# 链接解析下载器 v2.9.3-apple.3（macOS + iOS 合并发布） / LinkDownloader v2.9.3-apple.3 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.9.3-apple.1` 起的变化如下。

### 新功能

- [Mac 版] 任务列表和历史记录的右键菜单里新增「播放」，用内置播放器看下载好的视频。有同名弹幕文件时直接显示弹幕，可在工具栏开关（⌘D）和调整。双击和原来的「打开」方式不变。
- [Mac 版] 历史记录的下载记录里点一行，按 ⌘R 可在访达中显示文件。
- [iOS 版] 视频播放器换了新的控制按钮：关闭、AirPlay、前后 10 秒、播放暂停和进度条一起显示、一起淡出。连点快进或后退会累加，缓冲时显示转圈。
- [iOS 版] 播放器新增「…」菜单：弹幕开关和设置、播放速度、字幕（外挂和内嵌）、音轨。没有可选内容的项不显示。
- [iOS 版] 视频下载好以后，结果卡片的封面上会出现播放标志，点封面直接播放。以前点封面总是再存一张封面图。想存封面，请用卡片上的保存封面按钮。
- [iOS 版] 历史记录里的「分享」现在发送视频本身，不再只发网页链接；链接改用「分享链接」。
- [iOS 版] 下载保存完成后，首页会出现一条简短提示。

### 修复

- [iOS 版] iPad 上从首页打开的页面会马上关掉、点侧栏没有反应。现在页面能正常打开，侧栏里当前页面有底色标记。
- [iOS 版] 更新 App 后，以前保存在 App 文件夹里的视频和音频可能显示「丢失」，没下完的网盘任务会失败。现在能找到这些视频和音频，网盘任务可以继续。更新前已经失败的网盘任务，请点一次重试。
- [iOS 版] 暂停或取消后马上切到后台，下载可能自己继续。现在以你最后一次操作为准。
- [iOS 版] 切到后台时，一个停得慢的下载不再拖住其他下载。
- [iOS 版] App 在后台被系统关闭后，由系统下载完的视频会在下次打开时合并并保存，一般不用重新解析（X / Twitter 除外）。
- [iOS 版] 任务列表的文件损坏时，会保留原文件，尽量找回任务，并弹出提示。以前旧任务会直接消失，新任务也不会保存。
- [iOS 版] 「全部下载」会跳过已经单独下载的视频。
- [iOS 版] 历史记录左滑的按钮改名为「删除记录」；从历史记录打开存在「文件」里的视频，会用 App 自己的播放器。
- [Mac 版] 移动硬盘重新插上或电脑重启后，没下完的任务可能要从头下载，网盘任务还可能一直失败，并留下隐藏文件。现在可以接着下载。更新前就没下完的视频任务，仍可能从头下载一次。
- [Mac 版] 保存到 ExFAT 或 FAT32 硬盘时，网盘下载、多文件种子、转 GIF 和烧录弹幕会失败。现在可以完成。
- [Mac 版] 在 HFS+ 或 ExFAT 硬盘上，名称带重音字母或韩文等字符的任务不能接着下载，字幕也可能找不到。现在正常。
- [Mac 版] 视频、音频、图片和直播录制会先真正写进硬盘，再显示完成，减少刚完成就拔盘或断电时丢文件的情况。
- [Mac 版] 提取音频时暂停再继续，可能把不完整的 M4A 当成已完成。现在会重新提取。以前暂停过的任务，如果 M4A 不能正常播放，请重新下载。
- [Mac 版] 标题里有半个表情符号时，整个任务列表和这条历史记录可能都存不下来。现在能正常保存。
- [Mac 版] 历史记录文件损坏时，会保留原文件、新建一份并提示你。以前会一直没有历史记录，也没有提示。
- [Mac 版] 导入旧版数据后，新的网盘下载可能被误当成等待云备份的旧任务而上传；如果没有打开「保留本地文件」，本地文件还会移到废纸篓。现在不会。
- [Mac 版] 在历史记录里双击删除按钮，可能一次删掉两条记录，或顺带打开下一条。现在只删一条。
- [Mac 版] 任务重新下载时，卡片上的名称会换回视频标题，不再停留在旧文件名。
- [Mac 版] 界面库升级到 PySide6 6.12.1，修掉一类可能导致随机闪退的问题。

### 改进

