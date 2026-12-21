"""Central test-isolation setup and fail-fast guard for all Python test suites.

Redirects app data/config/cache/home environment roots into a process-scoped
temporary directory BEFORE `app.config` (or `apple.macos.bootstrap`) is imported,
and fails immediately if any resolved data path or runtime constant lands in a
real user data location on the host machine.
"""

from __future__ import annotations

import atexit
import os
import shutil
import sys
import tempfile
from typing import Iterable

try:
    import pwd
except ImportError:  # pragma: no cover - Windows
    pwd = None  # type: ignore[assignment]


class TestIsolationError(AssertionError):
    """Raised when a test resolves a data path or keychain service to real user data."""


class _DeniedSecurity:
    """Tests that need Keychain semantics must supply their own in-memory backend."""

    def __getattr__(self, name):
        raise TestIsolationError(f"Unexpected Security.{name} in an isolated test")


_ISOLATION_ENV_KEY = "LD_TEST_ISOLATION_ROOT"
_PROD_KEYCHAIN_SERVICE = "LinkDownloader"

# Subtrees under the real user home where NO test path may ever land (exact or child).
_FORBIDDEN_SUBTREES: tuple[tuple[str, ...], ...] = (
    ("Library", "Application Support", "VideoDownloader"),
    ("Library", "Application Support", "LinkDownloader"),
    ("Library", "Application Support", "PanDL"),
    ("Library", "Preferences"),
    ("Library", "Containers"),
    ("Library", "Group Containers"),
    ("AppData", "Roaming", "VideoDownloader"),
    ("AppData", "Roaming", "LinkDownloader"),
    ("AppData", "Roaming", "PanDL"),
    ("VideoDownloader",),
    ("PanDL",),
    (".config", "VideoDownloader"),
    (".config", "LinkDownloader"),
    (".config", "PanDL"),
    ("Downloads", "链接解析下载器"),
)

# Exact directories under the real user home that must never be used as a root env var.
_FORBIDDEN_EXACT_ROOTS: tuple[tuple[str, ...], ...] = (
    (),
    ("Library", "Application Support"),
    ("Library", "Caches"),
    ("AppData", "Roaming"),
    ("AppData", "Local"),
    (".config",),
    (".local", "share"),
    (".cache",),
)


def _norm(path: str | os.PathLike[str]) -> str:
    return os.path.realpath(os.path.abspath(os.path.expanduser(os.fspath(path))))


def _capture_real_homes() -> tuple[str, ...]:
    """Record the real host user home(s) before any test mutates HOME."""
    homes: list[str] = []

    def _add(candidate: str | None) -> None:
        if not candidate:
            return
        resolved = os.path.realpath(os.path.abspath(candidate))
        if resolved and resolved not in homes:
            homes.append(resolved)

    # Prefer OS account database (immune to HOME env overrides in subprocesses).
    if pwd is not None:
        try:
            _add(pwd.getpwuid(os.getuid()).pw_dir)
        except KeyError:
            pass

    # Also capture current HOME / USERPROFILE / HOMEDRIVE+HOMEPATH unless already redirected by our guard.
    iso_root = os.environ.get(_ISOLATION_ENV_KEY)
    candidates: list[str | None] = [
        os.environ.get("HOME"),
        os.environ.get("USERPROFILE"),
    ]
    homepath = os.environ.get("HOMEPATH")
    if homepath:
        candidates.append(os.path.join(os.environ.get("HOMEDRIVE", ""), homepath))

    for cur_home in candidates:
        if not cur_home:
            continue
        cur_norm = os.path.realpath(os.path.abspath(cur_home))
        if not iso_root or not _is_same_or_child(cur_norm, _norm(iso_root)):
            _add(cur_norm)

    if not homes:
        _add(os.path.expanduser("~"))
    return tuple(homes)


def _is_same_or_child(candidate: str, root: str) -> bool:
    c = os.path.normcase(candidate)
    r = os.path.normcase(root)
    try:
        return os.path.commonpath([c, r]) == r
    except ValueError:
        return False


_REAL_HOMES: tuple[str, ...] = _capture_real_homes()
_ACTIVE_ROOT: str | None = None


def real_home_dirs() -> tuple[str, ...]:
    """Return canonical real host user home directory path(s)."""
    return _REAL_HOMES


