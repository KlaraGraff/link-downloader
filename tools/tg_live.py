"""Check a Telegram fixture offline. In a disposable Mac guest only,
--live [--login] opens the GUI with a test link from stdin and a fresh store.
Use a disposable test account. No settings or downloads persist.
"""
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.check_links import diagnostic


def telegram(root, live):
    from app import tg
    if not live:
        return int(tg.is_tg_url('https://t.me/example/42')), 1

    from apple.macos import bootstrap
    probe = getattr(bootstrap, 'is_virtual_mac', None)
    if probe is None:  # Before the shared probe in #81.
        from apple.macos.tests.host_browser import _mac_guest as probe
    if not probe():
        raise RuntimeError
    from tools.tg_rpc import engine_path
    exe = engine_path()
    from app import browser, config, pan
    pan.engine_path = lambda: exe
    pan._extra_env = lambda: dict(os.environ, PAN_ENGINE_KEY=os.urandom(32).hex())
    text = sys.stdin.read().strip()
    login = '--login' in sys.argv
    if not (text or login) or (text and (not tg.is_tg_url(text) or len(text.split()) != 1)):
        raise ValueError
    download = Path(root, 'download')
    download.mkdir()
    settings = dict(download_dir=str(download), close_to_tray=False, tray_hint_shown=True,
                    check_app_update=False, check_core_update=False, hotkey='', auto_parse_clipboard=False,
                    notify_sound=False, notify_done=False)
    Path(config.CONFIG_PATH).write_text(json.dumps(settings), encoding='utf-8')
    browser.installed = lambda: []
    os.environ['QT_QPA_PLATFORM'] = 'cocoa'
    from PySide6.QtCore import QTimer
    from app import gui

    app = gui.setup_app(sys.argv[:1])
    window = gui.MainWindow()
    window.show()

    started = False

    def start():
        nonlocal started
        if not window.pan.alive:
            QTimer.singleShot(200, start)
            return
        if text:
            window.composer.edit.setPlainText(text)
            window._parse_input()
        started = not login or window.tg_login()

    QTimer.singleShot(500, start)
    QTimer.singleShot(20000, lambda: None if started else app.exit(1))
    return int(app.exec() == 0 and started), 1


if __name__ == '__main__':
    sys.exit(diagnostic(telegram, sys.argv[1:], login=True))
