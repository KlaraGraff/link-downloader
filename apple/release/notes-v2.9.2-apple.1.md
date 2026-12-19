# 链接解析下载器 v2.9.2-apple.1（macOS + iOS 合并发布） / LinkDownloader v2.9.2-apple.1 (macOS + iOS)

> **免责声明**：使用 Apple 版前请先阅读 [Apple 版使用条款与免责声明](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md)（基于 GPL-3.0 开源项目 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2 的非官方移植）。**只限合法、合理的个人用途，严禁用于侵权和其他违法用途。**

## 更新内容

自 `v2.8.1-apple.5` 起的主要变化：同步上游 2.9.0–2.9.2 中适用于 Mac 和 iOS 的改动，并补上 Apple 版自己的修复。

### 新功能

- [Apple 版] B站 图文可以解析下载了：动态里的图片和专栏文章，贴分享链接就行，可以全下，也可以只挑其中几张。
- [Apple 版] Iwara 的「原画」和「预览」分开列出，可以分别选择。
- [Mac 版] 保存位置菜单记住最近手选的 10 个文件夹；在解析记录里可以「多选解析」，一次把多条记录送回首页重新解析。
- [Mac 版] 合并音视频、转换格式时，卡片上显示做到百分之几和大约还要多久。

### 改进

- [Apple 版] 视频暂停后再继续时，换到另一家下载节点（B站 常见）也能接着下，不用从头下载；断网时先等网络恢复，分片视频断网后接着下。
- [Apple 版] 网盘任务被强行结束后，平台提供校验值的文件会从上次保存的进度接着下；网盘断网后会等待恢复，磁盘空间不足、登录失效时提示更具体。
- [Apple 版] 种子续传更可靠：重名文件分开保存，只勾选部分文件时不会写出没勾选的文件，最后几块没校验完时不会提前显示完成。
- [Apple 版] 网页解析会多等一会儿正片，减少只找到预览或占位小视频的情况；网页源码里转义过的视频地址也能找到。
- [Apple 版] 夸克大文件和大文件夹下载更可靠；同一批网盘或 Telegram 文件重复提交时先提醒。
- [Apple 版] 任务和设置保存更稳：写盘失败会重试，文件损坏时保留原文件并退回默认值。
- [Mac 版] 「关于」页可以查看随包第三方组件的许可原文。
- [Mac 版] 普通视频在本机合并、转换时不再占着下载名额，排队的任务可以接着下。
- [Mac 版] 退出更稳：按 ⌘Q、在程序坞点「退出」或注销时，先暂停任务、停下网盘引擎并保存任务和设置再退出；收尾最多等 9 秒，不会卡住。

### 修复

- [Mac 版] 不同图集里的同名图片以前可能互相覆盖。现在遇到重名会另取文件名，原图也会保留。
- [Mac 版] 导入旧版数据失败后，下次启动可能仍会导入部分内容。现在只会应用完整导入的数据，也不会重复导入。
- [iOS 版] 重新打开应用时，等待中的下载可能消失，续传也可能选错视频。现在会保留任务，续传或更新链接前先核对视频和网址，无法确认时请你重新选择。
- [iOS 版] 部分带 E-AC-3 音轨的视频转成 MP4 后会丢失声音。现在如果转换会丢失音轨，就保留原始 TS 文件。
- [iOS 版] 代理网址中的用户名和密码可能泄露。现在会拒绝这类网址，并清除以前保存的含账号密码的代理地址。
- [Apple 版] B站视频以前可能只下载到部分弹幕。现在会分段获取完整弹幕，如果获取失败，仍会保留能下载到的部分。
- [iOS 版] 下载 B站视频封面时，以前只保存图片。现在有简介的视频还会在封面旁保存一份简介文本。登录后默认选择账号可用的最高清晰度，同一清晰度优先选 AVC，其次是 HEVC。只有设备支持硬件播放 AV1 时，才会显示仅提供 AV1 的清晰度。
- [Apple 版] 修复 X（推特）手机端分享的动图链接（结尾带「/video/1」）解析失败的问题。
- [Apple 版] 网站用自己的方式加密的视频，现在会直接标明加了密、下不了，不再只显示一个看不懂的英文单词。
- [Apple 版] 同名视频会另存一份，不再覆盖原文件；删除历史记录会保留已下载的文件。
- [Apple 版] 网盘下载在 macOS 和 iOS 上能正常完成：上游 2.9.1 新加的安全改名只支持 Windows 和 Linux，我们补上了 macOS / iOS 的实现，不会在最后一步提示「下载完成但重命名文件失败」。
- [Mac 版] 修复网址里带「#」的网页，从历史记录重新解析时落到网站首页、找不到视频的问题。
- [iOS 版] 后台下载回到前台接手时，某个分片的进度记录损坏只会跳过这一个分片，不再让整个任务都对不上进度。
- [iOS 版] 应用内播放器现在会铺满屏幕，顶部不再被导航栏遮住。
- [iOS 版] 保存到「照片」的合并视频会用视频标题作为文件名，不再显示为「merged N」。长文件名会保留扩展名和完整的表情符号，存到「文件」时重名副本从「(2)」开始编号。

