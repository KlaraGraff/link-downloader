# 链接解析下载器 v2.9.3-apple.2（macOS + iOS 合并发布） / LinkDownloader v2.9.3-apple.2 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.9.3-apple.1` 起的变化如下。

### 新功能

- [Mac 版] 任务列表和历史记录的右键菜单里新增「播放」，用内置播放器看下载好的视频。有同名弹幕文件时直接显示弹幕，可在工具栏开关（⌘D）和调整。双击和原来的「打开」方式不变。
- [Mac 版] 历史记录的下载记录里点一行，按 ⌘R 可在访达中显示文件。
- [iOS 版] 视频播放器换了新的控制按钮：关闭、AirPlay、前后 10 秒、播放暂停和进度条一起显示、一起淡出。连点快进或后退会累加，缓冲时显示转圈。
- [iOS 版] 播放器新增「…」菜单：弹幕开关和设置、播放速度、字幕（外挂和内嵌）、音轨。没有可选内容的项不显示。

### 修复

- [iOS 版] iPad 上从首页打开的页面会马上关掉、点侧栏没有反应。现在页面能正常打开，侧栏里当前页面有底色标记。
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
- [iOS 版] 新播放器暂时没有画中画按钮。
- [iOS 版] 打不开的视频没有提示。
- [iOS 版] 再次打开视频时，恢复的外挂字幕可能和内嵌字幕同时显示。

## 安装说明（中文）

### iOS 安装说明

- 我们已将此前的 iOS 版本提交至 **TestFlight 外部审核**，目前正在审核；按苹果对下载类应用的审核规则，有可能被拒。如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 通过之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.3-ios.2-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名，已通过 Apple 公证。
- 下载 `LinkDownloader-2.9.3-mac.2-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.3-mac.2-macos-arm64.dmg` | 124812552 | `65b977b73bf124d6ff2e4d01c87a0ff7ff845d995449a300451e170abd2fc896` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.3-ios.2-unsigned.ipa` | 46692061 | `f07db05c5c1d3f3b0514f1fb2b5579b2f1d67331e4477ce1f5f12a51236314d0` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.9.3-apple.1`)

#### New Features

- **[Mac]** A new 「播放」 (Play) item in the right-click menu of tasks and history opens downloaded videos in a built-in player. If a matching danmaku file exists, comments are shown; turn them on or off (⌘D) and adjust them in the toolbar. Double-click and the existing open actions work as before.
- **[Mac]** In download history, click a row and press ⌘R to show the file in Finder.
- **[iOS]** New video player controls: close, AirPlay, 10-second skip, play/pause and the progress bar appear and fade together. Repeated skips add up, and a spinner shows while buffering.
- **[iOS]** A new “…” menu holds danmaku switch and settings, playback speed, subtitles (external and embedded) and audio tracks. Items with nothing to choose are hidden.

#### Improvements

- **[Mac]** The list view in History uses a new list: older records load as you near the bottom, with no “显示更多” (Show more) button to click. Refreshing and paging keep your place, and the current row and ⌘R stay on the same record. After you delete the current record, the next one is not selected automatically.
- **[Mac]** The Downloads page uses a new list that only builds the cards you can see, even with many tasks. It looks and works the same.
- **[Mac]** On the Downloads page, Tab and Shift+Tab move through the buttons on each card (turn on “Keyboard navigation” in System Settings > Keyboard).
- **[Mac]** Icon-only buttons now have names for VoiceOver and other screen readers.

#### Fixes

- **[iOS]** On iPad, pages opened from Home closed at once and sidebar rows did nothing. Pages now stay open, and the current sidebar row is highlighted.
- **[Mac]** Double-clicking the delete button in History could remove two records or open the next one. It now removes only one.
- **[Mac]** When a task is downloaded again, its card shows the video title instead of the old file name.
- **[Mac]** The UI library is updated to PySide6 6.12.1, which fixes a cause of random crashes.

### Known Issues

- **[macOS]** When Chrome first opens for site login, macOS may say that LinkDownloader was prevented from modifying apps or accessing data. These alerts relate to Chrome starting up. You can usually continue signing in and downloading.
- **[macOS]** The built-in player only plays formats macOS supports. If an MKV or WebM file does not open, use 「打开文件」 in the task list or 「打开」 in History.
- **[macOS]** On the Downloads page, the page does not scroll by itself when the VoiceOver cursor moves to a task that is off screen.
- **[iOS]** The new player has no Picture in Picture button yet.
- **[iOS]** A video that cannot be opened shows no message.
- **[iOS]** When you reopen a video, a restored external subtitle may show together with an embedded one.

### iOS Installation

- We submitted an earlier iOS build for **TestFlight external review**, and it is still in review. It may be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- Until then, an **unsigned IPA** (`LinkDownloader-2.9.3-ios.2-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed with Apple Developer ID, notarized by Apple).
- Download `LinkDownloader-2.9.3-mac.2-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
