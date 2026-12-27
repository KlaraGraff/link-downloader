# 链接解析下载器 v2.9.8-apple.1（macOS + iOS 合并发布） / LinkDownloader v2.9.8-apple.1 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.8 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.9.3-apple.3` 起的变化如下。这一版合并了原项目 [2.9.5](https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.5)、[2.9.7](https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.7) 和 [2.9.8](https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.8) 的更新，也包含 Apple 版自己的修复。

### 重要：视频可能少约 2 秒

- **`v2.9.3-apple.3` 和更早的版本，Mac 和 iOS 都有这个问题**：下载分段视频时暂停再继续，如果正好停在一小段刚下完的时候，成品可能少约 2 秒，任务仍显示「已完成」。
- 这一版会把那一小段重新下载，不再漏掉。
- 已经下载好的视频不会自动补上。如果任务里写着「有 1 小段视频（约 2 秒）一直下不下来，已跳过」，或者播放时发现少了一小段，请重新下载。
- iOS 版下载这类视频时，切到别的 App 也可能让下载自动暂停，所以没有手动暂停过的视频也可能受影响。

### Mac 和 iOS 都有

- 修复下载停在 99% 或四分之三左右不动的问题。太慢或没有反应的连接，会自动换一条接着下。
- 网很慢，或者网站反应慢时，下载更稳。信号恢复后接着下，不用从头来。
- 修复暂停再继续、断网重连后，有些视频后半段坏掉或少一段，却显示「已完成」的问题。
- 网站忙的时候只回一句话，不会再被当成视频存下来。
- 修复只下载其中一段时，开头早了十几秒，或者没下全也显示完成的问题。
- Telegram 频道和群组里，以前找不到或提示不能保存的一些视频和图片，现在可以下载。

以前下坏的视频修不回来，请重新下载一次。

### Mac 版新功能

- 支持 Pixiv：登录后可以保存插画、漫画的原图，把小说存成 TXT。也可以从作者主页批量挑选。
- 抖音能选到作者上传的更高清晰度，最高 4K 和 60 帧。**有 4K 的作品默认会下 4K，一条可能有几百 MB**。想省空间，在输入框右下方的「清晰度」里选 1080p。解析时会在后台打开作品网页，慢几秒。
- 粘贴抖音作者主页的链接，可以勾选里面的作品一起下载。抖音的评论也能导出。
- 支持 UC 网盘和迅雷云盘的分享链接。磁链也可以交给迅雷云盘解析。
- Telegram 可以选一对一私聊，也多了图片和动图分类。
- B 站 UP 主主页可以批量下载图文投稿。
- 能下载汽水音乐的单曲，歌名和歌词写在文件里。会员歌只有试听。
- 历史记录可以「多选」，批量重新解析或删除。删除记录不会删除下载好的文件。
- 下载页加了「全部取消」。

原项目新加的「AI 助手」只支持 Windows，Mac 版里没有。

### Mac 版修复

- 下载的最后一步遇到硬盘错误时，任务可能怎么重试都失败，也可能多存一份，或者把文件留在隐藏文件夹里。现在重试会接着做完最后一步，一般不用重新下载。
- 下载视频或提取音频时，如果 App 被强制退出或闪退，没下完的文件会一直留在隐藏文件夹里占空间。现在重新下载或取消任务时会清理。更新前已经留下的文件不会自动清理。
- 分段视频下到一半时退出或闪退，下次打开可能误报任务列表「有损坏」。现在不会误报。
- 只下载视频的其中一段时，断网会被误报成「写入磁盘失败」，也不会重试。现在会按网络问题重试。

- 合并视频、转 MP3 时可以取消。转到一半时退出，重新打开会接着做。
- 标题一样的几篇图文会分开存，不再混在一个文件夹里。

### iOS 版修复

- App 被系统关闭后，如果后台下载正好在你重新打开 App 之前完成，任务可能失败，并要求重新解析。现在会正常合并并保存（X / Twitter 除外）。
- App 被系统关闭后重新打开，系统还在下载的任务点「继续」会失败，并要求重新解析。现在会接着下载，完成后保存（X / Twitter 除外）。

