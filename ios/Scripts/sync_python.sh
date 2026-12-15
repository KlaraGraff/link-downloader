#!/usr/bin/env bash
set -euo pipefail

# Syncs shared Python core (app/*.py), android_bridge.py, ios_bridge.py, generates _bundled.py,
# installs pure-Python wheels for CPython 3.13, precompiles .pyc bytecode, and optionally copies
# into an Xcode app bundle ($CODESIGNING_FOLDER_PATH/python or --dest <dir>).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"

YTDLP_VERSION="2026.12.12"
YTDLP_EJS_VERSION="0.9.0"
PACKAGES_STAMP="yt-dlp==${YTDLP_VERSION}+yt-dlp-ejs==${YTDLP_EJS_VERSION}+requests+urllib3+idna+charset-normalizer+certifi+segno"

DEST_PYTHON_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dest)
      DEST_PYTHON_DIR="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$DEST_PYTHON_DIR" && -n "${CODESIGNING_FOLDER_PATH:-}" ]]; then
  DEST_PYTHON_DIR="$CODESIGNING_FOLDER_PATH/python"
fi

find_python313() {
  for candidate in \
    "${PYTHON313_BIN:-}" \
    "$(command -v python3.13 2>/dev/null || true)" \
    "$HOME/.local/bin/python3.13" \
    "/opt/homebrew/bin/python3.13" \
    "/usr/local/bin/python3.13"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  if command -v python3 >/dev/null 2>&1; then
    command -v python3
    return 0
  fi
  return 1
}

PYTHON_BIN="$(find_python313)"
if [[ -z "$PYTHON_BIN" ]]; then
  echo "Error: python3.13 / python3 not found in PATH." >&2
  exit 1
fi

STAGE_ROOT="$IOS_DIR/Build/python"
SRC_DIR="$STAGE_ROOT/src"
APP_DST="$SRC_DIR/app"
PACKAGES_DIR="$STAGE_ROOT/app_packages"
STAMP_FILE="$PACKAGES_DIR/.packages-stamp"

mkdir -p "$APP_DST/fonts" "$PACKAGES_DIR"

# 1. Sync shared app/*.py modules (exact manifest from android/app/build.gradle.kts syncPythonCore)
APP_FILES=(
  "__init__.py"
  "core.py"
  "extractors.py"
  "collection.py"
  "bilibili.py"
  "danmaku.py"
  "config.py"
  "explain.py"
  "login_check.py"
  "history.py"
  "details.py"
  "fastdl.py"
  "fastfd.py"
  "fragfix.py"
  "clip.py"
  "bili_lists.py"
  "core_update.py"
  "app_update.py"
  "gdrive.py"
  "cloud_guide.py"
  "secure_store.py"
  "runtime_update.py"
  "page_sniff.py"
  "sniffer.py"
  "browser.py"
  "motion_photo.py"
  "comments.py"
  "comment_page.py"
  "help_guide.py"
  "osutil.py"
  "fonts/VDSans-Regular.ttf"
  "fonts/VDSans-SemiBold.ttf"
  "fonts/VDSerif-Regular.ttf"
  "fonts/VDSerif-SemiBold.ttf"
  "fonts/OFL.txt"
)

for rel in "${APP_FILES[@]}"; do
  src_file="$REPO_ROOT/app/$rel"
  if [[ ! -f "$src_file" ]]; then
    echo "Error: missing shared Python file: $src_file" >&2
    exit 1
  fi
  dst_file="$APP_DST/$rel"
  mkdir -p "$(dirname "$dst_file")"
  rsync -au "$src_file" "$dst_file"
done

# 2. Generate app/_bundled.py
BUNDLED_CONTENT="# 构建时生成，不要手改
YTDLP = '${YTDLP_VERSION}'
YTDLP_EJS = '${YTDLP_EJS_VERSION}'
"
BUNDLED_FILE="$APP_DST/_bundled.py"
if [[ ! -f "$BUNDLED_FILE" ]] || [[ "$(cat "$BUNDLED_FILE")" != "$BUNDLED_CONTENT" ]]; then
  printf '%s' "$BUNDLED_CONTENT" > "$BUNDLED_FILE"
fi

