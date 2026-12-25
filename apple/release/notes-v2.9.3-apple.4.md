# 链接解析下载器 v2.9.3-apple.4（macOS + iOS 合并发布） / LinkDownloader v2.9.3-apple.4 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.9.3-apple.3` 起的变化如下。这一版只有修复，没有新功能。

### 重要：视频可能少约 2 秒

- **`v2.9.3-apple.3` 和更早的版本，Mac 和 iOS 都有这个问题**：下载分段视频时暂停再继续，如果正好停在一小段刚下完的时候，成品可能少约 2 秒，任务仍显示「已完成」。
- 这一版会把那一小段重新下载，不再漏掉。
- 已经下载好的视频不会自动补上。如果任务里写着「有 1 小段视频（约 2 秒）一直下不下来，已跳过」，或者播放时发现少了一小段，请重新下载。
- iOS 版下载这类视频时，切到别的 App 也可能让下载自动暂停，所以没有手动暂停过的视频也可能受影响。

### Mac 版修复

- 下载的最后一步遇到硬盘错误时，任务可能怎么重试都失败，也可能多存一份，或者把文件留在隐藏文件夹里。现在重试会接着做完最后一步，一般不用重新下载。
- 下载视频或提取音频时，如果 App 被强制退出或闪退，没下完的文件会一直留在隐藏文件夹里占空间。现在重新下载或取消任务时会清理。更新前已经留下的文件不会自动清理。
- 分段视频下到一半时退出或闪退，下次打开可能误报任务列表「有损坏」。现在不会误报。

### iOS 版修复

- App 被系统关闭后，如果后台下载正好在你重新打开 App 之前完成，任务可能失败，并要求重新解析。现在会正常合并并保存（X / Twitter 除外）。
- App 被系统关闭后重新打开，系统还在下载的任务点「继续」会失败，并要求重新解析。现在会接着下载，完成后保存（X / Twitter 除外）。

## 已知问题

- [Mac 版] 首次打开 Chrome 登录网站时，macOS 可能提示「LinkDownloader 被阻止修改你 Mac 上的 App」或数据访问受阻。这些提示与 Chrome 启动时的操作有关，通常仍可继续登录和下载。
- [Mac 版] 内置播放器只能播放 macOS 系统支持的视频。MKV、WebM 等打不开时，请在任务列表选「打开文件」，或在历史记录选「打开」。
- [Mac 版] 用旁白朗读下载页时，移到屏幕外的任务，页面不会自动滚动过去。
- [Mac 版] 下载途中直接拔掉硬盘，任务会从头下载，旧的隐藏文件可能留在硬盘上。请先暂停任务，再推出硬盘。
- [Mac 版] 网盘和种子下载到 ExFAT 或 FAT32 硬盘时，最后要复制一次，剩余空间最好有文件大小的三倍左右。
- [Mac 版] 转 GIF 或烧录弹幕时强制退出，会留下隐藏的临时文件夹。
- [Mac 版] 任务刚开始约 2 秒内被强制退出，临时文件仍可能留在隐藏文件夹里。
- [Mac 版] 没有在 SMB 等网络硬盘上测试过。
- [iOS 版] 新播放器暂时没有画中画按钮。
- [iOS 版] 打不开的视频没有提示。
- [iOS 版] App 被系统关闭后才保存好的视频，不会出现在历史记录里，也没有字幕、弹幕、封面和简介。
- [iOS 版] 后台下载没完成时点了暂停，之后 App 又被关闭，要重新解析才能继续。
- [iOS 版] 下载刚开始时点暂停或取消，偶尔要再点一次。
- [iOS 版] 上面的 iOS 修复只在自动测试里检查过，还没有在真 iPhone 或 iPad 上试过。
- [iOS 版] 再次打开视频时，恢复的外挂字幕可能和内嵌字幕同时显示。

## 安装说明（中文）

### iOS 安装说明