def assert_isolated_path(
    path: str | os.PathLike[str] | None,
    label: str = "data path",
    *,
    extra_real_homes: Iterable[str] = (),
) -> str:
    """Fail immediately with TestIsolationError if `path` lands in a real user data location."""
    if path is None or not str(path).strip():
        raise TestIsolationError(f"Test isolation violation: {label} is empty or unset.")

    resolved = _norm(path)
    homes = list(_REAL_HOMES)
    for h in extra_real_homes:
        nh = _norm(h)
        if nh not in homes:
            homes.append(nh)

    for home in homes:
        for parts in _FORBIDDEN_SUBTREES:
            forbidden = os.path.join(home, *parts)
            if _is_same_or_child(resolved, forbidden):
                raise TestIsolationError(
                    f"Test isolation violation: {label} resolved to real user data path "
                    f"{resolved!r} (inside forbidden {forbidden!r})."
                )
        for parts in _FORBIDDEN_EXACT_ROOTS:
            forbidden_exact = os.path.join(home, *parts)
            if os.path.normcase(resolved) == os.path.normcase(forbidden_exact):
                raise TestIsolationError(
                    f"Test isolation violation: {label} resolved to real user root "
                    f"{resolved!r} (matches forbidden {forbidden_exact!r})."
                )
    return resolved


def assert_keychain_service_isolated(
    service: str | None,
    label: str = "macOS Keychain service",
) -> None:
    """Fail immediately if a macOS Keychain service equals the production service name."""
    if not service or service == _PROD_KEYCHAIN_SERVICE:
        raise TestIsolationError(
            f"Test isolation violation: {label} is {service!r} "
            f"(must not use production service {_PROD_KEYCHAIN_SERVICE!r})."
        )


def require_offscreen(app) -> None:
    if app is not None and getattr(app, "platformName", lambda: None)() != "offscreen":
        raise TestIsolationError("Native Qt platform in isolated test")


def enable_qt_test_mode() -> bool:
    """Enable Qt's QStandardPaths test mode when PySide6 is installed."""
    try:
        from PySide6.QtCore import QStandardPaths
    except Exception:  # noqa: BLE001
        return False
    from PySide6.QtCore import QCoreApplication
    require_offscreen(QCoreApplication.instance())
    QStandardPaths.setTestModeEnabled(True)
    return bool(QStandardPaths.isTestModeEnabled())


