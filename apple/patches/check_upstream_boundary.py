#!/usr/bin/env python3
"""Upstream boundary gate: verifies only registered upstream files are modified.

Usage:
  python3 apple/patches/check_upstream_boundary.py [--base upstream/main] [--working-tree] [--check-budgets] [--json]
"""

from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
REGISTRY_PATH = SCRIPT_DIR / "patches.json"


def _git(args: list[str], cwd: pathlib.Path = REPO_ROOT) -> str:
    return subprocess.check_output(["git", "-c", "core.quotepath=false", *args], cwd=cwd, text=True)


def _diff_name_status(base_ref: str, working_tree: bool) -> list[tuple[str, str]]:
    cmd = ["diff", "--name-status", "--no-renames", base_ref] if working_tree else [
        "diff", "--name-status", "--no-renames", f"{base_ref}...HEAD"
    ]
    rows: list[tuple[str, str]] = []
    for line in _git(cmd).splitlines():
        if not line.strip():
            continue
        parts = line.split("\t", 1)
        if len(parts) == 2:
            rows.append((parts[0].strip(), parts[1].strip()))
    return rows


def _diff_numstat(base_ref: str, working_tree: bool) -> dict[str, tuple[int, int]]:
    cmd = ["diff", "--numstat", "--no-renames", base_ref] if working_tree else [
        "diff", "--numstat", "--no-renames", f"{base_ref}...HEAD"
    ]
    stats: dict[str, tuple[int, int]] = {}
    for line in _git(cmd).splitlines():
        parts = line.split("\t")
        if len(parts) != 3:
            continue
        add_s, del_s, path = parts
        add = int(add_s) if add_s.isdigit() else 0
        rem = int(del_s) if del_s.isdigit() else 0
        stats[path] = (add, rem)
    return stats


def _is_apple_owned(path: str, registry: dict[str, Any]) -> bool:
    for prefix in registry.get("apple_owned_prefixes", ()):
        if path.startswith(prefix):
            return True
    if path in set(registry.get("apple_owned_files", ())):
        return True
    if path in set(registry.get("pending_mac_moves", ())):
        return True
    return False


def analyze(base_ref: str | None = None, working_tree: bool = False) -> dict[str, Any]:
    registry = json.loads(REGISTRY_PATH.read_text(encoding="utf-8"))
    ref = base_ref or registry.get("base_ref", "upstream/main")

    name_status = _diff_name_status(ref, working_tree)
    numstat = _diff_numstat(ref, working_tree)

    patch_by_file: dict[str, str] = {}
    for patch in registry.get("patches", ()):
        for f in patch.get("files", ()):
            patch_by_file[f] = patch["id"]
    pending_removal = set(registry.get("pending_removal", ()))

    modified_upstream: list[str] = []
    registered_modified: list[str] = []
    pending_modified: list[str] = []
    unregistered_modified: list[str] = []
    unregistered_added: list[str] = []
    apple_added_count = 0

    for status, path in name_status:
        if status == "A":
            if _is_apple_owned(path, registry):
                apple_added_count += 1
            elif path in patch_by_file:
                registered_modified.append(path)        # new file that belongs to a registered patch
            else:
                unregistered_added.append(path)
            continue

        # Modified, Deleted, Type-changed on files present in upstream/main
        modified_upstream.append(path)
        if path in patch_by_file:
            registered_modified.append(path)
        elif path in pending_removal:
            pending_modified.append(path)
        else:
            unregistered_modified.append(path)

    patch_reports: list[dict[str, Any]] = []
    budget_violations: list[dict[str, Any]] = []
    for patch in registry.get("patches", ()):
        pid = patch["id"]
        files = patch.get("files", [])
        added = 0
        deleted = 0
        touched_files: list[str] = []
        for f in files:
            if f in numstat:
                a, d = numstat[f]
                added += a
                deleted += d
                touched_files.append(f)
        changed = added + deleted
        budget = int(patch.get("max_changed_lines", 0))
        over = budget > 0 and changed > budget
        entry = {
            "id": pid,
            "category": patch.get("category", ""),
            "files": touched_files,
            "registered_files": len(files),
            "added": added,
            "deleted": deleted,
            "changed": changed,
            "max_changed_lines": budget,
            "over_budget": over,
        }
        patch_reports.append(entry)
        if over:
            budget_violations.append(entry)

    return {
        "base_ref": ref,
        "working_tree": working_tree,
        "enforce_budgets": bool(registry.get("enforce_budgets", False)),
        "total_modified_upstream": len(modified_upstream),
        "registered_modified_count": len(registered_modified),
        "pending_removal_count": len(pending_modified),
        "unregistered_modified": sorted(unregistered_modified),
        "unregistered_added": sorted(unregistered_added),
        "apple_added_count": apple_added_count,
        "modified_upstream_files": sorted(modified_upstream),
        "pending_removal_files": sorted(pending_modified),
        "patches": patch_reports,
        "budget_violations": budget_violations,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Check upstream modification boundary.")
    ap.add_argument("--base", default=None, help="Git ref to diff against (default from patches.json)")
    ap.add_argument("--working-tree", action="store_true", help="Diff working tree against base instead of base...HEAD")
    ap.add_argument("--check-budgets", action="store_true", help="Fail if any patch exceeds max_changed_lines")
    ap.add_argument("--strict-no-pending", action="store_true", help="Fail if any pending_removal files remain modified")
    ap.add_argument("--json", action="store_true", dest="as_json", help="Output JSON report")
    args = ap.parse_args()

    report = analyze(base_ref=args.base, working_tree=args.working_tree)
    enforce_budgets = args.check_budgets or report["enforce_budgets"]

    if args.as_json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(f"Upstream Boundary Report (base={report['base_ref']}, mode={'working-tree' if args.working_tree else 'HEAD'})")
        print(
            f"  Modified upstream files: {report['total_modified_upstream']} "
            f"(registered={report['registered_modified_count']}, "
            f"pending_removal={report['pending_removal_count']}, "
            f"unregistered={len(report['unregistered_modified'])})"
        )
        print(
            f"  Added files: apple_owned={report['apple_added_count']}, "
            f"unregistered={len(report['unregistered_added'])}"
        )
        print("")
        print(f"  {'Patch':<6} {'Cat':<14} {'Files':<7} {'+Add/-Del':<12} {'Total/Budget':<14} {'Status'}")
        for p in report["patches"]:
            delta = f"+{p['added']}/-{p['deleted']}"
            ratio = f"{p['changed']}/{p['max_changed_lines']}"
            status = "OVER_BUDGET" if p["over_budget"] else "OK"
            print(f"  {p['id']:<6} {p['category']:<14} {len(p['files'])}/{p['registered_files']:<5} {delta:<12} {ratio:<14} {status}")
        if report["unregistered_modified"]:
            print("\nERROR: Unregistered modified upstream files:")
            for f in report["unregistered_modified"]:
                print(f"  - {f}")
        if report["unregistered_added"]:
            print("\nERROR: Unregistered added files outside Apple-owned paths:")
            for f in report["unregistered_added"]:
                print(f"  - {f}")
        if enforce_budgets and report["budget_violations"]:
            print("\nERROR: Patch line budget exceeded:")
            for v in report["budget_violations"]:
                print(f"  - {v['id']}: {v['changed']} > {v['max_changed_lines']}")

    failed = False
    if report["unregistered_modified"] or report["unregistered_added"]:
        failed = True
    if enforce_budgets and report["budget_violations"]:
        failed = True
    if args.strict_no_pending and report["pending_removal_count"] > 0:
        failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
