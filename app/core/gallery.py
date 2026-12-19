"""图文资源与文件下载。"""
import errno
import hashlib
import json
import os
import re
import shutil
import threading
from .. import core


def gallery_items(info):
    """图文的每张图（选图片的网格用）：[{'i': 第几张（从 1 起）, 'thumb': 小图地址, 'url': 原图, 'headers': 请求头,
    'live': 有没有实况视频, 'width', 'height'}]"""
    out = []
    for i, img in enumerate((info or {}).get('vd_gallery') or [], 1):
        out.append({'i': i, 'thumb': img.get('thumb') or img['url'], 'url': img['url'],
                    'headers': img.get('http_headers') or info.get('http_headers') or {},
                    'live': bool((img.get('live') or {}).get('url')),
                    'width': img.get('width') or 0, 'height': img.get('height') or 0})
    return out


def picked_label(label, info, pick):
    """图文只选了几张时，清晰度框里跟着写「所选 2 张图片」（原来是「全部 17 张图片」），实况视频也只数选中的。
    手机版是 MainViewModel.kt 的 pickedLabel，改这里要一起改。"""
    if not pick:
        return label
    lives = sum(1 for it in gallery_items(info) if it['live'] and it['i'] in pick)
    label = re.sub(r'^全部 \d+ 张图片', f'所选 {len(pick)} 张图片', label)
    return re.sub(r' \+ \d+ 段实况视频', f' + {lives} 段实况视频' if lives else '（都没有实况视频）', label)


def gallery_files(info, with_live=True, pick=None, codec_pref='compat'):
    """图文要下载的文件：[(第几张, [地址, 备用地址…], 请求头, 扩展名, 是不是实况视频)]。
    pick：只要这几张（第几张，从 1 起）；None = 全部。codec_pref：实况有 H.264 版本时，看重兼容就用它，否则用原片"""
    out = []
    pick = set(pick) if pick else None
    for i, img in enumerate((info or {}).get('vd_gallery') or [], 1):
        if pick is not None and i not in pick:
            continue
        headers = img.get('http_headers') or info.get('http_headers') or {}
        out.append((i, [img['url'], *(img.get('alt_urls') or [])], headers, img.get('ext') or 'jpg', False))
        live = img.get('live') or {}
        if with_live and live.get('url'):
            urls = [live['url'], *(live.get('alt_urls') or [])]
            if live.get('h264'):
                urls.insert(0 if codec_pref in ('compat', 'h264') else 1, live['h264'])
            out.append((i, urls, live.get('http_headers') or headers, live.get('ext') or 'mp4', True))
    return out


def gallery_paths(ydl, info, title, outtmpl, jobs):
    """图文的保存位置。返回 (每个文件的路径, 任务的「文件」)：
    帖子里只有一张图（没有实况）→ 和视频一样按文件名模板存成一个文件；
    多张 → 按文件名模板建一个文件夹，里面是「标题_01.jpg」「标题_01.mp4」（实况视频和它那张图同名）。
    只选了其中几张时也放进文件夹、保留原来的序号（标题_07.jpg），以后再补下别的几张不会冲突"""
    from yt_dlp.utils import sanitize_filename
    base = ydl.prepare_filename({**info, 'ext': 'jpg'}, outtmpl=outtmpl)
    base = base[:-4] if base.lower().endswith('.jpg') else os.path.splitext(base)[0]
    count = len((info or {}).get('vd_gallery') or []) or len(jobs)
    if len(jobs) == 1 and count == 1:
        path = f'{base}.{jobs[0][3]}'
        return [path], path
    width = max(2, len(str(count)))
    short = sanitize_filename(title or info.get('id') or 'image')[:40].strip(' .') or 'image'
    return [os.path.join(base, f'{short}_{i:0{width}d}.{ext}') for i, _u, _h, ext, _live in jobs], base


IMAGE_EXTS = ('jpg', 'png', 'webp', 'gif', 'heic', 'avif', 'jpeg')
VIDEO_EXTS = ('mp4', 'mov', 'webm')


