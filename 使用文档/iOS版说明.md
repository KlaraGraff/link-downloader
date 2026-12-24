# iOS 版说明（非官方移植）

> 使用前请先读 [Apple 版使用条款与免责声明](Apple版使用条款与免责声明.md)：只限合法、合理的个人用途，严禁用于侵权和其他违法用途。

> iOS 版仅作为学习和研究用途的源代码构建版本提供，不上架 App Store。iOS 版已提交 TestFlight 外部审核，正在审核；通过之前，请用未签名安装包（IPA）自行签名安装。每位使用者对自己的安装和使用行为负责。如果权利人认为本项目的任何内容不妥，请在本仓库提 Issue，我们核实后会及时删除或下架相关内容和版本。

在 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.8.1 与 [look00002a-web](https://github.com/look00002a-web/link-downloader) 的 macOS 移植基础上进行非官方 iOS 移植（仓库分支：`KlaraGraff/link-downloader` `ios`）。

> **重要非官方与 GPL-3.0 声明**
> - 原作者明确不接受 iOS 平台的 PR 且不提供 iOS 技术支持（见 [开发说明](开发说明.md)），**iOS 版的任何问题请勿向原项目提 Issue 或 PR**，请仅在当前 fork 仓库内反馈。
> - 本软件继续遵循 **GNU General Public License v3.0（GPL-3.0）** 开源协议：向他人分发安装包（IPA）时，必须同时提供对应的完整修改源码，并保留原作者署名与许可声明。
> - 受苹果 App Store 审核条款（5.2.3 第三方音视频下载、2.5.2 内核在线更新）以及 App Store 条款与 GPL-3.0 第 10 条冲突的影响，**本软件不会上架 App Store**。TestFlight 外部审核已提交，正在审核；通过之前仅能通过侧载方式安装。

---

## 系统要求

- **iPhone / iPad**：iOS 17.0 或更新版本（iOS 26.0 起额外支持系统级 `BGContinuedProcessingTask` 后台续传）。
- **AV1 2K/4K 硬解**：仅在搭载硬件 AV1 解码器的机型（如 iPhone 15 Pro / A17 Pro 及更新机型）上自动列出。

---

## 侧载安装步骤（推荐 AltStore / SideStore）

### 方式一：订阅 SideStore / AltStore 源（推荐，支持自动检测更新与自动续签）

1. 在电脑或 iPhone 上先安装好 [SideStore](https://sidestore.io/)（推荐，安装后可脱离电脑通过本机 VPN 自动续签）或 [AltStore](https://altstore.io/)。
2. 在 SideStore / AltStore 中进入 **Sources（软件源）→ 添加源（`+`）**，粘贴本 fork 的源地址：
   ```text
   https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
   ```
3. 在源列表中找到 **「链接解析下载器」**，点击安装并输入你的 Apple ID 完成签名。
4. 首次打开前，前往 iPhone **设置 → 通用 → VPN 与设备管理**，信任你的开发者证书。
5. **免费 Apple ID 说明**：免费个人账号签名的应用每 7 天过期一次、同一设备最多激活 3 个侧载 App；保持 SideStore / AltStore 自动刷新即可无感续签。拥有付费 Apple 开发者账号（$99/年）则有效期为 1 年。

### 方式二：手动侧载未签名 IPA

1. 前往本 fork 的 [Releases 页面](https://github.com/KlaraGraff/link-downloader/releases) 下载对应 Apple 合并发布（`v<版本>-apple.<N>`）中的 `LinkDownloader-<版本>-ios.<N>-unsigned.ipa`（或按文末步骤在本机编译生成）。
2. 使用 **SideStore**、**AltStore** 或 **Sideloadly** 导入该 `.ipa` 并使用自己的 Apple ID 签名安装到 iPhone。
3. 在 **设置 → 通用 → VPN 与设备管理** 中信任证书后即可打开使用。

---

## 与电脑版 / 安卓版的差异

| 功能模块 | iOS 版行为与限制 |
| --- | --- |
| **核心引擎** | 嵌入官方支持 iOS 的 CPython 3.13（BeeWare `Python.xcframework`），复用原版 `app/*.py` 与 `android_bridge.py`；网盘 / Telegram / 磁力通过 `gomobile bind` 编译的 `Pan.xcframework` 在同进程运行，**不依赖 ffmpeg** |
| **音视频合并** | 使用原生 `AVFoundation` 零重编码直通合并（H.264 / H.265 / AV1 + AAC）；HLS 的 MPEG-TS 通过 Go `mediacommon` 无损转封装为 MP4。因系统不支持 WebM / VP9，清晰度列表自动隐藏 VP9 |
| **保存位置** | 视频与图文默认保存到系统 **「照片」**（仅请求「添加照片」权限），同时可选存一份到 **「文件」→「我的 iPhone」→「链接解析下载器」**；字幕、弹幕 XML、评论、封面和网盘文件保存在「文件」对应子目录；不支持静默写入沙盒外任意目录，可用系统导出器导出到任意位置 |
| **后台下载** | 采用三层策略：① iOS 26+ 优先 `BGContinuedProcessingTask` 锁屏续传；② 直链视频切后台自动通过 `URLSession` 后台会话分块接力，回前台按偏移无损拼回 `.part`；③ HLS 分片、网盘与磁力切后台自动暂停，回前台从断点接着下 |
| **YouTube JS 验证** | 使用系统 `JavaScriptCore`（App 内无 JIT 解释执行）：同一播放器版本首次求解约 3–6 秒，命中缓存后约 0.1–0.2 秒 |
| **登录与 Cookie 加密** | 支持 B站电视端扫码、内嵌 `WKWebView` 网站登录与导入 `cookies.txt`；所有 Cookie 使用 CryptoKit AES-256-GCM 加密存储（`VDS1` 格式），密钥保存在 iOS 钥匙串中（`AfterFirstUnlockThisDeviceOnly`）。无法读取系统 Safari / Chrome 的 Cookie |
| **实况照片与 GIF** | 抖音实况图直接写入 iOS 原生 **实况照片（Live Photo）**；X 动图使用系统 `ImageIO` 压缩为 `≤ 1 MB` 的 GIF |
| **弹幕版与分享扩展** | B站弹幕版使用 `Metal` / `CoreImage` + 硬件 H.264 / HEVC 编码在前台生成；支持系统「分享」菜单（Safari / 第三方 App）直接把链接送回主 App 解析 |
| **Telegram** | 自编译版本不内置 Telegram API 凭据，首次使用需在 Telegram 登录页填入自己的 `api_id` 与 `api_hash`（申请方法见 [开发说明](开发说明.md)） |
| **内核与软件更新** | 解析内核（`yt-dlp`）支持应用内在线更新（稳定版 / 预览版）与一键恢复内置版本；App 本体无法自安装，通过设置页新版本提示 + AltStore / SideStore 源更新 |
| **深链接** | 支持 `linkdl://parse?url=<编码后的链接>` 直接唤起首页填入链接 |

---

## 本机自行构建与打包

环境要求：Apple Silicon Mac、Xcode 16+、`xcodegen`（`brew install xcodegen`）、Python 3.13、Go（用于构建 `Pan.xcframework`）。

```bash
# 1. 可选：自定义 Bundle ID 与开发者团队（用于在 Xcode 直接真机调试）
cp ios/Config/Local.xcconfig.example ios/Config/Local.xcconfig

# 2. 一键完成依赖准备、工程生成、模拟器构建 + 全量 XCTest + 未签名 Release 归档与 IPA 打包
ios/Scripts/build_local.sh
```

构建完成后产出：
- 归档包：`ios/Build/LinkDownloader.xcarchive`
- 未签名侧载安装包：`ios/Build/LinkDownloader-<版本>-ios.<N>-test-unsigned.ipa`

默认生成测试版：桌面名字是「链接测试版」，可以和正式版同时安装，不接收磁力、迅雷链接和种子文件。要打正式版，在命令前加 `LD_RELEASE_BUILD=1`，文件名里就没有 `-test`。

逐项自动化与真机验收用例表见 [ios/TESTING.md](../ios/TESTING.md)；整体架构与模块设计见 [ios/PLAN.md](../ios/PLAN.md)。
