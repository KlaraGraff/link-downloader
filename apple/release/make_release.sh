#!/usr/bin/env bash
# Prepare or create a DRAFT combined Apple GitHub Release (macOS signed/notarized DMG + iOS unsigned IPA).
# Always passes `--draft` to `gh release create`: releases are reviewed and published by hand.
#
# Usage:
#   apple/release/make_release.sh [--dmg PATH] [--ipa PATH] [--notes-file PATH] [--target REF] [--dry-run]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$ROOT_DIR"

DRY_RUN=0
DMG_PATH=""
IPA_PATH=""
NOTES_FILE=""
TARGET_REF=""
ARCH="${ARCH:-$(uname -m)}"

usage() {
  cat <<'EOF'
Usage: apple/release/make_release.sh [options]

Options:
  --dmg PATH         Path to signed/notarized macOS DMG (default: dist/LinkDownloader-<ver>-mac.<N>-macos-<arch>.dmg)
  --ipa PATH         Path to unsigned iOS sideload IPA (default: ios/Build/LinkDownloader-<ver>-ios.<N>-unsigned.ipa)
  --notes-file PATH  Custom release notes Markdown file (optional; generates default template if omitted)
  --target REF       Optional git commit/branch for tag creation (passed to `gh release create --target`)
  --dry-run          Print resolved metadata, notes preview, and exact `gh` command without calling GitHub
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dmg)
      [[ $# -ge 2 ]] || { echo "Error: --dmg requires a path" >&2; exit 2; }
      DMG_PATH="$2"
      shift 2
      ;;
    --ipa)
      [[ $# -ge 2 ]] || { echo "Error: --ipa requires a path" >&2; exit 2; }
      IPA_PATH="$2"
      shift 2
      ;;
    --notes-file)
      [[ $# -ge 2 ]] || { echo "Error: --notes-file requires a path" >&2; exit 2; }
      NOTES_FILE="$2"
      shift 2
      ;;
    --target)
      [[ $# -ge 2 ]] || { echo "Error: --target requires a git ref" >&2; exit 2; }
      TARGET_REF="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

META_OUT="$(python3 - "$ROOT_DIR/app/__init__.py" "$ROOT_DIR/apple/version.json" <<'PY'
import json, pathlib, re, sys

init_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^APP_VERSION\s*=\s*['\"]([^'\"]+)['\"]", init_text, re.M)
if not m:
    sys.exit("Error: failed to read APP_VERSION from app/__init__.py")
ver = m.group(1)

meta = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
rel = meta.get("apple_release", meta.get("mac_release"))
if rel is None or int(rel) <= 0:
    sys.exit("Error: invalid apple_release in apple/version.json")
repo = str(meta.get("fork_repo") or "KlaraGraff/link-downloader")
print(ver)
print(int(rel))
print(repo)
print(int(meta.get("ios_build", rel)))
PY
)"

VER="$(printf '%s\n' "$META_OUT" | sed -n '1p')"
APPLE_REL="$(printf '%s\n' "$META_OUT" | sed -n '2p')"
IOS_BUILD="$(printf '%s\n' "$META_OUT" | sed -n '4p')"
FORK_REPO="$(printf '%s\n' "$META_OUT" | sed -n '3p')"

TAG="v${VER}-apple.${APPLE_REL}"
EXPECTED_DMG_NAME="LinkDownloader-${VER}-mac.${APPLE_REL}-macos-${ARCH}.dmg"
EXPECTED_IPA_NAME="LinkDownloader-${VER}-ios.${APPLE_REL}-unsigned.ipa"

if [[ -z "$DMG_PATH" ]]; then
  DMG_PATH="$ROOT_DIR/dist/$EXPECTED_DMG_NAME"
fi
if [[ -z "$IPA_PATH" ]]; then
  IPA_PATH="$ROOT_DIR/ios/Build/$EXPECTED_IPA_NAME"
fi

if [[ ! -f "$DMG_PATH" ]]; then
  echo "Error: macOS DMG not found: $DMG_PATH" >&2
  echo "Build and sign/notarize first:" >&2
  echo "  LD_RELEASE_BUILD=1 apple/macos/package.sh" >&2
  echo "  LD_RELEASE_BUILD=1 SIGN_ID='Developer ID Application: ...' apple/macos/sign_and_notarize.sh" >&2
  exit 1
fi
if [[ ! -f "$IPA_PATH" ]]; then
  echo "Error: iOS unsigned IPA not found: $IPA_PATH" >&2
  echo "Build sideload IPA first:" >&2
  echo "  LD_RELEASE_BUILD=1 ios/Scripts/package_sideload.sh" >&2
  exit 1
fi

DMG_BASE="$(basename "$DMG_PATH")"
IPA_BASE="$(basename "$IPA_PATH")"
if [[ "$DMG_BASE" != "$EXPECTED_DMG_NAME" ]]; then
  echo "Error: DMG filename '$DMG_BASE' does not match expected '$EXPECTED_DMG_NAME'." >&2
  exit 1
fi
if [[ "$IPA_BASE" != "$EXPECTED_IPA_NAME" ]]; then
  echo "Error: IPA filename '$IPA_BASE' does not match expected '$EXPECTED_IPA_NAME'." >&2
  exit 1
fi

DMG_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
IPA_SHA="$(shasum -a 256 "$IPA_PATH" | awk '{print $1}')"
DMG_BYTES="$(stat -f%z "$DMG_PATH")"
IPA_BYTES="$(stat -f%z "$IPA_PATH")"

# Non-fatal sanity checks so maintainers catch drift before publishing.
if [[ -f "$ROOT_DIR/ios/project.yml" ]]; then
  PROJ_BUILD="$(sed -n 's/^[[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*"\{0,1\}\([0-9]*\)"\{0,1\}/\1/p' "$ROOT_DIR/ios/project.yml" | head -n 1 || true)"
  if [[ -n "$PROJ_BUILD" && "$PROJ_BUILD" != "$IOS_BUILD" ]]; then
    echo "Warning: ios/project.yml CURRENT_PROJECT_VERSION=$PROJ_BUILD differs from apple/version.json ios_build=$IOS_BUILD" >&2
  fi
fi

EXPECTED_IPA_URL="https://github.com/${FORK_REPO}/releases/download/${TAG}/${EXPECTED_IPA_NAME}"
if [[ -f "$ROOT_DIR/ios/altstore-source.json" ]]; then
  if ! grep -Fq "$EXPECTED_IPA_URL" "$ROOT_DIR/ios/altstore-source.json"; then
    echo "Warning: ios/altstore-source.json does not yet reference $EXPECTED_IPA_URL" >&2
    echo "         Run ios/Scripts/package_sideload.sh or apple/release/update_altstore_source.py and commit before publishing." >&2
  fi
fi

TMP_NOTES=""
cleanup() {
  if [[ -n "$TMP_NOTES" && -f "$TMP_NOTES" ]]; then
    rm -f "$TMP_NOTES"
  fi
}
trap cleanup EXIT

if [[ -n "$NOTES_FILE" ]]; then
  if [[ ! -f "$NOTES_FILE" ]]; then
    echo "Error: notes file not found: $NOTES_FILE" >&2
    exit 1
  fi
  EFFECTIVE_NOTES="$NOTES_FILE"
else
  TMP_NOTES="$(mktemp "${TMPDIR:-/tmp}/apple-release-notes.XXXXXX")"
  cat >"$TMP_NOTES" <<EOF
非官方 Apple 版（macOS + iOS 合并发布，基于 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) ${VER}，GPL-3.0，源代码即本仓库）。

## 更新内容

### 新功能
- [Apple 版] macOS 与 iOS 合并为同一 GitHub Release（\`${TAG}\`）

### 改进
- [Mac 版] （发布前补充本次 macOS 改动）
- [iOS 版] （发布前补充本次 iOS 改动）

### 修复
- （发布前补充本次修复）

## 下载文件

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | \`${DMG_BASE}\` | ${DMG_BYTES} | \`${DMG_SHA}\` |
| iOS 侧载未签名 IPA (iOS 17+) | \`${IPA_BASE}\` | ${IPA_BYTES} | \`${IPA_SHA}\` |

> iOS 侧载用户可通过 AltStore / SideStore 订阅源自动获取更新：\`https://raw.githubusercontent.com/${FORK_REPO}/apple/ios/altstore-source.json\`
EOF
  EFFECTIVE_NOTES="$TMP_NOTES"
fi

GH_CMD=(
  gh release create "$TAG"
  "$DMG_PATH"
  "$IPA_PATH"
  --repo "$FORK_REPO"
  --draft
  --title "$TAG"
  --notes-file "$EFFECTIVE_NOTES"
)
if [[ -n "$TARGET_REF" ]]; then
  GH_CMD+=(--target "$TARGET_REF")
fi

echo "==> Combined Apple Release Plan (DRAFT ONLY)"
echo "    Repository:  $FORK_REPO"
echo "    Tag:         $TAG"
echo "    macOS DMG:   $DMG_PATH ($DMG_BYTES bytes, sha256=$DMG_SHA)"
echo "    iOS IPA:     $IPA_PATH ($IPA_BYTES bytes, sha256=$IPA_SHA)"

if [[ "$DRY_RUN" == "1" ]]; then
  echo ""
  echo "==> Release Notes Preview"
  cat "$EFFECTIVE_NOTES"
  echo ""
  echo "==> Dry-run command (NOT executed):"
  printf '  '
  printf '%q ' "${GH_CMD[@]}"
  printf '\n'
  exit 0
fi

if ! command -v gh >/dev/null 2>&1; then
  echo "Error: GitHub CLI (gh) is not installed." >&2
  exit 1
fi

if gh release view "$TAG" --repo "$FORK_REPO" >/dev/null 2>&1; then
  echo "Error: Release $TAG already exists on $FORK_REPO; refusing to overwrite." >&2
  exit 1
fi

echo "==> Creating DRAFT GitHub Release $TAG on $FORK_REPO ..."
"${GH_CMD[@]}"
echo "==> Draft release created. Review assets and release notes on GitHub, then publish manually."