### iOS 版还没有的功能

原项目的这些新功能需要新的界面，这一版还没有加入：UC 网盘、迅雷云盘、Pixiv、抖音作者主页和抖音评论、抖音 1080p 以上的清晰度、Telegram 私聊、历史记录多选。打开 UC、迅雷和 Pixiv 链接时会直接说明还不支持。

## 已知问题

- [Mac 版] Pixiv、UC、迅雷和抖音主页要在独立的 Chrome 或 Edge 窗口里打开网页。这些功能只做过自动测试，还没有用真实账号在 Mac 上试过。
- [Mac 版] 迅雷云盘会占用你自己的空间和额度。需要转存时，会放到「PanDL临时转存（可删除）」文件夹，下载完成后把确认属于这个任务的副本移到回收站。磁链「存云盘并下载」会保存整个种子，云端副本会留着。

- [Mac 版] 首次打开 Chrome 登录网站时，macOS 可能提示「LinkDownloader 被阻止修改你 Mac 上的 App」或数据访问受阻。这些提示与 Chrome 启动时的操作有关，通常仍可继续登录和下载。
- [Mac 版] 内置播放器只能播放 macOS 系统支持的视频。MKV、WebM 等打不开时，请在任务列表选「打开文件」，或在历史记录选「打开」。
- [Mac 版] 用旁白朗读下载页时，移到屏幕外的任务，页面不会自动滚动过去。
- [Mac 版] 下载途中直接拔掉硬盘，任务会从头下载，旧的隐藏文件可能留在硬盘上。请先暂停任务，再推出硬盘。
- [Mac 版] 硬盘没接上时点任务右边的叉，任务会取消，但没下完的文件会留在硬盘的隐藏文件夹（「.vd-」开头）里。想清理干净，请先接上硬盘，再取消任务。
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

- 我们已将此前的 iOS 版本提交至 **TestFlight 外部审核**，目前还没有收到通过的结果；按苹果对下载类应用的审核规则，有可能被拒。如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 通过之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.8-ios.1-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名，已通过 Apple 公证。
- 下载 `LinkDownloader-2.9.8-mac.1-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.8-mac.1-macos-arm64.dmg` | 125469351 | `a375489773d8b95dc16169bd92bc276ff7aabcfd919ccd5f95f5ca9d2f2cba17` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.8-ios.1-unsigned.ipa` | 47886552 | `2c87a664181a3822cfb9a18ae247dc765a911874b1c31582de5e31d4fe182a6d` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.8). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.9.3-apple.3`)

This version brings in the original project's updates [2.9.5](https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.5), [2.9.7](https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.7) and [2.9.8](https://github.com/MoyerZhang-Claude/link-downloader/releases/tag/v2.9.8), plus fixes of our own.

#### Important: a video could miss about 2 seconds

- **`v2.9.3-apple.3` and earlier have this problem on both Mac and iOS.** Some videos are downloaded in small pieces. If you paused just as one piece was complete and then continued, the finished video could miss about 2 seconds, and the task still showed as done.
- This version downloads that piece again, so nothing is left out.
- Videos you already have are not repaired. If the task says 「有 1 小段视频（约 2 秒）一直下不下来，已跳过」 (one short piece was skipped), or the video skips a short part, download it again.
- On iOS, switching to another app can also pause this kind of download, so videos you never paused yourself can be affected too.

#### Both Mac and iOS

- Downloads no longer stop at 99% or at about three quarters. A connection that is too slow or silent is replaced, and the download goes on.
- Downloads are steadier on slow networks and slow sites. They continue when the signal is back.
- After a pause or a lost connection, some videos had a broken or missing part but showed as done. This is fixed.
- A short "busy" reply from a site is no longer saved as a video.
- Downloading only part of a video no longer starts several seconds early, and no longer shows as done when something is missing.
- Some videos and pictures in Telegram channels and groups that were not found, or could not be saved, now can be.

Videos that were already damaged can't be repaired. Please download them again.

#### New on Mac

