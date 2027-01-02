#!/usr/bin/env bash
set -euo pipefail

# Syncs shared Python core (app/*.py, app/core/*.py), the Android bridge modules
# (android/app/src/main/python/*.py), ios_bridge.py, generates _bundled.py,
# installs pure-Python wheels for CPython 3.13, precompiles .pyc bytecode, and optionally copies
# into an Xcode app bundle ($CODESIGNING_FOLDER_PATH/python or --dest <dir>).

unset CDPATH
if [[ -L "${BASH_SOURCE[0]}" ]]; then
  echo "Error: refusing symlinked staging script" >&2
  exit 1
fi
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"

MANIFEST_PATH="$REPO_ROOT/apple/shared/python_core_manifest.json"
REQ_FILE="$REPO_ROOT/requirements.txt"
GRADLE_FILE="$REPO_ROOT/android/app/build.gradle.kts"

if [[ ! -f "$MANIFEST_PATH" ]]; then
  echo "Error: missing manifest: $MANIFEST_PATH" >&2
  exit 1
fi
if [[ ! -f "$REQ_FILE" ]]; then
  echo "Error: missing requirements.txt: $REQ_FILE" >&2
  exit 1
fi

read_versions() {
  python3 - "$REQ_FILE" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m_yt = re.search(r"^\s*yt-dlp(?:\[[^\]]+\])?==([0-9A-Za-z._-]+)", text, re.M)
m_ejs = re.search(r"^\s*yt-dlp-ejs==([0-9A-Za-z._-]+)", text, re.M)
if not m_yt or not m_ejs:
    sys.exit("Error: failed to parse yt-dlp / yt-dlp-ejs versions from requirements.txt")
print(m_yt.group(1))
print(m_ejs.group(1))
PY
}

VERSIONS_OUT="$(read_versions)"
YTDLP_VERSION="$(printf '%s\n' "$VERSIONS_OUT" | sed -n '1p')"
YTDLP_EJS_VERSION="$(printf '%s\n' "$VERSIONS_OUT" | sed -n '2p')"
# Writes song names and lyrics into audio files (app/song_tags.py); same version as Android.
MUTAGEN_VERSION="$(sed -nE 's/.*install\("mutagen==([0-9.]+)"\).*/\1/p' "$GRADLE_FILE")"
if [[ -z "$MUTAGEN_VERSION" ]]; then
  echo "Error: failed to parse the mutagen version from $GRADLE_FILE" >&2
  exit 1
fi
PACKAGES_STAMP="yt-dlp==${YTDLP_VERSION}+yt-dlp-ejs==${YTDLP_EJS_VERSION}+requests+urllib3+idna+charset-normalizer+certifi+segno+mutagen==${MUTAGEN_VERSION}"

DEST_PYTHON_DIR=""
SOURCES_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sources-only)
      # Stage src/ (steps 1-3) and stop: used by test_ios_bridge.py to import the bundle layout on the host.
      SOURCES_ONLY=1
      shift
      ;;
    --dest)
      DEST_PYTHON_DIR="${2:?Error: --dest requires a nonempty bundle path}"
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

STAGE_ROOT="${SYNC_PYTHON_STAGE_ROOT:-$IOS_DIR/Build/python}"
SRC_DIR="$STAGE_ROOT/src"
APP_DST="$SRC_DIR/app"
PACKAGES_DIR="$STAGE_ROOT/app_packages"
STAMP_FILE="$PACKAGES_DIR/.packages-stamp"

