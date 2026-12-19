"""B站完整弹幕：旧接口 comment.bilibili.com/{cid}.xml 有条数上限（热门视频常常只给几百条），
分段接口 api.bilibili.com/x/v2/dm/web/seg.so 每 6 分钟一段，能拿到全部。结果仍写成旧版 XML 格式，
转 ASS、烧录、手机播放器都不用改。分段接口失败时保留旧 XML。

protobuf 字段号核对自 bilibili-API-collect 的 dm.proto（原仓库 2026-01 清空，此处引用镜像）：
https://github.com/SocialSisterYi/bilibili-API-collect/blob/master/grpc_api/bilibili/community/service/dm/v1/dm.proto
https://github.com/rinnein/bilibili-API-collect/blob/master/grpc_api/bilibili/community/service/dm/v1/dm.proto
  DmSegMobileReply { repeated DanmakuElem elems = 1; }
  DanmakuElem { int64 id = 1; int32 progress = 2 (毫秒); int32 mode = 3; int32 fontsize = 4; uint32 color = 5;
                string midHash = 6; string content = 7; int64 ctime = 8; int32 weight = 9; string action = 10;
                int32 pool = 11; string idStr = 12; int32 attr = 13; ... }
"""
import logging
import math
import os
import re
import tempfile
from xml.sax.saxutils import escape, quoteattr

SEGMENT_SECONDS = 360
MAX_SEGMENTS = 240          # 24 小时
SEG_URL = 'https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid={cid}&segment_index={index}'
_CID = re.compile(r'^https?://comment\.bilibili\.com/(\d+)\.xml')
_LEGACY_D = re.compile(r'<d p="([^"]*)">.*?</d>', re.S)
_BAD_CHARS = re.compile(r'[\x00-\x08\x0b\x0c\x0e-\x1f]')

# DanmakuElem 字段号 → 名字。字符串字段之外都是 varint
_ELEM = {1: 'id', 2: 'progress', 3: 'mode', 4: 'fontsize', 5: 'color', 6: 'midHash', 7: 'content',
         8: 'ctime', 9: 'weight', 11: 'pool', 12: 'idStr'}
_STRINGS = {'midHash', 'content', 'idStr'}


def _varint(buf, pos):
    result = shift = 0
    while True:
        if pos >= len(buf) or shift > 63:
            raise ValueError('protobuf varint 不完整')
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not b & 0x80:
            return result, pos
        shift += 7


def _fields(buf):
    """逐个返回 (字段号, 值)。varint 返回整数，长度前缀返回 bytes；固定长度的跳过。"""
    pos = 0
    while pos < len(buf):
        key, pos = _varint(buf, pos)
        num, wire = key >> 3, key & 7
        if wire == 0:
            value, pos = _varint(buf, pos)
        elif wire == 2:
            size, pos = _varint(buf, pos)
            if pos + size > len(buf):
                raise ValueError('protobuf 长度超出数据')
            value, pos = buf[pos:pos + size], pos + size
        elif wire in (1, 5):
            pos += 8 if wire == 1 else 4
            continue
        else:
            raise ValueError(f'protobuf 不支持的类型 {wire}')
        yield num, value


def _signed(n):
    return n - (1 << 64) if n >= 1 << 63 else n     # 负数 int32/int64 按 64 位补码编码


def parse_segment(data):
    """一段 DmSegMobileReply → [dict]（字段名同 dm.proto）。"""
    elems = []
    for num, value in _fields(data):
        if num != 1 or not isinstance(value, bytes):
            continue
        e = {}
        for n, v in _fields(value):
            name = _ELEM.get(n)
            if name in _STRINGS:
                e[name] = v.decode('utf-8', 'replace') if isinstance(v, bytes) else ''
            elif name and isinstance(v, int):
                e[name] = _signed(v)
        elems.append(e)
    return elems


