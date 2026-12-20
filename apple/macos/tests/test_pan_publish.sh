#!/bin/bash
# Run with the project Go toolchain under mac-ci-turn.
set -eu
cd "$(dirname "$0")/../../../pan"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/publish.XXXXXXXX")
case "$tmp" in "${TMPDIR:-/tmp}"*) ;; *) exit 1;; esac
trap 'rm -f "$tmp/overlay.json"; rmdir "$tmp"' EXIT
tests="$PWD/../apple/macos/tests"
printf '{"Replace":{"%s/internal/fsutil/force_darwin.go":"%s/publish_overlay.go","%s/internal/queue/publish_darwin_test.go":"%s/publish_queue_test.go"}}' "$PWD" "$tests" "$PWD" "$tests" > "$tmp/overlay.json"
go test -count=1 -overlay="$tmp/overlay.json" ./internal/queue -run 'TestFinalizeLateCollision|TestFinalizeReplacement|TestFinalizeShortCopy|TestLegacySingleTorrentResumesAfterUpgrade|TestLegacyPartialTorrentCompletesAfterUpgrade|TestTorrentReservationFailurePreservesNeighbors'
