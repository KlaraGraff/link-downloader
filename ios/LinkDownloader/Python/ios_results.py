"""The Home page's parse flow: which links wait in line, and the human check of a site.

One bridge function, `results`, with an `op`. The rules are upstream's (app/pacing.py, app/human_check.py);
which card waits or stops is decided in Swift (ParseLines.swift, ParseStops.swift)."""

from __future__ import annotations

import json
from typing import Any


def _plan(ab: Any, a: dict[str, Any]) -> Any:
    return {"places": json.loads(ab.plan_batch(json.dumps(a["urls"]), json.dumps(a.get("reuse") or [])))}


def _turn(ab: Any, a: dict[str, Any]) -> Any:
    return {"wait": ab.turn(a["url"], a["site"], int(a["many"]), int(a["busy"]))}


def _try_now(ab: Any, a: dict[str, Any]) -> Any:
    ab.try_now(json.dumps(a["urls"]), json.dumps(a.get("resuming") or []))


def _moved(ab: Any, _a: dict[str, Any]) -> Any:
    ab.moved()


def _at_hand(ab: Any, a: dict[str, Any]) -> Any:
    return {"urls": json.loads(ab.at_hand(json.dumps(a["urls"])))}


def _verify_start(ab: Any, a: dict[str, Any]) -> Any:
    return json.loads(ab.verify_start(a["site"], a["url"], a.get("page") or ""))


def _verified(ab: Any, a: dict[str, Any]) -> Any:
    return json.loads(ab.verified(a["site"], json.dumps(a["cookies"]), a["page"]))


_OPS = {"plan": _plan, "turn": _turn, "try_now": _try_now, "moved": _moved, "at_hand": _at_hand,
        "verify_start": _verify_start, "verified": _verified}


def run(ab: Any, args: dict[str, Any]) -> Any:
    return _OPS[args["op"]](ab, args)
