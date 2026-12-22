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
- PR CI does not build the iOS app or run its app or UI tests; on iOS it only runs the CoreKit unit tests. For iOS changes, run the tests locally (see `ios/TESTING.md`) and keep the `.xcresult`.
- PR CI does not run the Mac History tests. For History changes, run `python -B -m unittest tools.test_history_bounded` on a Mac.
