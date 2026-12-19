#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root=$(mktemp -d /tmp/ld-queue.XXXXXXXX)
[[ "$root" == /tmp/ld-queue.???????? && ! -L "$root" ]] || exit 1
trap 'rm -rf "$root"' EXIT
mkdir "$root/pan.noindex"
cp -R "$here"/../pan/{go.mod,go.sum,internal,cmd} "$root/pan.noindex/"
cp "$here/queue_test.go" "$root/pan.noindex/internal/queue/perf_test.go"
cd "$root/pan.noindex"
export TMPDIR="$root"
go version
go test -mod=readonly -run '^$' -bench '^BenchmarkPerf$' -benchmem -benchtime=500ms -count=3 -cpuprofile "$root/cpu" ./internal/queue
go tool pprof -top -nodecount=20 queue.test "$root/cpu"
go tool pprof -top -cum -nodecount=30 queue.test "$root/cpu"
