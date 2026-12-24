# iOS 发布与 TestFlight 操作清单（给 maple）

> 适用仓库：`KlaraGraff/link-downloader`（非官方 iOS 移植分支，GPL-3.0）。
> 本清单所有脚本均只在本机执行构建与导出，**不会自动上传 App Store Connect，也不会自动发布 GitHub Release 或更新线上软件源**；最终发布渠道由你本人决定；TestFlight 上传须经你同意后，由代理执行（见下文第 3 步）。

---

## 两个编译期分发变体速览

应用名称、Bundle ID 与 App Group 统一定义在 `ios/Config/Base.xcconfig`（可由 `ios/Config/Local.xcconfig` 覆盖），主 App、ShareExtension 与全部脚本共用同一份配置：

| 变体（`LD_DISTRIBUTION`） | 编译方案 / 配置 | 行为差异 | 适用场景 |
| --- | --- | --- | --- |
| `testflight` | `LinkDownloader-TestFlight` / `ReleaseTestFlight` | 编译期关闭解析内核在线更新（规避 App Review **2.5.2**），隐藏设置页及错误卡片中的内核更新与侧载更新入口；**内置 `yt-dlp` 照常可用** | 付费开发者账号 TestFlight 内部测试（免审核） |
| `sideload`（默认） | `LinkDownloader` / `Release` | 保留完整功能（含 `yt-dlp` 在线内核更新与侧载新版本检查） | 未签名 IPA + AltStore / SideStore / Sideloadly 侧载 |

---

## 本机最新验证状态（2026-12-15，含真实网盘引擎）

- **网盘引擎 `Pan.xcframework`**：已通过 `ios/Scripts/build_pan.sh` 编出（109 MB：`ios-arm64` 37 MB + `ios-arm64_x86_64-simulator` 72 MB），在 `ios/project.yml` 中以静态链接（`embed: false`，避免 `gomobile` 生成的 `MinimumOSVersion = 100.0` 触发 App Store Connect / TestFlight 校验失败）正式接入主 App。若在干净工作区首次归档前尚未生成该框架，先执行 `ios/Scripts/build_pan.sh`。
- **Go 侧检查**：`pan/` 下 `go vet`（默认及 `-tags nowebtorrent,purego_utp`）与 `go test -tags nowebtorrent,purego_utp ./...` 14 个测试包全绿；`mobile/remux` 3/3 通过。
- **iOS 模拟器全量测试（`ios/Scripts/build_local.sh`）**：
  - `sideload`：**147/147 XCTest 通过**（`LinkDownloaderTests` 50 + `CoreKitTests` 42 + `PanKitTests` 21 + `MediaKitTests` 34，含真实 `LivePanEngine` `ping`/`listTasks` 冒烟与 `RemuxTS + AVFoundation` 转封校验）。
  - `testflight`：**147/147 XCTest 通过**，未签名归档 `LinkDownloader-TestFlight-unsigned.ipa`（46 MB，47,814,629 bytes）。
- **侧载未签名 IPA（`ios/Scripts/package_sideload.sh`）**：已刷新至 `ios/Build/LinkDownloader-unsigned.ipa`（**46 MB，47,814,569 bytes**），并已同步更新本地 `ios/altstore-source.json`。

---

## 一、TestFlight 构建与上传步骤（早上按顺序做）

### 1. 准备已有的发行证书和两份描述文件

在本机安装团队 `J622D6994N` 共用的 **Apple Distribution** 证书和私钥。在 Apple Developer 中为 `io.github.klaragraff.linkdownloader` 和 `io.github.klaragraff.linkdownloader.ShareExtension` 分别安装有效的 App Store Connect 描述文件，两份均选择同一证书，启用 `group.io.github.klaragraff.linkdownloader`。在 App Store Connect 中核对主 App 记录。

在未跟踪的 `ios/Config/Local.xcconfig` 中填写以下三项，也可用同名环境变量。描述文件可填名称或 UUID。

```xcconfig
DEVELOPMENT_TEAM = J622D6994N
TESTFLIGHT_APP_PROFILE = io.github.klaragraff.linkdownloader AppStore 1220
TESTFLIGHT_SHARE_PROFILE = linkdownloader.ShareExtension AppStore 1220
```

### 2. 本机手动签名并导出

干净工作区先运行 `ios/Scripts/build_pan.sh`，再运行 `LD_RELEASE_BUILD=1 ios/Scripts/archive_testflight.sh`（没设这个变量会停下）。脚本预检描述文件和证书，用同一身份归档并导出 `ReleaseTestFlight`，不申请证书或更新描述文件。

### 3. 单独上传（维护者同意后由代理执行）

每次上传前先取得维护者同意。Apple ID 密码、登录和二次验证只由维护者本人处理：Xcode 里需已登录有上传权限的账户，遇到要求登录时停下交给维护者。

复制上一步生成的导出选项，把 `destination` 改为 `upload`，再用同一个归档上传：