# Start src/ from scratch so files upstream deleted or moved (e.g. app/core.py -> app/core/) are not bundled.
# Check both trees before any mutation, including during --sources-only.
validate_paths() {
  python3 -I -B - "$IOS_DIR" "$STAGE_ROOT" "$DEST_PYTHON_DIR" <<'PY'
import os
import plistlib
import pwd
import re
import stat
import sys
from pathlib import Path

ios = Path(sys.argv[1])
build = ios / "Build"
stage = build / "python"
dest = sys.argv[3]
owned_roots = [build]


def refuse(path):
    sys.exit(f"Error: refusing unsafe Python staging path {path!s}. "
             "Use ios/Build/python and a LinkDownloader Xcode build product without symlinks.")


def check(path, *, directory=True):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if directory:
        if not stat.S_ISDIR(info.st_mode):
            refuse(path)
    elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        refuse(path)
    if info.st_uid != os.getuid() and any(
        path == root or root in path.parents for root in owned_roots
    ):
        refuse(path)


def check_tree(root):
    check(root)
    if root.exists():
        for child in root.iterdir():
            if stat.S_ISDIR(child.lstat().st_mode):
                check_tree(child)
            else:
                check(child, directory=False)


if ios.name != "ios" or str(stage) != sys.argv[2]:
    refuse(sys.argv[2])
check(build)
check(build / ".metadata_never_index", directory=False)
check_tree(stage)
if dest:
    roots = [build / "DerivedData", build / "DerivedData-TestFlight"]
    # For ordinary Xcode builds verify the project recorded by Xcode itself.
    standard = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library/Developer/Xcode/DerivedData"
    if dest.startswith(str(standard) + "/"):
        name = dest[len(str(standard)) + 1:].split("/")[0]
        if not re.fullmatch(r"LinkDownloader-[a-z]{28}", name):
            refuse(dest)
        root = standard / name
        owned_roots.append(root)
        for parent in reversed(root.parents):
            check(parent)
        check(root)
        info = root / "info.plist"
        check(info, directory=False)
        try:
            with info.open("rb") as stream:
                workspace = plistlib.load(stream)["WorkspacePath"]
        except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException):
            refuse(info)
        project = ios / "LinkDownloader.xcodeproj"
        if workspace not in (str(project), str(project / "project.xcworkspace")):
            refuse(info)
        roots.append(root)

    allowed = set()
    for root in roots:
        products = root / "Build/Products"
        for config in ("Debug", "Release", "DebugTestFlight", "ReleaseTestFlight"):
            for platform in ("iphoneos", "iphonesimulator"):
                allowed.add(products / f"{config}-{platform}")
        archives = root / "Build/Intermediates.noindex/ArchiveIntermediates"
        for scheme in ("LinkDownloader", "LinkDownloader-TestFlight"):
            allowed.add(archives / scheme / "InstallationBuildProductsLocation/Applications")
    if dest not in {str(p / "LinkDownloader.app/python") for p in allowed}:
        refuse(dest)
    for parent in reversed(Path(dest).parents):
        check(parent)
    check_tree(Path(dest))
PY
}
validate_paths
rm -rf "$SRC_DIR"
mkdir -p "$IOS_DIR/Build" "$APP_DST/fonts" "$PACKAGES_DIR"
touch "$IOS_DIR/Build/.metadata_never_index"

# 1. Verify manifest matches android/app/build.gradle.kts syncPythonCore and sync app/*.py
APP_FILES_RAW="$(python3 - "$MANIFEST_PATH" "$GRADLE_FILE" "$REPO_ROOT/app" <<'PY'
import json, pathlib, re, sys

manifest = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
app_files = list(manifest.get("app_files") or [])
gradle_path = pathlib.Path(sys.argv[2])
if gradle_path.is_file():
    gtext = gradle_path.read_text(encoding="utf-8")
    m = re.search(r"val\s+syncPythonCore\b.*?include\((.*?)\)", gtext, re.S)
    if not m:
        sys.exit(f"Error: could not parse syncPythonCore include(...) in {gradle_path}")
    gradle_files = re.findall(r'"([^"]+)"', m.group(1))
    missing_in_manifest = sorted(set(gradle_files) - set(app_files))
    extra_in_manifest = sorted(set(app_files) - set(gradle_files))
    if missing_in_manifest or extra_in_manifest:
        sys.exit(
            "Error: python_core_manifest.json out of sync with android/app/build.gradle.kts syncPythonCore:\n"
            f"  missing_in_manifest={missing_in_manifest}\n"
            f"  extra_in_manifest={extra_in_manifest}"
        )
app_root = pathlib.Path(sys.argv[3])
for rel in app_files:
    if any(ch in rel for ch in "*?["):
        matches = sorted(p.relative_to(app_root).as_posix() for p in app_root.glob(rel) if p.is_file())
        if not matches:
            sys.exit(f"Error: manifest pattern matched no files under app/: {rel}")
        for m in matches:
            print(m)
    else:
        print(rel)
