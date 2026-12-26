"""macOS version of upstream `ui_kit.reveal_in_explorer`: Finder selects the file. bootstrap puts it in place."""

from __future__ import annotations

import os

from apple.macos.wording import open_path, select_file


def mac_reveal(path, inside=False):
    """Same contract as ui_kit.reveal_in_explorer: False when no folder on the way up can be opened."""
    if not path:
        return False
    if os.path.isfile(path) or not inside and os.path.exists(path):
        select_file(path)
        return True
    while not os.path.isdir(path):
        if os.path.dirname(path) == path or not os.path.dirname(path):
            return False
        path = os.path.dirname(path)
    open_path(path)
    return True
