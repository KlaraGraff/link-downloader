# macOS XCUITest Bundle (`LinkDownloaderMacUITests`)

Minimal host-less macOS XCUITest bundle that drives the already-installed PySide6 app (`io.github.linkdownloader.mac`) via `XCUIApplication(bundleIdentifier:)`.

> **Do not run this UI test on the host Mac** — it takes over the screen and keyboard focus. Compile on the host with `xcodebuild build-for-testing`, copy `MenuBarCloseTests.noindex.zip` into a Tart macOS VM, and execute `xcodebuild test-without-building` inside the VM.

## What `MenuBarCloseTests` verifies

Single test method: `LinkDownloaderMacUITests/MenuBarCloseTests/testMenuBarCloseReopenCookieWindowAndQuit`

1. **Launch**: Launches `io.github.linkdownloader.mac`, waits up to 30 s for the main window (`链接解析下载器` / `LinkDownloader`), and dismisses the first-run welcome tour (`跳过`) if shown.
2. **Close to menu bar**: Clicks the native macOS close button (`XCUIIdentifierCloseWindow`), verifies the window hides while the app process stays running (`.runningForeground` or `.runningBackground`), and verifies the Qt `QSystemTrayIcon` status item exists in `app.statusItems`.
3. **Reopen from menu bar**: Clicks the status item, selects `显示主窗口` (from `app/gui.py:_setup_tray`), and verifies the main window reappears.
4. **Browser Cookie login window**: Opens Settings via `Cmd+,`, switches to `网络与登录`, clicks the first site login button (`登录` / `重新登录` under `网站登录`), asserts both the in-window `LoginDialog` (`取消`) and the spawned Chromium browser window (`Edge` / `Chrome` / `Brave`) appear, closes the browser window, dismisses `LoginDialog` / `SettingsPanel`, and asserts the browser window is gone while the main window remains.
5. **Quit**: Sends `Cmd+Q` and asserts the app reaches `.notRunning` within 15 s.

Every step records a full-screen screenshot attachment (`lifetime = .keepAlways`) inside `XCTContext.runActivity(named:)` for inspection in the `.xcresult` bundle.

## How the Qt `QSystemTrayIcon` status item is located

Qt 6 (`QCocoaSystemTrayIcon` in PySide6 6.12) creates an AppKit `NSStatusItem` inside the `LinkDownloader` process itself, not inside `com.apple.systemuiserver` or `com.apple.controlcenter`. macOS Accessibility exposes third-party `NSStatusItem` instances under the owning app's `AXExtrasMenuBar`, which XCUITest queries through `app.statusItems`.

Because `QSystemTrayIcon.setToolTip(APP_NAME)` maps to `NSStatusBarButton.toolTip` (`AXHelp`), which may not always surface as `title`/`label`, `MenuBarCloseTests` matches `app.statusItems` containing `链接解析下载器` / `LinkDownloader` first and falls back to `app.statusItems.firstMatch` (the app creates exactly one `QSystemTrayIcon`).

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
- At least one browser supported by `apple/macos/adapters/browser.py` installed in `/Applications` (Microsoft Edge, Google Chrome, or Brave Browser) so Step 4's website `登录` button is enabled.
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
# Enable passwordless UI automation in the VM session
sudo automationmodetool enable-automationmode-without-authentication

# Unpack test products (.xctestrun + Debug/LinkDownloaderMacUITests-Runner.app)
mkdir -p /tmp/linkdownloader-uitests.noindex
unzip -o /tmp/MenuBarCloseTests.noindex.zip -d /tmp/linkdownloader-uitests.noindex

# Locate the unpacked .xctestrun file
XCTESTRUN="$(ls /tmp/linkdownloader-uitests.noindex/*.xctestrun | head -n 1)"

# Run only MenuBarCloseTests and save screenshots in the .xcresult bundle
xcodebuild test-without-building \
  -xctestrun "$XCTESTRUN" \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:LinkDownloaderMacUITests/MenuBarCloseTests/testMenuBarCloseReopenCookieWindowAndQuit \
  -resultBundlePath /tmp/MenuBarCloseTests.xcresult
```

To inspect failure details or extract step screenshots from `/tmp/MenuBarCloseTests.xcresult`:

```bash
xcrun xcresulttool get test-results summary --path /tmp/MenuBarCloseTests.xcresult
```

## Non-deterministic / VM environment notes

- **First-run browser / Keychain prompts**: On a fresh macOS VM, launching Chrome / Edge / Brave for the first time via `browser.open_plain` may trigger a macOS Keychain access dialog (e.g. `Chrome Safe Storage`) or OS notification/TCC prompt that can steal focus until granted or pre-approved in the VM golden image.
- **No supported Chromium browser installed**: If none of Edge, Chrome, or Brave is installed in `/Applications` (or `~/Applications`), `app/settings_dialog.py` disables the website `登录` buttons and Step 4 fails with an explicit diagnostic.
- **Qt Accessibility / `QSystemTrayIcon` tooltip**: Qt's `QSystemTrayIcon` does not set `NSStatusItem.button.title`, and `NavItem` is a custom checkable `QAbstractButton`; the test queries `app.statusItems.firstMatch` and `.any` descendants by label/title to handle Qt/macOS AX differences.
- **App settings state**: Step 2 assumes `close_to_tray` is `true` (the default in `app/config.py`). If a VM image has persisted `config.json` with `close_to_tray: false`, reset `~/Library/Application Support/VideoDownloader/config.json` before running.
