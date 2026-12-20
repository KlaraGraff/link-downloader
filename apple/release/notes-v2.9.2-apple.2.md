# 链接解析下载器 v2.9.2-apple.2（macOS + iOS 合并发布） / LinkDownloader v2.9.2-apple.2 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.9.2-apple.1` 起的变化如下。

### 修复

- [Mac 版] 以前，刚启动就退出应用，有时会清空整个任务列表，已下载的文件仍保留在磁盘上。现在即使在列表加载完之前退出，下次打开应用也能看到原来的任务。
- [Mac 版] 开启下载通知后，即使窗口不在前台，下载失败时也会再次收到提醒。

### 新功能

- [iOS 版] 再次打开没看完的视频时，会从上次停下的位置稍往前一点继续播放。也可以选择从头播放。

### 改进

- [Mac 版] 任务很多时，启动后恢复暂停的任务更快，保存列表时界面也更流畅。
- [iOS 版] 任务很多时，重新打开应用后恢复下载队列更快。同时下载多个文件时，列表中的进度更新也更流畅。

## 已知问题

- [Mac 版] 网站登录时会打开 Chrome。这时 macOS 可能弹出「LinkDownloader 被阻止修改你 Mac 上的 App」。这是 Chrome 被我们打开后想更新自己，被系统拦下了，我们的软件不会修改任何 App。可以忽略，不影响登录和下载。

## 安装说明（中文）

### iOS 安装说明

- 我们已将 iOS 版提交至 **TestFlight 外部审核**，但按苹果对下载类应用的审核规则大概率会被拒；如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 在此之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.2-ios.2-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名，公证待完成。
- 下载 `LinkDownloader-2.9.2-mac.2-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.2-mac.2-macos-arm64.dmg` | 122341102 | `d41ccf947f8caa28e20099cc76fab0a9587c8604d5faf0ca754c1e9a9358e69e` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.2-ios.2-unsigned.ipa` | 46440984 | `0c041b7b677a76ef33ead769809951811cc47c40c1ecd3b5b443a51215e70b29` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.9.2-apple.1`)

#### Fixes

- **[macOS]** Quitting just after launch could erase the entire task list. Downloaded files stayed on disk. Your tasks now reappear on the next launch even if you quit before the list finishes loading.
- **[macOS]** If you have download notifications enabled, you’ll once again get a warning when a download fails while the window is in the background.

#### New Features

- **[iOS]** When you reopen an unfinished video, playback resumes a little before where you left off. You can also choose to start from the beginning.

#### Improvements

- **[macOS]** Large lists of paused tasks load faster at startup, and the app stays more responsive while saving the list.
- **[iOS]** Large download queues recover faster when you reopen the app. Progress updates are smoother when several files are downloading at once.

### Known Issues

- **[macOS]** Site login opens Chrome. macOS may then show "LinkDownloader was prevented from modifying apps on your Mac". This is Chrome trying to update itself after we started it, and macOS blocking it. Our app does not modify any app. You can ignore it; login and downloads still work.

### iOS Installation

- We have submitted the iOS build for **TestFlight external review**. It is likely to be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- In the meantime, an **unsigned IPA** (`LinkDownloader-2.9.2-ios.2-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed with Apple Developer ID, notarization pending).
- Download `LinkDownloader-2.9.2-mac.2-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
