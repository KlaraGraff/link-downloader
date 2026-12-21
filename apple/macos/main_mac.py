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


def _prepare_core() -> None:
    if not getattr(sys, "frozen", False):
        return
    from app import core_update  # noqa: E402
    from apple.shared import core_policy  # noqa: E402

    if core_policy.allows_core_update():
        core_update.install_override()
    else:
        core_policy.enforce_core_update_disabled(core_update)


def _diagnostics(urls: list[str]) -> list[str]:
    """Keep diagnostic fields useful without echoing user URLs, titles or errors."""
    from app import config, core, core_update
    from apple.macos import bootstrap

    lines = [
        f"ffmpeg: {'available' if config.ffmpeg_dir() else 'missing'}",
        f"js runtimes: {', '.join(core._js_runtimes())}",
        "browser: disabled",
        "secure store: ok (temporary key)",
        f"yt-dlp: {core_update.current_version()}",
    ]
    if not urls:
        return lines
    if not bootstrap.is_virtual_mac():
        for index, url in enumerate(urls, 1):
            status = "recognized" if core.extract_urls(url) else "unrecognized"
            lines.append(f"URL {index}: {status} (offline, live parsing requires a virtual Mac)")
        return lines

    # Join both parser queues before the temporary storage is removed.
    settings = config.Settings()
    parser = core.Parser(lambda: settings, lambda level, msg: None)
    results = ["FAIL"] * len(urls)
    try:
        for index, url in enumerate(urls):
            parser.submit(
                url,
                lambda _, video, i=index: results.__setitem__(i, f"OK ({len(video.options)} options)"),
                lambda *_: None,
                lambda _, subs, i=index: results.__setitem__(i, f"EXPAND ({len(subs)} items)"),
            )
    finally:
        parser.pool.shutdown()
        parser.slow.shutdown()
    return lines + [f"{result} URL {index}" for index, result in enumerate(results, 1)]


def _write_report(path: str, lines: list[str]) -> None:
    """Allow a new report or a private empty file, never truncate an unrelated file."""
    import stat
    from pathlib import Path

    target = Path(os.path.abspath(path))
    if any(part.casefold() == "library" for part in target.parts):
        raise ValueError("Private report destination")
    # macOS exposes /tmp and /var as symlinks. Walk the rest without following links.
    if target.parts[1:2] in (("tmp",), ("var",)):
        target = Path("/private", *target.parts[1:])
    parent = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in target.parts[1:-1]:
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            os.close(parent)
            parent = child
        flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = os.open(target.name, flags, 0o600, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "w", encoding="utf-8") as report:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or info.st_size or info.st_mode & 0o077):
            raise ValueError("Unsafe report destination")
        report.write("\n".join(lines) + "\n")


def selftest(out_path: str | None, urls: list[str]) -> None:
    """Run the offline smoke check and optionally write a diagnostic report."""
    import tempfile
    from pathlib import Path

    # Never reuse cached paths or a caller-selected TMPDIR. This is a one-shot CLI.
    if any(name.startswith("app.") or name == "apple.macos.mac_native" for name in sys.modules):
        raise RuntimeError("Self-test requires a fresh interpreter")
    with tempfile.TemporaryDirectory(prefix="ld-selftest-", dir="/private/tmp") as directory:
        root = Path(directory)
        if root.parent != Path("/private/tmp") or root.resolve(strict=True) != root:
            raise RuntimeError("Invalid self-test directory")
        info = root.stat()
        if not root.is_dir() or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise RuntimeError("Invalid self-test directory")
        os.environ["APPDATA"] = directory
        os.environ["LD_TEST_ISOLATION_ROOT"] = directory
        from apple.shared.test_isolation import _DeniedSecurity

        if os.environ["APPDATA"] != directory:
            raise RuntimeError("Invalid self-test APPDATA")
        # A blank fixture prevents app.config from auto-importing legacy data.
        expected = root / "VideoDownloader"
        expected.mkdir()
        (expected / "config.json").write_text("{}", encoding="utf-8")
        from apple.macos import bootstrap, mac_native

        mac_native._keychain_api = _DeniedSecurity()
        mac_native._key = os.urandom(32)
        bootstrap.install_core_adapters()
        from app import browser, config, core, secure_store

        if (os.environ["APPDATA"] != directory or config.DATA != str(expected)
                or mac_native.DATA != str(expected) or expected.resolve(strict=True) != expected):
            raise RuntimeError("Unexpected self-test data path")
        fixture = "https://example.invalid/video"
        core.preload()
        blob = secure_store.protect(b"selftest")
        if (core.extract_urls(fixture) != [fixture] or browser.available()
                or secure_store.unprotect(blob) != b"selftest" or b"selftest" in blob):
            raise RuntimeError("Self-test failed")
        if out_path is None:
            print("offline self-test passed")
        else:
            _write_report(out_path, _diagnostics(urls))


def main() -> None:
    if "--selftest" in sys.argv[1:]:
        if sys.argv[1] != "--selftest":
            raise SystemExit("Usage: LinkDownloader --selftest [out_file [urls...]]")
        try:
            selftest(sys.argv[2] if len(sys.argv) > 2 else None, sys.argv[3:])
        except Exception:
            raise SystemExit("Self-test failed") from None
        return

    from apple.macos import bootstrap

    bootstrap.prepare_environment()
    from apple.macos.adapters.single_instance import MacSingleInstance

    instance = MacSingleInstance()
    try:
        if instance.primary:
            _prepare_core()
            bootstrap.install_gui_adapters()
            from app.gui import run

            run(instance)
    finally:
        instance.close()


if __name__ == "__main__":
    main()
