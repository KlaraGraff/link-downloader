#!/usr/bin/env python3
"""Analyze an upstream sync merge for conflicts, silent interface drift, and new-feature impact.

Writes a structured Markdown sync report matching MODULAR_PLAN.md §5.1 and an optional JSON summary
evaluating Q6 auto-Draft-PR eligibility (zero conflicts + all suites green; never auto-merge/release).
"""

from __future__ import annotations

import ast
import argparse
import json
import pathlib
import re
import subprocess
import sys
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
PATCHES_JSON = REPO_ROOT / "apple" / "patches" / "patches.json"
MANIFEST_JSON = REPO_ROOT / "apple" / "shared" / "python_core_manifest.json"
LAST_SYNCED_JSON = SCRIPT_DIR / "last_synced.json"

PREPARE_PAN_ANCHORS = (
    "func main() {",
    "flag.Parse()",
    "os.Exit(2)",
    "bufio.NewWriter(os.Stdout)",
    "bufio.NewReaderSize(os.Stdin, 1<<20)",
    '\t"flag"\n',
)


def _git(args: list[str], cwd: pathlib.Path) -> str:
    return subprocess.check_output(["git", "-c", "core.quotepath=false", *args], cwd=cwd, text=True)


def _git_show(ref: str, relpath: str, cwd: pathlib.Path) -> str:
    try:
        return _git(["show", f"{ref}:{relpath}"], cwd=cwd)
    except subprocess.CalledProcessError:
        return ""


