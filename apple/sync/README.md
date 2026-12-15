# Upstream Sync Automation (`apple/sync/`)

Implements the local upstream sync pipeline approved in `MODULAR_PLAN.md` (Q6):

- **Zero GitHub Actions waste**: runs locally in an isolated temporary `git worktree` and queues heavy builds through `mac-ci-turn --build`.
- **Safe auto-Draft-PR gate**: opens a **Draft PR** (`gh pr create --draft --base apple`) **only** when there are **0 merge conflicts**, **0 breaking interface drifts**, and **100% of test suites pass**. Never auto-merges and never creates release tags.

## Commands

```bash
# Dry-run in an isolated temp worktree (no push, no PR, cleans up automatically):
bash apple/sync/sync_upstream.sh --dry-run

# Lightweight release check (a few KB via git ls-remote --tags upstream):
bash apple/sync/sync_upstream.sh --watch

# Sync a specific upstream tag manually (creates Draft PR only if all gates pass):
bash apple/sync/sync_upstream.sh --tag v2.8.2 --open-draft-pr
```

## Optional Twice-Daily `launchd` Watcher (09:00 & 21:00)

Install manually when ready (not auto-installed):

```bash
cp apple/sync/io.github.klaragraff.link-upstream-watch.plist ~/Library/LaunchAgents/
launchctl load -w ~/Library/LaunchAgents/io.github.klaragraff.link-upstream-watch.plist
```
