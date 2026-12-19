"""Dedicated macOS entry point (replaces root `main.py` for macOS builds).

Keeps upstream `main.py` completely unmodified while wiring macOS adapters,
App Review 2.5.2 core_policy gating, `--selftest` smoke mode, and `MacSingleInstance`.
"""

from __future__ import annotations

import os
import sys

if sys.stdout is None or sys.stderr is None:
    _devnull = open(os.devnull, "w", encoding="utf-8")
    sys.stdout = sys.stdout or _devnull
    sys.stderr = sys.stderr or _devnull

_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if _REPO_ROOT not in sys.path:
    sys.path.insert(0, _REPO_ROOT)

from apple.macos import bootstrap  # noqa: E402

bootstrap.prepare_environment()


def _prepare_core() -> None:
    if not getattr(sys, "frozen", False):
        return
    from app import core_update  # noqa: E402
    from apple.shared import core_policy  # noqa: E402

    if core_policy.allows_core_update():
        core_update.install_override()
    else:
        core_policy.enforce_core_update_disabled(core_update)


def selftest(out_path: str, urls: list[str]) -> None:
    """Headless `--selftest <out_file> [urls...]` smoke check for packaged `.app`."""
    import threading

    bootstrap.install_core_adapters()
    from app import core, core_update
    from app.config import Settings, ffmpeg_dir

    settings = Settings.load()
    core.preload()
    lines = [f"ffmpeg: {ffmpeg_dir()}", f"yt-dlp: {core_update.current_version()}"]
    lock = threading.Lock()
    done = threading.Semaphore(0)

    def ok(url, v):
        with lock:
            lines.append(f"OK [{v.platform}] {v.title[:60]} | " + " ; ".join(o.label for o in v.options))
        done.release()

    def err(url, msg, raw):
        with lock:
            lines.append(f"FAIL {url} | {msg} | {raw[:300]}")
        done.release()

    parser = core.Parser(lambda: settings, lambda level, msg: None)
    for u in urls:
        parser.submit(u, ok, err, lambda url, subs: (lines.append(f"EXPAND {url} -> {len(subs)}"), done.release()))
    for _ in urls:
        done.acquire(timeout=300)
    lines.insert(1, f"js runtimes: {core._js_runtimes()}")
    try:
        from app import browser, proc_job, secure_store

        proc_job.install()
        if browser.available():
            lines.insert(2, f"browser: {browser.find_browser()[1]} ok, {len(browser.read_cookies())} cookies")
        else:
            lines.insert(2, "browser: 没有找到 Edge / Chrome")
        browser.shutdown()
        blob = secure_store.protect(b"selftest")
        good = secure_store.unprotect(blob) == b"selftest" and b"selftest" not in blob
        lines.insert(3, f"secure store: {'ok' if good else 'FAIL'}")
    except Exception as e:  # noqa: BLE001
        lines.insert(2, f"browser: FAIL {type(e).__name__}: {e}")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def main() -> None:
    from apple.macos.adapters.single_instance import MacSingleInstance

    instance = MacSingleInstance()
    try:
        if instance.primary:
            _prepare_core()
            if len(sys.argv) > 2 and sys.argv[1] == "--selftest":
                selftest(sys.argv[2], sys.argv[3:])
                return
            bootstrap.install_gui_adapters()
            from app.gui import run

            run(instance)
    finally:
        instance.close()


if __name__ == "__main__":
    main()