def _parse_req_versions(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        m = re.match(r"^([A-Za-z0-9_.-]+)(?:\[[^\]]+\])?==([^\s]+)$", line)
        if m:
            out[m.group(1).lower()] = m.group(2)
    return out


def _func_args(node: ast.FunctionDef) -> list[str]:
    """Parameter names; a trailing "=" marks a parameter with a default."""
    pos = node.args.posonlyargs + node.args.args
    first_default = len(pos) - len(node.args.defaults)
    args = [a.arg + ("=" if i >= first_default else "") for i, a in enumerate(pos)]
    if node.args.vararg:
        args.append("*" + node.args.vararg.arg)
    args.extend(a.arg + ("" if d is None else "=") for a, d in zip(node.args.kwonlyargs, node.args.kw_defaults))
    if node.args.kwarg:
        args.append("**" + node.args.kwarg.arg)
    return args


def _top_level_funcs(source: str, read_module: Any = None) -> dict[str, list[str]]:
    """Public top-level functions and their parameters.

    With `read_module(name) -> source`, also follows re-exports such as `download = _part_download.download`
    (upstream 2.9 split android_bridge.py into bridge_*.py and re-exports the API this way)."""
    if not source.strip():
        return {}
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return {}
    funcs: dict[str, list[str]] = {}
    aliases: dict[str, str] = {}
    sibling_cache: dict[str, dict[str, list[str]]] = {}
    for node in tree.body:
        if isinstance(node, ast.Import):
            for a in node.names:
                aliases[a.asname or a.name] = a.name
        elif isinstance(node, ast.FunctionDef) and not node.name.startswith("_"):
            funcs[node.name] = _func_args(node)
        elif (read_module is not None and isinstance(node, ast.Assign) and len(node.targets) == 1
              and isinstance(node.targets[0], ast.Name) and not node.targets[0].id.startswith("_")
              and isinstance(node.value, ast.Attribute) and isinstance(node.value.value, ast.Name)
              and node.value.value.id in aliases):
            mod = aliases[node.value.value.id]
            if mod not in sibling_cache:
                sibling_cache[mod] = {}
                try:
                    sib_tree = ast.parse(read_module(mod) or "")
                except SyntaxError:
                    sib_tree = ast.Module(body=[], type_ignores=[])
                for sub in sib_tree.body:
                    if isinstance(sub, ast.FunctionDef):
                        sibling_cache[mod][sub.name] = _func_args(sub)
            target = sibling_cache[mod].get(node.value.attr)
            if target is not None:
                funcs[node.targets[0].id] = target
    return funcs


def _check_conflicts(repo: pathlib.Path) -> list[dict[str, Any]]:
    registry = json.loads((repo / "apple" / "patches" / "patches.json").read_text(encoding="utf-8"))
    patch_by_file: dict[str, str] = {}
    for patch in registry.get("patches", ()):
        for f in patch.get("files", ()):
            patch_by_file[f] = patch["id"]

    raw = _git(["diff", "--name-only", "--diff-filter=U"], cwd=repo)
    conflicts: list[dict[str, Any]] = []
    for path in (line.strip() for line in raw.splitlines() if line.strip()):
        full = repo / path
        hunks = 0
        if full.is_file():
            text = full.read_text(encoding="utf-8", errors="replace")
            hunks = sum(1 for line in text.splitlines() if line.startswith("<<<<<<<"))
        conflicts.append(
            {
                "file": path,
                "patch_id": patch_by_file.get(path, "UNREGISTERED"),
                "hunks": hunks,
            }
        )
    return conflicts


def _check_sync_python_manifest(repo: pathlib.Path) -> dict[str, list[str]]:
    manifest = json.loads((repo / "apple" / "shared" / "python_core_manifest.json").read_text(encoding="utf-8"))
    manifest_files = set(manifest.get("app_files") or [])
    gradle_path = repo / "android" / "app" / "build.gradle.kts"
    if not gradle_path.is_file():
        return {"missing_in_manifest": [], "extra_in_manifest": []}
    gtext = gradle_path.read_text(encoding="utf-8")
    m = re.search(r"val\s+syncPythonCore\b.*?include\((.*?)\)", gtext, re.S)
    if not m:
        return {"missing_in_manifest": ["<unable to parse syncPythonCore>"], "extra_in_manifest": []}
    gradle_files = set(re.findall(r'"([^"]+)"', m.group(1)))
    return {
        "missing_in_manifest": sorted(gradle_files - manifest_files),
        "extra_in_manifest": sorted(manifest_files - gradle_files),
    }


def _check_prepare_pan_anchors(repo: pathlib.Path) -> dict[str, Any]:
    main_go = repo / "pan" / "cmd" / "pan-engine" / "main.go"
    if not main_go.is_file():
        return {"matched": 0, "total": len(PREPARE_PAN_ANCHORS), "missing": list(PREPARE_PAN_ANCHORS)}
    text = main_go.read_text(encoding="utf-8")
    missing = [a for a in PREPARE_PAN_ANCHORS if a not in text]
    return {
        "matched": len(PREPARE_PAN_ANCHORS) - len(missing),
        "total": len(PREPARE_PAN_ANCHORS),
        "missing": missing,
    }


def _check_android_bridge_drift(repo: pathlib.Path, old_ref: str, new_ref: str) -> dict[str, Any]:
    base = "android/app/src/main/python"
    rel = f"{base}/android_bridge.py"
    old_funcs = _top_level_funcs(_git_show(old_ref, rel, repo), lambda m: _git_show(old_ref, f"{base}/{m}.py", repo))
    cur_path = repo / rel
    if cur_path.is_file():
        new_src = cur_path.read_text(encoding="utf-8")

        def read_new(m: str) -> str:
            p = repo / base / f"{m}.py"
            return p.read_text(encoding="utf-8") if p.is_file() else ""
    else:
        new_src = _git_show(new_ref, rel, repo)

        def read_new(m: str) -> str:
            return _git_show(new_ref, f"{base}/{m}.py", repo)
    new_funcs = _top_level_funcs(new_src, read_new)

    def names(args: list[str]) -> list[str]:
        return [a.rstrip("=") for a in args]

    def compatible(old: list[str], new: list[str]) -> bool:
        # Old callers keep working when the old parameters stay in place and every new one is optional.
        kept = names(new[: len(old)]) == names(old) and all(n.endswith("=") or not o.endswith("=") for o, n in zip(old, new))
        return kept and all(a.endswith("=") or a.startswith("*") for a in new[len(old):])

    added = sorted(set(new_funcs) - set(old_funcs))
    removed = sorted(set(old_funcs) - set(new_funcs))
    changed = [name for name in sorted(set(old_funcs) & set(new_funcs)) if old_funcs[name] != new_funcs[name]]
    sig_changed = [f"{n}: {old_funcs[n]} -> {new_funcs[n]}" for n in changed if not compatible(old_funcs[n], new_funcs[n])]
    extended = [f"{n}: {old_funcs[n]} -> {new_funcs[n]}" for n in changed if compatible(old_funcs[n], new_funcs[n])]
    return {
        "added": added,
        "removed": removed,
        "signature_changed": sig_changed,
        "signature_extended": extended,
        "breaking": bool(removed or sig_changed),
    }


def _summarize_changes(repo: pathlib.Path, old_ref: str, new_ref: str, target_tag: str) -> dict[str, Any]:
    try:
        files_raw = _git(["diff", "--name-only", f"{old_ref}..{new_ref}"], cwd=repo)
        files = [f for f in files_raw.splitlines() if f.strip()]
    except subprocess.CalledProcessError:
        files = []

    counts = {
        "total": len(files),
        "app": sum(1 for f in files if f.startswith("app/")),
        "pan": sum(1 for f in files if f.startswith("pan/")),
        "android": sum(1 for f in files if f.startswith("android/")),
        "other": sum(1 for f in files if not f.startswith(("app/", "pan/", "android/"))),
    }

    old_reqs = _parse_req_versions(_git_show(old_ref, "requirements.txt", repo))
    req_path = repo / "requirements.txt"
    new_reqs = _parse_req_versions(req_path.read_text(encoding="utf-8")) if req_path.is_file() else {}
    req_changes = {}
    for k in sorted(set(old_reqs) | set(new_reqs)):
        if old_reqs.get(k) != new_reqs.get(k):
            req_changes[k] = {"from": old_reqs.get(k, ""), "to": new_reqs.get(k, "")}

    # Try release notes matching tag version
    ver = target_tag.lstrip("vV")
    notes_file = repo / "发布说明" / f"{ver}.md"
    feature_items: list[dict[str, str]] = []
    if notes_file.is_file():
        for line in notes_file.read_text(encoding="utf-8").splitlines():
            m = re.match(r"^\s*[-*]\s+(.+)$", line)
            if not m:
                continue
            item = m.group(1).strip()
            low = item.lower()
            if any(k in low for k in ("windows", "安装程序", "setup.exe", "托盘")):
                mac_imp, ios_imp = "通常无需/已适配", "仅桌面端"
            elif any(k in low for k in ("安卓", "android", "apk")):
                mac_imp, ios_imp = "仅移动端", "评估同步至 SwiftUI"
            else:
                mac_imp, ios_imp = "自动继承（PySide6 共用核心）", "后端自动继承，评估是否补 SwiftUI"
            feature_items.append({"item": item, "macos": mac_imp, "ios": ios_imp})

    return {
        "counts": counts,
        "old_reqs": old_reqs,
        "new_reqs": new_reqs,
        "req_changes": req_changes,
        "feature_items": feature_items[:30],
    }


def render_markdown(analysis: dict[str, Any]) -> str:
    old_tag = analysis["old_tag"]
    new_tag = analysis["new_tag"]
    conflicts = analysis["conflicts"]
    drift = analysis["android_bridge_drift"]
    manifest = analysis["sync_python_manifest"]
    anchors = analysis["prepare_pan_anchors"]
    changes = analysis["changes"]
    results = analysis["test_results"]

    merge_status = "✅ 无冲突" if not conflicts else f"⚠️ 冲突 {len(conflicts)} 处"
    pr_status = (
        "✅ 满足自动开 Draft PR 条件（仅 Draft，不自动合入/不发版）"
        if analysis["auto_pr_eligible"]
        else "⏸️ 暂停（需人工介入，不自动开 PR）"
    )
    if analysis["dry_run"]:
        pr_status = f"[DRY-RUN] {pr_status}"

    def badge(name: str) -> str:
        val = results.get(name, "skipped")
        if val == "pass":
            return "✅"
        if val == "fail":
            return "❌"
        return "⏭️"

    matrix = (
        f"Boundary {badge('boundary')} | Contracts {badge('contracts')} | "
        f"Python Offline {badge('python_offline')} | App Update {badge('app_update')} | "
        f"Mac Tests {badge('mac_tests')} | Go pan {badge('go_pan')} | "
        f"iOS Bridge {badge('ios_bridge')} | iOS sideload {badge('ios_sideload')} | "
        f"iOS testflight {badge('ios_testflight')}"
    )

    old_yt = changes["old_reqs"].get("yt-dlp", "?")
    new_yt = changes["new_reqs"].get("yt-dlp", old_yt)
    old_ejs = changes["old_reqs"].get("yt-dlp-ejs", "?")
    new_ejs = changes["new_reqs"].get("yt-dlp-ejs", old_ejs)

    lines = [
        f"# 上游同步报告：{old_tag} → {new_tag}",
        "",
        "## 1. 结论与门禁",
        f"- 合并状态：{merge_status}",
        f"- 自动开 PR 判定：{pr_status}",
        f"- 验证矩阵：{matrix}",
        f"- 变更范围：`{analysis['old_ref']}` → `{analysis['new_ref']}`（dry_run={analysis['dry_run']}）",
        "",
        "## 2. 上游变更概览",
        (
            f"- 修改文件：{changes['counts']['total']} 个"
            f"（`app/` {changes['counts']['app']}, `pan/` {changes['counts']['pan']}, "
            f"`android/` {changes['counts']['android']}, 其余 {changes['counts']['other']}）"
        ),
        f"- 解析内核版本：`yt-dlp` {old_yt} → {new_yt} | `yt-dlp-ejs` {old_ejs} → {new_ejs}",
    ]
    if changes["req_changes"]:
        lines.append("- `requirements.txt` 依赖变化：" + ", ".join(
            f"`{k}` ({v['from'] or 'new'} → {v['to'] or 'removed'})"
            for k, v in changes["req_changes"].items()
        ))
    else:
        lines.append("- `requirements.txt` 依赖变化：无")

    if changes["feature_items"]:
        lines.extend(["", "| 上游变更条目 | macOS 影响 | iOS 影响 |", "| --- | --- | --- |"])
        for fi in changes["feature_items"]:
            lines.append(f"| {fi['item']} | {fi['macos']} | {fi['ios']} |")

    lines.extend(["", "## 3. 冲突与隐性漂移清单"])
    if conflicts:
        lines.append("- 直接冲突：")
        for c in conflicts:
            lines.append(f"  - `{c['file']}`（补丁 `{c['patch_id']}`，冲突块 {c['hunks']} 处）")
    else:
        lines.append("- 直接冲突：0 处")

    lines.append(
        f"- `android_bridge.py` 漂移：新增 {len(drift['added'])} 个，移除 {len(drift['removed'])} 个，"
        f"签名变化 {len(drift['signature_changed'])} 个"
    )
    if drift["added"]:
        lines.append("  - 新增：" + ", ".join(f"`{x}`" for x in drift["added"]))
    if drift["removed"]:
        lines.append("  - 移除：" + ", ".join(f"`{x}`" for x in drift["removed"]))
    if drift["signature_changed"]:
        lines.append("  - 签名变更：" + "; ".join(f"`{x}`" for x in drift["signature_changed"]))
    if drift.get("signature_extended"):
        lines.append("  - 只加了可选参数（兼容）：" + "; ".join(f"`{x}`" for x in drift["signature_extended"]))

    lines.append(
        f"- `syncPythonCore` 清单比对：缺失 {len(manifest['missing_in_manifest'])} 项，"
        f"多余 {len(manifest['extra_in_manifest'])} 项"
    )
    if manifest["missing_in_manifest"]:
        lines.append("  - 缺失：" + ", ".join(f"`{x}`" for x in manifest["missing_in_manifest"]))
    if manifest["extra_in_manifest"]:
        lines.append("  - 多余：" + ", ".join(f"`{x}`" for x in manifest["extra_in_manifest"]))

    anchor_ok = "✅" if anchors["matched"] == anchors["total"] else "❌"
    lines.append(f"- `prepare_pan.py` 锚点检查：{anchor_ok} {anchors['matched']}/{anchors['total']} 命中")
    if anchors["missing"]:
        lines.append("  - 缺失锚点：" + ", ".join(repr(a) for a in anchors["missing"]))

    if analysis["blockers"]:
        lines.extend(["", "## 4. 阻断自动建 PR 的原因"])
        for b in analysis["blockers"]:
            lines.append(f"- {b}")

    return "\n".join(lines) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser(description="Analyze upstream merge state and generate report.")
    ap.add_argument("--repo", default=str(REPO_ROOT), help="Path to git worktree to analyze")
    ap.add_argument("--old-ref", default="upstream/main", help="Previous synced upstream ref")
    ap.add_argument("--new-ref", default="upstream/main", help="Target upstream ref being merged")
    ap.add_argument("--old-tag", default="", help="Previous synced upstream tag")
    ap.add_argument("--new-tag", default="", help="Target upstream tag")
    ap.add_argument("--results-json", default="", help="Optional JSON file mapping suite name -> pass/fail/skipped")
    ap.add_argument("--report-out", default="", help="Path to write Markdown report")
    ap.add_argument("--json-out", default="", help="Path to write JSON analysis")
    ap.add_argument("--dry-run", action="store_true", help="Mark report as dry-run")
    args = ap.parse_args()

    repo = pathlib.Path(args.repo).resolve()
    last_meta = {}
    last_path = repo / "apple" / "sync" / "last_synced.json"
    if last_path.is_file():
        last_meta = json.loads(last_path.read_text(encoding="utf-8"))

    old_tag = args.old_tag or str(last_meta.get("upstream_tag") or args.old_ref)
    new_tag = args.new_tag or args.new_ref

    test_results: dict[str, str] = {}
    if args.results_json and pathlib.Path(args.results_json).is_file():
        test_results = json.loads(pathlib.Path(args.results_json).read_text(encoding="utf-8"))

    conflicts = _check_conflicts(repo)
    drift = _check_android_bridge_drift(repo, args.old_ref, args.new_ref)
    manifest = _check_sync_python_manifest(repo)
    anchors = _check_prepare_pan_anchors(repo)
    changes = _summarize_changes(repo, args.old_ref, args.new_ref, new_tag)

    blockers: list[str] = []
    if conflicts:
        blockers.append(f"存在 {len(conflicts)} 个合并冲突")
    if drift["breaking"]:
        blockers.append("android_bridge.py 存在破坏性移除或签名变更")
    if manifest["missing_in_manifest"] or manifest["extra_in_manifest"]:
        blockers.append("python_core_manifest.json 与 android/app/build.gradle.kts syncPythonCore 不一致")
    if anchors["matched"] != anchors["total"]:
        blockers.append(f"prepare_pan.py 锚点仅命中 {anchors['matched']}/{anchors['total']}")

    required_suites = (
        "boundary",
        "contracts",
        "python_offline",
        "app_update",
        "mac_tests",
        "go_pan",
        "ios_bridge",
        "ios_sideload",
        "ios_testflight",
    )
    for suite in required_suites:
        st = test_results.get(suite)
        if st != "pass":
            blockers.append(f"测试套件 {suite} 状态为 {st or '未运行'}")

    analysis = {
        "old_ref": args.old_ref,
        "new_ref": args.new_ref,
        "old_tag": old_tag,
        "new_tag": new_tag,
        "dry_run": args.dry_run,
        "conflicts": conflicts,
        "android_bridge_drift": drift,
        "sync_python_manifest": manifest,
        "prepare_pan_anchors": anchors,
        "changes": changes,
        "test_results": test_results,
        "blockers": blockers,
        "auto_pr_eligible": len(blockers) == 0,
    }

    md = render_markdown(analysis)
    if args.report_out:
        out_p = pathlib.Path(args.report_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(md, encoding="utf-8")
    else:
        print(md)

    if args.json_out:
        json_p = pathlib.Path(args.json_out)
        json_p.parent.mkdir(parents=True, exist_ok=True)
        json_p.write_text(json.dumps(analysis, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    return 0


if __name__ == "__main__":
    sys.exit(main())