PY
)"

APP_FILES=()
while IFS= read -r rel; do
  [[ -n "$rel" ]] && APP_FILES+=("$rel")
done <<< "$APP_FILES_RAW"

for rel in "${APP_FILES[@]}"; do
  src_file="$REPO_ROOT/app/$rel"
  if [[ ! -f "$src_file" ]]; then
    echo "Error: missing shared Python file: $src_file" >&2
    exit 1
  fi
  dst_file="$APP_DST/$rel"
  mkdir -p "$(dirname "$dst_file")"
  rsync -rtu "$src_file" "$dst_file"
done

# 1b. Sync apple/shared modules declared in python_core_manifest.json
APPLE_SHARED_RAW="$(python3 - "$MANIFEST_PATH" <<'PY'
import json, pathlib, sys
manifest = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
for rel in manifest.get("apple_shared_files") or []:
    print(rel)
PY
)"
while IFS= read -r rel; do
  [[ -z "$rel" ]] && continue
  src_file="$REPO_ROOT/$rel"
  if [[ ! -f "$src_file" ]]; then
    echo "Error: missing Apple shared Python file: $src_file" >&2
    exit 1
  fi
  dst_file="$SRC_DIR/$rel"
  mkdir -p "$(dirname "$dst_file")"
  rsync -rtu "$src_file" "$dst_file"
done <<< "$APPLE_SHARED_RAW"

# 2. Generate app/_bundled.py
BUNDLED_CONTENT="# 构建时生成，不要手改
YTDLP = '${YTDLP_VERSION}'
YTDLP_EJS = '${YTDLP_EJS_VERSION}'
"
BUNDLED_FILE="$APP_DST/_bundled.py"
if [[ ! -f "$BUNDLED_FILE" ]] || [[ "$(cat "$BUNDLED_FILE")" != "$BUNDLED_CONTENT" ]]; then
  printf '%s' "$BUNDLED_CONTENT" > "$BUNDLED_FILE"
fi

# 3. Sync the Android bridge modules (android_bridge.py imports parse_results, bridge_*.py, ...),
#    ios_bridge.py, and ios_help.py
BRIDGE_DIR="$REPO_ROOT/android/app/src/main/python"
ANDROID_BRIDGE="$BRIDGE_DIR/android_bridge.py"
IOS_BRIDGE="$IOS_DIR/LinkDownloader/Python/ios_bridge.py"
IOS_HELP="$IOS_DIR/LinkDownloader/Python/ios_help.py"
if [[ ! -f "$ANDROID_BRIDGE" ]]; then
  echo "Error: missing $ANDROID_BRIDGE" >&2
  exit 1
fi
if [[ ! -f "$IOS_BRIDGE" ]]; then
  echo "Error: missing $IOS_BRIDGE" >&2
  exit 1
fi
if [[ ! -f "$IOS_HELP" ]]; then
  echo "Error: missing $IOS_HELP" >&2
  exit 1
