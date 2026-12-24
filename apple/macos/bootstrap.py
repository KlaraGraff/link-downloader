"""macOS startup bootstrap: environment setup and adapter registration.

Must call `prepare_environment()` before importing any `app.*` module so that
`APPDATA`, `SSL_CERT_FILE`, and `os.startfile` are in place from module import time.
"""

from __future__ import annotations

from dataclasses import make_dataclass
import importlib
import os
import platform
import subprocess
import sys

_env_prepared = False
_core_installed = False
_gui_installed = False

# Upstream defines reveal_in_explorer in app/ui_kit.py (Windows `explorer /select`); these modules bind it by
# name at import time, so each one is patched. library_ui imports it from ui_kit at call time.
REVEAL_MODULES = ("app.ui_kit", "app.gui", "app.history_page", "app.history_rows", "app.task_views")


def is_virtual_mac():
    if sys.platform != 'darwin':
        return False
    try:
        model, guest = subprocess.check_output(
            ['/usr/sbin/sysctl', '-n', 'hw.model', 'kern.hv_vmm_present'], text=True, timeout=5
        ).splitlines()
    except (OSError, ValueError, subprocess.SubprocessError):
        return False
    return model.startswith('VirtualMac') and guest == '1'


def prepare_environment() -> None:
    """Configure macOS APPDATA, os.startfile polyfill, and certifi SSL CA bundle."""
    global _env_prepared
    if _env_prepared or sys.platform != "darwin":
        return
    from apple.macos import test_build

    if test_build.active() and not os.environ.get("APPDATA"):
        os.environ["APPDATA"] = test_build.data_base()
    os.environ.setdefault("APPDATA", test_build.data_base())
    from apple.macos.wording import open_path

    if not hasattr(os, "startfile"):
        os.startfile = open_path  # type: ignore[attr-defined]

    from apple.macos import mac_native

    mac_native.ensure_ssl_certs()
    _env_prepared = True


def _darwin_deno_asset() -> str:
    arch = "aarch64" if platform.machine().upper() in ("ARM64", "AARCH64") else "x86_64"
    return f"deno-{arch}-apple-darwin.zip"


def install_core_adapters() -> None:
    """Register headless/core macOS adapters onto unmodified upstream modules."""
    global _core_installed
    if _core_installed or sys.platform != "darwin":
        return
    prepare_environment()

    from app import config, core_update, danmaku, gdrive, runtime_update, secure_store
    from apple.macos import mac_native, test_build
    from apple.macos.adapters import (
        app_update as app_update_adapter,
        browser as browser_adapter,
        help_guide as help_guide_adapter,
        logsafe as logsafe_adapter,
        proc_job as proc_job_adapter,
    )
    from apple.shared import core_policy

    secure_store.set_backend(mac_native.encrypt, mac_native.decrypt)
    gdrive.to_recycle_bin = mac_native.trash
    danmaku.DANMAKU_FONT = "PingFang SC"
    # Settings.load() constructs cls() before applying each saved field. Use real
    # bool types here because the loader checks field types by identity.
    config.Settings = make_dataclass(
        "MacSettings",
        [("save_danmaku", bool, True), ("burn_danmaku", bool, False), *test_build.setting_defaults()],
        bases=(config.Settings,),
    )

    runtime_update._asset_resolver = _darwin_deno_asset
    runtime_update._supported_check = lambda: (
        core_policy.allows_runtime_update()
        and platform.machine().upper() in ("AMD64", "X86_64", "ARM64", "AARCH64")
    )

    browser_adapter.install()
    proc_job_adapter.install()
    help_guide_adapter.install()
    logsafe_adapter.install()
    app_update_adapter.install(gui=False)

    if not core_policy.allows_core_update():
        core_policy.enforce_core_update_disabled(core_update)

    _core_installed = True


