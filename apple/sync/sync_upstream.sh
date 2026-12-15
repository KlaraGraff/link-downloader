#!/usr/bin/env bash
# Automated local upstream sync orchestrator (MODULAR_PLAN.md §5.1, Q6).
#
# Rules:
# - Always runs locally in an isolated temporary git worktree (never mutates the caller's working tree).
# - Runs heavy builds/tests through `mac-ci-turn --build` when available.
# - Auto-opens a Draft PR ONLY when `--open-draft-pr` is enabled (not `--dry-run`), zero conflicts,
#   zero breaking drift, and 100% of test suites pass.
# - NEVER auto-merges into the base branch, and NEVER creates tags or releases.
#
# Usage:
#   apple/sync/sync_upstream.sh --dry-run [--ref upstream/main] [--base HEAD]
#   apple/sync/sync_upstream.sh --watch
#   apple/sync/sync_upstream.sh --tag v2.8.2 [--open-draft-pr]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LAST_SYNCED_JSON="$SCRIPT_DIR/last_synced.json"
REPORTS_DIR="$SCRIPT_DIR/reports"

PY="${PY:-}"
if [[ -z "$PY" ]]; then
  for cand in "$REPO_ROOT/.venv/bin/python" "/Users/OA/Creation/link/.venv/bin/python" "$(command -v python3 2>/dev/null || true)"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
      PY="$cand"
      break
    fi
  done
fi

GO_BIN_DIR="${GO_BIN_DIR:-/Users/OA/Creation/link/.toolchain/go/bin}"
if [[ -d "$GO_BIN_DIR" ]]; then
  export PATH="$GO_BIN_DIR:$PATH"
fi
export GOPATH="${GOPATH:-/Users/OA/Creation/link/.toolchain/gopath}"
export GOPROXY="${GOPROXY:-file:///Users/OA/Creation/.goproxy,https://proxy.golang.org,direct}"

TARGET_TAG=""
TARGET_REF=""
BASE_REF="HEAD"
DRY_RUN=0
WATCH_ONLY=0
OPEN_DRAFT_PR=0
SKIP_IOS=0
SKIP_FETCH=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      TARGET_TAG="$2"
      TARGET_REF="$2"
      shift 2
      ;;
    --ref)
      TARGET_REF="$2"
      shift 2
      ;;
    --base)
      BASE_REF="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      OPEN_DRAFT_PR=0
      shift
      ;;
    --watch)
      WATCH_ONLY=1
      shift
      ;;
    --open-draft-pr)
      OPEN_DRAFT_PR=1
      shift
      ;;
    --skip-ios)
      SKIP_IOS=1
      shift
      ;;
    --skip-fetch)
      SKIP_FETCH=1
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

run_heavy() {
  if command -v mac-ci-turn >/dev/null 2>&1; then
    mac-ci-turn --build "$@"
  else
    "$@"
  fi
}

if [[ "$WATCH_ONLY" == "1" ]]; then
  LAST_TAG="$("$PY" -c "import json; print(json.load(open('$LAST_SYNCED_JSON', encoding='utf-8')).get('upstream_tag', ''))")"
  REMOTE="$("$PY" -c "import json; print(json.load(open('$LAST_SYNCED_JSON', encoding='utf-8')).get('upstream_remote', 'upstream'))")"
  LATEST_TAG="$(git -C "$REPO_ROOT" ls-remote --tags --refs "$REMOTE" 'refs/tags/v*' \
    | awk -F'/' '{print $NF}' \
    | grep -E '^v[0-9]+\.[0-9]+(\.[0-9]+)?$' \
    | sort -V \
    | tail -n 1 || true)"
  echo "watch: last_synced=${LAST_TAG:-<none>} latest_upstream=${LATEST_TAG:-<none>}"
  if [[ -z "$LATEST_TAG" || "$LATEST_TAG" == "$LAST_TAG" ]]; then
    echo "watch: no newer upstream release tag."
    exit 0
  fi
  echo "watch: newer upstream tag detected ($LATEST_TAG); invoking sync_upstream.sh --tag $LATEST_TAG --open-draft-pr"
  exec "$0" --tag "$LATEST_TAG" --open-draft-pr
fi

if [[ -z "$TARGET_REF" ]]; then
  TARGET_REF="upstream/main"
fi
if [[ -z "$TARGET_TAG" ]]; then
  TARGET_TAG="${TARGET_REF##*/}"
fi

OLD_COMMIT="$("$PY" -c "import json; print(json.load(open('$LAST_SYNCED_JSON', encoding='utf-8')).get('upstream_commit', 'upstream/main'))")"
OLD_TAG="$("$PY" -c "import json; print(json.load(open('$LAST_SYNCED_JSON', encoding='utf-8')).get('upstream_tag', 'v2.8.1'))")"

if [[ "$DRY_RUN" == "0" && "$SKIP_FETCH" == "0" ]]; then
  echo "==> Fetching upstream tags and branches..."
  git -C "$REPO_ROOT" fetch upstream --tags