fi
for src_file in "$BRIDGE_DIR"/*.py; do
  rsync -rtu "$src_file" "$SRC_DIR/$(basename "$src_file")"
done
rsync -rtu "$IOS_BRIDGE" "$SRC_DIR/ios_bridge.py"
rsync -rtu "$IOS_HELP" "$SRC_DIR/ios_help.py"

if [[ "$SOURCES_ONLY" -eq 1 ]]; then
  echo "sync_python.sh: staged sources only -> $SRC_DIR"
  exit 0
fi

# 4. Install pure-Python wheels into app_packages (cached with stamp; reuses local coordinator cache if available)
has_required_packages() {
  local dir="$1"
  for mod in yt_dlp yt_dlp_ejs requests urllib3 idna charset_normalizer certifi segno mutagen; do
    if [[ ! -d "$dir/$mod" ]]; then
      return 1
    fi
  done
  return 0
}

if [[ ! -f "$STAMP_FILE" ]] || [[ "$(cat "$STAMP_FILE")" != "$PACKAGES_STAMP" ]] || ! has_required_packages "$PACKAGES_DIR"; then
  validate_paths
  rm -rf "$PACKAGES_DIR"
  mkdir -p "$PACKAGES_DIR"

  LOCAL_PKG_CANDIDATES=()
  if [[ -n "${PYIOS_APP_PACKAGES_CACHE:-}" ]]; then
    LOCAL_PKG_CANDIDATES+=("$PYIOS_APP_PACKAGES_CACHE")
  fi
  LOCAL_PKG_CANDIDATES+=(
    "$IOS_DIR/build/pyios/app_packages_stage"
  )

  COPIED_PKGS=0
  for candidate in "${LOCAL_PKG_CANDIDATES[@]}"; do
    if [[ -d "$candidate" ]] && has_required_packages "$candidate"; then
      echo "Copying pure-Python app_packages from local cache: $candidate"
      rsync -rt --exclude 'bin' --exclude 'share' --exclude '__pycache__' "$candidate/" "$PACKAGES_DIR/"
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
      segno \
      "mutagen==${MUTAGEN_VERSION}"
    validate_paths
    rm -rf "$PACKAGES_DIR/bin" "$PACKAGES_DIR/share"
  fi

  validate_paths
  printf '%s\n' "$PACKAGES_STAMP" > "$STAMP_FILE"
fi

# 5. Precompile bytecode (.pyc) when running with Python 3.13.
# The app never writes .pyc files, so whatever is missing or ignored here is compiled again at every launch.
# "unchecked-hash" makes Python use the files whatever the file times are after packing and installing.
# -s/-p keep this computer's folder names out of the shipped files.
PY_MAJOR_MINOR="$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
CAN_PRECOMPILE=0
if [[ "$PY_MAJOR_MINOR" == "3.13" ]]; then
  CAN_PRECOMPILE=1
else
  echo "warning: skipping .pyc precompile because $PYTHON_BIN is Python $PY_MAJOR_MINOR (target is 3.13); the app will start slowly."
fi

precompile() {
  local root="$1"
  shift
  "$PYTHON_BIN" -I -m compileall -q -f -j 0 --invalidation-mode unchecked-hash -s "$root" -p python "$@"
}

if [[ "$CAN_PRECOMPILE" -eq 1 ]]; then
  echo "Precompiling Python 3.13 bytecode..."
  precompile "$STAGE_ROOT" "$SRC_DIR" "$PACKAGES_DIR"
fi

# 6. Copy staged src/ and app_packages/ into target bundle directory if requested
if [[ -n "$DEST_PYTHON_DIR" ]]; then
  validate_paths
  echo "Syncing Python src and app_packages -> $DEST_PYTHON_DIR"
  mkdir -p "$DEST_PYTHON_DIR/src" "$DEST_PYTHON_DIR/app_packages"
  rsync -a --delete "$SRC_DIR/" "$DEST_PYTHON_DIR/src/"
  rsync -a --delete --exclude '.packages-stamp' "$PACKAGES_DIR/" "$DEST_PYTHON_DIR/app_packages/"

  # 7. Precompile the standard library, which an earlier build phase has copied into the bundle without .pyc files
  STDLIB_DIR="$DEST_PYTHON_DIR/lib/python3.13"
  if [[ ! -d "$STDLIB_DIR" ]]; then
    echo "Error: missing $STDLIB_DIR; the standard library must be installed before this script runs." >&2
    exit 1
  fi
  if [[ "$CAN_PRECOMPILE" -eq 1 ]]; then
    # Python ignores .pyc files with another magic number, so a mismatch must not go unnoticed.
    "$PYTHON_BIN" -I -B - "$STDLIB_DIR/importlib/_bootstrap_external.py" <<'PY'
import importlib.util, pathlib, re, sys
found = re.search(r"^MAGIC_NUMBER = \((\d+)\)", pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"), re.M)
host = int.from_bytes(importlib.util.MAGIC_NUMBER[:2], "little")
if not found or int(found[1]) != host:
    sys.exit(f"Error: {sys.executable} writes bytecode {host}, but the bundled Python needs {found and found[1]}")
PY
    echo "Precompiling the Python standard library..."
    precompile "$DEST_PYTHON_DIR" "$STDLIB_DIR"
  fi
fi

echo "sync_python.sh completed."
