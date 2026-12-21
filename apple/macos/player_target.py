"""Resolve a completed desktop download to a safe local playback target."""
from dataclasses import dataclass
import os
import stat


_VIDEO_EXTENSIONS = frozenset({'.avi', '.m4v', '.mkv', '.mov', '.mp4', '.mpeg', '.mpg', '.ts', '.webm', '.wmv'})


@dataclass(frozen=True)
class PlayTarget:
    videoPath: str
    xmlPath: str | None
    burned: bool


def _value(snapshot, name, default=None):
    return snapshot.get(name, default) if isinstance(snapshot, dict) else getattr(snapshot, name, default)


def candidate(snapshot):
    """Select the original video when retained, else the completed burned copy."""
    original = _value(snapshot, 'filepath') or ''
    burned = _value(snapshot, 'burned_path') or ''
    if original and original != burned:
        return original, False
    if burned:
        return burned, True
    return original, False


def _readable_regular(path):
    try:
        info = os.lstat(path)
        if not stat.S_ISREG(info.st_mode) or not info.st_ino or not info.st_mode & 0o444:
            return False
        with open(path, 'rb') as stream:
            stream.read(1)
        return True
    except (OSError, ValueError):
        return False


def resolve(snapshot):
    """Validate paths and sidecar XML. Call from a worker thread."""
    path, burned = candidate(snapshot)
    if not isinstance(path, str) or not path or os.path.splitext(path)[1].lower() not in _VIDEO_EXTENSIONS:
        return None
    if not _readable_regular(path):
        fallback = _value(snapshot, 'burned_path') or ''
        if path == _value(snapshot, 'filepath') and fallback != path and isinstance(fallback, str):
            if os.path.splitext(fallback)[1].lower() in _VIDEO_EXTENSIONS and _readable_regular(fallback):
                path, burned = fallback, True
            else:
                return None
        else:
            return None
    xml = _value(snapshot, 'danmaku_xml') or ''
    if burned or not isinstance(xml, str) or not xml or not _readable_regular(xml):
        xml = None
    return PlayTarget(path, xml, burned)
