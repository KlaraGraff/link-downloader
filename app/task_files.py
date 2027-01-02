"""电脑版任务的临时文件清单。只有写入时登记的文件才允许取消清理。"""
import contextlib
import errno
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass, replace

from .config import SUBFOLDER_MODES, filename_parts
from .details import publication_date
from .fsutil import same_name


_folder_lock = threading.Lock()         # 建文件夹、收回空文件夹：两个任务用同一层时别一个建一个收
_publish_lock = threading.Lock()
_OWN_DIR = re.compile(r'\.vd-[a-f0-9]{16}')
_BOOK = '.vd-files'
_EMPTY = hashlib.sha256().digest()
_NO_LINK = (errno.EXDEV, errno.ENOTSUP, errno.EOPNOTSUPP, errno.EPERM, errno.ENOSYS)
_EPISODE = re.compile(r'(?:第([0-9]{2,9})集(?: (P[0-9]{2,9}))?|P[0-9]{2,9})')


def _content_hash(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.digest()


def _require_content(path, expected):
    want = expected[1] if isinstance(expected, tuple) else None
    if want is not None and _content_hash(path) != want:
        raise OSError('下载文件已变化，请重新下载')

def _require(path, expected):
    stamp = expected[0] if isinstance(expected, tuple) else expected
    if not stamp or signature(path) != stamp:
        raise OSError('下载文件已变化，请重新下载')
    _require_content(path, expected)


def _publish_hidden(hidden, dest, stamp, digest, made):
    try:
        _rename_exclusive(hidden, dest)
    except OSError as exc:
        if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOSYS):
            raise
        try:
            os.link(hidden, dest)
        except OSError as link_error:
            if link_error.errno not in _NO_LINK:
                raise
            # Reserve an empty inode, then replace only that inode with the
            # verified hidden file. A killed copy never exposes final bytes.
            with open(dest, 'xb') as placeholder:
                reserved = _stamp(os.fstat(placeholder.fileno()))
            made(reserved, _EMPTY)
            try:
                if signature(dest) != reserved or reserved[2] != 0:
                    raise FileExistsError(dest)
                os.rename(hidden, dest)
                made(stamp, digest)
            except OSError:
                if signature(dest) == reserved:
                    with contextlib.suppress(OSError):
                        os.unlink(dest)
                raise
            stamp = _stamp(os.stat(dest))
    made(stamp, digest)
    _require(dest, (stamp, digest))
    return stamp


def _ignore(*_):
    pass


def _staging(source, dest):
    """复制时先写的临时文件放在任务自己的 .vd- 目录里（和下载目录同一个卷），万一删不掉，清理任务时还能收回。"""
    for folder in map(os.path.dirname, (source, dest)):
        if any(_OWN_DIR.fullmatch(os.path.basename(p)) for p in (folder, os.path.dirname(folder))):
            return folder
    return os.path.dirname(dest)


def _copy_new(source, dest, expected=None, made=_ignore):
    expected = expected or (signature(source), _content_hash(source))
    _require(source, expected)
    with open(source, 'rb') as src:
        if _stamp(os.fstat(src.fileno())) != (expected[0] if isinstance(expected, tuple) else expected):
            raise OSError('下载文件已变化，请重新下载')
        hidden = tempfile.NamedTemporaryFile(prefix='.vd-publish-', dir=_staging(source, dest), delete=False)
        identity = os.fstat(hidden.fileno())
        try:
            with hidden:
                try:
                    shutil.copyfileobj(src, hidden)
                    hidden.flush()
                finally:            # ExFAT、FAT 的空文件写进数据后会换编号，失败时才认得出该删的是它
                    with contextlib.suppress(OSError):
                        hidden.flush()
                    identity = os.fstat(hidden.fileno())
                os.fsync(hidden.fileno())
                stamp = _stamp(os.fstat(hidden.fileno()))
                hidden.seek(0)
                digest = hashlib.file_digest(hidden, 'sha256').digest()
            _require(source, expected)
            if digest != _content_hash(source):
                raise OSError('下载文件复制校验失败')
            _require(hidden.name, (stamp, digest))
            copied = _publish_hidden(hidden.name, dest, stamp, digest, made)
        finally:
            with contextlib.suppress(OSError):
                if os.path.samestat(identity, os.lstat(hidden.name)):
                    os.unlink(hidden.name)
    _require(source, expected)
    _require(dest, (copied, digest))
    os.unlink(source)
    return copied, digest


def _rename_exclusive(source, dest):
    import ctypes
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    if rename(os.fsencode(source), os.fsencode(dest), 0x00000004):  # RENAME_EXCL
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), dest)


def _move_new(source, dest, expected=None, made=_ignore):
    """dest 一放好就用它的签名和内容调用 made，之后的步骤（比如删掉 source）再出错，调用方也知道 dest 是自己的。"""
    before = expected or (signature(source), _content_hash(source))
    _require(source, before)
    if os.name == 'nt':
        os.rename(source, dest)  # Windows 不覆盖
        made(*before)
    else:
        if sys.platform == 'darwin':
            try:
                _rename_exclusive(source, dest)
                made(*before)
                return before
            except OSError as exc:
                if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOSYS):
                    raise
        try:
            _require(source, before)
            os.link(source, dest)
        except OSError as exc:
            if exc.errno not in _NO_LINK:
                raise
            return _copy_new(source, dest, before, made)
        made(*before)
        _require(dest, before)
        _require(source, before)
        os.unlink(source)
    return before


def _stamp(s):
    return [s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns]


@dataclass(frozen=True)
class TaskNaming:
    """入队就确定规则。首次写入时记住日期，跨日续传仍能找到同一份半成品。"""
    template: str
    subfolder: str
    published: str
    saved: str = ''
    episode: str = ''

    @classmethod
    def capture(cls, video, settings):
        from .collection import current_episode
        episode, info = '', video.info if isinstance(video.info, dict) else {}       # 存坏了的任务也要恢复出来
        if 'episode' in filename_parts(settings.filename_template):
            label = current_episode(info, video.collection, video.episode)
            if isinstance(label, str) and _EPISODE.fullmatch(label):
                episode = label
        return cls(settings.filename_template, settings.subfolder, publication_date(info), episode=episode)

    @classmethod
    def restore(cls, data):
        plan = cls(**data)
        if (not filename_parts(plan.template) or plan.subfolder not in SUBFOLDER_MODES
                or not isinstance(plan.episode, str) or plan.episode and not _EPISODE.fullmatch(plan.episode)
                or any(not re.fullmatch(r'(?:[0-9]{8})?', date) for date in (plan.published, plan.saved))):
            raise ValueError
        return plan


def compose_name(template, values):
    """设置示例和成品用同一套拼接规则。没有的段连同分隔符一起省略。"""
    parts = [values[key] for key in filename_parts(template) if values[key]]
    if not parts:
        return values['title']
    if len(parts) == 2 and template in ('title_quality', 'title_id'):
        return f'{parts[0]} [{parts[1]}]'
    return (' - ' if template == 'uploader_title' else '_').join(parts)