def install_gui_adapters() -> None:
    """Register PySide6 GUI adapters (theme, hotkey, pan, pan_ui, update_ui, wording filter)."""
    global _gui_installed
    if _gui_installed or sys.platform != "darwin":
        return
    install_core_adapters()

    from app import gui, pan, result_card, results_page, settings_dialog, theme, update_mixin
    from apple.macos import mac_native, wording
    from apple.macos.adapters import (
        about_terms as about_terms_adapter,
        app_update as app_update_adapter,
        hotkey as hotkey_adapter,
        pan_ui as pan_ui_adapter,
        player as player_adapter,
    )
    from apple.macos.version import DISPLAY_VERSION, FORK_REPO

    # Theme defaults for macOS (keeps app/theme.py platform-neutral).
    theme.DEFAULT_LATIN = "Helvetica Neue"
    theme.DEFAULT_SANS = theme.SANS = "PingFang SC"
    theme.MONO = "Menlo"

    hotkey_adapter.install()
    pan_ui_adapter.install()
    app_update_adapter.install(gui=True)
    about_terms_adapter.install()
    player_adapter.install(gui.MainWindow)

    # Pan engine key injection & non-frozen build/pan-engine lookup.
    pan._extra_env = lambda: {**os.environ, "PAN_ENGINE_KEY": mac_native.engine_key()}
    orig_engine_path = pan.engine_path

    def mac_engine_path():
        p = orig_engine_path()
        if not getattr(sys, "frozen", False) and not os.path.isfile(p):
            alt = os.path.join(pan.ROOT, "build", "pan-engine")
            if os.path.isfile(alt):
                return alt
        return p

    pan.engine_path = mac_engine_path

    # GUI / Settings version display, GitHub link & Finder reveal + dynamic wording adapters.
    gui.APP_VERSION = DISPLAY_VERSION
    update_mixin.APP_VERSION = DISPLAY_VERSION
    gui.GITHUB_URL = f"https://github.com/{FORK_REPO}"
    for name in REVEAL_MODULES:
        setattr(importlib.import_module(name), "reveal_in_explorer", pan_ui_adapter.mac_reveal)
    settings_dialog.APP_VERSION = DISPLAY_VERSION

    # These tooltips are also reset after Qt's one-time Polish event.
    def mac_danmaku_tag(settings):
        label, tip = result_card.danmaku_tag(settings)
        return label, wording.wording(tip)

    def mac_danmaku_chip_tip(settings):
        return wording.wording(result_card.danmaku_chip_tip(settings))

    gui.danmaku_tag = results_page.danmaku_tag = mac_danmaku_tag
    gui.danmaku_chip_tip = results_page.danmaku_chip_tip = mac_danmaku_chip_tip

    orig_tray_message = gui.MainWindow._tray_message

    def mac_tray_message(self, title, body, icon=gui.QSystemTrayIcon.Information):
        return orig_tray_message(self, title, wording.wording(body), icon)

    gui.MainWindow._tray_message = mac_tray_message

    orig_live_note = gui.MainWindow._live_note

    @staticmethod
    def mac_live_note(active):
        return wording.wording(orig_live_note(active))

    gui.MainWindow._live_note = mac_live_note

    orig_desc_init = settings_dialog._Desc.__init__
    orig_desc_set_tip = settings_dialog._Desc.set_tip
    orig_desc_set_status = settings_dialog._Desc.set_status

    def mac_desc_init(self, tip="", status=""):
        return orig_desc_init(self, wording.wording(tip or ""), wording.wording(status or ""))

    def mac_desc_set_tip(self, text):
        return orig_desc_set_tip(self, wording.wording(text or ""))

    def mac_desc_set_status(self, text, error=False, solo=False):
        return orig_desc_set_status(self, wording.wording(text or ""), error=error, solo=solo)

    settings_dialog._Desc.__init__ = mac_desc_init
    settings_dialog._Desc.set_tip = mac_desc_set_tip
    settings_dialog._Desc.set_status = mac_desc_set_status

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
