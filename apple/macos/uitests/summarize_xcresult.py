#!/usr/bin/env python3
"""Summarize a macOS XCUITest .xcresult bundle and enforce pass / no-skip gates."""

from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys
from typing import Any


def _xcresult_json(subcommand: str, xcresult_path: pathlib.Path) -> dict[str, Any]:
    out = subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", subcommand, "--path", str(xcresult_path)],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    return json.loads(out)


def _result(summary: dict[str, Any]) -> str:
    result = summary.get("result")
    return result if result in ("Passed", "Failed", "Succeeded", "Skipped") else "unknown"


def render_markdown(
    summary: dict[str, Any],
    *,
    xcodebuild_outcome: str,
    fail_on_skip: bool,
) -> str:
    result = _result(summary)
    total = int(summary.get("totalTestCount", 0))
    passed = int(summary.get("passedTests", 0))
    failed = int(summary.get("failedTests", 0))
    skipped = int(summary.get("skippedTests", 0))
    expected_failures = int(summary.get("expectedFailures", 0))

    lines = [
        "### macOS XCUITest Summary (`LinkDownloaderMacUITests`)",
        "",
        f"- **Result**: `{result}` (xcodebuild step: `{xcodebuild_outcome or 'unknown'}`)",
        f"- **Counts**: total `{total}` | passed `{passed}` | failed `{failed}` | skipped `{skipped}` | expected failures `{expected_failures}`",
        f"- **Browser skip gate**: `{'strict (fail on skip)' if fail_on_skip else 'relaxed (no supported browser detected)'}`",
    ]
    lines.append("")
    return "\n".join(lines)


def _only_cookie_skipped(tests: dict[str, Any]) -> bool:
    # Use identifiers only for the gate. Never publish the test tree or skip messages.
    pending = list(tests.get("testNodes") or [])
    skipped = []
    while pending:
        node = pending.pop()
        pending.extend(node.get("children") or [])
        if node.get("nodeType") == "Test Case" and node.get("result") == "Skipped":
            skipped.append(str(node.get("nodeIdentifier", "")).removesuffix("()"))
    return skipped == ["MenuBarCloseTests/testCookieLoginWindow"]


def evaluate_gate(
    summary: dict[str, Any],
    *,
    xcodebuild_outcome: str,
    fail_on_skip: bool,
    tests: dict[str, Any] | None = None,
) -> list[str]:
    errors: list[str] = []
    total = int(summary.get("totalTestCount", 0))
    failed = int(summary.get("failedTests", 0))
    skipped = int(summary.get("skippedTests", 0))
    result = _result(summary)

    if xcodebuild_outcome and xcodebuild_outcome != "success":
        errors.append(f"xcodebuild step outcome was '{xcodebuild_outcome}'.")
    if total <= 0:
        errors.append("No tests were recorded in the .xcresult bundle.")
    elif int(summary.get("passedTests", 0)) <= 0:
        errors.append("No XCUITest passed.")
    if failed > 0 or result == "Failed":
        errors.append(f"XCUITest reported {failed} failure(s) (result={result}).")
    if fail_on_skip and skipped > 0:
        errors.append(
            f"{skipped} test(s) were skipped (XCTSkip) despite a supported browser "
            "(Edge/Chrome/Brave) being installed on the runner."
        )
    elif skipped and (skipped != 1 or not _only_cookie_skipped(tests or {})):
        errors.append("Only the cookie login test may skip without a supported browser.")
    return errors


def _write_summary(summary_file: str | None, markdown: str) -> None:
    if not summary_file:
        return
    with open(summary_file, "a", encoding="utf-8") as fh:
        fh.write(markdown)
        if not markdown.endswith("\n"):
            fh.write("\n")


def main() -> int:
    parser = argparse.ArgumentParser(description="Summarize .xcresult and enforce XCUITest pass/no-skip gate.")
    parser.add_argument("--xcresult", required=True, help="Path to the .xcresult bundle")
    parser.add_argument("--xcodebuild-outcome", default="", choices=("", "success", "failure", "cancelled", "skipped"), help="Outcome of the xcodebuild step")
    parser.add_argument("--fail-on-skip", action="store_true", help="Fail if any test reports XCTSkip")
    parser.add_argument("--summary-file", default="", help="Optional Markdown file (e.g. GITHUB_STEP_SUMMARY)")
    args = parser.parse_args()

    xcresult_path = pathlib.Path(args.xcresult)
    if not xcresult_path.exists():
        msg = (
            "### macOS XCUITest Summary (`LinkDownloaderMacUITests`)\n\n"
            f"- **Result**: `Failed` (no `.xcresult` bundle found; "
            f"xcodebuild step: `{args.xcodebuild_outcome or 'unknown'}`)\n"
        )
        print(msg)
        _write_summary(args.summary_file, msg)
        return 1

    try:
        summary = _xcresult_json("summary", xcresult_path)
        tests = None
        if not args.fail_on_skip and summary.get("skippedTests") == 1:
            tests = _xcresult_json("tests", xcresult_path)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        msg = "### macOS XCUITest Summary\n\nFailed to read the result bundle.\n"
        print(msg, file=sys.stderr)
        _write_summary(args.summary_file, msg)
        return 1

    markdown = render_markdown(
        summary,
        xcodebuild_outcome=args.xcodebuild_outcome,
        fail_on_skip=args.fail_on_skip,
    )
    print(markdown)
    _write_summary(args.summary_file, markdown)

    errors = evaluate_gate(
        summary,
        tests=tests,
        xcodebuild_outcome=args.xcodebuild_outcome,
        fail_on_skip=args.fail_on_skip,
    )
    for err in errors:
        print(f"::error::{err}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