- Pixiv: after signing in, save original pictures and manga, and save novels as TXT. You can also pick many works from an artist's page.
- Douyin: choose the higher qualities the author uploaded, up to 4K and 60 fps. **Works with 4K are downloaded in 4K by default, which can be several hundred MB each.** To save space, choose 1080p under 「清晰度」 at the bottom right of the input box. Parsing takes a few seconds longer, because the work's page is opened in the background.
- Paste a link to a Douyin author's page to pick several works. Douyin comments can be exported too.
- UC Drive and Xunlei Cloud share links. Magnet links can also be read through Xunlei Cloud.
- Telegram: open one-to-one chats, and new groups for pictures and GIFs.
- Bilibili: download picture posts from a creator's page in one go.
- Single songs from Qishui Music, with title and lyrics in the file. Members-only songs are a preview only.
- History: 「多选」 lets you parse again or delete many records. Deleting records does not delete downloaded files.
- Downloads: 「全部取消」 cancels everything that is not finished.

The original project's new AI assistant works on Windows only and is not in the Mac version.

#### Mac Fixes

- After a disk error at the last step of a download, every retry could fail, a second copy could be saved, or the file could stay in a hidden folder. A retry now finishes the last step, usually without downloading again.
- If the app was force-quit or crashed while downloading a video or extracting audio, unfinished files stayed in a hidden folder and used disk space. They are now removed when you download again or cancel the task. Files left behind before this update are not removed automatically.
- After quitting or crashing halfway through a video downloaded in pieces, the app could wrongly say that the task list was damaged. It no longer does.

- Merging a video or converting to MP3 can be cancelled. If you quit halfway, it goes on the next time you open the app.
- Picture posts with the same title are saved separately, no longer mixed in one folder.
- When you download only part of a video, a lost connection is no longer reported as a disk write error. The app now treats it as a network problem and retries.

#### iOS Fixes

- If iOS closed the app and a background download finished just before you opened it again, the task could fail and ask you to parse the link again. The video is now merged and saved (not for X / Twitter).
- If iOS closed the app and you tapped continue while the system was still downloading, the task failed and asked you to parse the link again. It now goes on and is saved when complete (not for X / Twitter).

#### Not on iOS Yet

These new features need new screens and are not in this version: UC Drive, Xunlei Cloud, Pixiv, Douyin author pages and comments, Douyin above 1080p, Telegram one-to-one chats, and selecting many History records. UC, Xunlei and Pixiv links show a message that they are not supported yet.

### Known Issues

- **[macOS]** Pixiv, UC, Xunlei and Douyin author pages open in a separate Chrome or Edge window. These features passed automated tests only. We have not tried them on a Mac with real accounts.
- **[macOS]** Xunlei Cloud uses your own space and quota. When a copy is needed, it goes into 「PanDL临时转存（可删除）」, and copies confirmed as belonging to the task are moved to the trash when the download is done. For magnet links, 「存云盘并下载」 saves the whole torrent and keeps the cloud copy.

- **[macOS]** When Chrome first opens for site login, macOS may say that LinkDownloader was prevented from modifying apps or accessing data. These alerts relate to Chrome starting up. You can usually continue signing in and downloading.
- **[macOS]** The built-in player only plays formats macOS supports. If an MKV or WebM file does not open, use 「打开文件」 in the task list or 「打开」 in History.
- **[macOS]** On the Downloads page, the page does not scroll by itself when the VoiceOver cursor moves to a task that is off screen.
- **[macOS]** If you unplug a drive during a download, the task starts over and old hidden files may stay on the drive. Pause the task and eject the drive first.
- **[macOS]** If you click the X on a task while its drive is disconnected, the task is canceled, but its unfinished files stay on the drive in a hidden folder whose name starts with `.vd-`. To remove them too, reconnect the drive before you cancel the task.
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

- We submitted an earlier iOS build for **TestFlight external review** and have no approval yet. It may be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- Until then, an **unsigned IPA** (`LinkDownloader-2.9.8-ios.1-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed with Apple Developer ID, notarized by Apple).
- Download `LinkDownloader-2.9.8-mac.1-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
