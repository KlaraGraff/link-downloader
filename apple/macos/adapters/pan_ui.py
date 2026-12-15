"""macOS adapter for upstream `app/pan_ui.py` (`reveal` uses Finder `-R`)."""

from __future__ import annotations

import os

from apple.macos.wording import open_path, select_file

_installed = False


def mac_reveal(path):
    if not path:
        return
    if os.path.isfile(path):
        select_file(path)
    elif os.path.isdir(path):
        open_path(path)
    else:
        parent = os.path.dirname(path)
        while parent and not os.path.isdir(parent) and os.path.dirname(parent) != parent:
            parent = os.path.dirname(parent)
        if parent and os.path.isdir(parent):
            open_path(parent)


def install() -> None:
    global _installed
    if _installed:
        return
    from app import pan_ui

    pan_ui.reveal = mac_reveal
    _installed = True
