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
import stat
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
    ("Library",),
    ("AppData", "Roaming", "VideoDownloader"),
    ("AppData", "Roaming", "LinkDownloader"),
    ("AppData", "Roaming", "PanDL"),
    ("VideoDownloader",),
    ("LinkDownloader",),
    ("PanDL",),
    (".config", "VideoDownloader"),
    (".config", "LinkDownloader"),
    (".config", "PanDL"),
    ("Downloads", "链接解析下载器"),
)

# Exact directories under the real user home that must never be used as a root env var.
_FORBIDDEN_EXACT_ROOTS: tuple[tuple[str, ...], ...] = (
    (),
    ("AppData", "Roaming"),
    ("AppData", "Local"),
    (".config",),
    (".local", "share"),
    (".cache",),
)


def _lexical(path):
    raw = os.fspath(path)
    if ".." in raw.replace(os.altsep or os.sep, os.sep).split(os.sep):
        raise TestIsolationError("Parent traversal in test path")
    value = os.path.abspath(raw)
    if sys.platform == "darwin" and (value == "/tmp" or value.startswith("/tmp/")):
        return "/private" + value
    return value


def _capture_real_homes() -> tuple[str, ...]:
    # Environment markers are never authority to ignore a protected location.
    homes = []
    if pwd is not None:
        try:
            homes.append(pwd.getpwuid(os.getuid()).pw_dir)
        except KeyError:
            pass
    homes.extend([os.environ.get("HOME"), os.environ.get("USERPROFILE")])
    if os.environ.get("HOMEPATH"):
        homes.append(os.path.join(os.environ.get("HOMEDRIVE", ""), os.environ["HOMEPATH"]))
    return tuple(dict.fromkeys(_lexical(h) for h in homes if h))


def _system_temp():
    if os.name != "nt":
        return _lexical("/tmp")
    import ctypes
    local = ctypes.create_unicode_buffer(260)
    if ctypes.windll.shell32.SHGetFolderPathW(None, 0x1C, None, 0, local):
        raise TestIsolationError("Cannot locate local app data")
    return _lexical(os.path.join(local.value, "Temp"))


# SHGetFolderPathW fails after USERPROFILE is redirected. Only the parent
# computes this location. Child scripts receive its literal, never an env hint.
_TEMP_PARENT: str | None = None


def _temp_parent():
    global _TEMP_PARENT
    if _TEMP_PARENT is None:
        _TEMP_PARENT = _system_temp()
    return _TEMP_PARENT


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
    """Return lexical host home paths captured before redirection."""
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

    resolved = _lexical(path)
    homes = list(_REAL_HOMES)
    for h in extra_real_homes:
        nh = _lexical(h)
        if nh not in homes:
            homes.append(nh)

    for home in homes:
        for parts in _FORBIDDEN_SUBTREES:
            forbidden = os.path.join(home, *parts)
            if _is_same_or_child(resolved.casefold(), forbidden.casefold()):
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
    parent = _temp_parent()
    if not _is_same_or_child(resolved, parent):
        raise TestIsolationError(f"{label} outside system temp")
    # Never follow a supplied component, including a dangling symlink or
    # Windows junction. Missing tails are fine for paths not yet created.
    current = parent
    for part in os.path.relpath(resolved, parent).split(os.sep):
        if part != ".":
            current = os.path.join(current, part)
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            break
        if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
            raise TestIsolationError(f"Link in {label}")
    return resolved


def output_path(path):
    """Exclude login and checkout paths lexically, before any metadata probe."""
    from pathlib import Path
    from app import config

    target = Path(_lexical(path))
    forbidden = {"cookies", "library", "videodownloader", "linkdownloader", "pandl"}
    if (any(part.rstrip(" .").casefold() in forbidden for part in target.parts)
            or _is_same_or_child(str(target).casefold(), _lexical(config.ROOT).casefold())
            or ":" in target.name):
        raise TestIsolationError("Protected output path")
    return Path(assert_isolated_path(target, "output"))


