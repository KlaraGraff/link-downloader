import os
import sys

# pythonw / 打包后的窗口程序没有控制台，给标准输出一个去处，避免第三方库写入时报错
if sys.stdout is None or sys.stderr is None:
    _devnull = open(os.devnull, 'w', encoding='utf-8')
    sys.stdout = sys.stdout or _devnull
    sys.stderr = sys.stderr or _devnull

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


def _write_report(path, lines):
    """Create a private report without following links or truncating user data."""
    from pathlib import Path
    import stat

    target = Path(os.path.abspath(path))
    if any(part.casefold() in {'library', 'videodownloader', 'linkdownloader', 'pandl'}
           for part in target.parts):
        raise ValueError
    if os.name == 'nt':
        # No dir_fd on Windows. Reject junctions too and require a new file.
        for directory in reversed(target.parents):
            if os.lstat(directory).st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                raise ValueError
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    else:
        if sys.platform == 'darwin' and target.parts[1:2] in (('tmp',), ('var',)):
            target = Path('/private', *target.parts[1:])
        parent = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
        try:
            for part in target.parts[1:-1]:
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
                os.close(parent)
                parent = child
            flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
            fd = os.open(target.name, flags, 0o600, dir_fd=parent)
        finally:
            os.close(parent)
    with os.fdopen(fd, 'w', encoding='utf-8') as stream:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size
                or (os.name != 'nt' and (info.st_uid != os.getuid() or info.st_mode & 0o077))):
            raise ValueError
        stream.write('\n'.join(lines) + '\n')


def selftest(args):
    """Legacy report arguments are recognized offline. Live checks use stdin."""
    from tools.check_links import check_links, diagnostic
    if not args or args == ['--live']:
        return diagnostic(check_links, args)

    def report(root, live):
        from app import config, core, core_update
        result = check_links(root, live)
        if result != (1, 1):
            return result
        lines = [
            f"ffmpeg: {'available' if config.ffmpeg_dir() else 'missing'}",
            f"js runtimes: {', '.join(core._js_runtimes())}",
            "browser: disabled",
            "secure store: disabled",
            f"yt-dlp: {core_update.current_version()}",
        ]
        for index, url in enumerate(args[1:], 1):
            status = 'recognized' if core.extract_urls(url) else 'unrecognized'
            lines.append(f'URL {index}: {status} (offline)')
        _write_report(args[0], lines)
        return result

    return diagnostic(report, [])


if __name__ == '__main__':
    if '--selftest' in sys.argv[1:]:
        if sys.argv[1] != '--selftest':
            sys.exit(2)
        sys.exit(selftest(sys.argv[2:]))
    else:
        if getattr(sys, 'frozen', False):
            from app import core_update
            core_update.install_override()
        from app.single_instance import SingleInstance
        instance = SingleInstance()
        try:
            if instance.primary:
                from app import logsafe
                from app.config import DATA
                logsafe.enable_crash_log(DATA)
                from app.gui import run
                run(instance)
        finally:
            instance.close()