def _component(value, limit):
    """沿用 yt-dlp 的非法字符替换，按 Windows 的 UTF-16 长度截断，不能切开表情。"""
    from yt_dlp.utils import sanitize_filename
    raw = str(value or '').strip()[:512]
    text = sanitize_filename(raw).encode('utf-16-le', 'ignore')[:limit * 2].decode('utf-16-le', 'ignore').strip(' .')
    if re.match(r'(?i)^(?:con|prn|aux|nul|conin\$|conout\$|(?:com|lpt)[0-9¹²³]) *(?:\.|$)', text):
        return '_' + text
    return text


def literal_template(path):
    # yt-dlp 先展开环境变量再填模板。%% 与 $ 混用时仍可能展开 %PATH%，
    # 让这两个符号都到填模板时才出现（未定义字段的默认值）。
    return path.replace('%', '%(vd_percent|%)s').replace('$', '%(vd_dollar|$)s')


def _author(video):
    info = video.info
    return info.get('uploader') or info.get('channel') or info.get('creator') or video.uploader


def _without_episode(title, label):
    """只移出与这次集号相同的标记，保留作品标题里的其他数字。"""
    original = title
    match = _EPISODE.fullmatch(label)
    if no := match[1]:
        title = re.sub(rf'第\s*0*{int(no)}\s*集', ' ', title, count=1)
    if part := match[2] or (label if not no else ''):
        title = re.sub(rf'(?i)(?<![a-z0-9])P0*{int(part[1:])}(?![a-z0-9])', ' ', title, count=1)
    return original if title == original else ' '.join(title.split()).strip(' _-')


def episode_heading(title, label):
    """只改变卡片上的显示顺序。课程名很长时，也能分清每张卡片是哪一集。"""
    if not label or not _EPISODE.fullmatch(label) or title.startswith(label + ' '):
        return title
    return f'{label} {_without_episode(title, label)}'.rstrip()


def _media_stem(video, plan, tag='', live_start='', suffix=''):
    info = video.info
    work = _component(info.get('id'), 40)
    # 直播标题的时间只到分钟，自己加到秒。Pixiv 选页的「1/3 张」只用于显示，目录仍与整部共用。
    title = (live_start and info.get('vd_title')) or info.get('title') or (video.title if video.title != video.url else '')
    keys = filename_parts(plan.template)
    if 'episode' in keys and plan.episode and title:
        title = _component(_without_episode(str(title), plan.episode), 80)
    else:
        title = _component(title, 100 if len(keys) == 1 else 80) or work or '作品'
    values = dict(title=title, author=_component(_author(video), 30), id=work, published=plan.published,
                  saved=plan.saved, quality=_component(tag, 30), episode=plan.episode)
    if live_start:
        if plan.template.startswith('custom:'):
            suffix = ' ' + live_start + suffix
        else:
            values['title'] += ' ' + live_start
    # 给片段、重名编号、弹幕版、字幕语言和临时扩展名留空间，优先缩短标题，保留末尾的 ID 和日期。
    stem = compose_name(plan.template, values)
    used = len((stem + suffix).encode('utf-16-le')) // 2
    if used > 170 and 'title' in keys:
        values['title'] = _component(title, max(8, len(title.encode('utf-16-le')) // 2 - (used - 170)))
        stem = compose_name(plan.template, values)
    return stem + suffix


def _stem(task, plan, live_start=''):
    from . import clip
    tag = task.option.tag
    if task.option.kind == 'gallery' and task.compressed_gallery:
        tag = ''  # gallery_paths 已为各个命名预设加上「 [压缩图]」
    elif plan.template != 'title_quality' and (task.option.kind != 'video' or tag in ('默认', '动图')):
        tag = ''  # 旧预设保留 [图文]、[TXT · 3 章] 等原有格式
    suffix = ''
    if task.section:
        suffix = f' [片段 {clip.label(task.section)}' + (' 精确]' if task.precise else ']')
    return _media_stem(task.video, plan, tag, live_start, suffix)


def group_folders(platform, author, mode):
    if mode not in ('platform', 'platform_uploader'):
        return ()
    site = _component(platform, 40) or '其它'
    return (site, _component(author, 40) or '未知作者') if mode == 'platform_uploader' else (site,)


def cover_target(video, settings):
    """单独保存封面：点保存时确定规则和目录，等封面加载完毕后仍用这一次的选择。"""
    plan = TaskNaming.capture(video, settings)
    title = video.title[:80] if plan.template in ('title', 'title_quality') else _media_stem(
        video, replace(plan, saved=time.strftime('%Y%m%d')))
    return title, settings.download_dir, group_folders(video.platform, _author(video), plan.subfolder)


def final_stem(task, fallback):
    """成品移出临时目录时才确定保存日期。按字段重新组合，不能误改发布日期或标题里的数字。"""
    plan = task.naming
    if plan and 'saved' in filename_parts(plan.template) and plan.saved != (today := time.strftime('%Y%m%d')):
        return _stem(task, replace(plan, saved=today))
    return fallback


def output_template(task, s, now_name):
    """输出文件名模板。只让 yt-dlp 填实际扩展名，不把站点提供的内容当成模板。"""
    plan = task.naming or TaskNaming.capture(task.video, s)
    if not plan.saved:
        task.naming = plan = replace(plan, saved=time.strftime('%Y%m%d'))
    stem = _stem(task, plan, (task.began or now_name()) if task.live else '')
    path = os.path.join(task.out_dir, *group_folders(task.video.platform, _author(task.video), plan.subfolder))
    if plan.subfolder != 'none' and not task.files._inside(path):
        raise OSError('自动分出的文件夹指向了保存目录以外，请更换保存位置')
    return literal_template(os.path.join(path, stem)) + '.%(ext)s'


def signature(path, directory=False):
    try:
        s = os.lstat(path)
        if not (stat.S_ISDIR if directory else stat.S_ISREG)(s.st_mode) or not s.st_ino:
            return None
        return [s.st_dev, s.st_ino] if directory else _stamp(s)
    except (OSError, ValueError):
        return None


def _born(path):
    """[文件编号, 创建时间]。程序往里写的时候，大小和修改时间会变，这两个不会。"""
    s = os.lstat(path)
    born = getattr(s, 'st_birthtime', 0)
    return [s.st_ino, born if born > 0 else None]


def _still(path, saved):
    """还是不是 _born() 记下的那个文件。不知道的那一项不比，两项都不知道就不算。"""
    try:
        now = _born(path)
    except (OSError, ValueError):
        return False
    return any(saved) and all(old is None or old == new for old, new in zip(saved, now))


def _create(path):
    """新建一个文件，返回 _born()。ExFAT、FAT 的空文件没有固定编号，清空再写又会换一个，那里只能看创建时间。"""
    with open(path, 'xb', buffering=0) as f:        # 有缓冲的话，关文件时会再写一次、再报一次错
        try:
            empty = os.fstat(f.fileno()).st_ino
            f.write(b'\0')
        except OSError:             # 硬盘满了：还没登记，不收回就会一直藏着
            f.close()
            os.remove(path)
            raise
    number, born = _born(path)
    return [number if number == empty else None, born]


def _is_state(path, size):
    """是不是多连接下载的进度文件（见 fastdl.progress_data），而且说的是这么大的那个文件。"""
    stamp = signature(path)
    if not stamp or stamp[2] > 1024 * 1024:
        return False
    try:
        with open(path, encoding='utf-8') as f:
            data = json.load(f)
    except (OSError, ValueError):
        return False
    return (isinstance(data, dict) and {'version', 'resource', 'etag', 'digest', 'total', 'segments'} <= data.keys()
            and data['version'] == 1 and data['total'] == size and isinstance(data['segments'], list))


def _shadow(path):
    """exFAT 存不了扩展属性，macOS 会在旁边另放一个「._原名」。是它的才返回路径，内容不像的当成别人的文件。"""
    folder, name = os.path.split(path)
    shadow = os.path.join(folder, '._' + name)
    with contextlib.suppress(OSError):
        if signature(shadow):
            with open(shadow, 'rb') as f:
                if f.read(4) == b'\x00\x05\x16\x07':
                    return shadow


def _rmdir(folder):
    """只删真正空的目录。只剩「._」文件时，macOS 的 rmdir 会不看内容，把它们一起删掉。"""
    if os.listdir(folder):
        raise OSError(errno.ENOTEMPTY, os.strerror(errno.ENOTEMPTY), folder)
    os.rmdir(folder)


def _sync(path):
    """等内容真正写到盘上。macOS 的 fsync 只送到硬盘的缓存，突然拔掉还是会丢。"""
    f = os.open(path, os.O_RDONLY)      # 目录也能打开
    try:
        if sys.platform == 'darwin':
            import fcntl
            try:
                fcntl.fcntl(f, fcntl.F_FULLFSYNC)
                return
            except OSError as exc:
                if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOTTY):
                    raise
        os.fsync(f)
    finally:
        os.close(f)


def flush(path):
    """成品用上最终的名字之前先写到盘上，改名后再写文件夹（名字记在那里）：显示完成后马上拔掉硬盘，也不会剩一个
    坏文件。只在下载线程里调用。有的网络盘不支持，那就和以前一样；真的写不进去要报错，不能算下载完成。
    Windows 只读打开的文件不能这样写，保持原样。确实写好了才返回 True。"""
    if os.name == 'nt':
        return False
    try:
        _sync(path)
        return True
    except OSError as exc:
        if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOTTY, errno.ENOSYS,
                             errno.EPERM, errno.EACCES, errno.EBADF):
            raise
        return False


