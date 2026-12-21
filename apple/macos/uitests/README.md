# macOS XCUITest Bundle (`LinkDownloaderMacUITests`)

Minimal host-less macOS XCUITest bundle that drives the already-installed PySide6 app (`io.github.linkdownloader.mac`) via `XCUIApplication(bundleIdentifier:)`.

> **Do not run this UI test on the host Mac** — it takes over the screen and keyboard focus. Compile on the host with `xcodebuild build-for-testing`, copy `MenuBarCloseTests.noindex.zip` into a Tart macOS VM, and execute `xcodebuild test-without-building` inside the VM.

## What `MenuBarCloseTests` verifies

Two independent test methods so Cmd-Q termination does not depend on whether a Chromium browser is installed in the VM:

1. **`MenuBarCloseTests/testCloseToMenuBarReopenAndQuit`**:
   - Launches `io.github.linkdownloader.mac`, waits up to 30 s for the main window (`链接解析下载器` / `LinkDownloader`), and dismisses the first-run welcome tour (`跳过`) if shown.
   - Clicks the native macOS close button (`XCUIIdentifierCloseWindow`), verifies the window hides while the app process stays running (`.runningForeground` or `.runningBackground`), and verifies the Qt `QSystemTrayIcon` status item exists in `app.statusItems`.
   - Clicks the status item, selects `显示主窗口` (from `app/gui.py:_setup_tray`), and verifies the main window reappears.
   - Sends `Cmd+Q` and asserts the app reaches `.notRunning` within 15 s.
2. **`MenuBarCloseTests/testCookieLoginWindow`**:
   - Launches the app, opens Settings via `Cmd+,`, clicks the `网络与登录` `CheckBox` (`QApplication.MainWindow.central.SettingsPanel.Card.clear.NavItem`), and locates the first site login button (`登录` / `重新登录` with `.clear.clear.clear.` identifier inside `QApplication.MainWindow.central.SettingsPanel.Card.QStackedWidget`).
   - If no supported browser (Edge, Chrome, or Brave) is installed in the VM, verifies the button exists and is disabled, closes Settings, terminates cleanly via `Cmd+Q`, and marks the browser-window portion as `XCTSkip`.
   - If a supported browser is installed, clicks login, asserts both the in-window `LoginDialog` (`取消`) and the spawned browser window appear, closes the browser window, dismisses `LoginDialog` and Settings, asserts the browser window is gone while the main window remains, and terminates via `Cmd+Q`.

## Disposable runners and results

The manual GitHub Actions workflow requires a GitHub-hosted macOS runner before checkout or browser discovery. Each shell block also checks the VirtualMac model and hypervisor flag. The test harness and summary script come from the workflow SHA. The optional source ref selects only the app build and is ignored for a DMG. Use trusted refs and public HTTPS DMG links without credentials, query strings or fragments. The installer checks the bundle ID and signature integrity before installation and refuses an existing target. Ad hoc signatures do not authenticate the publisher.

Use synthetic data and a fresh disposable desktop without personal accounts. Local result bundles can contain full-display screenshots even for passing tests, accessibility trees and login details. Keep them inside the guest and discard the guest after testing. CI publishes counts and status only. At least one test must pass. Only the cookie login test may skip when no supported browser is installed. On xcodebuild failure it exports only failure attachments and uploads only images for one day. It never uploads the raw bundle, logs or passing-test screenshots.

## What `QuitAndRevealTests` and `vm_system_quit_check.sh` verify

Every test launches the app with `APPDATA` pointing at a fresh folder under the runner's temp directory (`TempAppData.swift`), so it never reads or writes `~/Library/Application Support/VideoDownloader`.

