"""macOS adapter for upstream `app/logsafe.py` (redacts /Users/<user> paths)."""

from __future__ import annotations

import re

_HOME_MAC = re.compile(r'(?<![\w:])/Users/(?!Shared\b)[^/\s:"\'<>|]+')
_installed = False


def install() -> None:
    global _installed
    if _installed:
        return
    from app import logsafe

    orig_redact = logsafe.redact

    def mac_redact(text):
        out = orig_redact(text)
        if out and "/Users/" in out:
            out = _HOME_MAC.sub("~", out)
        return out

    logsafe.redact = mac_redact
    _installed = True
