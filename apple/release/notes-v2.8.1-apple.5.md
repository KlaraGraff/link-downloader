# 链接解析下载器 v2.8.1-apple.5（macOS + iOS 合并发布） / LinkDownloader v2.8.1-apple.5 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.8.1 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.8.1-mac.2` / `ios-v2.8.1` 起的主要变化：

### 新功能

- [Apple 版] macOS 与 iOS 合并在同一个 GitHub Release（`v2.8.1-apple.5`）下发布，安装包文件名保持兼容，已安装 `v2.8.1-mac.2` 或 `ios-v2.8.1` 的用户可在应用内自动收到更新提示。
- [Apple 版] 新增 [Apple 版隐私政策](https://github.com/KlaraGraff/link-downloader/blob/apple/apple/PRIVACY.md)（不收集任何用户数据）。
- [iOS 版] 后台下载与续传全面升级：切到后台或锁屏后交由系统持续下载，回到应用无缝接管续传；iOS 26 及以上支持在系统层显示实时进度；大体积任务完成准备合并时推送通知提醒。
- [iOS 版] 新增基于 `mp4ff`（MIT 协议）的线性流式 MP4/fMP4 合并器，大幅加快 B站等大体积视频的合并速度；遇不兼容流时自动回退至原生 AVFoundation 合并。

### 改进

- [Apple 版] 增强通用网页视频嗅探评分，减少命中占位视频并提高 JS 动态加载播放器的解析成功率。
- [iOS 版] 合并阶段显示明确进度；更新检查与关于页仅展示 iOS 相关条目、格式化发布日期与完整 Apple 版本号（如 `v2.8.1-apple.5`）。
- [iOS 版] 导航与交互手感优化：设置页改为系统 Sheet 弹出，侧边栏抽屉仅在首页响应，下载列表左缘右滑直接返回上一页不再误呼出侧边栏；图库预览升级为系统「照片」风格的双指缩放与浏览体验。

### 修复

- [Mac 版] 「关于」弹窗中的 GitHub 链接现指向 Apple 版移植仓库（`KlaraGraff/link-downloader`）。
- [iOS 版] 合并或保存到相册失败时不再删除已下载的音视频分片，重试直接复用本地文件无需重下。
- [iOS 版] 修复流量提醒误判：仅在纯蜂窝移动网络下触发流量确认弹窗，并记住「等连上 Wi-Fi」选择不再反复弹出。
- [iOS 版] 修复系统钥匙串持久化，加密密钥与登录凭据在重启应用后不再丢失。
- [iOS 版] 修复扫一扫、登录与帮助弹窗的呈现及手势冲突，优化播放器封面与无障碍焦点。

## 安装说明（中文）

### iOS 安装说明

- 我们已将 iOS 版提交至 **TestFlight 外部审核**，但按苹果对下载类应用的审核规则大概率会被拒；如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 在此之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.8.1-ios.5-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名与公证。
- 下载 `LinkDownloader-2.8.1-mac.5-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.8.1-mac.5-macos-arm64.dmg` | 121845774 | `fd8905232706480a0f2d31275164d851df3bb2918a5e1e2171ed6a6e7c080fc7` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.8.1-ios.5-unsigned.ipa` | 46049829 | `b6c763ba9cc4de24217bdb57d049f64d5773d4418e3c4cd6f2e3158f57473c31` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.8.1). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.8.1-mac.2` / `ios-v2.8.1`)

#### New Features
- **[Apple]** macOS and iOS are now published together in a single GitHub Release (`v2.8.1-apple.5`), with compatible asset names so existing `v2.8.1-mac.2` and `ios-v2.8.1` installations continue to receive in-app update notifications automatically.
- **[Apple]** Added the [Apple Builds Privacy Policy](https://github.com/KlaraGraff/link-downloader/blob/apple/apple/PRIVACY.md) (zero data collection).
- **[iOS]** Upgraded background downloads: transfers continue in the background or when locked via system handoff and resume seamlessly in the foreground; iOS 26+ shows system-level progress; notifications alert you when large downloads are ready to merge.
- **[iOS]** Added a linear streaming MP4/fMP4 merger powered by `mp4ff` (MIT license) for significantly faster large-video merges, with automatic AVFoundation fallback.

#### Improvements
- **[Apple]** Improved generic video page sniffing with candidate scoring to skip placeholders and detect more JavaScript-loaded players.
- **[iOS]** Added determinate merge progress; polished the update check screen to display iOS-only release notes, formatted release dates, and the full Apple version (e.g. `v2.8.1-apple.5`).
- **[iOS]** Refined navigation and gestures: Settings now opens as a native sheet, the sidebar drawer is restricted to Home so the Downloads page swipes back cleanly instead of opening the drawer, and the gallery preview now supports Photos-style pinch zoom.

#### Fixes
- **[macOS]** Fixed the GitHub link in the About dialog to point to the Apple fork repository (`KlaraGraff/link-downloader`).
- **[iOS]** Preserved already-downloaded audio/video streams when merging or saving fails so retrying reuses local files instead of re-downloading.
- **[iOS]** Fixed cellular-data prompts to trigger only on active cellular-only connections (no false prompts on Wi-Fi) and to remember choosing "Wait for Wi-Fi".
- **[iOS]** Fixed Keychain persistence so encryption keys and login credentials survive app restarts.
- **[iOS]** Fixed scanner, login, and help sheet presentation, row swipe conflicts, player cover layout, and accessibility focus.

### iOS Installation

- We have submitted the iOS build for **TestFlight external review**. It is likely to be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- In the meantime, an **unsigned IPA** (`LinkDownloader-2.8.1-ios.5-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed and notarized with Apple Developer ID).
- Download `LinkDownloader-2.8.1-mac.5-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
