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
            forbidden = os.path.realpath(os.path.join(home, *parts))
            if _is_same_or_child(resolved, forbidden):
                raise TestIsolationError(
                    f"Test isolation violation: {label} resolved to real user data path "
                    f"{resolved!r} (inside forbidden {forbidden!r})."
                )
        for parts in _FORBIDDEN_EXACT_ROOTS:
            forbidden_exact = os.path.realpath(os.path.join(home, *parts)) if parts else home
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


def enable_qt_test_mode() -> bool:
    """Enable Qt's QStandardPaths test mode when PySide6 is installed."""
    try:
        from PySide6.QtCore import QStandardPaths
    except Exception:  # noqa: BLE001
        return False
    QStandardPaths.setTestModeEnabled(True)
    return bool(QStandardPaths.isTestModeEnabled())


def assert_runtime_isolated(
    *,
    check_loaded_modules: bool = True,
    extra_real_homes: Iterable[str] = (),
) -> None:
    """Verify environment variables and all loaded app modules point away from real user data."""
    appdata = os.environ.get("APPDATA")
    assert_isolated_path(appdata, "env APPDATA", extra_real_homes=extra_real_homes)

    home = os.environ.get("HOME")
    if home is not None:
        assert_isolated_path(home, "env HOME", extra_real_homes=extra_real_homes)

    userprofile = os.environ.get("USERPROFILE")
    if os.name == "nt" or userprofile is not None:
        assert_isolated_path(userprofile, "env USERPROFILE", extra_real_homes=extra_real_homes)

    for var in ("LOCALAPPDATA", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"):
        val = os.environ.get(var)
        if val:
            assert_isolated_path(val, f"env {var}", extra_real_homes=extra_real_homes)

    if not check_loaded_modules:
        return

    cfg = sys.modules.get("app.config")
    if cfg is not None:
        assert_isolated_path(getattr(cfg, "DATA", None), "app.config.DATA", extra_real_homes=extra_real_homes)
        assert_isolated_path(
            getattr(cfg, "CONFIG_PATH", None), "app.config.CONFIG_PATH", extra_real_homes=extra_real_homes
        )
        assert_isolated_path(getattr(cfg, "PENDING", None), "app.config.PENDING", extra_real_homes=extra_real_homes)
        assert_isolated_path(
            getattr(cfg, "DEFAULT_DOWNLOAD_DIR", None),
            "app.config.DEFAULT_DOWNLOAD_DIR",
            extra_real_homes=extra_real_homes,
        )
        if hasattr(cfg, "data_root"):
            assert_isolated_path(cfg.data_root(), "app.config.data_root()", extra_real_homes=extra_real_homes)

    bili = sys.modules.get("app.bilibili")
    if bili is not None and hasattr(bili, "DATA_DIR"):
        assert_isolated_path(bili.DATA_DIR, "app.bilibili.DATA_DIR", extra_real_homes=extra_real_homes)

    pan = sys.modules.get("app.pan")
    if pan is not None and hasattr(pan, "OLD_PANDL_DIR"):
        assert_isolated_path(pan.OLD_PANDL_DIR, "app.pan.OLD_PANDL_DIR", extra_real_homes=extra_real_homes)

    core = sys.modules.get("app.core")
    if core is not None and hasattr(core, "COOKIE_DIR"):
        assert_isolated_path(core.COOKIE_DIR, "app.core.COOKIE_DIR", extra_real_homes=extra_real_homes)

    site_login = sys.modules.get("app.site_login")
    if site_login is not None:
        if hasattr(site_login, "COOKIE_DIR"):
            assert_isolated_path(
                site_login.COOKIE_DIR, "app.site_login.COOKIE_DIR", extra_real_homes=extra_real_homes
            )
        if hasattr(site_login, "META_PATH"):
            assert_isolated_path(
                site_login.META_PATH, "app.site_login.META_PATH", extra_real_homes=extra_real_homes
            )

    wording = sys.modules.get("apple.macos.wording")
    if wording is not None and hasattr(wording, "data_base"):
        assert_isolated_path(
            wording.data_base(), "apple.macos.wording.data_base()", extra_real_homes=extra_real_homes
        )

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

    if base_dir is None and _ACTIVE_ROOT and os.path.isdir(_ACTIVE_ROOT):
        if enable_qt:
            enable_qt_test_mode()
        assert_runtime_isolated(check_loaded_modules=True)
        return _ACTIVE_ROOT

    if base_dir is not None:
        root = _norm(base_dir)
        os.makedirs(root, exist_ok=True)
    else:
        root = _norm(tempfile.mkdtemp(prefix=prefix))
        atexit.register(shutil.rmtree, root, True)

    assert_isolated_path(root, "test isolation root")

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

    if enable_qt:
        enable_qt_test_mode()

    assert_runtime_isolated(check_loaded_modules=True)
    return root
