---
paths:
  - ".github/workflows/**"
  - "tools/**"
  - "pan/**"
  - "app/**"
  - "apple/**"
  - "ios/**"
---
# Tests and CI

- Check in the cloud whatever can be checked there. A Mac is for builds, unit tests, simulator and VM checks only.
- Cloud Linux, before pushing: `python -X utf8 tools/release_check.py --bare 两端一致性 核心离线测试 软件更新测试 审计用例 内核接口` and `python -X utf8 tools/release_check.py go`.
- Run Mac checks once on the final commit after review fixes, not on every small commit. Several small topics may queue together, with results recorded per commit.
- PR CI runs nothing on macOS or iOS. It does not build the iOS app or run any iOS tests. For iOS changes, run the tests locally (see `ios/TESTING.md`) and keep the `.xcresult`.
- PR CI does not run the Mac History tests. For History changes, run `python -B -m unittest tools.test_history_bounded` on a Mac.

## Local Mac checks that replace GitHub macOS runners

Commit first, then run on a Mac with Xcode 27.3. Never run the `corekit` and `sideload` modes at the same time: they share one worktree. The script refuses a working tree with local changes. It tests the commit merged with the current `apple`, as the GitHub jobs did.

| The PR changes | Run |
| --- | --- |
| `ios/`, `android/app/src/main/python/` or `apple/ci/mac_checks.sh` | `mac-ci-turn --build apple/ci/mac_checks.sh corekit` (CoreKit unit tests) |
| `ios/Scripts/build_pan.sh`, `ios/Scripts/package_sideload.sh` or `apple/ci/mac_checks.sh` | `mac-ci-turn --build apple/ci/mac_checks.sh sideload` (unsigned IPA build and check) |
| `.github/workflows/mac-build.yml` | A manual GitHub run of that workflow on the PR branch (see below) |

- Paste the script's last line, which names the mode, the PR commit and the `apple` commit, into the PR. A new commit needs a new run.
- A result also expires when `apple` gains changes to the paths in its row. Just before merging, run `git fetch origin apple` and `git diff --name-only <apple commit in the result> origin/apple -- <paths in the row>`; if it lists anything, run the check again. For this reason, do not set auto-merge on a PR that needs a Mac check.
- Exception to not using GitHub macOS runners: the local script never reads `mac-build.yml`, so a PR that changes that file, and only such a PR, needs one manual run on its final commit. The run tests the branch as it is, without merging `apple`, so the branch must contain the current `apple`; if it does not, merge `apple` in first (this is not merging just to catch up). Start the run with `gh api -X POST repos/KlaraGraff/link-downloader/actions/workflows/mac-build.yml/dispatches -f ref=<branch>`. The `sideload` job must pass; put the run link and the current `apple` commit in the PR. A manual run signs and publishes nothing. Signing, upload and draft release steps stay untested until a release tag.
- Code from outside this repository, such as a PR from another fork, does not run on the Mac without the maintainer's approval (see the hard rules in `AGENTS.md`).
- Do not register a personal Mac as a GitHub Actions runner: the repository is public.
