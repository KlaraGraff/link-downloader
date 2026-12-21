import os
import sys

# pythonw / 打包后的窗口程序没有控制台，给标准输出一个去处，避免第三方库写入时报错
if sys.stdout is None or sys.stderr is None:
    _devnull = open(os.devnull, 'w', encoding='utf-8')
    sys.stdout = sys.stdout or _devnull
    sys.stderr = sys.stderr or _devnull

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


if __name__ == '__main__':
    if sys.argv[1:2] == ['--selftest']:
        # Never load installed overrides or collect browser/login state for diagnostics.
        from tools.check_links import check_links, diagnostic
        sys.exit(diagnostic(check_links, sys.argv[2:]))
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
