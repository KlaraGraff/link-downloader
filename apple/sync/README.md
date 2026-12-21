# Upstream release watcher

Run `bash apple/sync/sync_upstream.sh --watch` to compare the newest public
numeric release tag with `upstream_tag` in the adjacent `last_synced.json`.
The watcher runs only an anonymous HTTPS `git ls-remote` against
`MoyerZhang-Claude/link-downloader`. It ignores Git configuration and disables
credential helpers and prompts. All other command modes are refused.

Each check writes a new private log (0600) in `~/.link-upstream-watch` (0700).
An existing symlink, wrong owner or different directory permissions stop the check.
Only the timestamp, validated numeric versions and status or a generic failure
are logged. Git diagnostics, credentials and tokens are never logged.

The watcher is report-only. It writes nothing outside that directory, never
fetches objects, modifies a checkout, pushes or creates pull requests, and
never runs builds, tests, apps or browsers. Validate changes separately on a
disposable runner without host credentials. Publishing is a separate manual step.

The optional LaunchAgent plist is an uninstalled template for 09:00 and 21:00.
Its placeholder points to a private reviewed copy of the script kept with
`last_synced.json`, independent of any changing checkout. It requires Python 3
and Git on PATH. The template has no stdout or stderr log destinations.
