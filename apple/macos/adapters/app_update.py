"""macOS adapter for upstream `app/app_update.py` and `app/update_ui.py`."""

from __future__ import annotations

from apple.shared import app_update_apple, core_policy

_installed = False


def install(gui: bool = False) -> None:
    global _installed
    from app import app_update

    if not _installed:
        orig_check = app_update.check
        orig_parse_release = app_update.parse_release
        orig_parse_notes = app_update.parse_notes

        app_update.REPO = app_update_apple.FORK_REPO
        app_update.RELEASES_PAGE = app_update_apple.releases_page_for("macos")
        app_update._API = app_update_apple.api_url_for("macos")

        def mac_parse_notes(body, platform):
            if platform in app_update_apple.APPLE_PLATFORMS:
                return app_update_apple.parse_notes(body, platform)
            return orig_parse_notes(body, platform)

        def mac_parse_release(data, platform, current=None):
            if platform in app_update_apple.APPLE_PLATFORMS:
                return app_update_apple.parse_release(data, platform, current)
            return orig_parse_release(data, platform, current or app_update.APP_VERSION)

        def mac_check(platform, current=None, timeout=10, proxy=""):
            # Upstream desktop callers pass 'windows'; route macOS desktop checks to fork DMG releases.
            target = "macos" if platform in ("macos", "windows") else platform
            if target in app_update_apple.APPLE_PLATFORMS:
                if not core_policy.allows_app_update_check():
                    return None
                return app_update_apple.check(target, current=current, timeout=timeout, proxy=proxy)
            return orig_check(platform, current or app_update.APP_VERSION, timeout=timeout, proxy=proxy)

        app_update.parse_notes = mac_parse_notes
        app_update.parse_release = mac_parse_release
        app_update.check = mac_check
        _installed = True

    if gui:
        from app import update_ui
        from apple.macos.version import DISPLAY_VERSION

        update_ui.APP_VERSION = DISPLAY_VERSION
        update_ui.clean_downloads = lambda: None