fi

SAFE_TAG="$(printf '%s' "$TARGET_TAG" | tr '/: ' '---')"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/link-sync-${SAFE_TAG}.XXXXXX")"
WT_DIR="$TMP_BASE/worktree"
RESULTS_JSON="$TMP_BASE/results.json"
ANALYSIS_JSON="$TMP_BASE/analysis.json"
REPORT_MD="$REPORTS_DIR/sync-${SAFE_TAG}$([[ "$DRY_RUN" == "1" ]] && echo "-dry-run" || echo "").md"
SYNC_BRANCH="sync/upstream-${SAFE_TAG}"
KEEP_WT=0

cleanup() {
  if [[ "$KEEP_WT" == "0" ]]; then
    if [[ -d "$WT_DIR" ]]; then
      git -C "$REPO_ROOT" worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
      git -C "$REPO_ROOT" branch -D "$SYNC_BRANCH" >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_BASE"
  else
    echo "==> Preserving worktree for manual resolution: $WT_DIR"
  fi
}
trap cleanup EXIT

mkdir -p "$TMP_BASE" "$REPORTS_DIR"
touch "$TMP_BASE/.metadata_never_index"

echo "==> Creating isolated worktree at $WT_DIR (base=$BASE_REF, target=$TARGET_REF)"
if [[ "$DRY_RUN" == "1" ]]; then
  git -C "$REPO_ROOT" worktree add --detach "$WT_DIR" "$BASE_REF" >/dev/null
else
  git -C "$REPO_ROOT" worktree add -B "$SYNC_BRANCH" "$WT_DIR" "$BASE_REF" >/dev/null
fi
git -C "$WT_DIR" config rerere.enabled true

echo "==> Attempting --no-ff --no-commit merge of $TARGET_REF..."
MERGE_CONFLICT=0
set +e
git -C "$WT_DIR" merge --no-ff --no-commit "$TARGET_REF"
MERGE_RC=$?
set -e
if [[ "$MERGE_RC" -ne 0 ]]; then
  MERGE_CONFLICT=1
  echo "==> Merge reported conflicts (exit $MERGE_RC); skipping test execution and generating report."
fi

# Initialize results dict
"$PY" - "$RESULTS_JSON" <<'PY'
import json, pathlib, sys
pathlib.Path(sys.argv[1]).write_text(json.dumps({
    "boundary": "skipped",
    "contracts": "skipped",
    "python_offline": "skipped",
    "app_update": "skipped",
    "mac_tests": "skipped",
    "go_pan": "skipped",
    "ios_bridge": "skipped",
    "ios_sideload": "skipped",
    "ios_testflight": "skipped",
}), encoding="utf-8")
PY

record_result() {
  local key="$1"
  local status="$2"
  "$PY" - "$RESULTS_JSON" "$key" "$status" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d[sys.argv[2]] = sys.argv[3]
p.write_text(json.dumps(d), encoding="utf-8")
PY
}