def flush_folders(folder, root):
    """从成品所在的文件夹写到下载目录的上一层：中间的（平台、作者）和下载目录本身都可能是刚建的。不越过所在的卷。"""
    top = os.path.dirname(os.path.realpath(root))
    folder = os.path.realpath(folder)
    while True:
        flush(folder)
        if folder == top or os.path.ismount(folder):
            return
        folder = os.path.dirname(folder)


def renumbered(saved, now):
    """macOS 重启、重新接上移动硬盘后，同一个卷的设备号会变。路径和文件编号都没变时，返回换上现在设备号的记录。
    大小和修改时间不动，仍由调用方逐项核对。Windows 的卷序列号不会变，不放宽。"""
    if (os.name != 'nt' and now and isinstance(saved, list) and len(saved) == len(now)
            and saved[0] != now[0] and saved[1] == now[1]):
        return [now[0], *saved[1:]]
    return saved


def output_paths(outputs, fallback):
    """旧记录只认明确的单文件，新记录按清单核对。目录不能当成文件清单。"""
    if outputs is None:
        stamp = signature(fallback) if fallback else None
        return [(fallback, stamp)] if stamp else []
    return [(f['path'], now) for f in outputs if isinstance(f, dict) and f.get('stamp')
            and isinstance(f.get('path'), str) and (now := signature(f['path']))
            and now == renumbered(f['stamp'], now)]


def batch_file_count(tasks):
    """文件变动、丢失或没有可用清单时，仍然统计本来应传的文件。"""
    return sum(max(1, len(t.get('outputs') or [])) for t in tasks if t.get('status') == 'completed')


def batch_paths(tasks):
    """引擎只交回选中的成品，文件编号同 queue.OutputFile。"""
    for task in tasks:
        base = task.get('filePath')
        if task.get('status') != 'completed' or not base:
            continue
        if 'outputs' not in task:
            yield from output_paths(None, base)
            continue
        for f in task.get('outputs') or []:
            rel = f.get('relative', '')
            path = os.path.join(base, rel) if rel else base
            if rel and (os.path.splitdrive(rel)[0] or os.path.isabs(rel) or '..' in rel.replace('\\', '/').split('/')
                        or os.path.realpath(path) != os.path.join(os.path.realpath(base), rel)):
                continue
            stamp = signature(path)
            if not stamp:
                continue
            # GetFileInformationByHandle 返回 32 位卷序列号，Python 的 st_dev 可能是 64 位。
            volume, saved = stamp[0] & 0xffffffff, str(f.get('id'))
            same = saved == f'{volume:x}:{stamp[1]:x}' if os.name == 'nt' else saved.endswith(f':{stamp[1]:x}')
            if same and stamp[2:] == [f.get('size'), f.get('modified')]:
                yield path, stamp


def _real(path):
    try:
        return os.path.realpath(path)
    except OSError:             # 盘在，但是打不开（没联网的 NAS、没解锁的盘）：先照写的记着，打得开了再算
        return os.path.abspath(path)


def away(folder):
    """盘没插、没解锁，网络盘没连上，进不去。只是文件夹被删了的不算：里面的也一起没了"""
    while not os.path.lexists(folder) and os.path.dirname(folder) != folder:
        if os.path.dirname(folder) == '/Volumes':       # Mac：盘拔掉以后这一层就没了，再往上总是在的
            return True
        folder = os.path.dirname(folder)
    return not os.path.isdir(folder)


class Torn(Exception):
    """成品在原来的文件里改，改到一半出错了：不能当成下好的"""

    def __init__(self):
        super().__init__('写封面写到一半出错了，存下来的后半截放不了：保存位置可能断开过一下。连好以后再重试，会重新下载')