- 我们已将此前的 iOS 版本提交至 **TestFlight 外部审核**，目前正在审核；按苹果对下载类应用的审核规则，有可能被拒。如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 通过之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.3-ios.4-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名，已通过 Apple 公证。
- 下载 `LinkDownloader-2.9.3-mac.4-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.3-mac.4-macos-arm64.dmg` | 发布时填写 | 发布时填写 |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.3-ios.4-unsigned.ipa` | 发布时填写 | 发布时填写 |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.9.3-apple.3`)

This version only has fixes, no new features.

#### Important: a video could miss about 2 seconds

- **`v2.9.3-apple.3` and earlier have this problem on both Mac and iOS.** Some videos are downloaded in small pieces. If you paused just as one piece was complete and then continued, the finished video could miss about 2 seconds, and the task still showed as done.
- This version downloads that piece again, so nothing is left out.
- Videos you already have are not repaired. If the task says 「有 1 小段视频（约 2 秒）一直下不下来，已跳过」 (one short piece was skipped), or the video skips a short part, download it again.
- On iOS, switching to another app can also pause this kind of download, so videos you never paused yourself can be affected too.

#### Mac Fixes

- After a disk error at the last step of a download, every retry could fail, a second copy could be saved, or the file could stay in a hidden folder. A retry now finishes the last step, usually without downloading again.
- If the app was force-quit or crashed while downloading a video or extracting audio, unfinished files stayed in a hidden folder and used disk space. They are now removed when you download again or cancel the task. Files left behind before this update are not removed automatically.
- After quitting or crashing halfway through a video downloaded in pieces, the app could wrongly say that the task list was damaged. It no longer does.

#### iOS Fixes

- If iOS closed the app and a background download finished just before you opened it again, the task could fail and ask you to parse the link again. The video is now merged and saved (not for X / Twitter).
- If iOS closed the app and you tapped continue while the system was still downloading, the task failed and asked you to parse the link again. It now goes on and is saved when complete (not for X / Twitter).

### Known Issues

- **[macOS]** When Chrome first opens for site login, macOS may say that LinkDownloader was prevented from modifying apps or accessing data. These alerts relate to Chrome starting up. You can usually continue signing in and downloading.
- **[macOS]** The built-in player only plays formats macOS supports. If an MKV or WebM file does not open, use 「打开文件」 in the task list or 「打开」 in History.
- **[macOS]** On the Downloads page, the page does not scroll by itself when the VoiceOver cursor moves to a task that is off screen.
- **[macOS]** If you unplug a drive during a download, the task starts over and old hidden files may stay on the drive. Pause the task and eject the drive first.
- **[macOS]** Cloud-drive and torrent downloads to ExFAT or FAT32 drives are copied once at the end. Keep about three times the file size free.
- **[macOS]** Force-quitting while a GIF is made or danmaku is burned in leaves a hidden temporary folder.
- **[macOS]** If the app is force-quit within about 2 seconds after a task starts, temporary files can still stay in a hidden folder.
- **[macOS]** Not tested on SMB or other network drives.
- **[iOS]** The new player has no Picture in Picture button yet.
- **[iOS]** A video that cannot be opened shows no message.
- **[iOS]** A video saved after iOS closed the app does not appear in History and has no subtitles, danmaku, cover or description.
- **[iOS]** If you pause an unfinished background download and the app is then closed, you need to parse the link again to continue.
- **[iOS]** If you pause or cancel just as a download starts, you may need to tap a second time.
- **[iOS]** The iOS fixes above were checked only by automated tests, not on a real iPhone or iPad.
- **[iOS]** When you reopen a video, a restored external subtitle may show together with an embedded one.

### iOS Installation

- We submitted an earlier iOS build for **TestFlight external review**, and it is still in review. It may be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- Until then, an **unsigned IPA** (`LinkDownloader-2.9.3-ios.4-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed with Apple Developer ID, notarized by Apple).
- Download `LinkDownloader-2.9.3-mac.4-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