- **`testCmdQSavesSettingsAndExits`**: deletes `config.json` while the app runs, presses Cmd-Q, and checks that the app exits within 15 s, writes `config.json` again with `window_geometry` (saved by `_shutdown`), and leaves no `LinkDownloader*` crash report.
- **`testRevealFromHistoryRowSelectsFileInFinder`**: seeds a download record (`history.db`, schema 0, which the app migrates) and a file. It opens 历史记录 → 已下载的视频, hovers the row and clicks its 打开所在文件夹 button. Finder must open the folder with the file selected.
- **`vm_system_quit_check.sh dock|logout`** (run in the VM with `vm-ssh`, not XCUITest): sends the Dock "Quit" event (`kAEQuitApplication`), or the logout event (the same, plus `keyAEQuitReason = kAELogOut`; Qt then also emits `commitDataRequest`). It runs the same checks as the Cmd-Q test. The XCUITest runner is sandboxed and cannot send Apple Events, and the Dock menu is not in its AX tree.

Not automatable with XCUITest: anything behind a Qt context menu, such as the cover card's 详细信息… → 打开所在文件夹 (`app/library_ui.py`). `QMenu` is in the AX tree but never posts `AXMenuOpened`. Any XCTest click that opens one fails after about 45 s with "timed out while waiting for menu open notification", even though the menu is open. `XCTExpectFailure` does not cover that system issue. Posting a raw `CGEvent` right click instead needs Accessibility consent for the runner.

## How Qt widgets and `QSystemTrayIcon` appear in the macOS AX tree

Verified from the Tart VM `R.xcresult` accessibility snapshot:

- **`QSystemTrayIcon`**: Qt 6 (`QCocoaSystemTrayIcon` in PySide6 6.12) creates an AppKit `NSStatusItem` inside the app process exposed under `AXExtrasMenuBar` (`app.statusItems`, not `SystemUIServer` or `ControlCenter`), with empty title/label and a menu containing `MenuItem` `title: '显示主窗口'`, `'解析剪贴板里的链接'`, and `'退出'`.
- **`QLabel`**: Exposes text via AX `value` (not `title` or `label`).
- **`SettingsPanel` nav & site login rows**: Nav items are `CheckBox` elements with identifier `QApplication.MainWindow.central.SettingsPanel.Card.clear.NavItem` and `title: '网络与登录'`; site login buttons under `self.sites_box` sit inside `Group` `QApplication.MainWindow.central.SettingsPanel.Card.QStackedWidget` with identifier containing `.clear.clear.clear.` and `title: '登录'` (or `'重新登录'`).

## Build on the host (compile only)

```bash
xcodegen generate --spec apple/macos/uitests/project.yml --project apple/macos/uitests

mac-ci-turn xcodebuild build-for-testing \
  -project apple/macos/uitests/LinkDownloaderMacUITests.xcodeproj \
  -scheme LinkDownloaderMacUITests \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath apple/macos/uitests/DerivedData.noindex

(
  cd apple/macos/uitests/DerivedData.noindex/Build/Products
  zip -ry ../../MenuBarCloseTests.noindex.zip \
    *.xctestrun \
    Debug/LinkDownloaderMacUITests-Runner.app
)
```

## Run inside a Tart macOS VM

### 1. Prerequisites in the VM

- `链接解析下载器.app` (`io.github.linkdownloader.mac`) installed in `/Applications` (ensure `mdfind "kMDItemCFBundleIdentifier == 'io.github.linkdownloader.mac'"` returns only `/Applications/链接解析下载器.app`).
- Optional for full `testCookieLoginWindow` execution: at least one of Microsoft Edge, Google Chrome, or Brave Browser installed in `/Applications` (otherwise `testCookieLoginWindow` verifies the disabled button, runs Cmd-Q, and reports `XCTSkip`).
- Xcode or Command Line Tools with `xcodebuild` and `automationmodetool` available.

### 2. Copy the zip into the VM

Either via `scp` (replace `<vm-user>` and `<vm-ip>`, e.g. from `tart ip <vm-name>`):