if [[ "$MERGE_CONFLICT" == "0" ]]; then
  # Symlink local ffmpeg into worktree if present in main repo so ffmpeg tests execute.
  if [[ -x "$REPO_ROOT/ffmpeg/ffmpeg" && -x "$REPO_ROOT/ffmpeg/ffprobe" ]]; then
    mkdir -p "$WT_DIR/ffmpeg"
    ln -sf "$REPO_ROOT/ffmpeg/ffmpeg" "$WT_DIR/ffmpeg/ffmpeg"
    ln -sf "$REPO_ROOT/ffmpeg/ffprobe" "$WT_DIR/ffmpeg/ffprobe"
  fi

  echo "==> [1/7] Checking upstream boundary gate"
  if (cd "$WT_DIR" && "$PY" apple/patches/check_upstream_boundary.py --working-tree --base "$TARGET_REF" --strict-no-pending --check-budgets); then
    record_result boundary pass
  else
    record_result boundary fail
  fi

  echo "==> [2/7] Checking upstream contract tests & compileall"
  if (cd "$WT_DIR" && "$PY" -m compileall -q app android/app/src/main/python tools apple && QT_QPA_PLATFORM=offscreen "$PY" apple/macos/tests/test_upstream_contracts.py); then
    record_result contracts pass
  else
    record_result contracts fail
  fi

  echo "==> [3/7] Running macOS headless unit tests & update tests"
  if (cd "$WT_DIR" && "$PY" apple/macos/tests/test_mac_update.py && \
      "$PY" -m unittest \
        apple.macos.tests.test_mac.Mac.test_ssl_certs \
        apple.macos.tests.test_mac.Mac.test_encrypt \
        apple.macos.tests.test_mac.Mac.test_hotkey \
        apple.macos.tests.test_mac.Mac.test_watchdog \
        apple.macos.tests.test_mac.Mac.test_instance \
        apple.macos.tests.test_mac.Mac.test_stay_awake \
        apple.macos.tests.test_mac.Mac.test_wording \
        apple.macos.tests.test_mac.Mac.test_trash \
        apple.macos.tests.test_mac.Mac.test_danmaku); then
    record_result mac_tests pass
  else
    record_result mac_tests fail
  fi

  echo "==> [4/7] Running iOS bridge unit tests"
  if (cd "$WT_DIR" && "$PY" ios/LinkDownloader/Python/test_ios_bridge.py); then
    record_result ios_bridge pass
  else
    record_result ios_bridge fail
  fi

  if [[ "$DRY_RUN" == "0" ]]; then
    echo "==> [5/7] Running upstream Python offline & app_update tests"
    if (cd "$WT_DIR" && "$PY" tools/test_core_offline.py); then
      record_result python_offline pass
    else
      record_result python_offline fail
    fi
    if (cd "$WT_DIR" && "$PY" tools/test_app_update.py); then
      record_result app_update pass
    else
      record_result app_update fail
    fi

    echo "==> [6/7] Running Go pan engine checks & tests"
    if (cd "$WT_DIR/pan" && test -z "$(gofmt -l .)" && go vet -tags nowebtorrent,purego_utp ./... && go test -tags nowebtorrent,purego_utp ./...); then
      record_result go_pan pass
    else
      record_result go_pan fail
    fi

    if [[ "$SKIP_IOS" == "0" ]]; then
      echo "==> [7/7] Running iOS sideload & testflight XCTests"
      PAN_CHANGED="$(git -C "$WT_DIR" diff --name-only "$OLD_COMMIT...$TARGET_REF" -- pan/ | wc -l | tr -d ' ')"
      REBUILD_PAN_VAL=0
      if [[ "$PAN_CHANGED" != "0" ]]; then
        REBUILD_PAN_VAL=1
      fi
      if run_heavy env REBUILD_PAN="$REBUILD_PAN_VAL" "$WT_DIR/ios/Scripts/build_local.sh" --distribution sideload --skip-archive; then
        record_result ios_sideload pass
      else
        record_result ios_sideload fail
      fi
      if run_heavy env REBUILD_PAN=0 "$WT_DIR/ios/Scripts/build_local.sh" --distribution testflight --skip-archive; then
        record_result ios_testflight pass
      else
        record_result ios_testflight fail
      fi
    fi
  else
    echo "==> Dry-run mode: skipping heavy full offline/Go/Xcode suites (verified fast boundary/contracts/mac/ios_bridge)."
  fi
fi

echo "==> Generating structured sync report: $REPORT_MD"
"$PY" "$SCRIPT_DIR/analyze_sync.py" \
  --repo "$WT_DIR" \
  --old-ref "$OLD_COMMIT" \
  --new-ref "$TARGET_REF" \
  --old-tag "$OLD_TAG" \
  --new-tag "$TARGET_TAG" \
  --results-json "$RESULTS_JSON" \
  --report-out "$REPORT_MD" \
  --json-out "$ANALYSIS_JSON" \
  $([[ "$DRY_RUN" == "1" ]] && echo "--dry-run" || true)

AUTO_PR="$("$PY" -c "import json; print('1' if json.load(open('$ANALYSIS_JSON', encoding='utf-8'))['auto_pr_eligible'] else '0')")"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "==> Dry-run complete. Report written to: $REPORT_MD"
  exit 0
fi

if [[ "$MERGE_CONFLICT" == "1" ]]; then
  KEEP_WT=1
  echo "==> Conflicts detected. Not committing or opening PR. See report: $REPORT_MD"
  exit 1
fi

if [[ "$OPEN_DRAFT_PR" == "1" && "$AUTO_PR" == "1" ]]; then
  NEW_COMMIT="$(git -C "$WT_DIR" rev-parse "$TARGET_REF")"
  "$PY" - "$WT_DIR/apple/sync/last_synced.json" "$NEW_COMMIT" "$TARGET_TAG" <<'PY'
import datetime, json, pathlib, sys
p = pathlib.Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d["upstream_commit"] = sys.argv[2]
d["upstream_tag"] = sys.argv[3]
d["synced_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
p.write_text(json.dumps(d, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY
  git -C "$WT_DIR" add apple/sync/last_synced.json
  git -C "$WT_DIR" commit -m "sync: merge upstream ${TARGET_TAG}"
  git -C "$WT_DIR" push -u origin "$SYNC_BRANCH"
  gh pr create --draft \
    --base apple \
    --head "$SYNC_BRANCH" \
    --title "sync: merge upstream ${TARGET_TAG}" \
    --body-file "$REPORT_MD"
  echo "==> Draft PR created for $SYNC_BRANCH (never auto-merged or released)."
else
  KEEP_WT=1
  echo "==> Auto-PR gate not satisfied (auto_pr_eligible=$AUTO_PR, open_draft_pr=$OPEN_DRAFT_PR). Report: $REPORT_MD"
fi
