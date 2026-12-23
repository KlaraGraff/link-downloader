#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
UPSTREAM_PAN="$REPO_ROOT/pan"
BUILD_DIR="$IOS_DIR/Build"
PAN_BUILD_DIR="$BUILD_DIR/pan"
XCFRAMEWORK_OUT="$BUILD_DIR/Pan.xcframework"

# ---------------------------------------------------------------------------
# Toolchain discovery (reuse local toolchain & modcache when available)
# ---------------------------------------------------------------------------
# .toolchain/ sits in the main checkout and .goproxy/ beside it. A linked worktree
# shares both, so find the main checkout through Git's common directory.
MAIN_CHECKOUT="$REPO_ROOT"
if GIT_COMMON_DIR="$(cd "$REPO_ROOT" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd)" &&
  [[ "$(basename "$GIT_COMMON_DIR")" == ".git" ]]; then
  MAIN_CHECKOUT="$(dirname "$GIT_COMMON_DIR")"
fi
TOOLCHAIN_DIR="$MAIN_CHECKOUT/.toolchain"
LOCAL_GOPROXY="$(dirname "$MAIN_CHECKOUT")/.goproxy"

if [[ -z "${GO_BIN:-}" ]]; then
  if [[ -x "$TOOLCHAIN_DIR/go/bin/go" ]]; then
    GO_BIN="$TOOLCHAIN_DIR/go/bin/go"
  elif command -v go >/dev/null 2>&1; then
    GO_BIN="$(command -v go)"
  else
    echo "Error: go toolchain not found in $TOOLCHAIN_DIR/go/bin or PATH; install Go or set GO_BIN" >&2
    exit 1
  fi
fi

GO_DIR="$(cd "$(dirname "$GO_BIN")" && pwd)"
export PATH="$GO_DIR:$PATH"

if [[ -z "${GOMODCACHE:-}" && -d "$TOOLCHAIN_DIR/gopath/pkg/mod" ]]; then
  export GOMODCACHE="$TOOLCHAIN_DIR/gopath/pkg/mod"
fi

if [[ -z "${GOPATH:-}" ]]; then
  export GOPATH="$BUILD_DIR/gopath"
fi

if [[ -z "${GOPROXY:-}" ]]; then
  if [[ -d "$LOCAL_GOPROXY" ]]; then
    export GOPROXY="file://$LOCAL_GOPROXY,https://proxy.golang.org|https://goproxy.cn|direct"
  else
    echo "No local Go proxy at $LOCAL_GOPROXY; using the network."
    export GOPROXY="https://proxy.golang.org|https://goproxy.cn|direct"
  fi
fi
export GOFLAGS="${GOFLAGS:-"-modcacherw"}"

echo "Using go:       $GO_BIN ($("$GO_BIN" version))"
echo "Using modcache: $(go env GOMODCACHE)"
echo "Using proxy:    $GOPROXY"

find_gomobile_bin_dir() {
  local candidates=(
    "$GOPATH/bin"
    "$REPO_ROOT/build/gopath/bin"
    "$TOOLCHAIN_DIR/gopath/bin"
  )
  for dir in "${candidates[@]}"; do
    if [[ -x "$dir/gomobile" && -x "$dir/gobind" ]]; then
      echo "$dir"
      return 0
    fi
  done
  if command -v gomobile >/dev/null 2>&1 && command -v gobind >/dev/null 2>&1; then
    dirname "$(command -v gomobile)"
    return 0
  fi
  return 1
}

if GOMOBILE_BIN_DIR="$(find_gomobile_bin_dir)"; then
  export PATH="$GOMOBILE_BIN_DIR:$PATH"
else
  echo "gomobile and gobind not found; installing them into $GOPATH/bin..."
  mkdir -p "$GOPATH/bin"
  go install golang.org/x/mobile/cmd/gomobile@v0.0.0-20261210021432-8278c22f72ca
  go install golang.org/x/mobile/cmd/gobind@v0.0.0-20261210021432-8278c22f72ca
  export PATH="$GOPATH/bin:$PATH"
fi

echo "Using gomobile: $(command -v gomobile)"
echo "Using gobind:   $(command -v gobind)"

# ---------------------------------------------------------------------------
# 1. Copy upstream pan/ -> ios/Build/pan/ (upstream pan/ stays untouched)
# ---------------------------------------------------------------------------
if [[ ! -f "$UPSTREAM_PAN/go.mod" ]]; then
  echo "Error: upstream pan/ not found at $UPSTREAM_PAN" >&2
  exit 1
fi

mkdir -p "$BUILD_DIR"
rm -rf "$PAN_BUILD_DIR"
mkdir -p "$PAN_BUILD_DIR"

if command -v rsync >/dev/null 2>&1; then
  rsync -a --exclude='.git' --exclude='bin' "$UPSTREAM_PAN/" "$PAN_BUILD_DIR/"