```bash
scp apple/macos/uitests/MenuBarCloseTests.noindex.zip \
  <vm-user>@<vm-ip>:/tmp/MenuBarCloseTests.noindex.zip
```

Or mount the directory read-only when starting the VM (`tart run --no-graphics --dir=uitests:apple/macos/uitests:ro <vm-name>`), then inside the VM copy from `/Volumes/My Shared Files/uitests/MenuBarCloseTests.noindex.zip`.

### 3. Enable UI automation mode and run `test-without-building` (inside the VM)

```bash
# Run this entire block in a fresh disposable Tart guest.
(
set -euo pipefail
[[ "$(/usr/sbin/sysctl -n hw.model)" == VirtualMac* ]] || exit 1
[[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" == 1 ]] || exit 1

# Enable passwordless UI automation in the VM session
sudo automationmodetool enable-automationmode-without-authentication

# Unpack test products (.xctestrun + Debug/LinkDownloaderMacUITests-Runner.app)
mkdir -p /tmp/linkdownloader-uitests.noindex
unzip -o /tmp/MenuBarCloseTests.noindex.zip -d /tmp/linkdownloader-uitests.noindex

# Locate the unpacked .xctestrun file
XCTESTRUN="$(ls /tmp/linkdownloader-uitests.noindex/*.xctestrun | head -n 1)"

# xcodebuild strips TEST_RUNNER_ and passes LD_HOST_BROWSER_TESTS=1 to XCTest.
TEST_RUNNER_LD_HOST_BROWSER_TESTS=1 xcodebuild test-without-building \
  -xctestrun "$XCTESTRUN" \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:LinkDownloaderMacUITests/MenuBarCloseTests \
  -resultBundlePath /tmp/MenuBarCloseTests.xcresult
)
```

Only opt in inside the VM. The cookie-login UI test and Python browser tests skip
unless `HOME` matches the macOS account home and `CFFIXED_USER_HOME` is unset or
matches it too. A temporary home can trigger “Keychain Not Found” dialogs.
For Python, run `LD_HOST_BROWSER_TESTS=1 python apple/macos/tests/test_mac.py`
and `LD_HOST_BROWSER_TESTS=1 python apple/macos/tests/test_page_sniff_headless.py`
separately in the VM checkout. The latter needs Playwright's Chromium headless
shell or a browser executable specified by `VD_TEST_CHROMIUM`.

To inspect the result inside the guest, read the summary from `/tmp/MenuBarCloseTests.xcresult`:

```bash
xcrun xcresulttool get test-results summary --path /tmp/MenuBarCloseTests.xcresult
```

## Non-deterministic / VM environment notes

- **Notification banners**: the VM shows persistent banners at the top right: Chrome's first-run notification prompts and "Data Access Blocked" (the app reading the runner's container temp folder). They catch hovers and clicks on the right part of the window. Wait for banners to clear or dismiss them in the guest. The history test also seeds two newer records, so its row sits below the banners.
- **Do not send Apple Events to System Events from `vm-ssh`**: that opens a TCC consent dialog that nobody can answer, and later UI tests fail behind it.

- **First-run browser / Keychain prompts**: On a fresh macOS VM with Edge, Chrome, or Brave installed, launching the browser for the first time via `browser.open_plain` may trigger a macOS Keychain access dialog (e.g. `Chrome Safe Storage`) or OS notification/TCC prompt until pre-approved in the VM image.
- **No supported Chromium browser installed**: When none of Edge, Chrome, or Brave is installed, `testCloseToMenuBarReopenAndQuit` still runs in full and passes, while `testCookieLoginWindow` asserts the site login button exists and is disabled, closes cleanly with `Cmd+Q`, and skips the external browser sub-check via `XCTSkip`.
- **App settings state**: `testCloseToMenuBarReopenAndQuit` assumes `close_to_tray` is `true` (the default in `app/config.py`). Use the settings seeded by `TempAppData` for each launch. Never reset the account’s settings or data directory.