def sniff_ext(head):
    """按文件开头的几个字节认出真正的格式（网站给的扩展名常常不对：小红书原图可能是 HEIC / PNG）。认不出返回 ''"""
    if head[:3] == b'\xff\xd8\xff':
        return 'jpg'
    if head[:8] == b'\x89PNG\r\n\x1a\n':
        return 'png'
    if head[:4] == b'GIF8':
        return 'gif'
    if head[:4] == b'RIFF' and head[8:12] == b'WEBP':
        return 'webp'
    if head[4:8] == b'ftyp':
        brand = head[8:12]
        if brand in (b'heic', b'heix', b'hevc', b'heim', b'heis', b'mif1', b'msf1'):
            return 'heic'
        if brand in (b'avif', b'avis'):
            return 'avif'
        if brand == b'qt  ':
            return 'mov'
        return 'mp4'
    if head[:4] == b'\x1a\x45\xdf\xa3':
        return 'webm'
    return ''


def existing_variant(path, video=False):
    """同名但扩展名可能被纠正过的已下载文件（续传时判断这张图下过没有）"""
    stem = os.path.splitext(path)[0]
    for ext in (os.path.splitext(path)[1].lstrip('.'), *(VIDEO_EXTS if video else IMAGE_EXTS)):
        p = f'{stem}.{ext}'
        if ext and core._file_size(p) > 0:
            return p
    return ''


_gallery_lock = threading.Lock()


def _numbered(stem):
    yield stem
    for i in range(2, 10001):
        yield f'{stem} ({i})'
    raise OSError('同名文件太多，请更换下载目录')


class GalleryReservation:
    """按输出位置登记帖子和成品签名。只保存摘要，不把网址、标题或登录参数写进数据目录。"""
    def __init__(self, task, paths, target):
        from ..history import video_key

        def digest(value):
            return hashlib.sha256(value.encode('utf-8')).hexdigest()

        info = task.video.info
        self.owner = digest(video_key({**info, 'webpage_url': info.get('webpage_url') or task.video.url}))
        self.pending = {}
        self.overwrites = {}
        single = paths == [target]
        base, ext = os.path.splitext(target) if single else (target, '')
        folder = os.path.join(core.DATA, 'gallery')
        os.makedirs(folder, exist_ok=True)
        with _gallery_lock:
            for stem in _numbered(base):
                key = digest(os.path.realpath(stem).casefold())
                self.path = os.path.join(folder, key + '.json')
                try:
                    data = self._read()
                except FileNotFoundError:
                    # 旧任务没有登记表，只有同一任务保存的签名能证明目录归属。
                    previous = task._expected_name == stem + ext and any(
                        task.files.output(p, '', existing=True) for p in task.files.dump()['files']
                        if (os.path.splitext(p)[0] if single else os.path.dirname(p)) == stem)
                    if not previous:
                        if single and existing_variant(stem + ext):
                            continue
                        if not single and os.path.lexists(stem) and (
                                not os.path.isdir(stem) or os.path.islink(stem) or
                                any(os.path.splitext(p)[1][1:].lower() in IMAGE_EXTS + VIDEO_EXTS
                                    for p in os.listdir(stem))):
                            continue
                    data = {'owner': self.owner, 'files': {}}
                    try:
                        with open(self.path, 'x', encoding='utf-8') as f:
                            json.dump(data, f)
                    except FileExistsError:
                        continue
                if data['owner'] == self.owner:
                    self.files = data['files']
                    self.target = stem + ext
                    self.paths = [self.target] if single else [os.path.join(stem, os.path.basename(p)) for p in paths]
                    break

    def _read(self):
        with open(self.path, encoding='utf-8') as f:
            try:
                return json.load(f)
            except json.JSONDecodeError:
                return {'owner': None}  # 其它进程仍在登记，或上次写入被中断

    def existing(self, job, path, task):
        from ..task_files import signature
        entry = self.files.get(f'{job[0]}:{job[4]}')
        if entry:
            suffix, stamp = entry
            if re.fullmatch(r'(?: \(\d+\))?\.[a-zA-Z0-9]+', suffix):
                candidate = os.path.splitext(path)[0] + suffix
                if stamp and signature(candidate) == stamp:
                    if task.overwrite:
                        self.overwrites[path] = (candidate, stamp)
                        return ''
                    return candidate
        # 旧版或上次被中断的任务仍可凭任务清单认领，不能只看文件名。
        candidate = existing_variant(path, video=job[4])
        if not task.overwrite and candidate and task.files.output(candidate, '', existing=True):
            return candidate
        return ''

    def remember(self, job, path, output):
        if output:
            suffix = output['path'][len(os.path.splitext(path)[0]):]
            self.pending[f'{job[0]}:{job[4]}'] = [suffix, output['stamp']]

    def save(self):
        """一次合并本轮的成品，保留并发任务补下的其它序号。"""
        from .. import fsutil
        if not self.pending:
            return
        with _gallery_lock:
            data = self._read()
            if data['owner'] != self.owner:
                raise OSError('图文保存位置已变化，请重试')
            data['files'].update(self.pending)
            fsutil.write_json(self.path, data, unique=True)