# 3. Sync android_bridge.py and ios_bridge.py
ANDROID_BRIDGE="$REPO_ROOT/android/app/src/main/python/android_bridge.py"
IOS_BRIDGE="$IOS_DIR/LinkDownloader/Python/ios_bridge.py"
if [[ ! -f "$ANDROID_BRIDGE" ]]; then
  echo "Error: missing $ANDROID_BRIDGE" >&2
  exit 1
fi
if [[ ! -f "$IOS_BRIDGE" ]]; then
  echo "Error: missing $IOS_BRIDGE" >&2
  exit 1
fi
rsync -au "$ANDROID_BRIDGE" "$SRC_DIR/android_bridge.py"
rsync -au "$IOS_BRIDGE" "$SRC_DIR/ios_bridge.py"

# 4. Install pure-Python wheels into app_packages (cached with stamp; reuses local coordinator cache if available)
has_required_packages() {
  local dir="$1"
  for mod in yt_dlp yt_dlp_ejs requests urllib3 idna charset_normalizer certifi segno; do
    if [[ ! -d "$dir/$mod" ]]; then
      return 1
    fi
  done
  return 0
}

if [[ ! -f "$STAMP_FILE" ]] || [[ "$(cat "$STAMP_FILE")" != "$PACKAGES_STAMP" ]] || ! has_required_packages "$PACKAGES_DIR"; then
  rm -rf "$PACKAGES_DIR"
  mkdir -p "$PACKAGES_DIR"

  LOCAL_PKG_CANDIDATES=()
  if [[ -n "${PYIOS_APP_PACKAGES_CACHE:-}" ]]; then
    LOCAL_PKG_CANDIDATES+=("$PYIOS_APP_PACKAGES_CACHE")
  fi
  LOCAL_PKG_CANDIDATES+=(
    "/Users/OA/orca/workspaces/link/ios/build/pyios/app_packages_stage"
    "$IOS_DIR/build/pyios/app_packages_stage"
  )

  COPIED_PKGS=0
  for candidate in "${LOCAL_PKG_CANDIDATES[@]}"; do
    if [[ -d "$candidate" ]] && has_required_packages "$candidate"; then
      echo "Copying pure-Python app_packages from local cache: $candidate"
      rsync -a --exclude 'bin' --exclude 'share' --exclude '__pycache__' "$candidate/" "$PACKAGES_DIR/"
      COPIED_PKGS=1
      break
    fi
  done

  if [[ "$COPIED_PKGS" -eq 0 ]]; then
    echo "Installing pure-Python wheels for CPython 3.13 into $PACKAGES_DIR..."
    "$PYTHON_BIN" -m pip install \
      --upgrade \
      --target "$PACKAGES_DIR" \
      --only-binary=:all: \
      --platform any \
      --python-version 3.13 \
      --implementation py \
      "yt-dlp==${YTDLP_VERSION}" \
      "yt-dlp-ejs==${YTDLP_EJS_VERSION}" \
      requests \
      urllib3 \
      idna \
      charset-normalizer \
      certifi \
      segno
    rm -rf "$PACKAGES_DIR/bin" "$PACKAGES_DIR/share"
  fi

  printf '%s\n' "$PACKAGES_STAMP" > "$STAMP_FILE"
fi

# 5. Precompile bytecode (.pyc) when running with Python 3.13
PY_MAJOR_MINOR="$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
if [[ "$PY_MAJOR_MINOR" == "3.13" ]]; then
  echo "Precompiling Python 3.13 bytecode..."
  "$PYTHON_BIN" -m compileall -q -f "$SRC_DIR"
  "$PYTHON_BIN" -m compileall -q -f "$PACKAGES_DIR"
else
  echo "Note: skipping .pyc precompile because $PYTHON_BIN is Python $PY_MAJOR_MINOR (target is 3.13)."
fi

# 6. Copy staged src/ and app_packages/ into target bundle directory if requested
if [[ -n "$DEST_PYTHON_DIR" ]]; then
  echo "Syncing Python src and app_packages -> $DEST_PYTHON_DIR"
  mkdir -p "$DEST_PYTHON_DIR/src" "$DEST_PYTHON_DIR/app_packages"
  rsync -a --delete "$SRC_DIR/" "$DEST_PYTHON_DIR/src/"
  rsync -a --delete --exclude '.packages-stamp' "$PACKAGES_DIR/" "$DEST_PYTHON_DIR/app_packages/"
fi

echo "sync_python.sh completed."
