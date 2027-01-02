import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# pythonw / 打包后的窗口程序没有控制台，避免第三方库写入时报错
if sys.stdout is None or sys.stderr is None:
    from app.stdio import null_output
    if sys.stdout is None:
        sys.stdout = null_output()
    if sys.stderr is None:
        sys.stderr = null_output()


def _write_report(path, lines):
    """Require a new file in an empty private directory under system temp."""
    from apple.shared.test_isolation import create_output
    with create_output(path, empty_parent=True) as stream:
        stream.write(('\n'.join(lines) + '\n').encode('utf-8'))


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
        from app.single_instance import SingleInstance
        instance = SingleInstance()
        try:
            if instance.primary:
                from app import logsafe
                from app.config import DATA
                from app.legacy_data import prepare_data
                try:
                    notice = prepare_data()
                except OSError:
                    from PySide6.QtWidgets import QApplication, QMessageBox
                    from app import APP_NAME
                    app = QApplication(sys.argv)
                    QMessageBox.critical(None, APP_NAME, '暂时无法安全打开数据目录。请检查文件是否被占用、磁盘空间和写入权限，再重新打开软件。')
                    sys.exit(1)
                logsafe.enable_crash_log(DATA)
                if getattr(sys, 'frozen', False):
                    from app import core_update
                    core_update.install_override()
                from app.gui import run
                run(instance, startup_notice=notice)
        finally:
            instance.close()
