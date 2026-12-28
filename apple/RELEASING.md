# Apple 合并发布说明（macOS + iOS）

从 `v2.8.1-apple.3` 起，macOS 与 iOS 在 `KlaraGraff/link-downloader` 中共用**同一个 GitHub Release**，不再分开发布 `v*-mac.*` 和 `ios-v*` 两个独立 Release。这样两端应用内更新检查（`apple/shared/app_update_apple.py` 读取 `/releases/latest`）始终能在最新一次发布中找到各自的产物。

## 版本号与产物命名约定

- **发布计数**：`apple/version.json` 中的 `apple_release`（正整数）。
  - 上游基础版本（`app/__init__.py` 的 `APP_VERSION`）**变化时重置为 `1`**（例如 `2.8.1-apple.5` 之后同步到 `2.9.2`，就是 `v2.9.2-apple.1`）；基础版本不变时每次发布加 1，**永不回退**。
  - 这样仍能保证每个版本都更新：标签 `v<APP_VERSION>-apple.<N>` 是新的；`norm_version()` 先比基础版本再比 `N`，`2.9.2-apple.1` 大于 `2.8.1-apple.5`；iOS 的 `CFBundleVersion`（`CURRENT_PROJECT_VERSION`）只需在同一个 `CFBundleShortVersionString`（`MARKETING_VERSION`）内递增，TestFlight 在新的营销版本下接受从 `1` 开始的 build。
- **Git 标签**：`v<APP_VERSION>-apple.<apple_release>`（例如 `v2.8.1-apple.3`）。
- **同一 Release 下的两个附件（共用同一个 `<apple_release>` 编号 `N`）**：
  - macOS（Apple Silicon，已签名公证）：`LinkDownloader-<APP_VERSION>-mac.<apple_release>-macos-arm64.dmg`（例如 `LinkDownloader-2.8.1-mac.3-macos-arm64.dmg`）
  - iOS（未签名侧载包）：`LinkDownloader-<APP_VERSION>-ios.<apple_release>-unsigned.ipa`（例如 `LinkDownloader-2.8.1-ios.3-unsigned.ipa`）

### 版本比较与旧版兼容

- `apple/shared/app_update_apple.py` 的 `norm_version()` 统一解析 `-apple.N` / `-mac.N` / `-ios.N` 后缀为 `(base_tuple, N)`：
  - `2.8.1-apple.3` / `2.8.1-mac.3` / `2.8.1-ios.3` 均为 `((2, 8, 1), 3)`，严格大于 `2.8.1-mac.2` (`((2, 8, 1), 2)`) 与 `2.8.1` / `ios-v2.8.1` (`((2, 8, 1), 0)`)。
  - GitHub `/releases/latest` 按发布时间选取最新正式 Release（而非按标签字母序）。
- **已发布的旧版两端均可自动检测到新版本**：
  - 已安装的 `v2.8.1-mac.2` 客户端通过 `^LinkDownloader-(\d+(?:\.\d+)*(?:-mac\.\d+)?)-macos-arm64\.dmg$` 匹配 `LinkDownloader-2.8.1-mac.3-macos-arm64.dmg`，比较 `2.8.1-mac.3 > 2.8.1-mac.2` 并直接提示更新。
  - 已安装的 `ios-v2.8.1` 客户端通过 `^LinkDownloader-(\d+(?:\.\d+)*(?:-ios\.\d+)?)(?:-unsigned)?\.ipa$` 匹配 `LinkDownloader-2.8.1-ios.3-unsigned.ipa`，比较 `2.8.1-ios.3 > 2.8.1` 并直接提示更新。

## 发布步骤（标签构建、合并草稿、人工发布）

1. **递增版本号**
   - 上游基础版本没变：将 `apple/version.json` 的 `apple_release` 加 1。同步了新的上游版本时改为 `1`。
   - 将 `apple/version.json` 的 `ios_build` 和 `ios/project.yml` 的 `CURRENT_PROJECT_VERSION` 设为当前营销版本的下一个可用构建号。TestFlight 可能已占用较大的构建号。标签和公开附件名仍使用 `apple_release`，AltStore 的 buildVersion 使用 IPA 内的 iOS 构建号。
2. **配置 Mac 签名密钥**
   GitHub Actions 仓库设置以下五个 Secrets。`APPLE_CERTIFICATE` 是 Developer ID Application 私钥 `.p12` 的 Base64 编码，`APPLE_CERTIFICATE_PASSWORD` 是导出密码，`APPLE_ID` 是有公证权限的账户，`APPLE_PASSWORD` 是 App 专用密码，`APPLE_TEAM_ID` 是证书所属团队。限制发布标签的创建和修改权限。不要提交证书或密钥。
3. **提交并推送版本**
   通过 PR 同步 `app/__init__.py`、`apple/version.json` 和 `ios/project.yml`。版本检查通过后，由维护者给已合入 `apple` 的提交推送 `v<APP_VERSION>-apple.<N>` 标签。手动运行工作流生成 ad hoc 测试 DMG，并构建、检查未签名 IPA（该 IPA 不上传），不读取 Secrets。
   在本机运行 `package.sh` 默认生成测试版：名字带「测试版」和版本号，DMG 文件名带 `-test`，Bundle ID、数据和下载文件夹都和正式版分开，不能签名发布。在本机打正式包时，`apple/macos/package.sh` 和 `apple/macos/sign_and_notarize.sh` 都要加 `LD_RELEASE_BUILD=1`。iOS 的 `package_sideload.sh`、`build_local.sh` 同样默认生成测试版；`archive_testflight.sh` 没有这个变量会停下。GitHub 上打的包一律用正式名字，手动运行生成的测试 DMG 也没有「测试版」标记。
4. **审核工作流产物**
   标签工作流在临时钥匙串中签名、公证、装订 DMG 并验证 Gatekeeper，之后清理钥匙串。单独任务生成未签名侧载 IPA，并提供 `altstore-review` 产物。缺少密钥、公证失败或构建失败不会建草稿。通过 PR 同步核对过的 `ios/altstore-source.json`。同名 Release 或草稿已存在时请先人工核查。
5. **人工发布**
   工作流只创建一个包含签名 DMG 与未签名 IPA 的草稿。核对两个附件、SHA-256、AltStore 源并补齐发布说明后，手动点击 **Publish release**。不要运行 `make_release.sh` 参与本流程。

iOS 版不再提交苹果审核：不提交 TestFlight 外部测试，也不提交 App Store。TestFlight 只上传给内部测试组，做法不变。发布说明和公开文档不写会有公开的 TestFlight 链接。

TestFlight 仅在本机使用已有 Apple Distribution 证书和主 App、分享扩展各自的 App Store 描述文件手动签名。导出后，维护者同意本次上传，再由代理用 `xcodebuild -exportArchive` 上传；Apple ID 密码和登录由维护者本人处理。详见 [iOS 发布清单](../ios/RELEASE_CHECKLIST.md)。