else
  (cd "$UPSTREAM_PAN" && tar --exclude='.git' --exclude='bin' -cf - .) | (cd "$PAN_BUILD_DIR" && tar -xf -)
fi

# ---------------------------------------------------------------------------
# 2. Generate panmobile & remux packages inside the copy
# ---------------------------------------------------------------------------
python3 "$IOS_DIR/PanBridge/prepare_pan.py" "$PAN_BUILD_DIR"

# ---------------------------------------------------------------------------
# 3. Add iOS-only dependencies to the copy's go.mod and vet
# ---------------------------------------------------------------------------
cd "$PAN_BUILD_DIR"

echo "Resolving Pan dependencies..."
go get \
  golang.org/x/mobile/bind@v0.0.0-20261210021432-8278c22f72ca \
  github.com/bluenviron/mediacommon/v2@v2.10.1 \
  github.com/bluenviron/mediacommon/v2/pkg/formats/mpegts@v2.10.1 \
  github.com/bluenviron/mediacommon/v2/pkg/formats/pmp4@v2.10.1 \
  github.com/bluenviron/mediacommon/v2/pkg/formats/fmp4@v2.10.1 \
  github.com/Eyevinn/mp4ff@v0.65.0

echo "Vetting Pan packages..."
go vet -tags nowebtorrent,purego_utp ./mobile ./mobile/remux

# ---------------------------------------------------------------------------
# 4. Bind Pan.xcframework (iOS arm64 + iOS Simulator arm64/x86_64)
# ---------------------------------------------------------------------------
# Work around golang.org/x/mobile bind.go ("go list -m -json all" + "go mod tidy"):
# gomobile writes all transitive MVS modules as direct requires in a fresh gobind/go.mod
# without go.sum, forcing `go mod tidy` to crawl thousands of unpruned pre-Go-1.17 and
# *.test dependencies over the network. Restrict `go list -m -json ... all` to modules
# already in our pruned go.mod, seed go.sum, and resolve only gobind's real imports.
SHIM_DIR="$PAN_BUILD_DIR/.gomobile-go-shim"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/go" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
REAL_GO="${REAL_GO_BIN:?}"
PAN_COPY="${PAN_COPY_DIR:?}"

if [[ "${1:-}" == "list" && " $* " == *" -m "* && " $* " == *" -json "* && "${!#}" == "all" && "$PWD" == "$PAN_COPY" ]]; then
  "$REAL_GO" "$@" | python3 -c '
import json, re, sys
mod_text = open(sys.argv[1], encoding="utf-8").read()
allowed = set(re.findall(r"^\s*([a-zA-Z0-9._/-]+)\s+v\S+", mod_text, re.M))
raw = sys.stdin.read()
dec = json.JSONDecoder()
i, n = 0, len(raw)
while i < n:
    while i < n and raw[i].isspace():
        i += 1
    if i >= n:
        break
    obj, i = dec.raw_decode(raw, i)
    if obj.get("Main") or obj.get("Path") in allowed:
        json.dump(obj, sys.stdout)
        sys.stdout.write("\n")
' "$PAN_COPY/go.mod"
  exit 0
fi

if [[ "${1:-}" == "mod" && "${2:-}" == "tidy" && -f "./go.mod" && ! -f "./go.sum" && -f "$PAN_COPY/go.sum" ]]; then
  cp "$PAN_COPY/go.sum" "./go.sum"
  "$REAL_GO" mod edit -require=pandl@v0.0.0-00010101000000-000000000000
  "$REAL_GO" list -mod=mod -tags=nowebtorrent,purego_utp ./gobind >/dev/null
  exit 0
fi

exec "$REAL_GO" "$@"
EOF
chmod +x "$SHIM_DIR/go"

rm -rf "$XCFRAMEWORK_OUT"
PAN_TARGET="${PAN_TARGET:-ios,iossimulator}"
echo "Binding Pan.xcframework for $PAN_TARGET..."
REAL_GO_BIN="$GO_BIN" PAN_COPY_DIR="$PAN_BUILD_DIR" PATH="$SHIM_DIR:$PATH" \
  gomobile bind -v \
    -target "$PAN_TARGET" \
    -iosversion 17.0 \
    -tags nowebtorrent,purego_utp \
    -trimpath \
    -ldflags "-s -w" \
    -o "$XCFRAMEWORK_OUT" \
    ./mobile ./mobile/remux

if [[ ! -f "$XCFRAMEWORK_OUT/Info.plist" ]]; then
  echo "Error: Pan.xcframework was not generated at $XCFRAMEWORK_OUT" >&2
  exit 1
fi

echo "Built $XCFRAMEWORK_OUT:"
ls -la "$XCFRAMEWORK_OUT"
du -sh "$XCFRAMEWORK_OUT"
