"""macOS startup bootstrap: environment setup and adapter registration.

Must call `prepare_environment()` before importing any `app.*` module so that
`APPDATA`, `SSL_CERT_FILE`, and `os.startfile` are in place from module import time.
"""

from __future__ import annotations

import os
import sys

_env_prepared = False
_core_installed = False
_gui_installed = False


def prepare_environment() -> None:
    """Configure macOS APPDATA, os.startfile polyfill, and certifi SSL CA bundle."""
    global _env_prepared
    if _env_prepared or sys.platform != "darwin":
        return
    os.environ.setdefault(
        "APPDATA",
        os.path.join(os.path.expanduser("~"), "Library", "Application Support"),
    )
    from apple.macos.wording import open_path

    if not hasattr(os, "startfile"):
        os.startfile = open_path  # type: ignore[attr-defined]

    from apple.macos import mac_native

    mac_native.ensure_ssl_certs()
    _env_prepared = True


def install_core_adapters() -> None:
    """Register headless/core macOS adapters onto unmodified upstream modules."""
    global _core_installed
    if _core_installed or sys.platform != "darwin":
        return
    prepare_environment()

    from app import core_update, danmaku, gdrive, runtime_update, secure_store
    from apple.macos import mac_native
    from apple.macos.adapters import (
        app_update as app_update_adapter,
        help_guide as help_guide_adapter,
        logsafe as logsafe_adapter,
        proc_job as proc_job_adapter,
    )
    from apple.shared import core_policy

    secure_store.set_backend(mac_native.encrypt, mac_native.decrypt)
    gdrive.to_recycle_bin = mac_native.trash
    danmaku.DANMAKU_FONT = "PingFang SC"

    proc_job_adapter.install()
    help_guide_adapter.install()
    logsafe_adapter.install()
    app_update_adapter.install(gui=False)

    if not core_policy.allows_core_update():
        core_policy.enforce_core_update_disabled(core_update)
    if not core_policy.allows_runtime_update():
        runtime_update.supported = lambda: False

    _core_installed = True


def install_gui_adapters() -> None:
    """Register PySide6 GUI adapters (hotkey, pan_ui, update_ui, pan env, Qt wording filter)."""
    global _gui_installed
    if _gui_installed or sys.platform != "darwin":
        return
    install_core_adapters()

    from app import gui, pan
    from apple.macos import mac_native, wording
    from apple.macos.adapters import (
        app_update as app_update_adapter,
        hotkey as hotkey_adapter,
        pan_ui as pan_ui_adapter,
    )

    hotkey_adapter.install()
    pan_ui_adapter.install()
    app_update_adapter.install(gui=True)
    pan._extra_env = lambda: {**os.environ, "PAN_ENGINE_KEY": mac_native.engine_key()}

    orig_setup_app = gui.setup_app

    def mac_setup_app(argv):
        qt_app = orig_setup_app(argv)
        wording.install_qt_wording_filter(qt_app)
        return qt_app

    gui.setup_app = mac_setup_app
    _gui_installed = True


def install_all(gui: bool = False) -> None:
    if gui:
        install_gui_adapters()
    else:
        install_core_adapters()
