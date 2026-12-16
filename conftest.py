"""Root pytest configuration: isolate all Python tests from real user data."""

from __future__ import annotations

import os
import sys

_REPO_ROOT = os.path.dirname(os.path.abspath(__file__))
if _REPO_ROOT not in sys.path:
    sys.path.insert(0, _REPO_ROOT)

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

# Redirect APPDATA, HOME, XDG_*, and Qt test mode before pytest collects any test module.
_ISOLATION_ROOT = install_test_isolation()

try:
    import pytest
except ImportError:  # pragma: no cover - repo supports plain unittest without pytest
    pytest = None  # type: ignore[assignment]

if pytest is not None:

    @pytest.fixture(scope="session", autouse=True)
    def _ensure_session_test_isolation():
        install_test_isolation()
        assert_runtime_isolated(check_loaded_modules=True)
        yield _ISOLATION_ROOT
        assert_runtime_isolated(check_loaded_modules=True)

    @pytest.fixture(autouse=True)
    def _verify_test_isolation_per_test():
        assert_runtime_isolated(check_loaded_modules=True)
        yield
        assert_runtime_isolated(check_loaded_modules=True)
