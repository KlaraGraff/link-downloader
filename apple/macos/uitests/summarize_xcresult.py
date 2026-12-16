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
    )
    return json.loads(out)


def collect_test_cases(tests_data: dict[str, Any]) -> list[dict[str, str]]:
    cases: list[dict[str, str]] = []

    def walk(nodes: list[dict[str, Any]], suite_prefix: str = "") -> None:
        for node in nodes:
            node_type = node.get("nodeType", "")
            name = str(node.get("name", ""))
            children = node.get("children") or []
            if node_type == "Test Case":
                ident = str(node.get("nodeIdentifier") or (f"{suite_prefix}/{name}" if suite_prefix else name))
                notes: list[str] = []
                for child in children:
                    ctype = child.get("nodeType", "")
                    if ctype in ("Failure Message", "Skip Message"):
                        msg = str(child.get("name") or child.get("details") or "").strip()
                        if msg:
                            notes.append(msg.replace("\n", " "))
                cases.append(
                    {
                        "name": ident,
                        "result": str(node.get("result", "unknown")),
                        "duration": str(node.get("duration", "-")),
                        "notes": "; ".join(notes),
                    }
                )
            else:
                next_prefix = name if node_type == "Test Suite" else suite_prefix
                if children:
                    walk(children, next_prefix)

    walk(tests_data.get("testNodes") or [])
    return cases


def render_markdown(
    summary: dict[str, Any],
    cases: list[dict[str, str]],
    *,
    xcodebuild_outcome: str,
    fail_on_skip: bool,
) -> str:
    result = summary.get("result", "unknown")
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
    env_desc = str(summary.get("environmentDescription") or "").strip()
    if env_desc:
        lines.append(f"- **Environment**: {env_desc}")

    if cases:
        lines.extend(["", "| Test Case | Result | Duration | Notes |", "| --- | --- | --- | --- |"])
        for case in cases:
            note = case["notes"].replace("|", "\\|")
            lines.append(f"| `{case['name']}` | `{case['result']}` | {case['duration']} | {note} |")

    failures = summary.get("testFailures") or []
    if failures:
        lines.extend(["", "#### Failures", ""])
        for item in failures:
            ident = item.get("testIdentifierString") or item.get("testName") or "unknown"
            text = str(item.get("failureText") or "").strip().replace("\n", " ")
            lines.append(f"- `{ident}`: {text}")

    lines.append("")
    return "\n".join(lines)


def evaluate_gate(
    summary: dict[str, Any],
    *,
    xcodebuild_outcome: str,
    fail_on_skip: bool,
) -> list[str]:
    errors: list[str] = []
    total = int(summary.get("totalTestCount", 0))
    failed = int(summary.get("failedTests", 0))
    skipped = int(summary.get("skippedTests", 0))
    result = str(summary.get("result", "unknown"))

    if xcodebuild_outcome and xcodebuild_outcome != "success":
        errors.append(f"xcodebuild step outcome was '{xcodebuild_outcome}'.")
    if total <= 0:
        errors.append("No tests were recorded in the .xcresult bundle.")
    if failed > 0 or result == "Failed":
        errors.append(f"XCUITest reported {failed} failure(s) (result={result}).")
    if fail_on_skip and skipped > 0:
        errors.append(
            f"{skipped} test(s) were skipped (XCTSkip) despite a supported browser "
            "(Edge/Chrome/Brave) being installed on the runner."
        )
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
    parser.add_argument("--xcodebuild-outcome", default="", help="Outcome of the xcodebuild step")
    parser.add_argument("--fail-on-skip", action="store_true", help="Fail if any test reports XCTSkip")
    parser.add_argument("--summary-file", default="", help="Optional Markdown file (e.g. GITHUB_STEP_SUMMARY)")
    args = parser.parse_args()

    xcresult_path = pathlib.Path(args.xcresult)
    if not xcresult_path.exists():
        msg = (
            "### macOS XCUITest Summary (`LinkDownloaderMacUITests`)\n\n"
            f"- **Result**: `Failed` (no `.xcresult` bundle found at `{xcresult_path}`; "
            f"xcodebuild step: `{args.xcodebuild_outcome or 'unknown'}`)\n"
        )
        print(msg)
        _write_summary(args.summary_file, msg)
        return 1

    try:
        summary = _xcresult_json("summary", xcresult_path)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError) as exc:
        msg = f"ERROR: failed to read summary from {xcresult_path}: {exc}\n"
        print(msg, file=sys.stderr)
        _write_summary(args.summary_file, f"### macOS XCUITest Summary\n\n- **Error**: `{exc}`\n")
        return 1

    try:
        tests_data = _xcresult_json("tests", xcresult_path)
        cases = collect_test_cases(tests_data)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        cases = []

    markdown = render_markdown(
        summary,
        cases,
        xcodebuild_outcome=args.xcodebuild_outcome,
        fail_on_skip=args.fail_on_skip,
    )
    print(markdown)
    _write_summary(args.summary_file, markdown)

    errors = evaluate_gate(
        summary,
        xcodebuild_outcome=args.xcodebuild_outcome,
        fail_on_skip=args.fail_on_skip,
    )
    for err in errors:
        print(f"::error::{err}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
