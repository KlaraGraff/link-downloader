# Apple 合并发布说明（macOS + iOS）

从 `v2.8.1-apple.3` 起，macOS 与 iOS 在 `KlaraGraff/link-downloader` 中共用**同一个 GitHub Release**，不再分开发布 `v*-mac.*` 和 `ios-v*` 两个独立 Release。这样两端应用内更新检查（`apple/shared/app_update_apple.py` 读取 `/releases/latest`）始终能在最新一次发布中找到各自的产物。

## 版本号与产物命名约定

- **唯一递增计数**：`apple/version.json` 中的 `apple_release`（正整数，**全局单调递增，永不回退**；当前已发布 `v2.8.1-mac.2` 与 TestFlight build `2`，下一版从 `3` 开始）。
  - 即使上游 `app/__init__.py` 的 `APP_VERSION` 升级（例如 `2.8.1` → `2.8.2`），`apple_release` 也继续单调加 1（如 `v2.8.2-apple.4`），确保 iOS `CFBundleVersion`（`CURRENT_PROJECT_VERSION`）对 TestFlight 与 AltStore 始终严格递增。
- **Git 标签**：`v<APP_VERSION>-apple.<apple_release>`（例如 `v2.8.1-apple.3`）。
- **同一 Release 下的两个附件**：
  - macOS（Apple Silicon，已签名公证）：`LinkDownloader-<APP_VERSION>-apple.<apple_release>-macos-arm64.dmg`
  - iOS（未签名侧载包）：`LinkDownloader-<APP_VERSION>-apple.<apple_release>-ios-unsigned.ipa`

### 版本比较与旧版兼容

- `apple/shared/app_update_apple.py` 的 `norm_version()` 统一解析 `-apple.N` / `-mac.N` / `-ios.N` 后缀为 `(base_tuple, N)`：
  - `2.8.1-apple.3` (`((2, 8, 1), 3)`) > `2.8.1-mac.2` (`((2, 8, 1), 2)`) > `2.8.1` / `ios-v2.8.1` (`((2, 8, 1), 0)`)。
  - GitHub `/releases/latest` 按发布时间选取最新正式 Release（而非按标签字母序）。
- 已安装的 `ios-v2.8.1` 客户端内置 `_IOS_FALLBACK_IPA` 兜底规则，能直接识别 `v2.8.1-apple.3` 中的 `LinkDownloader-2.8.1-apple.3-ios-unsigned.ipa` 并提示更新。
- 一次性过渡说明：已发布的旧版 `v2.8.1-mac.2` 客户端内嵌的 DMG 正则仅匹配 `-mac.N`（无兜底规则），从 `v2.8.1-mac.2` 升级到 `v2.8.1-apple.3` 需在 Releases 页面手动下载一次；从 `v2.8.1-apple.3` 起两端均带兜底规则，后续版本均可自动检测到更新。

## 发布步骤（本地构建 + 草稿 Release + 人工发布）

1. **递增版本号**
   - 将 `apple/version.json` 的 `apple_release` 加 1（如 `3`）。
   - 同步更新 `ios/project.yml` 的 `CURRENT_PROJECT_VERSION` 为同一数字（构建脚本也会显式传入该值）。
2. **构建并签名公证 macOS DMG**
   ```bash
   apple/macos/package.sh
   SIGN_ID='Developer ID Application: ...' apple/macos/sign_and_notarize.sh
   ```
   产物：`dist/LinkDownloader-<ver>-apple.<N>-macos-arm64.dmg`。
3. **构建 iOS 未签名侧载 IPA 并更新 AltStore 源**
   ```bash
   ios/Scripts/package_sideload.sh
   ```
   产物：`ios/Build/LinkDownloader-<ver>-apple.<N>-ios-unsigned.ipa`，并自动调用 `apple/release/update_altstore_source.py` 在 `ios/altstore-source.json` 顶部写入新版本条目（保留历史 `ios-v2.8.1` 条目完整有效）。
   如需同步出 TestFlight 包，运行 `ios/Scripts/archive_testflight.sh` 后手动上传 App Store Connect。
4. **演练检查（不访问 GitHub）**
   ```bash
   apple/release/make_release.sh --dry-run
   ```
   核对标签名、两个文件路径、SHA-256、更新说明模板以及 `ios/altstore-source.json` 是否已包含新链接。
5. **提交并推送 `apple` 分支**
   提交 `apple/version.json`、`ios/project.yml`、`ios/altstore-source.json` 等变更并推送到 `origin/apple`。
6. **创建草稿 Release（仅 `--draft`，绝不自动公开）**
   ```bash
   apple/release/make_release.sh
   ```
   脚本会拒绝覆盖已存在的 Release，并始终使用 `gh release create --draft` 上传签名公证后的 DMG 和未签名 IPA。
7. **人工审核并发布**
   打开 GitHub 草稿 Release，核对说明文案、两个附件与校验值，确认无误后手动点击 **Publish release**。
   - `.github/workflows/mac-build.yml` 仅监听 `v*-apple.*` 标签；当 Release 已存在时会自动跳过上传未签名 DMG。
