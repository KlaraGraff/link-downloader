"""The Home page's parse flow: which links wait in line.

One bridge function, `results`, with an `op`. The rules are upstream's (app/pacing.py);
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


_OPS = {"plan": _plan, "turn": _turn, "try_now": _try_now, "moved": _moved, "at_hand": _at_hand}


def run(ab: Any, args: dict[str, Any]) -> Any:
    return _OPS[args["op"]](ab, args)