- [Mac 版] 历史记录的列表视图换成新列表：滚到接近底部会自动加载更早的记录，不用再点「显示更多」；刷新和翻页后停在原来的位置，当前选中的记录和 ⌘R 不会跑到别的记录上。删除当前记录后不会自动选中下一条。
- [Mac 版] 下载页换成新列表：任务很多时，只生成看得见的那几张卡片。外观和用法不变。
- [Mac 版] 下载页的卡片按钮可以用 Tab 和 Shift+Tab 依次操作（需在「系统设置 → 键盘」打开「键盘导航」）。
- [Mac 版] 只有图标的按钮补上了名称，方便旁白识别。

## 已知问题

- [Mac 版] 首次打开 Chrome 登录网站时，macOS 可能提示「LinkDownloader 被阻止修改你 Mac 上的 App」或数据访问受阻。这些提示与 Chrome 启动时的操作有关，通常仍可继续登录和下载。
- [Mac 版] 内置播放器只能播放 macOS 系统支持的视频。MKV、WebM 等打不开时，请在任务列表选「打开文件」，或在历史记录选「打开」。
- [Mac 版] 用旁白朗读下载页时，移到屏幕外的任务，页面不会自动滚动过去。
- [Mac 版] 下载途中直接拔掉硬盘，任务会从头下载，旧的隐藏文件可能留在硬盘上。请先暂停任务，再推出硬盘。
- [Mac 版] 网盘和种子下载到 ExFAT 或 FAT32 硬盘时，最后要复制一次，剩余空间最好有文件大小的三倍左右。
- [Mac 版] 没有在 SMB 等网络硬盘上测试过。
- [iOS 版] 新播放器暂时没有画中画按钮。
- [iOS 版] 打不开的视频没有提示。
- [iOS 版] App 被系统关闭后才保存好的视频，不会出现在历史记录里，也没有字幕、弹幕、封面和简介。
- [iOS 版] 下载刚开始时点暂停或取消，偶尔要再点一次。
- [iOS 版] 上面的 iOS 改动主要在模拟器和自动测试里检查过，还没有在真 iPhone 或 iPad 上逐项试过。
- [iOS 版] 再次打开视频时，恢复的外挂字幕可能和内嵌字幕同时显示。

## 安装说明（中文）

### iOS 安装说明

- 我们已将此前的 iOS 版本提交至 **TestFlight 外部审核**，目前正在审核；按苹果对下载类应用的审核规则，有可能被拒。如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 通过之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.3-ios.3-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名，已通过 Apple 公证。
- 下载 `LinkDownloader-2.9.3-mac.3-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.3-mac.3-macos-arm64.dmg` | 124840587 | `80a329fd336d96836d5afafb646be1ad5f89161b328535688700f260d04afd96` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.3-ios.3-unsigned.ipa` | 46810043 | `02227dc40913a00685a37e527b750712fdc8ccae527df17c3d0cb628f1767673` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.9.3-apple.1`)

#### New Features

- **[Mac]** A new 「播放」 (Play) item in the right-click menu of tasks and history opens downloaded videos in a built-in player. If a matching danmaku file exists, comments are shown; turn them on or off (⌘D) and adjust them in the toolbar. Double-click and the existing open actions work as before.
- **[Mac]** In download history, click a row and press ⌘R to show the file in Finder.
- **[iOS]** New video player controls: close, AirPlay, 10-second skip, play/pause and the progress bar appear and fade together. Repeated skips add up, and a spinner shows while buffering.
- **[iOS]** A new “…” menu holds danmaku switch and settings, playback speed, subtitles (external and embedded) and audio tracks. Items with nothing to choose are hidden.
- **[iOS]** Once a video is downloaded, its cover on the result card shows a play sign, and a tap plays the video. Before, a tap always saved the cover picture. To save the cover, use the save-cover button on the card.
- **[iOS]** 「分享」 (Share) in History now sends the video itself instead of the web link. The link has its own item, 「分享链接」.
- **[iOS]** A short message on the home page tells you when a download is saved.

#### Improvements

- **[Mac]** The list view in History uses a new list: older records load as you near the bottom, with no “显示更多” (Show more) button to click. Refreshing and paging keep your place, and the current row and ⌘R stay on the same record. After you delete the current record, the next one is not selected automatically.
- **[Mac]** The Downloads page uses a new list that only builds the cards you can see, even with many tasks. It looks and works the same.
- **[Mac]** On the Downloads page, Tab and Shift+Tab move through the buttons on each card (turn on “Keyboard navigation” in System Settings > Keyboard).
- **[Mac]** Icon-only buttons now have names for VoiceOver and other screen readers.

