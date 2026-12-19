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
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape, quoteattr

SEGMENT_SECONDS = 360
MAX_SEGMENTS = 240          # 24 小时
SEG_URL = 'https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid={cid}&segment_index={index}'
_CID = re.compile(r'^https?://comment\.bilibili\.com/(\d+)\.xml')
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
            if pos > len(buf):
                raise ValueError('protobuf 定长字段不完整')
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
    for n, e in enumerate(elems):
        dmid = e.get('idStr') or str(e.get('id') or '')
        text = _BAD_CHARS.sub('', e.get('content', ''))
        if not text or (dmid and dmid in rows):
            continue
        t = max(0, e.get('progress', 0)) / 1000
        p = (f"{t:.5f},{e.get('mode') or 1},{e.get('fontsize') or 25},{e.get('color', 0) & 0xFFFFFF},"
             f"{e.get('ctime', 0)},{e.get('pool', 0)},{_BAD_CHARS.sub('', e.get('midHash', ''))},{dmid},"
             f"{e.get('weight', 0)}")
        rows[dmid or ('seg', n)] = (t, _row(p, text))
    return rows


def _row(p, text):
    return f'<d p={quoteattr(p)}>{escape(text)}</d>'


def _parse(data):
    """和 danmaku.parse_xml 一样读 XML（先去掉非法控制字符）。XML 不完整时抛 ET.ParseError。"""
    return ET.fromstring(_BAD_CHARS.sub('', data.decode('utf-8', 'replace')))


def _legacy_rows(data):
    """旧 XML 里的每条 <d> 都保留（引号、空白写法不限）：未登录时分段接口给得少，两边合起来最全。
    有弹幕 id 的按 id 去重，没有 id 的各算一条；时间读不出的排在最后。"""
    rows = {}
    for n, d in enumerate(_parse(data).iter('d')):
        p = d.get('p') or ''
        fields = p.split(',')
        try:
            t = float(fields[0])
        except ValueError:
            t = math.inf
        dmid = fields[7] if len(fields) > 7 else ''
        rows.setdefault(dmid or ('legacy', n), (t, _row(p, d.text or '')))
    return rows


def to_xml(elems, cid='', legacy=b''):
    """写成旧版弹幕 XML，现有的解析、转 ASS、烧录都能直接读。返回 (bytes, 条数)。"""
    rows = _legacy_rows(legacy) if legacy else {}
    rows.update(_rows(elems))     # 同一个 id：用分段接口的
    body = ''.join(row for _, row in sorted(rows.values(), key=lambda r: r[0]))   # 稳定排序：同一时间保持原顺序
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
            with ydl.urlopen(Request(SEG_URL.format(cid=cid, index=index), headers=headers)) as resp:
                got = parse_segment(resp.read())
            if not got and not duration:
                break
            elems.extend(got)
    except Exception as e:  # noqa: BLE001 - 失败只退回旧接口
        _log(log, f'完整弹幕获取失败，改用旧接口的弹幕（条数可能不全）：{_reason(e)}')
        return None
    if not elems:
        _log(log, '分段接口没有返回弹幕，改用旧接口的弹幕')
        return None
    return cid, elems


def write(path, fetched, log=None):
    """把分段接口的弹幕和已下载的旧 XML 合并，原子地写回 path。返回合并后的条数。
    失败（旧 XML 读不出、合并结果不合法、写入出错）时原文件不动，记下原因，返回 0。"""
    cid, elems = fetched
    temp = None
    try:
        try:
            with open(path, 'rb') as fp:
                legacy = fp.read()
        except FileNotFoundError:
            legacy = b''
        data, count = to_xml(elems, cid, legacy)
        if len(list(_parse(data).iter('d'))) != count:
            raise ValueError('合并结果条数不对')
        fd, temp = tempfile.mkstemp(prefix='.dmseg-', dir=os.path.dirname(path) or '.')
        with os.fdopen(fd, 'wb') as fp:
            fp.write(data)
        os.chmod(temp, 0o644)
        os.replace(temp, path)
        return count
    except Exception as e:  # noqa: BLE001 - 合并失败不影响已下载的旧 XML
        _log(log, f'完整弹幕合并失败，保留旧接口的弹幕：{_reason(e)}')
        return 0
    finally:
        if temp and os.path.exists(temp):
            os.remove(temp)


def _reason(e):
    """只记异常类型和 HTTP 状态码：异常文字里可能带 Cookie、签名网址等。"""
    status = getattr(e, 'status', None) or getattr(e, 'code', None)
    return type(e).__name__ + (f' HTTP {status}' if isinstance(status, int) else '')


def _log(log, msg):
    if log:
        log('warning', msg)
    else:
        logging.getLogger(__name__).warning(msg)