def create_output(path, *, empty_parent=False):
    """Create only. Never follow or overwrite a pre-existing report or screenshot."""
    target = output_path(path)
    if not target.name or str(target.parent) == _temp_parent():
        raise TestIsolationError("Expected a disposable output directory")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if os.name == "nt":
        # assert_isolated_path rejected reparse points under the user's Temp.
        if empty_parent and os.listdir(target.parent):
            raise TestIsolationError("Expected an empty report directory")
        fd = os.open(target, flags | os.O_BINARY, 0o600)
    else:
        parent = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
        try:
            for part in target.parts[1:-1]:
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
                os.close(parent)
                parent = child
            info = os.fstat(parent)
            if info.st_uid != os.getuid() or info.st_mode & 0o077 or (empty_parent and os.listdir(parent)):
                raise TestIsolationError("Expected a private disposable directory")
            fd = os.open(target.name, flags | os.O_NOFOLLOW, 0o600, dir_fd=parent)
        finally:
            os.close(parent)
    return os.fdopen(fd, "wb")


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
        if not path or not _ACTIVE_ROOT or not _is_same_or_child(_lexical(path), _ACTIVE_ROOT):
            raise TestIsolationError(f"{label} outside active test root")
        assert_isolated_path(path, label, extra_real_homes=extra_real_homes)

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
    _prepared: str | None = None,
) -> str:
    """Redirect APPDATA, HOME, and XDG_* into an isolated temp directory and verify immediately.

    Must be called before importing `app.config`, `apple.macos.bootstrap`, or `ios_bridge`.
    Calling repeatedly without `base_dir` reuses the active isolated temp root.
    """
    global _ACTIVE_ROOT

    os.environ["QT_QPA_PLATFORM"] = "offscreen"

    if base_dir is None and _ACTIVE_ROOT:
        assert_isolated_path(_ACTIVE_ROOT, "active root")
        if enable_qt:
            enable_qt_test_mode()
        assert_runtime_isolated(check_loaded_modules=True)
        return _ACTIVE_ROOT

    if "app.config" in sys.modules:
        raise TestIsolationError("Cannot redirect an already imported app.config")

    # Ignore inherited TMPDIR on Unix. Even tempfile.gettempdir() probes
    # candidate directories by creating files before returning a path.
    parent = _temp_parent()
    assert_isolated_path(parent, "system temp")
    if not prefix or os.path.basename(prefix) != prefix or os.path.splitdrive(prefix)[0]:
        raise TestIsolationError("Invalid isolation prefix")
    if base_dir is not None:
        base = assert_isolated_path(base_dir, "sandbox parent")
        if base == parent or not _is_same_or_child(base, parent) or not os.path.isdir(base):
            raise TestIsolationError("Expected a private directory under system temp")
        info = os.lstat(base)
        if os.name != "nt" and (info.st_uid != os.getuid() or info.st_mode & 0o077):
            raise TestIsolationError("Sandbox parent must be private and owned by this user")
        parent = base
    if _prepared is None:
        root = tempfile.mkdtemp(dir=parent, prefix=prefix)
        atexit.register(shutil.rmtree, root, True)
    else:
        # Only child_code passes a prepared directory, as a literal checked
        # in the parent. Never take the fixture or its root from the child env.
        if base_dir is None or not _is_same_or_child(_prepared, parent) or _prepared == parent:
            raise TestIsolationError("Invalid child fixture")
        root = assert_isolated_path(_prepared, "child fixture")
        config = assert_isolated_path(os.path.join(root, "VideoDownloader", "config.json"))
        if not os.path.isfile(config) or os.path.lexists(os.path.join(root, "VideoDownloader", "import_pending")):
            raise TestIsolationError("Missing or unsafe child config")

    home_dir = os.path.join(root, "home")
    subdirs = {
        "APPDATA": root if _prepared else os.path.join(root, "appdata"),
        "LOCALAPPDATA": os.path.join(root, "localappdata"),
        "HOME": home_dir,
        "USERPROFILE": home_dir,
        "XDG_CONFIG_HOME": os.path.join(root, "xdg_config"),
        "XDG_DATA_HOME": os.path.join(root, "xdg_data"),
        "XDG_CACHE_HOME": os.path.join(root, "xdg_cache"),
    }
    for env_key, sub in subdirs.items():
        assert_isolated_path(sub, env_key)
        os.makedirs(sub, exist_ok=True)
        os.environ[env_key] = sub
    if os.name == "nt":
        # Windows derives the standard folders from USERPROFILE and finds none while they are missing. The app would
        # then take the redirected APPDATA for the default location.
        for sub in ("Local", "Roaming"):
            os.makedirs(os.path.join(home_dir, "AppData", sub), exist_ok=True)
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
    if not _prepared:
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


def child_code(code, fixture=None):
    """Bootstrap a fresh interpreter, optionally using a parent-created test store."""
    args = ""
    if fixture is not None:
        if not _ACTIVE_ROOT or not _is_same_or_child(_lexical(fixture), _ACTIVE_ROOT):
            raise TestIsolationError("Child fixture outside test root")
        fixture = assert_isolated_path(fixture)
        args = f"base_dir={_ACTIVE_ROOT!r}, _prepared={fixture!r}"
    return ("from apple.shared import test_isolation as _iso\n"
            f"_iso._TEMP_PARENT = {_temp_parent()!r}\n"
            f"_iso.install_test_isolation({args})\n" + code)
