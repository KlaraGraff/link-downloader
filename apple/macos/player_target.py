"""Select and resolve local desktop playback targets."""
import os
import stat
from dataclasses import dataclass


_VIDEO_EXTENSIONS = frozenset({'.avi', '.m4v', '.mkv', '.mov', '.mp4', '.mpeg', '.mpg', '.ts', '.webm', '.wmv'})


@dataclass(frozen=True)
class PlayTarget:
    videoPath: str
    xmlPath: str | None
    burned: bool


def _value(snapshot, name, default=None):
    return snapshot.get(name, default) if isinstance(snapshot, dict) else getattr(snapshot, name, default)


def _video_candidate(path):
    if not isinstance(path, str) or not os.path.isabs(path) or '\0' in path:
        return False
    stem, extension = os.path.splitext(os.path.basename(path).lower())
    return extension in _VIDEO_EXTENSIONS and not stem.endswith(('.temp', '.tmp', '.part'))


def _is_history(snapshot):
    return _value(snapshot, 'kind') is not None and _value(snapshot, 'status') is None


def candidate(snapshot):
    """I/O-free filter for completed video tasks and video download history."""
    path = _value(snapshot, 'filepath')
    if not _video_candidate(path) or _value(snapshot, 'missing') or _value(snapshot, 'exists') is False:
        return None
    if _is_history(snapshot):
        if _value(snapshot, 'kind') != 'video' or _value(snapshot, 'count', 0) not in (None, 0):
            return None
    else:
        option = _value(snapshot, 'option')
        if (_value(snapshot, 'status') not in ('done', 'exists')
                or _value(option, 'kind') != 'video' or _value(option, 'convert') == 'gif'):
            return None
    stem = os.path.splitext(os.path.basename(path))[0]
    quality = _value(snapshot, 'quality')
    legacy = isinstance(quality, str) and quality.endswith('弹幕版')
    return path, path == _value(snapshot, 'burned_path') or '[弹幕版]' in stem or legacy


def _open_regular(path, *, dir_fd=None):
    # Inspect the opened file, avoiding a check/reopen race and blocking on FIFOs.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not info.st_mode & 0o444 or not os.read(fd, 1):
            raise OSError('Expected a readable, nonempty regular file')
        return info
    finally:
        os.close(fd)


def _exact_xml(path, supplied):
    folder = os.path.join(os.path.dirname(path), '弹幕数据')
    name = os.path.splitext(os.path.basename(path))[0] + '.xml'
    expected = os.path.join(folder, name)
    if supplied and supplied != expected:
        return None
    try:
        # Pin the real sidecar directory, then open its single expected child.
        directory_fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            _open_regular(name, dir_fd=directory_fd)
        finally:
            os.close(directory_fd)
    except OSError:
        return None
    return expected


def resolve(snapshot):
    """Resolve a snapshot on a worker thread. Swift checks tracks and parses XML."""
    selected = candidate(snapshot)
    if selected is None:
        return None
    path, burned = selected
    recorded = _value(snapshot, 'burned_path')
    try:
        info = _open_regular(path)
    except FileNotFoundError:
        # Only a missing task original permits switching to a recorded output.
        if _is_history(snapshot) or recorded == path or not _video_candidate(recorded):
            return None
        try:
            _open_regular(recorded)
        except OSError:
            return None
        return PlayTarget(recorded, None, True)
    except OSError:
        return None

    if not burned and isinstance(recorded, str) and os.path.isabs(recorded) and '\0' not in recorded:
        try:
            burned = os.path.samestat(info, os.stat(recorded))
        except OSError:
            pass  # A failed burn can leave a stale output path.
    if burned:
        return PlayTarget(path, None, True)
    supplied = None if _is_history(snapshot) else _value(snapshot, 'danmaku_xml')
    return PlayTarget(path, _exact_xml(path, supplied), False)