def _copy_new(tmp, dest):
    """exFAT 等不支持硬链接。独占创建并校验成品，失败只清理自己创建的文件。"""
    from ..fsutil import sha256
    identity = None
    try:
        with open(tmp, 'rb') as src, open(dest, 'xb') as dst:
            identity = os.fstat(dst.fileno())
            shutil.copyfileobj(src, dst)
            dst.flush()
            os.fsync(dst.fileno())
        if sha256(tmp) != sha256(dest) or not os.path.samestat(identity, os.lstat(dest)):
            raise OSError('图文文件复制校验失败')
    except BaseException:
        try:
            if identity and os.path.samestat(identity, os.lstat(dest)):
                os.unlink(dest)
        except FileNotFoundError:
            pass
        raise
    os.unlink(tmp)


def _publish_new(tmp, dest, owned=None):
    from ..task_files import _move_new, signature
    stem, ext = os.path.splitext(dest)
    if owned:
        path, stamp = owned
        if os.path.splitext(path)[1].lower() == ext.lower() and signature(path) == stamp:
            os.replace(tmp, path)
            return path
    for candidate in _numbered(stem):
        try:
            try:
                _move_new(tmp, candidate + ext)
            except OSError as exc:
                if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EPERM, errno.ENOSYS):
                    raise
                _copy_new(tmp, candidate + ext)
            return candidate + ext
        except FileExistsError:
            continue


def fetch_file(ydl, urls, headers, dest, on_bytes=None, should_stop=None, chunk=256 * 1024):
    """下载一个小文件（图片 / 实况视频）：先写 dest.part，下完改名。地址依次试，网站返回网页（不是图片 / 视频）也算失败。
    扩展名和文件真实格式不符时按真实格式改名。on_bytes(增加的字节数)：失败时会把这个地址已经报过的字节数减回去。
    返回 (文件大小, 最终路径)。"""
    from yt_dlp.networking import Request
    original = dest
    tmp = dest + '.part'
    if getattr(ydl, 'vd_gallery_files', False) is True:
        import uuid
        tmp += '.' + uuid.uuid4().hex
    clean = {k: v for k, v in (headers or {}).items() if k.lower() not in ('cookie', 'range')}
    last = None
    for url in urls:
        n = 0
        try:
            resp = ydl.urlopen(Request(url, headers=clean))
            try:
                ctype = (resp.headers.get('Content-Type') or '').lower()
                if 'text/html' in ctype or 'application/json' in ctype:
                    raise OSError(f'网站返回的不是文件（{ctype}）')
                with open(tmp, 'wb') as f:
                    while True:
                        if should_stop and should_stop():
                            raise core._Stopped()
                        block = resp.read(chunk)
                        if not block:
                            break
                        f.write(block)
                        n += len(block)
                        if on_bytes:
                            on_bytes(len(block))
            finally:
                resp.close()
            if not n:
                raise OSError('下载到的文件是空的')
            with open(tmp, 'rb') as f:
                real = sniff_ext(f.read(16))
            cur = os.path.splitext(dest)[1].lstrip('.').lower().replace('jpeg', 'jpg')
            if real and real != cur:
                dest = f'{os.path.splitext(dest)[0]}.{real}'
            if getattr(ydl, 'vd_gallery_files', False) is True:
                dest = _publish_new(tmp, dest, getattr(ydl, 'vd_gallery_overwrites', {}).get(original))
            else:
                os.replace(tmp, dest)
            return n, dest
        except core._Stopped:
            if getattr(ydl, "vd_gallery_files", False) is True:
                try:
                    os.remove(tmp)
                except OSError:
                    pass
            raise
        except Exception as e:  # noqa: BLE001 - 换下一个地址
            last = e
            if n and on_bytes:
                on_bytes(-n)
    try:
        os.remove(tmp)
    except OSError:
        pass
    raise last or OSError('没有下载地址')
