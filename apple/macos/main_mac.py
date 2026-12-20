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


def selftest() -> None:
    """Offline packaged smoke check. Only the exit status and fixed labels leave the process."""
    import tempfile
    from pathlib import Path

    # Never reuse cached paths or a caller-selected TMPDIR. This is a one-shot CLI.
    if any(name.startswith("app.") or name == "apple.macos.mac_native" for name in sys.modules):
        raise RuntimeError("Self-test requires a fresh interpreter")
    with tempfile.TemporaryDirectory(prefix="ld-selftest-", dir="/private/tmp") as directory:
        root = Path(directory)
        if root.resolve() != root or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077:
            raise RuntimeError("Invalid self-test directory")
        os.environ["APPDATA"] = directory
        os.environ["LD_TEST_ISOLATION_ROOT"] = directory
        from apple.shared.test_isolation import _DeniedSecurity, assert_isolated_path

        if assert_isolated_path(os.environ["APPDATA"]) != directory:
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

        if any(Path(path).resolve() != expected for path in (config.DATA, mac_native.DATA)):
            raise RuntimeError("Unexpected self-test data path")
        fixture = "https://example.invalid/video"
        core.preload()
        blob = secure_store.protect(b"selftest")
        if (core.extract_urls(fixture) != [fixture] or browser.available()
                or secure_store.unprotect(blob) != b"selftest" or b"selftest" in blob):
            raise RuntimeError("Self-test failed")
        print("offline self-test passed")


def main() -> None:
    if "--selftest" in sys.argv[1:]:
        if sys.argv[1:] != ["--selftest"]:
            raise SystemExit("Usage: LinkDownloader --selftest")
        try:
            selftest()
        except Exception:
            raise SystemExit("Offline self-test failed") from None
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
