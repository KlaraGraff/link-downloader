# Manual upstream sync and scheduled release checks

## Manual sync

Run from a trusted checkout with the required Python environment, Git remotes,
Go toolchain and `mac-ci-turn` available. Set `PY` to the Python executable
if the checkout has no `.venv`. Full validation also needs the iOS build tools.
Review upstream code before executing it. A worktree isolates source changes
but still runs the selected code with your account's permissions.

```bash
# Trial merge of existing refs. Defaults to upstream/main and HEAD.
bash apple/sync/sync_upstream.sh --dry-run --ref upstream/main --base HEAD

# Fetch and validate a release locally, retaining the merge for inspection.
bash apple/sync/sync_upstream.sh --tag v2.9.3

# On a fresh sync branch, explicitly authorize a push and draft if all gates pass.
bash apple/sync/sync_upstream.sh --tag v2.9.3 --open-draft-pr
```

Choose one invocation for a given tag. A full run creates a new
`sync/upstream-<tag>` branch and refuses to overwrite an existing branch.
Use `--skip-fetch` to work from local refs. A dry run skips fetch, uses a
detached worktree and removes it afterward, even with `--open-draft-pr`.

The trial merge uses `--no-ff --no-commit`. Conflicts skip validation.
Both modes check boundary budgets, compile Python, run the guarded Mac suite
(including contracts and updates) and run the guarded iOS Python bridge tests.
Full sync adds guarded offline and update tests, Go formatting, vet and tests,
and sideload and TestFlight simulator builds. These two checks are build-only
with `--skip-tests --skip-archive` to avoid launching apps. Browser opt-ins
are cleared and Qt runs offscreen. No host UI or browser tests run.
`--skip-ios` skips both builds and blocks publication.

Each run prints its private folder under `~/.link-upstream-sync` (0700).
`report.md` summarizes conflict, dependency, feature, bridge, manifest and
Pan anchor counts plus check statuses. Raw Git and test output, credentials
and untrusted release text stay out of the report. Inspect the retained
`worktree` for details on a full run without publication or with failed gates.

Only `--open-draft-pr` authorizes publication. A clean merge, no blocking
drift and all nine checks passing are required before updating
`last_synced.json`, committing, pushing to origin and opening a draft against
`KlaraGraff/link-downloader:apple`. Success removes the worktree. The script
never merges the draft or creates a release. Use numeric release tags when
refreshing the watcher baseline.

## Scheduled release watcher

Run `bash apple/sync/sync_upstream.sh --watch` to compare the newest public
numeric release tag with `upstream_tag` in the adjacent `last_synced.json`.
The watcher runs only an anonymous HTTPS `git ls-remote` against
`MoyerZhang-Claude/link-downloader`. It ignores Git configuration and disables
credential helpers and prompts. The flag must be used alone.

Each check writes a new private log (0600) in `~/.link-upstream-watch` (0700).
An existing symlink, wrong owner or different directory permissions stop the check.
Only the timestamp, validated numeric versions and status or a generic failure
are logged. Git diagnostics, credentials and tokens are never logged.

The watcher is report-only. It writes nothing outside that directory, never
fetches objects, modifies a checkout, pushes or creates pull requests, and
never runs builds, tests, apps or browsers.

The optional LaunchAgent plist is an uninstalled template for 09:00 and 21:00.
Its placeholder points to a private reviewed copy of the script kept with
`last_synced.json`, independent of any changing checkout. It requires Python 3
and Git on PATH. The template has no stdout or stderr log destinations.

After a release sync merges, the person maintaining the LaunchAgent must
refresh the private copy of `last_synced.json` from the reviewed merge and
verify its numeric `upstream_tag`. An old baseline repeats alerts. The watcher
never updates it.
