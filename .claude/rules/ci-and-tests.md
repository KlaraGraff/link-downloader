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

Commit first, then run on a Mac with Xcode 27.3. The script refuses a working tree with local changes.

| The PR changes | Run |
| --- | --- |
| `ios/`, `android/app/src/main/python/` or `apple/ci/mac_checks.sh` | `mac-ci-turn --build apple/ci/mac_checks.sh corekit` (CoreKit unit tests) |
| `ios/Scripts/build_pan.sh`, `ios/Scripts/package_sideload.sh`, `.github/workflows/mac-build.yml` or `apple/ci/mac_checks.sh` | `mac-ci-turn --build apple/ci/mac_checks.sh sideload` (unsigned IPA build and check) |

- Paste the script's last line, which names the mode and commit hash, into the PR. A new commit needs a new run.
- Do not register a personal Mac as a GitHub Actions runner: the repository is public.