def _rows(elems):
    """DanmakuElem → {弹幕id: (时间, '<d p="时间,模式,字号,颜色,发送时间,弹幕池,用户哈希,弹幕id,权重">正文</d>')}"""
    rows = {}
    for e in elems:
        dmid = e.get('idStr') or str(e.get('id', ''))
        text = _BAD_CHARS.sub('', e.get('content', ''))
        if not text or dmid in rows:
            continue
        t = max(0, e.get('progress', 0)) / 1000
        p = (f"{t:.5f},{e.get('mode') or 1},{e.get('fontsize') or 25},{e.get('color', 0) & 0xFFFFFF},"
             f"{e.get('ctime', 0)},{e.get('pool', 0)},{_BAD_CHARS.sub('', e.get('midHash', ''))},{dmid},"
             f"{e.get('weight', 0)}")
        rows[dmid] = (t, f'<d p={quoteattr(p)}>{escape(text)}</d>')
    return rows


def _legacy_rows(data):
    """旧 XML 里的 <d> 原样保留（按弹幕 id 去重）：未登录时分段接口给得少，两边合起来最全。"""
    rows = {}
    for m in _LEGACY_D.finditer(data.decode('utf-8', 'replace')):
        p = m.group(1).split(',')
        try:
            rows.setdefault(p[7] if len(p) > 7 and p[7] else m.group(0), (float(p[0]), m.group(0)))
        except ValueError:
            continue
    return rows


def to_xml(elems, cid='', legacy=b''):
    """写成旧版弹幕 XML，现有的解析、转 ASS、烧录都能直接读。返回 (bytes, 条数)。"""
    rows = _legacy_rows(legacy) if legacy else {}
    rows.update(_rows(elems))
    body = ''.join(row for _, row in sorted(rows.values(), key=lambda r: r[0]))
    head = (f'<?xml version="1.0" encoding="UTF-8"?><i><chatserver>chat.bilibili.com</chatserver>'
            f'<chatid>{escape(str(cid))}</chatid><mission>0</mission><maxlimit>{len(rows)}</maxlimit>'
            f'<state>0</state><real_name>0</real_name><source>seg.so</source>')
    return (head + body + '</i>').encode('utf-8'), len(rows)


def _cid(info):
    for sub in (info.get('subtitles') or {}).get('danmaku') or ():
        m = isinstance(sub, dict) and _CID.match(sub.get('url') or '')
        if m:
            return m.group(1)
    return None


def fetch(ydl, info, log=None):
    """用 yt-dlp 的会话（带用户的 B站 登录 Cookie 和请求头）按段取全部弹幕。
    返回 (cid, [DanmakuElem])；不是 B站 弹幕、或接口失败时返回 None（log 记下原因，调用方保留旧 XML）。"""
    cid = _cid(info)
    if not cid:
        return None
    from yt_dlp.networking import Request
    duration = info.get('duration') or 0
    count = min(MAX_SEGMENTS, max(1, math.ceil(duration / SEGMENT_SECONDS))) if duration else MAX_SEGMENTS
    headers = {'Referer': info.get('webpage_url') or 'https://www.bilibili.com/', 'Origin': 'https://www.bilibili.com'}
    elems = []
    try:
        for index in range(1, count + 1):
            got = parse_segment(ydl.urlopen(Request(SEG_URL.format(cid=cid, index=index), headers=headers)).read())
            if not got and not duration:
                break
            elems.extend(got)
    except Exception as e:  # noqa: BLE001 - 失败只退回旧接口
        _log(log, f'完整弹幕获取失败，改用旧接口的弹幕（条数可能不全）：{e}')
        return None
    if not elems:
        _log(log, '分段接口没有返回弹幕，改用旧接口的弹幕')
        return None
    return cid, elems


def write(path, fetched):
    """把分段接口的弹幕和已下载的旧 XML 合并，原子地写回 path。返回合并后的条数。"""
    cid, elems = fetched
    try:
        with open(path, 'rb') as fp:
            legacy = fp.read()
    except FileNotFoundError:
        legacy = b''
    data, count = to_xml(elems, cid, legacy)
    fd, temp = tempfile.mkstemp(prefix='.dmseg-', dir=os.path.dirname(path) or '.')
    try:
        with os.fdopen(fd, 'wb') as fp:
            fp.write(data)
        os.chmod(temp, 0o644)
        os.replace(temp, path)
    except BaseException:
        if os.path.exists(temp):
            os.remove(temp)
        raise
    return count


def _log(log, msg):
    if log:
        log('warning', msg)
    else:
        logging.getLogger(__name__).warning(msg)