```bash
cp ios/Build/TestFlight-ExportOptions.plist ios/Build/TestFlight-UploadOptions.plist
/usr/libexec/PlistBuddy -c "Set :destination upload" ios/Build/TestFlight-UploadOptions.plist
xcodebuild -exportArchive \
  -archivePath ios/Build/LinkDownloader-TestFlight.xcarchive \
  -exportPath ios/Build/TestFlight-Upload \
  -exportOptionsPlist ios/Build/TestFlight-UploadOptions.plist
```

### 4. 配置 TestFlight 内部测试组（Internal Testing，免审核）

1. 上传完成后，在 App Store Connect → 对应 App → **TestFlight** 页等待约 5–15 分钟完成构建处理。
2. 主应用的 `Info.plist` 已设置 `ITSAppUsesNonExemptEncryption = NO`，声明仅使用系统 HTTPS / TLS 与本地钥匙串加密，符合标准加密豁免条件。若仍提示「出口合规信息（Export Compliance）」，请核对本次构建中的该字段。
3. 在左侧 **内部测试（Internal Testing）** 新建测试组（例如「自用真机测试」），勾选刚才处理完成的构建版本。
4. **内部测试不需要苹果审核**，添加你自己及最多 100 名团队成员的 Apple ID 邮箱，手机端打开 **TestFlight** App 即可直接安装使用（每个构建有效期 90 天；进入「设置 → 关于与开源许可」可确认显示为 **TestFlight 版**，且「内核自检」内无在线更新入口）。

### 5. 提交 TestFlight 外部测试（External Testing）注意事项与 5.2.3 风险

> **高风险提醒（App Review 5.2.3 & GPL-3.0）**：
> - **条款 5.2.3（Audio/Video Downloading）**：苹果明确禁止未经授权从第三方视频平台（如 YouTube、B站 等）下载保存音视频内容。TestFlight **外部测试必须经过 Beta App Review 人工审核**，大概率会直接因 **5.2.3** 被拒；正式上架 App Store 基本不可能通过。
> - **GPL-3.0 冲突**：App Store 分发条款与 GPL-3.0 第 10 条存在兼容性争议，若仅限个人/内部 TestFlight 使用风险可控，不建议提交 App Store 公开发布。

如果你仍想试探一次外部测试审核：
1. 在 **TestFlight → 外部测试** 创建测试组并选择构建版本。
2. **测试信息（What to Test）** 建议写明：
   - 本构建为非官方开源工具测试版，已按 **2.5.2** 移除应用内在线更新脚本/代码功能，仅使用随包打包的内置解析模块；
   - 核心界面无需注册登录即可打开，可用公开无版权限制测试媒体链接验证解析与保存流程。
3. **备好退路**：一旦收到 5.2.3 驳回，不必反复申诉浪费时间，直接改用 **步骤 4 的内部测试**（自用/小圈子）或下方 **二、侧载兜底方案**。

---

## 二、侧载兜底方案（Sideload Fallback，无需过审）

如果你决定走侧载路线（或者外部 TestFlight 被 5.2.3 驳回）：

### 1. 本机生成未签名侧载 IPA 并同步本地源元数据

在仓库根目录执行：

```bash
LD_RELEASE_BUILD=1 ios/Scripts/package_sideload.sh
```

脚本会以 `LD_DISTRIBUTION=sideload` 归档未签名 Release 包，产出：
- 没设 `LD_RELEASE_BUILD=1` 时生成测试版：桌面名字是「链接测试版」，Bundle ID 以 `.test` 结尾，文件名带 `-test`，不改 AltStore 源，也不接收磁力、迅雷链接和种子文件。
- 未签名侧载包：`ios/Build/LinkDownloader-<版本>-ios.<N>-unsigned.ipa`
- 自动按实际构建的 `Info.plist` 版本号与 IPA 字节数，将新合并发布条目置顶写入本地 `ios/altstore-source.json`（保留历史 `ios-v2.8.1` 条目，仅修改本地文件，不推送、不发 Release）。

### 2. 安装到真机（本地离线即可）

- **SideStore（推荐） / AltStore**：将 `ios/Build/LinkDownloader-unsigned.ipa` 通过隔空投送（AirDrop）传到 iPhone，在 SideStore / AltStore 中点击 `+` 导入并用你的 Apple ID 签名安装；首次打开前到 **设置 → 通用 → VPN 与设备管理** 信任证书。
- **Sideloadly**：数据线连接 iPhone，在 Mac 上拖入 `ios/Build/LinkDownloader-unsigned.ipa` 签名安装。
- 免费 Apple ID 签名每 7 天过期一次（SideStore / AltStore 可自动续签）；付费开发者账号签名有效期为 1 年。

### 3. （仅在你本人拍板公开侧载分发后执行）

若确认面向他人公开侧载源：
1. 核对 `ios/altstore-source.json` 中的 `version`、`size` 与 `downloadURL`。
2. 遵循 GPL-3.0：确保对应版本的完整源码已在 `KlaraGraff/link-downloader` 公开，并保留原作者署名与非官方声明。
3. 公开发布按照 [Apple 发布步骤](../apple/RELEASING.md) 推送版本标签，由 CI 创建合并草稿，核对后人工发布。