def assert_runtime_isolated(
    *,
    check_loaded_modules: bool = True,
    extra_real_homes: Iterable[str] = (),
) -> None:
    """Verify environment variables and all loaded app modules point away from real user data."""
    def check(path, label):
        resolved = assert_isolated_path(path, label, extra_real_homes=extra_real_homes)
        if not _ACTIVE_ROOT or not _is_same_or_child(resolved, _ACTIVE_ROOT):
            raise TestIsolationError(f"{label} outside active test root")

    for var in ("APPDATA", "HOME", "USERPROFILE", "LOCALAPPDATA", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"):
        check(os.environ.get(var), f"env {var}")

    if not check_loaded_modules:
        return

    paths = {
        "app.config": ("DATA", "CONFIG_PATH", "PENDING", "DEFAULT_DOWNLOAD_DIR"),
        "app.bilibili": ("DATA_DIR", "COOKIE_PATH", "META_PATH", "_OLD_META"),
        "app.pan": ("DATA_DIR", "OLD_PANDL_DIR"),
        "app.core": ("COOKIE_DIR",),
        "app.site_login": ("COOKIE_DIR", "META_PATH"),
        "apple.macos.mac_native": ("DATA",),
    }
    for name, attrs in paths.items():
        module = sys.modules.get(name)
        if module is not None:
            for attr in attrs:
                check(getattr(module, attr, None), f"{name}.{attr}")

    cfg = sys.modules.get("app.config")
    if cfg is not None:
        check(cfg.data_root(), "app.config.data_root()")
    wording = sys.modules.get("apple.macos.wording")
    if wording is not None:
        check(wording.data_base(), "apple.macos.wording.data_base()")
    mac_native = sys.modules.get("apple.macos.mac_native")
    if mac_native is not None:
        assert_keychain_service_isolated(getattr(mac_native, "_SERVICE", None), "apple.macos.mac_native._SERVICE")


def install_test_isolation(
    *,
    base_dir: str | os.PathLike[str] | None = None,
    prefix: str = "ld-test-isolation-",
    enable_qt: bool = True,
) -> str:
    """Redirect APPDATA, HOME, and XDG_* into an isolated temp directory and verify immediately.

    Must be called before importing `app.config`, `apple.macos.bootstrap`, or `ios_bridge`.
    Calling repeatedly without `base_dir` reuses the active isolated temp root.
    """
    global _ACTIVE_ROOT

    os.environ["QT_QPA_PLATFORM"] = "offscreen"

    if base_dir is None and _ACTIVE_ROOT and os.path.isdir(_ACTIVE_ROOT):
        if enable_qt:
            enable_qt_test_mode()
        assert_runtime_isolated(check_loaded_modules=True)
        return _ACTIVE_ROOT

    if "app.config" in sys.modules:
        raise TestIsolationError("Cannot redirect an already imported app.config")

    # Ignore inherited TMPDIR on Unix. Even tempfile.gettempdir() probes
    # candidate directories by creating files before returning a path.
    if os.name == "nt":
        import ctypes
        local = ctypes.create_unicode_buffer(260)
        if ctypes.windll.shell32.SHGetFolderPathW(None, 0x1C, None, 0, local):
            raise TestIsolationError("Cannot locate local app data")
        parent = _norm(os.path.join(local.value, "Temp"))
    else:
        parent = _norm("/tmp")
    assert_isolated_path(parent, "system temp")
    if not prefix or os.path.basename(prefix) != prefix or os.path.splitdrive(prefix)[0]:
        raise TestIsolationError("Invalid isolation prefix")
    if base_dir is not None:
        base = assert_isolated_path(base_dir, "sandbox parent")
        if base == parent or not _is_same_or_child(base, parent) or not os.path.isdir(base):
            raise TestIsolationError("Expected a private directory under system temp")
        stat = os.stat(base)
        if os.name != "nt" and (stat.st_uid != os.getuid() or stat.st_mode & 0o077):
            raise TestIsolationError("Sandbox parent must be private and owned by this user")
        parent = base
    # Never adopt caller-supplied contents, even from an inherited test root.
    root = tempfile.mkdtemp(dir=parent, prefix=prefix)
    atexit.register(shutil.rmtree, root, True)

    home_dir = os.path.join(root, "home")
    subdirs = {
        "APPDATA": os.path.join(root, "appdata"),
        "LOCALAPPDATA": os.path.join(root, "localappdata"),
        "HOME": home_dir,
        "USERPROFILE": home_dir,
        "XDG_CONFIG_HOME": os.path.join(root, "xdg_config"),
        "XDG_DATA_HOME": os.path.join(root, "xdg_data"),
        "XDG_CACHE_HOME": os.path.join(root, "xdg_cache"),
    }
    for env_key, sub in subdirs.items():
        os.makedirs(sub, exist_ok=True)
        os.environ[env_key] = sub
    drive, home_tail = os.path.splitdrive(home_dir)
    if drive:
        os.environ["HOMEDRIVE"] = drive
        os.environ["HOMEPATH"] = home_tail
    os.environ[_ISOLATION_ENV_KEY] = root
    _ACTIVE_ROOT = root
    tempfile.tempdir = root
    for var in ("TMPDIR", "TEMP", "TMP"):
        os.environ[var] = root

    assert_runtime_isolated()
    # A fresh store would otherwise discover and import checkout data.
    data = os.path.join(subdirs["APPDATA"], "VideoDownloader")
    os.mkdir(data)
    with open(os.path.join(data, "config.json"), "x", encoding="utf-8") as stream:
        stream.write("{}")

    if sys.platform == "darwin":
        # Direct scripts and unittest don't load conftest. Keep the denial in
        # place through class cleanups, even after a per-test fake is restored.
        sys.modules["Security"] = None
        from apple.macos import mac_native
        from types import SimpleNamespace
        from unittest.mock import Mock

        if mac_native._keychain_api is None:
            mac_native._keychain_api = _DeniedSecurity()
        # GUI adapter installation can precede creation of a smoke-test window
        # with default settings. Replace only mac_native's Carbon loader.
        carbon = Mock()
        carbon.InstallEventHandler.return_value = 0
        carbon.RegisterEventHotKey.return_value = 0
        mac_native.ctypes = SimpleNamespace(**vars(mac_native.ctypes))
        mac_native.ctypes.CDLL = Mock(return_value=carbon)

    from app import bilibili
    bilibili._OLD_PATHS = [p for p in bilibili._OLD_PATHS if _is_same_or_child(p, data)]

    if enable_qt:
        enable_qt_test_mode()

    assert_runtime_isolated(check_loaded_modules=True)
    return root