class TaskFiles:
    def __init__(self, root):
        self.root = _real(root)
        self._lock = threading.RLock()
        self._dirs = {}
        self._files = {}
        self._subdirs = {}
        self._synced = {}       # 停下来时确认写到盘上的文件和当时的签名
        self._made = {}         # 正在往里写的音频：位置 -> _born()，写完就去掉
        self._placed = {}       # 移出到一半的成品：临时位置 -> [最终位置, 签名, 内容]，整组移完才清空
        self._books = {}        # 隐藏目录 -> 里面那份清单（_BOOK）的 _born()。下载中新建的文件随时记进去，见 mine
        self._created = {}      # 自己新建的文件 -> 编号和创建时间
        self._foreign = set()   # 下载中发现被换成了别人的文件：不认领、不删
        self._booked = {}       # 隐藏目录 -> {文件名: 清单里最后记下的编号和创建时间}
        self._open = set()      # 正在下载的隐藏目录，停下来（sync）才清空
        self._unread = set()    # 软件被强制关掉时还在下载的隐藏目录，要看清单才知道多了哪些文件。清理掉或接着用才去掉
        self.unsaved = False    # 开始用一个隐藏目录、新建了清单，任务列表要再存一次，不然下次找不到
        self._sealed = set()
        self._streams = set()
        self._live = set()
        self._active = set()
        self._folders = set()       # 为了存文件新建的文件夹：取消以后空着的话收回
        self._lent = set()          # 归了别的任务的文件
        self._cut = {}              # 下到一半盘不见了、来不及登记的：{「.vd-」文件夹: 里面哪几个名字是自己的}
        self._editing = ''          # 正在原地改的成品，见 editing
        self._kept = None           # 移动硬盘没插、网络盘没连上时打开的软件：登记的先原样留着

    def _inside(self, path):
        try:        # 网络盘最上面那一层（\\nas\共享名）末尾没有反斜杠，D:\ 这样的有：都加上再比。commonpath 碰到前一种会报错
            root, real = (os.path.normcase(p).rstrip(os.sep) + os.sep for p in (self.root, os.path.realpath(path)))
        except (ValueError, OSError):
            return False
        return real.startswith(root)

    def _back(self):
        """盘插回来了：真实位置再算一次（网络盘连上前后不是一个写法），把留着的登记核对一遍再用"""
        if os.path.isdir(self.root):
            self.root = _real(self.root)
            if self._kept:
                data, self._kept = self._kept, None
                self.restore(data)

    def open(self):
        """开始下之前先调这个，后面读写登记的才都是接回来以后的。保存位置打不开就抛 OSError"""
        os.makedirs(self.root, exist_ok=True)       # 不拿锁：断了的网络盘要等很久才回话，界面存盘也要用这把锁
        with self._lock:
            self._back()

    def makedirs(self, folder, leaf=''):
        """建文件夹（和里面的 leaf），记下哪几层是新建的。保存位置本身不算"""
        with self._lock, _folder_lock:
            self.open()
            if not self._inside(folder):
                raise OSError('下载文件夹的位置发生了变化，请检查保存位置')
            new, at = [], os.path.abspath(folder)
            while not os.path.lexists(at) and self._inside(at) and os.path.realpath(at) != self.root:
                new.append(at)
                at = os.path.dirname(at)
            os.makedirs(folder, exist_ok=True)
            self._folders.update(new)
            if leaf:
                os.mkdir(leaf)

    def output(self, path, kind, index=0, existing=False):
        stamp = signature(path) if path and self._inside(path) else None
        if stamp and (not existing or self._files.get(path) == stamp):
            return dict(path=path, kind=kind, index=index, ext=os.path.splitext(path)[1][1:].lower(), stamp=stamp)

    def temp(self, target):
        """yt-dlp 的 temp 和最终输出分开。同名的另一个任务不会复用这些分片。"""
        parent, name = os.path.split(os.path.abspath(target))
        with self._lock:
            self._back()
            known = {same_name(p): s for p, s in self._files.items()}
            books = self._book_paths()
            shadows = {same_name(x) for x in map(_shadow, [*self._files, *books]) if x}
            for folder, (original, identity) in self._dirs.items():
                if not identity or original != target or signature(folder, True) != identity:
                    continue
                # 暂停期间被换过文件、有人放进同名文件，整组都不接管。
                if folder in self._active or all(
                        known.get(same_name(p)) and known[same_name(p)] == signature(p)
                        for p in (os.path.join(folder, x) for x in os.listdir(folder))
                        if same_name(p) not in shadows and p not in books
                        and not re.search(r'\.old-[0-9a-f]{32}$', p)):  # 网站换了文件，旧的半截不接着用
                    self._reuse(folder)
                    self._start(folder)
                    self.stream(os.path.join(folder, name))
                    return os.path.join(folder, name)
            folder = os.path.join(parent, '.vd-' + uuid.uuid4().hex[:16])
            self.makedirs(parent, folder)
            self._dirs[folder] = [target, signature(folder, True)]
            self._start(folder)
            path = os.path.join(folder, name)
            self.stream(path)
            return path

    def prepare(self, target):
        """先建好要写的文件并登记，再交给 ffmpeg 覆盖。中途被强制关掉，下次也认得出来，不会一直藏着。"""
        path = self.temp(target)
        with self._lock:
            if path not in self._made or not self._ours(path):
                if os.path.lexists(path):       # 上次暂停剩下的
                    self.check(path)
                    os.remove(path)
                self._made[path] = _create(path)
                self.remember(path)
        return path

    def written(self, path):
        with self._lock:
            if path in self._made and self._ours(path):     # 硬盘没接上时先留着，接回来还认得出。被换掉的不认领
                self.remember(path)
                self._made.pop(path, None)

    def _start(self, folder):
        self._active.add(folder)
        self._unread.discard(folder)
        if folder not in self._open:        # 连接慢时，状态变化那次存盘早就过了
            self._open.add(folder)
            self.unsaved = True

    def _book_paths(self):
        return {p for f, born in self._books.items() if _still(p := os.path.join(f, _BOOK), born)}

    def mine(self, path, create=True, strict=False):
        """下载器马上要写（create=False：刚写了）隐藏目录里的这个文件，把编号和创建时间记进清单。任务列表只在状态变化时
        存盘，软件被强制关掉时，之后新建的文件全靠它认出来。写之前先建好空的，下载器再接着写，还是同一个文件。
        strict：已经在那里、又不是我们的文件就不登记，以后也不认领，返回 False。"""
        path = os.path.abspath(path)
        folder, name = os.path.split(path)
        book = os.path.join(folder, _BOOK)
        with self._lock, contextlib.suppress(OSError):      # 记不了清单不影响下载
            if folder not in self._active or signature(folder, True) != self._dirs[folder][1]:
                return
            if create and folder not in self._books:
                self._books[folder] = _create(book)
                self.unsaved = True
            if folder not in self._books or not _still(book, self._books[folder]):
                return
            booked, new = self._booked.setdefault(folder, {}), create and not os.path.lexists(path)
            if new:
                open(path, 'xb').close()
            if not signature(path):
                return
            number, born = _born(path)
            entry = [number if self._books[folder][0] else None, born]
            if new:
                self._created[path] = entry     # 清单写不进去时，也知道是自己建的
            if strict and not (self._files.get(path) == signature(path)
                               or any(_still(path, e) for e in (booked.get(name), self._created.get(path)) if e)):
                self._foreign.add(path)
                return False
            if booked.get(name) != entry:
                with open(book, 'ab', buffering=0) as f:        # 先换行：上一行可能只写了一半
                    f.write(b'\n' + json.dumps([name, *entry]).encode() + b'\n')
                booked[name] = entry
            return True

    def _claim_rest(self):
        """停下来或清理时，认回 collect 不知道的文件，比如转换到一半的 MP3。下载中不能认：还在改名、改写。"""
        for folder in self._open & self._dirs.keys():
            if signature(folder, True) == self._dirs[folder][1]:
                with contextlib.suppress(OSError):
                    self._read_book(folder)

    def _read_book(self, folder):
        """按清单认回隐藏目录里的文件。名字、编号、创建时间都对得上才认。只能清理，不能续传：没确认写完。"""
        book = os.path.join(folder, _BOOK)
        if folder not in self._books or not _still(book, self._books[folder]):
            return
        with open(book, 'rb') as f:
            lines = f.read().splitlines()
        there = set(map(same_name, os.listdir(folder)))

        def known(path):
            stamp, now = self._files.get(path), signature(path)
            return bool(stamp and now) and renumbered(stamp, now) == now

        def claim(path):
            self._files[path] = [None, *signature(path)[1:]]

        for line in filter(None, lines):
            try:
                name, *born = json.loads(line)
                if len(born) != 2 or not name or os.path.basename(name) != name:
                    continue
            except (ValueError, TypeError):
                continue
            # 下载、合并完会去掉 .part、.temp，还是同一个文件
            for path in {os.path.join(folder, n) for n in (name, name.removesuffix('.part'), re.sub(r'\.temp(\.\w+)$', r'\1', name))
                         if same_name(n) in there}:
                if path not in self._made and path not in self._sealed and not known(path) and signature(path) and _still(path, born):
                    claim(path)
                if not known(path):
                    continue
                state = path.removesuffix('.part') + '.part.vdstate'
                for p in (state, state + '.tmp'):       # 每秒换一个新文件，记不过来：看内容是不是这个视频的进度
                    if not known(p) and _is_state(p, signature(path)[2]):
                        claim(p)

    def _reuse(self, folder):
        """马上要改这些文件，停下来时再重新写盘。有的卷时间只到秒，改过以后签名可能不变。"""
        self._synced = {p: s for p, s in self._synced.items()
                        if os.path.dirname(p) != folder and os.path.dirname(os.path.dirname(p)) != folder}

    def rebind(self):
        """唯一能把登记换成新设备号的地方。硬盘可能是没弹出就拔掉的：大小、时间都对，内容却没写完。所以只有确认写到
        盘上的才换，其余的设备号永久作废（None）：再保存、重开、换回旧编号都不能续传，只能清理。停下来时在的文件少了
        一个，同一目录的 .part 也作废：没有进度文件，预分配的 .part 看起来就是下完的。换了编号的目录同时停用，collect 不会重新认领。"""
        with self._lock:
            self._back()
            lost = {os.path.dirname(p) for p in self._synced if not signature(p) and p not in self._placed}
            for folder, entry in self._dirs.items():
                now = renumbered(entry[1], signature(folder, True))
                if now != entry[1]:
                    self._active.discard(folder)
                    entry[1] = now
            for path, stamp in self._files.items():
                now = renumbered(stamp, signature(path))
                if now == stamp:
                    continue
                if self._synced.get(path) == stamp and (os.path.dirname(path) not in lost
                                                       or '.part' not in os.path.basename(path)):
                    self._files[path] = self._synced[path] = now
                else:
                    self._files[path] = [None, *stamp[1:]]
            for folder, stamp in self._subdirs.items():
                self._subdirs[folder] = renumbered(stamp, signature(folder, True))
            for folder in self._unread & self._dirs.keys():     # 每次都看：ExFAT 上的空文件，重新接上又会换编号
                if signature(folder, True) == self._dirs[folder][1]:
                    with contextlib.suppress(OSError):
                        self._read_book(folder)
            for path in self._made:     # 软件被强制关掉时还在写：大小和存下的对不上，但确实是当时建的那个
                if self._ours(path):
                    self._files[path] = signature(path)

    def _ours(self, path):
        """_made 里的文件是不是当时建的那个。编号和创建时间都要对，不知道的那一项不比。"""
        folder = os.path.dirname(path)
        return folder in self._dirs and signature(folder, True) == self._dirs[folder][1] and _still(path, self._made[path])

    def unsure(self, paths):
        """哪些可能没写完（硬盘中途断开过），或者没写到盘上就不见了。确认写到盘上以后才变的，是别人动的，不算。
        附件变了也不算，可能是别人改的。硬盘还在报错就照样报错，不能当成文件没了。第一个是视频或音频本身。
        Windows 上从来没法确认，设备号也不会变，所以变了就当成别人动的。"""
        for p in (self.root, *map(os.path.dirname, paths), *paths):
            try:
                os.lstat(p)
            except (FileNotFoundError, NotADirectoryError):
                if p == self.root:
                    raise
        return {p for p in paths if (self._files.get(p) or [0])[0] is None
                or p not in self._synced and p not in self._placed
                and (not signature(p) or p == paths[0] and os.name != 'nt' and signature(p) != self._files.get(p))}

    def discard(self, path):
        """不要这个没写完的附件了。变动过的不删。"""
        stamp, now = self._files.pop(path, None), signature(path)
        if stamp and now and renumbered(stamp, now) == now:
            with contextlib.suppress(OSError):
                os.remove(path)

    def retire(self, path):
        """重新下载时不再用这个目录，里面的文件等新的下好（或者取消）再一起清理。"""
        with self._lock:
            self._forget_moves()
            if entry := self._dirs.get(os.path.dirname(path)):
                entry[0] = ''

    def _forget_moves(self):
        for target, stamp, digest in self._placed.values():     # 已经移出去的不删，只收回占名字的空文件
            now = signature(target)
            if now and now == renumbered(stamp, now) and digest == _EMPTY.hex() and not now[2]:
                with contextlib.suppress(OSError):
                    os.unlink(target)
        self._placed = {}

    def sync(self):
        """状态改成暂停或失败之前，在下载线程里调用。已经确认过、之后没再用过的不用看硬盘：硬盘可能正好没接上。"""
        with self._lock:
            self._claim_rest()
            for path, stamp in list(self._files.items()):       # 还没收到数据的空文件不用留，ExFAT 上它的编号也不固定
                if (os.path.dirname(path) in self._open and stamp[2] == 0 and path not in self._sealed
                        and (signature(path) or [0])[1:] == stamp[1:]):
                    with contextlib.suppress(OSError):
                        os.remove(path)
                        del self._files[path]
            files = self._files.copy()
            synced = {p: s for p, s in self._synced.items() if files.get(p, s) == s}
        for path, stamp in files.items():
            if path in synced:
                continue
            with contextlib.suppress(OSError):
                if signature(path) == stamp:
                    _sync(path)
                    if signature(path) == stamp:
                        synced[path] = stamp
        with self._lock:
            self._synced = synced
            self._open.clear()

    def stream(self, path):
        with self._lock:
            self._streams.add(os.path.abspath(path))

    def watch(self, ydl, task):
        self._active.clear()
        self._sealed.clear()
        if task.live:
            name = task._expected_name
            if name:
                self._live = {p for p in (name, os.path.splitext(name)[0] + '.ts') if not os.path.lexists(p)}
            return
        if not hasattr(ydl, 'get_output_path'):
            return
        output, download = ydl.get_output_path, ydl.dl
        covers = set()

        def path(dir_type='', filename=None):
            dest = output(dir_type, filename)
            # 最终文件也要隔离，否则下载器会先看到旁边的同名成品，直接返回「已下载」。
            return self.temp(dest) if filename and dir_type in ('', 'default', 'temp', 'thumbnail') else dest

        def dl(name, *args, **kwargs):
            self.stream(name)
            info = args[0] if args else kwargs.get('info')
            # 封面早于视频写完。中途取消时没有最终结果，只认下载器此刻交回的文件和签名。
            if ydl.params.get('writethumbnail') and info:
                for thumb in info.get('thumbnails') or ():
                    cover = thumb.get('filepath')
                    if not cover or cover in covers:
                        continue
                    folder = os.path.dirname(cover)
                    if folder in self._active and signature(folder, True) == self._dirs[folder][1]:
                        self.finished(cover, changed=True)
                        covers.add(cover)  # 双流只记一次。暂停恢复后会重新校验目录并重新下载封面。
            part = os.path.abspath(name) + '.part'
            state = part + '.vdstate'
            if os.path.lexists(state) or os.path.lexists(state + '.tmp'):
                from . import fastdl, fastfd
                # 多连接预分配的文件中间还有空洞。只保留本任务的旧进度，普通下载器从头开始。
                with self._lock:
                    for p in (part, state, state + '.tmp'):
                        if os.path.lexists(p) and (p not in self._files or self._files[p] != signature(p)):
                            raise fastdl.DownloadFailed('临时文件已变动，请检查保存目录')
                    if not fastfd.can_resume(info, ydl.params):
                        fastdl.park_partial(part, state)
            # 分片、ffmpeg 的在 fragfix、ffdl 里登记：先要读播放列表，读不到就什么也不留
            if (info and info.get('protocol') in ('http', 'https') and not info.get('fragments')
                    and not os.path.lexists(name) and (os.path.lexists(part) or not os.path.lexists(state))):
                self.mine(part)
            return download(name, *args, **kwargs)

        ydl.get_output_path, ydl.dl = path, dl
        return True

    def reopen(self, path, companions):
        # 只重新启用这一个目录，绝不把邻居或途中换入的文件登记为下载所得。
        with self._lock:
            self._back()
        self._undo()        # 要读完整个文件，不能占着锁：主线程存任务列表时也要用
        with self._lock:
            self._back()
            folder = os.path.dirname(path)
            if (folder not in self._dirs or not self._inside(folder)
                    or signature(folder, True) != self._dirs[folder][1]):
                raise OSError('原任务目录已变动，已保留现有文件，请检查保存位置')
            for p in (path, *companions):
                parent = os.path.dirname(p)
                if (not self._files.get(p) or signature(p) != self._files[p] or not self._inside(p)
                        or parent != folder and (os.path.dirname(parent) != folder
                        or not self._subdirs.get(parent) or signature(parent, True) != self._subdirs[parent])):
                    raise OSError('原文件已变动，已保留现有文件，请检查保存位置')
            self._active.clear()
            self._start(folder)
            self._sealed.update((path, *companions))
            self._reuse(folder)

    def check(self, path):
        """核对并返回本任务登记的文件签名。被替换的文件不能移动、覆盖、删除或上传。"""
        if not self._active:
            return None
        stamp = self._files.get(path)
        if not stamp or stamp != signature(path) or not self._inside(path):
            raise OSError('下载文件已变化，请重新下载')
        return stamp

    def finished(self, path, *, changed=False):
        """只在下载器刚交还文件，或本程序确实生成了新文件时登记。"""
        if not self._active:
            return
        with self._lock:
            folder = os.path.dirname(path)
            identity = self._dirs[folder][1] if folder in self._active else self._subdirs.get(folder)
            stamp = signature(path)
            if not stamp or not identity or signature(folder, True) != identity or not self._inside(path):
                raise OSError('下载文件位置已变化，请重新下载')
            if not changed and path in self._files and self._files[path] != stamp:
                raise OSError('下载文件已变化，请重新下载')
            self._files[path] = stamp
            self._sealed.add(path)
            self.mine(path, create=False)

    def make_data_dir(self, folder):
        if not self._active:
            return
        with self._lock:
            if os.path.dirname(folder) not in self._active or not self._inside(folder):
                raise OSError('弹幕临时目录已变化，请重新下载')
            os.mkdir(folder)
            self._subdirs[folder] = signature(folder, True)

    def _undo(self):
        """把移出到一半的成品放回临时目录。硬盘出错时可能放不回，登记就留着，重试时再放，不会多出一份，也不会一直
        失败。最终位置上的文件要签名和内容都对得上才动，换成了别人的就不管。"""
        for p, (target, stamp, digest) in list(self._placed.items()):
            now, digest, folder = signature(target), bytes.fromhex(digest), os.path.dirname(p)
            identity = self._dirs[folder][1] if folder in self._dirs else self._subdirs.get(folder)
            if not identity or signature(folder, True) != identity:
                raise OSError('原任务目录已变动，已保留现有文件，请检查保存位置')
            if now and now == renumbered(stamp, now) and _content_hash(target) == digest:
                here = signature(p)
                if here and digest == _EMPTY:       # 只占了名字，内容还没移出去
                    os.unlink(target)
                elif here and _content_hash(p) == digest:       # 临时目录里的那份还在
                    self._files[p] = here
                    os.unlink(target)
                else:
                    if here and not here[2]:        # 上次放回时只占了名字
                        os.unlink(p)
                    _move_new(target, p, (now, digest), lambda s, _, p=p: self._files.__setitem__(p, s))
            if signature(p):        # 两边都看不到，可能是硬盘没接上
                del self._placed[p]

    def publish(self, task, original, rename=''):
        """在同盘一次移出成品。同组视频、字幕、弹幕和封面共用一个空闲名字。rename：成品换成这个名字（不带扩展名）"""
        folder, name = os.path.split(original)
        stem = os.path.splitext(name)[0]
        rename = final_stem(task, rename or stem)
        root = os.path.dirname(folder)
        if folder not in self._active or not self._inside(folder) or signature(folder, True) != self._dirs[folder][1]:
            raise OSError('下载临时目录已变化，请重新下载')
        parts = {}
        for p in (task.filepath, task.burned_path, task.danmaku_xml, *task.attachments):
            if not p or p in parts:
                continue
            try:
                os.lstat(p)     # 别的错误要报，不能当成没有这个文件，后面会把它清理掉
            except FileNotFoundError:
                continue  # 嵌入字幕后已删掉独立字幕
            parent, leaf = os.path.split(p)
            if not leaf.startswith(stem) or parent not in (folder, os.path.join(folder, '弹幕数据')):
                raise OSError('下载文件位置已变化，请重新下载')
            dest = root if parent == folder else os.path.join(root, '弹幕数据')
            if not self._inside(dest):
                raise OSError('保存目录已变化，请重新下载')
            if dest != root:
                os.makedirs(dest, exist_ok=True)
            self.check(p)
            parts[p] = (os.path.join(dest, rename), leaf[len(stem):], self._files[p], _content_hash(p))
        if task.filepath not in parts:
            raise OSError('没有找到本次下载的成品')
        for p in parts:         # 全部写完再开始改名，中途退出时整组都还在临时目录里，重试能接着做
            if flush(p):
                self._synced[p] = self._files[p]
        with _publish_lock:
            for i in range(1, 10001):
                suffix = '' if i == 1 else f' ({i})'
                targets = {p: base + suffix + ext for p, (base, ext, _, _) in parts.items()}
                if any(os.path.lexists(t) for t in targets.values()):
                    continue
                try:
                    for p, target in targets.items():
                        if signature(p) != parts[p][2] or _content_hash(p) != parts[p][3]:
                            raise OSError('下载文件已变化，请重新下载')
                        _move_new(p, target, (parts[p][2], parts[p][3]), lambda s, digest, p=p, target=target:
                                  self._placed.__setitem__(p, [target, s, digest.hex()]))
                    for parent in {os.path.dirname(t) for t in targets.values()}:
                        flush_folders(parent, self.root)
                except OSError as e:
                    if isinstance(e, FileExistsError):
                        self._undo()
                        parts = {p: (*x[:2], self._files[p], x[3]) for p, x in parts.items()}
                        continue
                    with contextlib.suppress(OSError):      # 报最初的错误。没放回的留给重试
                        self._undo()
                    raise
                self._placed = {}
                break
            else:
                raise OSError('同名文件太多，请更换下载目录')
        task.filepath = task._expected_name = targets[task.filepath]
        task.burned_path = targets.get(task.burned_path, '')
        task.danmaku_xml = targets.get(task.danmaku_xml, '')
        task.attachments = {targets[p]: k for p, k in task.attachments.items() if p in targets}
        self.cleanup()

    def owns(self, path):
        """这个文件是本任务下的，后来也没有被动过"""
        with self._lock:
            return bool(self._files.get(path)) and self._files[path] == signature(path)

    def release(self, paths):
        """这些文件归别的任务了：以后取消、清理都不碰。不去看盘：这个任务的盘可能正连不上，要等很久"""
        with self._lock:
            self._lent.update(paths)
            for path in paths:
                self._files.pop(path, None)
            if self._kept:      # 留着的也去掉，不然接回来又成了自己的。换成新的一份：后台可能正在把旧的那份写进文件
                self._kept = {**self._kept, 'files': {p: s for p, s in self._kept['files'].items() if p not in self._lent}}

    def has_temp(self):
        """「.vd-」临时文件夹里还留着东西。图文的图直接存在用户的文件夹里，不是临时文件"""
        with self._lock:
            had = self._kept or {'dirs': self._dirs, 'files': self._files, 'cut': self._cut}
            return bool(had.get('cut')) or any(os.path.dirname(path) in had['dirs'] for path in had['files'])

    def remember(self, path):
        with self._lock:
            stamp = signature(path)
            if stamp and self._inside(path) and path not in self._lent:
                self._files[path] = stamp

    def keep_live(self):
        """录好的直播没法重录：不再登记，重试、取消都不能删它。"""
        with self._lock:
            for path in self._live:
                self._files.pop(path, None)
            self._live = set()

    def collect(self, last=False):
        """只在下载器交还文件时调用。取消、重开软件都不能重新认领。
        last：下载器停下来了。盘这时候不见了就登记不了，先记下名字，等它回来再清。界面存盘时来问的不算：
        好好暂停的，可能只是正在等网络盘回话"""
        with self._lock:
            for path in self._live:
                self.remember(path)
            for folder, (original, identity) in self._dirs.items():
                if folder not in self._active or not identity:
                    continue
                base, ext = os.path.splitext(os.path.basename(original))
                exact = {base + '.temp' + ext}
                for path in self._streams:
                    if os.path.dirname(path) == folder:
                        name = os.path.basename(path)
                        exact.update(name + x for x in ('', '.part', '.part.vdstate', '.part.vdstate.tmp', '.ytdl', '.ytdl.tmp'))
                now = signature(folder, True)
                if now == identity and os.path.dirname(self._editing) != folder:
                    self._cut.pop(folder, None)
                    self._claim(folder, exact)
                elif now == identity or last and now is None and not os.path.isdir(self.root):
                    self._cut[folder] = sorted(exact | {os.path.basename(self._editing)} - {''})

    @contextlib.contextmanager
    def editing(self, path):
        """往 MP4 里写封面是在原来的文件里改：后面的几个 GB 要整个往后挪，慢的盘要好几分钟，退出软件时等不完。
        挪到一半的放得开头、后面全是花的，不能登记成下好的；记进 _cut，重新打开时清掉重下"""
        self._editing = path and os.path.abspath(path)
        try:
            yield
        except Torn:            # 改到一半出错的也一样：不登记，重试、取消时清掉
            raise
        except BaseException:
            self._editing = ''
            raise
        self._editing = ''

    def _claim(self, folder, exact):
        # 网站换了文件时改名留下的旧半截（fastdl.park_partial）也是这个任务的：续传不用它，下完、取消时一起清
        tail = re.compile(r'(?:-Frag\d+(?:\.part)?|\.old-[0-9a-f]{32})$')
        ours = {same_name(x): x for x in exact}
        with contextlib.suppress(OSError):
            for listed in map(same_name, os.listdir(folder)):
                whole = ours.get(listed)
                name = whole or ours.get(tail.sub('', listed))
                if name:
                    # 登记我们自己的写法，不用硬盘列出来的
                    path = os.path.join(folder, name if whole else name + tail.search(listed)[0])
                    if path not in self._sealed | self._foreign and (path not in self._made or self._ours(path)):
                        self.remember(path)

    def _claim_cut(self):
        """盘回来了：来不及登记的认回来，只为了清掉。断开前最后那几下写没写进盘说不准，不能接着用。返回是哪几个成品的"""
        back = set()
        if self._cut and os.path.isdir(self.root):
            self.rebind()       # 重新接上的盘，编号可能换过
            for folder, names in self._cut.items():
                if folder in self._dirs and signature(folder, True) == self._dirs[folder][1]:       # 还是当初自己建的那个
                    self._claim(folder, names)
                    back.add(self._dirs[folder][0])
            self._cut.clear()
        return back

    def drop_cut(self):
        """重新下之前：半路断开留下的那一份清掉。别的（能接着下的、下好的）不动"""
        with self._lock:
            for target in self._claim_cut():
                self.cleanup(target)

    def cleanup(self, old=None, keep=None, active=False):
        """old：只清理这个成品名的。keep：留下这个临时目录，其余的都清理。active：只清理这一次下载用的目录。"""
        def skip(folder):
            top = folder if folder in self._dirs else os.path.dirname(folder)
            return old and self._dirs.get(top, [None])[0] != old or keep and top == keep or active and top not in self._active

        with self._lock:
            self._back()
            self.rebind()
            self._claim_rest()
            self._claim_cut()
            if not old:
                self._forget_moves()
            removed = 0
            for path, stamp in list(self._files.items()):
                folder = os.path.dirname(path)
                if skip(folder):
                    continue
                now = signature(path)
                if not stamp or not now or not self._inside(path) or renumbered(stamp, now) != now:
                    continue
                shadow = _shadow(path) if folder in self._dirs or folder in self._subdirs else None  # 外面的可能早就在
                try:
                    os.remove(path)
                except OSError:
                    continue
                if shadow:
                    with contextlib.suppress(OSError):
                        os.remove(shadow)       # 系统多半已经一起删了
                del self._files[path]
                self._made.pop(path, None)
                removed += 1
            for folder, identity in [*self._subdirs.items(), *((f, x[1]) for f, x in self._dirs.items())]:
                if not skip(folder) and identity and self._inside(folder) and signature(folder, True) == identity:
                    with contextlib.suppress(OSError):
                        for name in os.listdir(folder):
                            if name.startswith('.vd-publish-') and signature(os.path.join(folder, name)):
                                os.remove(os.path.join(folder, name))       # 复制到一半、当时没删掉的
            for folder, born in list(self._books.items()):      # 我们的文件都删掉了，才不要清单
                if skip(folder) or any(
                        os.path.dirname(p) == folder and (now := signature(p)) and stamp and renumbered(stamp, now) == now
                        for p, stamp in self._files.items()):
                    continue
                book = os.path.join(folder, _BOOK)
                if folder in self._dirs and signature(folder, True) == self._dirs[folder][1] and _still(book, born):
                    shadow = _shadow(book)
                    with contextlib.suppress(OSError):
                        os.remove(book)
                        del self._books[folder]
                        self._unread.discard(folder)
                        if shadow and os.path.lexists(shadow):
                            os.remove(shadow)
            for folder, identity in list(self._subdirs.items()):
                if skip(folder):
                    continue
                if identity and self._inside(folder) and signature(folder, True) == identity:
                    with contextlib.suppress(OSError):
                        _rmdir(folder)  # 只收回本任务建立的空目录
                        del self._subdirs[folder]
            for folder, (_, identity) in list(self._dirs.items()):
                if identity and not skip(folder) and self._inside(folder) and signature(folder, True) == identity:
                    with contextlib.suppress(OSError):
                        _rmdir(folder)
                        del self._dirs[folder]
                        self._books.pop(folder, None)
                        self._unread.discard(folder)
                        self._open.discard(folder)
            for folder in sorted(self._folders, key=len, reverse=True):
                with contextlib.suppress(OSError), _folder_lock:
                    if self._inside(folder):
                        _rmdir(folder)  # 里面还有东西就删不掉，正好留着
                        self._folders.discard(folder)
            return removed

    def dump(self):
        with self._lock:
            return self._kept or {
                'dirs': self._dirs.copy(), 'files': self._files.copy(), 'subdirs': self._subdirs.copy(),
                'synced': self._synced.copy(), 'placed': self._placed.copy(),
                'made': self._made.copy(), 'books': self._books.copy(), 'open': sorted(self._open | self._unread),
                'folders': sorted(self._folders), 'cut': self._cut.copy()}

    def restore(self, data):
        if not isinstance(data, dict):
            return
        # 移动硬盘还没接上时先原样留着登记，不然下次存盘就把进度忘了。接回来以后（_back）再逐项核对。
        if not os.path.isdir(self.root) and all(isinstance(data.get(k), dict) for k in ('dirs', 'files', 'subdirs')):
            self._kept = data
            return

        def same(path, saved, directory=False):
            now = signature(path, directory)
            return bool(now) and now == renumbered(saved, now)

        folders = data.get('folders')
        self._folders.update(p for p in (folders if isinstance(folders, list) else ()) if isinstance(p, str) and self._inside(p)
                             and os.path.realpath(p) != self.root)
        for key in ('dirs', 'files', 'subdirs'):
            entries = data.get(key)
            if not isinstance(entries, dict):
                continue
            for path, value in entries.items():
                if not isinstance(path, str) or not isinstance(value, list) or not self._inside(path):
                    continue
                if key == 'dirs':
                    if (len(value) == 2 and isinstance(value[0], str) and value[1]
                            and _OWN_DIR.fullmatch(os.path.basename(path))
                            and isinstance(value[1], list) and len(value[1]) == 2 and same(path, value[1], True)):
                        self._dirs[path] = value
                elif key == 'subdirs':
                    if (os.path.dirname(path) in self._dirs and os.path.basename(path) == '弹幕数据'
                            and len(value) == 2 and same(path, value, True)):
                        self._subdirs[path] = value
                elif len(value) == 4 and same(path, value):
                    self._files[path] = value
        made = data.get('made')
        for path, born in made.items() if isinstance(made, dict) else ():
            if os.path.dirname(path) in self._dirs and isinstance(born, list) and len(born) == 2:
                self._made[path] = born
        books = data.get('books')
        for folder, born in books.items() if isinstance(books, dict) else ():
            if folder in self._dirs and isinstance(born, list) and len(born) == 2:
                self._books[folder] = born
        opened = data.get('open')
        self._unread = {f for f in opened if f in self._books} if isinstance(opened, list) else set()
        placed = data.get('placed')
        for path, value in placed.items() if isinstance(placed, dict) else ():
            if (isinstance(value, list) and len(value) == 3 and isinstance(value[0], str) and self._inside(value[0])
                    and isinstance(value[1], list) and len(value[1]) == 4 and isinstance(value[2], str)
                    and re.fullmatch('[0-9a-f]{64}', value[2])
                    and (os.path.dirname(path) in self._dirs or os.path.dirname(path) in self._subdirs)):
                self._placed[path] = value
        synced = data.get('synced')
        if isinstance(synced, dict):
            self._synced = synced.copy()        # 文件不在了也留着，rebind 要知道少了哪个
        cut = data.get('cut')
        self._cut.update((p, names) for p, names in (cut if isinstance(cut, dict) else {}).items()
                         if p in self._dirs and isinstance(names, list))
        self.rebind()