## 已知问题

- [Mac 版] 网站登录时会打开 Chrome。这时 macOS 可能弹出「LinkDownloader 被阻止修改你 Mac 上的 App」。这是 Chrome 被我们打开后想更新自己，被系统拦下了，我们的软件不会修改任何 App。可以忽略，不影响登录和下载。

## 安装说明（中文）

### iOS 安装说明

- 我们已将 iOS 版提交至 **TestFlight 外部审核**，但按苹果对下载类应用的审核规则大概率会被拒；如果通过审核，我们会第一时间在此补充 TestFlight 链接。
- 在此之前，本发布提供**未签名 IPA 安装包**（`LinkDownloader-2.9.2-ios.1-unsigned.ipa`）。我们不对 IPA 进行代签分发，因为对外分发已签名的 iOS 安装包存在法律风险，请使用你自己的 Apple ID 自行签名并侧载安装。
- 签名与侧载安装教程可参考开源社区持续维护的 **[SideStore](https://github.com/SideStore/SideStore)** 项目仓库（README 内附完整的安装、签名与自动续签文档）；安装 SideStore 或 AltStore 后，也可直接订阅本仓库软件源以获取后续更新：
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS 安装说明

- 适用于 Apple Silicon（M 系列芯片），macOS 15 及以上系统，已完成 Apple Developer ID 签名与公证。
- 下载 `LinkDownloader-2.9.2-mac.1-macos-arm64.dmg`，双击打开后将「链接解析下载器」拖入「应用程序」文件夹即可。

### 下载文件与校验（SHA-256）

| 平台 | 文件名 | 大小（字节） | SHA-256 |
| --- | --- | ---: | --- |
| macOS (Apple Silicon, macOS 15+) | `LinkDownloader-2.9.2-mac.1-macos-arm64.dmg` | 122329086 | `241a23b02c874c5673ab6dcf82e2d86c982a823403b1b53835ae26bbc15a7027` |
| iOS 未签名侧载 IPA (iOS 17+) | `LinkDownloader-2.9.2-ios.1-unsigned.ipa` | 46516099 | `20c77e40f24bcad276d42df7d62cd84f4594db223e3a640dc775c1144341d379` |

---

## English

> **Disclaimer**: Before using the Apple builds, please read the [Terms of Use and Disclaimer for the Apple Builds](https://github.com/KlaraGraff/link-downloader/blob/apple/使用文档/Apple版使用条款与免责声明.md#terms-of-use-and-disclaimer-for-the-apple-builds-macos--ios) (unofficial GPL-3.0 port based on [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.9.2). **Strictly for lawful, reasonable personal use; copyright infringement and any other illegal use are prohibited.**

### What's New (since `v2.8.1-apple.5`)

This release brings in the upstream 2.9.0–2.9.2 changes that apply to Mac and iOS, plus fixes of our own.

#### New Features
- **[Apple]** Bilibili image posts and articles (opus / 专栏) can be parsed and downloaded. Paste the share link; download all images or pick a few.
- **[Apple]** Iwara "original" and "preview" qualities are listed separately.
- **[macOS]** The save-location menu remembers the last 10 folders you picked. Parse history supports multi-select, so you can send several records back to Home at once.
- **[macOS]** Merging and converting show a percentage and an estimated time left on the card.

#### Improvements
- **[Apple]** Pausing and resuming a video no longer restarts it when the download switches to another CDN node (common on Bilibili). Downloads wait for the network to come back, and segmented videos resume after a disconnect.
- **[Apple]** After a netdisk task is killed, files with a platform checksum resume from the saved progress. Netdisk downloads wait for the network, and errors for full disks or expired logins are clearer.
- **[Apple]** More reliable torrent resume: same-name files are kept apart, unselected files are never written, and a torrent is not shown as complete before its last pieces are verified.
- **[Apple]** Page sniffing waits a little longer for the main video, so it finds fewer previews and placeholder clips. Escaped video URLs in page source are found too.
- **[Apple]** Quark large files and large folders download more reliably. Submitting the same netdisk or Telegram files twice now asks first.
- **[Apple]** Tasks and settings are saved more safely: failed writes are retried, and a damaged file is kept aside while defaults are restored.
- **[macOS]** The About page shows the license texts of the bundled third-party components.
- **[macOS]** Local merging and converting no longer hold a download slot, so queued tasks keep downloading.
- **[macOS]** Quitting is safer: ⌘Q, Dock "Quit" and logout first pause tasks, stop the netdisk engine and save tasks and settings. Cleanup is capped at 9 seconds, so quitting never hangs.

#### Fixes
- **[macOS]** Images from different galleries could overwrite each other when their names matched. The app now picks a new name and keeps both files.
- **[macOS]** A failed import from an older version could still apply some data on the next launch. Only complete imports take effect, and each is applied once.
- **[iOS]** Pending downloads could disappear on relaunch or resume with the wrong video. The app now keeps pending tasks and checks the video and URL before resuming or refreshing a link. If it cannot confirm a match, it asks you to select the video again.
- **[iOS]** Converting some videos with E-AC-3 audio to MP4 could leave them silent. The app now keeps the original TS file if conversion would drop an audio track.
- **[iOS]** A proxy address could expose a username and password. The app now rejects addresses containing credentials and clears any such addresses saved earlier.
- **[Apple]** Bilibili downloads could miss much of the danmaku. The app now fetches comments in sections to get the full set and keeps the available comments if that fails.
- **[iOS]** Saving a Bilibili cover used to save just the image. The app now saves the video description beside it as a text file when available. When you sign in, the default is the highest quality your account can access. At each quality, the app prefers AVC, then HEVC. AV1-only options appear on devices with hardware AV1 decoding.
- **[Apple]** Fixed X (Twitter) mobile share links to GIFs (ending in `/video/1`).
- **[Apple]** Videos encrypted with a site's own scheme are now marked as encrypted, instead of failing with an unclear English word.
- **[Apple]** Same-name videos are saved as a new copy instead of replacing the old file. Deleting history keeps the downloaded files.
- **[Apple]** Netdisk downloads now finish on macOS and iOS. Upstream 2.9.1 added a safe rename for Windows and Linux only; we added the macOS / iOS version, so the last step no longer fails with "download finished but rename failed".
- **[macOS]** Fixed pages whose URL uses `#`: re-parsing them from history no longer lands on the site's home page.
- **[iOS]** When the app takes back a background download, a damaged progress record for one part now skips only that part, instead of blocking the whole task.
- **[iOS]** The in-app player now fills the screen. The navigation bar no longer covers the top of the video.
- **[iOS]** Merged videos saved to Photos now use the video title as the file name instead of “merged N”. Long file names keep their extensions and avoid splitting emoji. Duplicate names in Files now start at “(2)”.

### Known Issues

- **[macOS]** Site login opens Chrome. macOS may then show "LinkDownloader was prevented from modifying apps on your Mac". This is Chrome trying to update itself after we started it, and macOS blocking it. Our app does not modify any app. You can ignore it; login and downloads still work.

### iOS Installation

- We have submitted the iOS build for **TestFlight external review**. It is likely to be rejected under Apple's download-app guidelines; if approved, we will add the TestFlight link here.
- In the meantime, an **unsigned IPA** (`LinkDownloader-2.9.2-ios.1-unsigned.ipa`) is provided. We do not sign it because distributing pre-signed iOS builds carries legal risk—please sign and sideload it yourself using your own Apple ID.
- For a step-by-step signing and sideloading guide, see the actively maintained open-source **[SideStore](https://github.com/SideStore/SideStore)** repository (its README links to full installation, signing, and refresh tutorials). You can also add our AltStore / SideStore feed URL for updates:
  ```text
  https://raw.githubusercontent.com/KlaraGraff/link-downloader/apple/ios/altstore-source.json
  ```

### macOS Installation

- Supports Apple Silicon Macs running macOS 15 or later (signed and notarized with Apple Developer ID).
- Download `LinkDownloader-2.9.2-mac.1-macos-arm64.dmg`, open it, and drag **LinkDownloader** into **Applications**.
