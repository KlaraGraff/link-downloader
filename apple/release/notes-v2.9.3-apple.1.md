# 链接解析下载器 v2.9.3-apple.1（macOS + iOS 合并发布） / LinkDownloader v2.9.3-apple.1 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.9.2-apple.2` 起的变化如下。

### 新功能

- [iOS 版] 播放视频时，可以在已下载的字幕之间切换，也可以关闭字幕。
- [iOS 版] 播放带有弹幕文件的 B 站视频时，可以随时显示或隐藏弹幕。
- [Mac 版] 新安装默认下载弹幕、默认不生成弹幕版。老用户保留原设置，可在设置里打开「下载弹幕」、关闭「生成「弹幕版」视频」。

### 修复

- [iOS 版] 一批照片或视频只保存了一部分时，重试会跳过已经存入「照片」的内容，避免重复保存。无法确定是否已保存时，会先询问你。
- [Mac 版] 全局快捷键现在使用 Mac 的按键设置。下载到移动硬盘或 U 盘时，遇到同名文件不会覆盖原文件。
- [iOS 版] 下载暂停或结束后，排队的任务能及时开始。在后台完成的下载会正确更新状态，保存失败后也能重试。
- [iOS 版] 下载视频片段时会检查收到的内容是否符合请求的范围。导出视频片段或 M4A 音频时，遇到卡住或文件不完整的情况会提示失败。
- [iOS 版] 网盘下载只会自动恢复被系统暂停的任务。你手动暂停的任务会保持暂停。

## 已知问题

- [Mac 版] 首次打开 Chrome 登录网站时，macOS 可能提示「LinkDownloader 被阻止修改你 Mac 上的 App」或数据访问受阻。这些提示与 Chrome 启动时的操作有关，通常仍可继续登录和下载。

## 安装说明（中文）

### iOS 安装说明

- 我们已将此前的 iOS 版本提交至 **TestFlight 外部审核**，但按苹果对下载类应用的审核规则大概率会被拒；如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 在此之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.3-ios.1-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名，已通过 Apple 公证。
- 下载 `LinkDownloader-2.9.3-mac.1-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.3-mac.1-macos-arm64.dmg` | 122381771 | `5c4301cea738bdb1c7d1dd9554b9b09d81084da39365319735095c8f10e14754` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.3-ios.1-unsigned.ipa` | 46767283 | `e30bf129b85557b8005c2444039b6b90d7cb41baebce735907384ebed9df700a` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.9.2-apple.2`)

#### New Features

- **[iOS]** Switch between downloaded subtitles or turn them off during playback.
- **[iOS]** Show or hide scrolling comments (danmaku) while watching a Bilibili video with a downloaded comment file.
- **[Mac]** New installs now download danmaku by default and no longer make the 弹幕版 by default. Existing users keep their saved settings. To get the new behaviour, turn on 「下载弹幕」 and turn off 「生成「弹幕版」视频」 in Settings.

#### Fixes

- **[iOS]** If only part of a batch made it into Photos, retrying skips items already saved to avoid duplicates. If the app can’t tell whether an item was saved, it asks you first.
- **[macOS]** Global shortcuts now use Mac key settings. Saving to a USB drive or external disk preserves existing files with the same name.
- **[iOS]** Queued downloads start promptly when another download pauses or finishes. Downloads completed in the background show the correct status, and you can retry a failed save.
- **[iOS]** The app checks that a server sends the requested part of a video. Clip and M4A exports now report an error if they stall or produce an incomplete file.
- **[iOS]** Only cloud drive downloads paused by the system resume automatically. Downloads you paused stay paused.

### Known Issues

- **[macOS]** When Chrome first opens for site login, macOS may say that LinkDownloader was prevented from modifying apps or accessing data. These alerts relate to Chrome starting up. You can usually continue signing in and downloading.

### iOS Installation

- We submitted an earlier iOS build for **TestFlight external review**. It is likely to be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- In the meantime, an **unsigned IPA** (`LinkDownloader-2.9.3-ios.1-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed with Apple Developer ID, notarized by Apple).
- Download `LinkDownloader-2.9.3-mac.1-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