#### Fixes

- **[iOS]** On iPad, pages opened from Home closed at once and sidebar rows did nothing. Pages now stay open, and the current sidebar row is highlighted.
- **[iOS]** After an app update, videos and audio saved in the app's folder could show as missing, and unfinished cloud-drive tasks failed. The files are found again and the tasks can continue. If a cloud-drive task had already failed before this update, tap retry once.
- **[iOS]** A download could carry on by itself if you paused or cancelled it and left the app right away. Your last action now counts.
- **[iOS]** When you leave the app, one download that is slow to stop no longer holds up the others.
- **[iOS]** If iOS closes the app while the system is downloading, the finished video is merged and saved the next time you open the app, usually without parsing the link again (not for X / Twitter).
- **[iOS]** If the task list file is damaged, the app keeps the file, recovers the tasks it can read and tells you. Before, old tasks disappeared and new ones were not saved.
- **[iOS]** 「全部下载」 (Download all) skips videos you already downloaded one by one.
- **[iOS]** The swipe action in History is now called 「删除记录」 (Delete record), and videos kept in Files open from History in the app's own player.
- **[Mac]** After an external drive was plugged in again or the Mac restarted, unfinished downloads could start over, cloud-drive tasks could keep failing, and hidden files stayed behind. They can now continue. A video task left unfinished before this update may still start over once.
- **[Mac]** On ExFAT and FAT32 drives, cloud-drive downloads, multi-file torrents, GIF conversion and burning danmaku failed. They now finish.
- **[Mac]** On HFS+ and ExFAT drives, tasks with accented, Korean or similar names could not continue, and their subtitles could be missed. Both now work.
- **[Mac]** Videos, audio, pictures and live recordings are fully written to the drive before they show as done. This lowers the risk of losing a file if the drive is unplugged or the power fails right after.
- **[Mac]** Pausing while the app extracts audio and then continuing could save an incomplete M4A as finished. It now extracts again. If an M4A from a paused task does not play properly, download it again.
- **[Mac]** A title with half an emoji could stop the whole task list and that history record from being saved. Both are now saved.
- **[Mac]** If the history file is damaged, the app keeps it, starts a new one and tells you. Before, history stayed unavailable without a message.
- **[Mac]** After importing data from an old version, a new cloud-drive download could be mistaken for an old task waiting for cloud backup and be uploaded; with "keep local files" off, the local file was also moved to the Trash. This no longer happens.
- **[Mac]** Double-clicking the delete button in History could remove two records or open the next one. It now removes only one.
- **[Mac]** When a task is downloaded again, its card shows the video title instead of the old file name.
- **[Mac]** The UI library is updated to PySide6 6.12.1, which fixes a cause of random crashes.

### Known Issues

- **[macOS]** When Chrome first opens for site login, macOS may say that LinkDownloader was prevented from modifying apps or accessing data. These alerts relate to Chrome starting up. You can usually continue signing in and downloading.
- **[macOS]** The built-in player only plays formats macOS supports. If an MKV or WebM file does not open, use 「打开文件」 in the task list or 「打开」 in History.
- **[macOS]** On the Downloads page, the page does not scroll by itself when the VoiceOver cursor moves to a task that is off screen.
- **[macOS]** If you unplug a drive during a download, the task starts over and old hidden files may stay on the drive. Pause the task and eject the drive first.
- **[macOS]** Cloud-drive and torrent downloads to ExFAT or FAT32 drives are copied once at the end. Keep about three times the file size free.
- **[macOS]** Not tested on SMB or other network drives.
- **[iOS]** The new player has no Picture in Picture button yet.
- **[iOS]** A video that cannot be opened shows no message.
- **[iOS]** A video saved after iOS closed the app does not appear in History and has no subtitles, danmaku, cover or description.
- **[iOS]** If you pause or cancel just as a download starts, you may need to tap a second time.
- **[iOS]** The iOS changes above were checked mainly in the simulator and by automated tests, not one by one on a real iPhone or iPad.
- **[iOS]** When you reopen a video, a restored external subtitle may show together with an embedded one.

### iOS Installation

- We submitted an earlier iOS build for **TestFlight external review**, and it is still in review. It may be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- Until then, an **unsigned IPA** (`LinkDownloader-2.9.3-ios.3-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed with Apple Developer ID, notarized by Apple).
- Download `LinkDownloader-2.9.3-mac.3-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
