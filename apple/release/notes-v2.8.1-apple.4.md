# 链接解析下载器 v2.8.1-apple.4（macOS + iOS 合并发布） / LinkDownloader v2.8.1-apple.4 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.8.1 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 中文说明

### 更新内容（自 `v2.8.1-mac.2` / `ios-v2.8.1` 起）

- **[Apple 合并发布]** 从本版本起，macOS 与 iOS 合并在同一个 GitHub Release（`v2.8.1-apple.4`）下发布；安装包文件名保持兼容，已安装 `v2.8.1-mac.2` 或 `ios-v2.8.1` 的用户仍可在应用内自动收到更新提示。
- **[iOS 后台下载修复]** 切到后台或锁屏后，下载会交由系统在后台持续进行，回到应用后自动无缝接管续传；iOS 26 及以上支持在系统层显示后台下载进度；大体积下载在后台完成并准备好合并时会发送通知提醒；合并阶段显示明确进度。
- **[iOS 合并提速]** 新增基于 `mp4ff`（MIT 协议）的线性流式 MP4/fMP4 合并器，显著加快 B站等大体积视频的合并速度；遇到不兼容流时自动回退到原生 AVFoundation 合并。
- **[iOS 失败保留已下载文件]** 合并或保存到相册失败时不再删除已下载的音视频分片，点击重试会直接复用本地已下载文件，无需重新下载。
- **[iOS 流量提醒修复]** 仅在纯蜂窝移动网络下触发流量确认弹窗，不再误将 Wi-Fi 识别为蜂窝流量，并记住「等连上 Wi-Fi」选择不再反复弹窗。
- **[iOS 钥匙串持久化修复]** 应用加密密钥与登录凭据改回保存在系统钥匙串中，重启应用后不再丢失登录状态。
- **[iOS 更新说明优化]** 设置与更新检查页现仅展示与 iOS 相关的更新条目、格式化后的发布日期及完整 Apple 版本号（如 `2.8.1-apple.4`）。
- **[macOS 关于页链接修复]** 「关于」弹窗中的 GitHub 链接现指向 Apple 版移植仓库（`KlaraGraff/link-downloader`）。
- **[通用视频嗅探增强]** 更多内嵌播放器或由 JS 动态加载的视频页面现可被正确嗅探解析。
- **[隐私政策]** 新增 [Apple 版隐私政策](https://github.com/KlaraGraff/link-downloader/blob/apple/apple/PRIVACY.md)（不收集任何用户数据）。
- **[测试隔离]** 自动化测试（Python / Swift / Go / macOS）不再触碰真实用户数据目录、系统钥匙串或废纸篓。

### iOS 安装说明

- 我们已将 iOS 版提交至 **TestFlight 外部审核**，但按苹果对下载类应用的审核规则大概率会被拒；如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 在此之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.8.1-ios.4-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统。
- 下载 `LinkDownloader-2.8.1-mac.4-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

<!-- 正式发布前将使用最终构建与公证产物更新大小与 SHA-256 -->

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.8.1-mac.4-macos-arm64.dmg` | TBD | `TBD` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.8.1-ios.4-unsigned.ipa` | TBD | `TBD` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.8.1). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.8.1-mac.2` / `ios-v2.8.1`)

- **[Unified Apple Release]** macOS and iOS are now published together in a single GitHub Release (`v2.8.1-apple.4`), with compatible asset names so existing `v2.8.1-mac.2` and `ios-v2.8.1` installations continue to receive in-app update notifications automatically.
- **[iOS Background Download Fix]** Downloads now continue in the background via the system and resume seamlessly when you return to the app; iOS 26+ displays system download progress; a notification alerts you when a large download is ready to merge; and determinate progress is shown while merging.
- **[iOS Faster Video Merging]** Added a new linear streaming MP4/fMP4 merger powered by `mp4ff` (MIT license), making large Bilibili and other segmented video merges much faster, with automatic fallback to AVFoundation.
- **[iOS Keep Downloads on Failure]** Downloaded media streams are now preserved if merging or saving fails, so retrying reuses the already-downloaded files instead of downloading them again.
- **[iOS Cellular Prompt Fix]** Only prompts for mobile-data confirmation on active cellular-only connections (no false prompts on Wi-Fi) and remembers choosing "Wait for Wi-Fi" without re-prompting.
- **[iOS Keychain Persistence Fix]** Encryption keys and login credentials are now persisted in the system Keychain so sessions survive app restarts.
- **[iOS Update Screen Polish]** The update check and About screens now show iOS-relevant release notes, formatted release dates, and the full Apple version number (e.g., `2.8.1-apple.4`).
- **[macOS About Link Fix]** The GitHub link in the About dialog now points to the Apple fork repository (`KlaraGraff/link-downloader`).
- **[Better Video Page Sniffing]** More web pages with embedded or JavaScript-loaded videos can now be sniffed and parsed.
- **[Privacy Policy]** Added the [Apple Builds Privacy Policy](https://github.com/KlaraGraff/link-downloader/blob/apple/apple/PRIVACY.md) (zero data collection).
- **[Test Isolation]** Automated test suites (Python, Swift, Go, macOS) no longer touch real user data directories, Keychain items, or Trash.

### iOS Installation

- We have submitted the iOS build for **TestFlight external review**. It is likely to be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- In the meantime, an **unsigned IPA** (`LinkDownloader-2.8.1-ios.4-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later.
- Download `LinkDownloader-2.8.1-mac.4-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
