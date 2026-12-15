# iOS 版功能对照审计报告（vs 上游 v2.8.1）

- **审计基线**：iOS 分支 `origin/ios`（`67a9088`） vs 上游 `v2.8.1`（`55027f1`，含桌面端 `app/`、安卓端 `android/`、发布说明 `2.5.0–2.8.1` 与使用文档）
- **审计方式**：纯静态代码与文档核对（未编译、未启动模拟器，未改任何应用代码）
- **原生与架构约束**：补齐方案均遵循苹果版工程规范——优先系统原生组件与材质（SwiftUI / UIKit / Photos / AVFoundation / QuickLook / Vision / NWPathMonitor）、动效对齐 Claude iOS（`DesignSystem/Motion.swift`）、重计算与解码离主线程并节流（≤4 Hz）、第三方库仅选用成熟维护且 GPL-3.0 兼容组件（如已引入的 Nuke 14.0.0 MIT）。

> **TestFlight 公开测试合规前置提示（引用 `ios/PLAN.md §1 / §14` 与 `ios/RELEASE_CHECKLIST.md`）**
> 1. **政策风险（5.2.3 / 2.5.2）**：外部/公开 TestFlight 需经过 Beta App Review，视频下载器存在 5.2.3 拒审风险（内部 TestFlight ≤100 人免审，可与侧载双轨推进）；发布 TestFlight 必须使用 `LinkDownloader-TestFlight` scheme（`LD_DISTRIBUTION_TESTFLIGHT` 编译期禁用 yt-dlp 在线更新，满足 2.5.2）。
> 2. **上传前置清单缺失（非上游功能项，约 `+2 h`）**：当前仓库尚无 `PrivacyInfo.xcprivacy`（`UserDefaults`/文件时间戳/磁盘容量 Required Reason API 申报，App Store Connect 上传会告警或拒收），且 `ios/LinkDownloader/Resources/Info.plist` 缺少 `ITSAppUsesNonExemptEncryption` 声明。

---

## 一、总览统计表

| 状态 | 项数 | 占比 | 其中阻塞公开 TestFlight（`must-have`） | `must-have` 工时 | 后续版本（`后续`） | `后续` 工时 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **已有且可用** | 16 | 25.0% | — | — | — | — |
| **部分** | 28 | 43.8% | 14 项 | 53 h | 14 项 | 52 h |
| **缺失** | 5 | 7.8% | 1 项 | 4 h | 4 项 | 13 h |
| **有意不做** | 15 | 23.4% | — | — | — | — |
| **合计** | **64** | **100%** | **15 项** | **57 h** | **18 项** | **65 h** |

---

## 二、全功能对照总表（64 项）

> 图标说明：`公测阻塞` 列中 **`must-have`** 表示阻塞公开 TestFlight Beta；`后续` 表示可放到 Beta 之后迭代；`—` 表示无需补齐。

### 1. 链接输入、粘贴与解析（8 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 1 | 多平台视频解析：B站/YouTube/X/抖音/小红书/微博/快手/TikTok/IG/Vimeo/微信视频号（桌面+安卓，2.8.0） | 已有且可用 | 复用 `app/core.py` + `extractors.py` + `yt-dlp`；内嵌 CPython 3.13、`JSRunner`（JSCore）与 `PageFetcher`（离屏 `WKWebView`）；已含腾讯元宝（视频号）登录预设 | — | — | — |
| 2 | 首页链接输入框与一键粘贴（桌面+安卓） | 已有且可用 | `HomeView.swift` 多行 `TextField(axis: .vertical)` + 系统原生 `PasteButton`（零权限弹窗）+ `Motion.composerExpand` 动效 | — | — | — |
| 3 | 批量粘贴、视频/网盘/BT/TG 混合自动分流与并发解析（桌面+安卓，2.8.0/2.8.1） | 部分 | ① `HomeViewModel.swift:389-405` `classifyInput` 遇混合输入只短路进单一类型；② `HomeView.swift:638-641` 跳网盘页仅拼 `link.url`，**丢弃 `link.pwd` 提取码**；③ `submitVideoURLs`（`HomeViewModel.swift:437`）串行解析（未做 `PLAN.md §6` 3 并发） | 混合文本拆分成三类并行分发；路由网盘保留完整 `PanLink`（含 `pwd`）；Swift `TaskGroup`（上限 3）并发解析视频 | 4 h | **must-have** |
| 4 | 常规网页视频自动嗅探（桌面+安卓） | 已有且可用 | `PageFetcher.swift:42-160` 离屏静音 `WKWebView` 注入 `WKUserScript` Hook `fetch`/`XHR`/`HTMLMediaElement.src`/EME DRM，联动 `sniffer.AUTOPLAY_JS` 与 `android_bridge._sniff_page` | — | — | — |
| 5 | 二维码扫码识别与相册选图识码（桌面+安卓） | 部分 | `QRScannerView.swift` 已用 `DataScannerViewController` + `PhotosPicker` + `VNDetectBarcodesRequest`；缺：① 跳首页只填入不自动解析（`HomeView.swift:688`）；② `ShareExtension` 不支持接收分享图片识码 | `AppRouter` 增加 `autoSubmit` 自动提交；`ShareExtension/Info.plist` 支持图片并用 `Vision` 识码传回主 App | 3 h | 后续 |
| 6 | 系统分享菜单（Share Sheet）与 URL Scheme 唤起（安卓） | 部分 | `ShareExtension` 支持文本/URL 与 `linkdl://`，但：① 回主 App 仅填空不自动开始解析（`HomeView.swift:688`）；② `ShareLinkPayloadBuilder` 漏 B站裸 `BV1...`、`thunder://`、40 位 infohash；③ `Info.plist` 与 `AppRouter.swift:148` 未注册 `magnet:`、`thunder:` | `Info.plist` 注册 `magnet`/`thunder` Scheme；补全正则；主 App 收到分享/深链后自动触发解析 | 3 h | **must-have** |
| 7 | 解析失败智能引导与一键动作（桌面+安卓） | 部分 | `ResultCardView.swift:225-270` 已展示友好报错与原始日志，但「去登录」「看帮助」「查内核」仅跳顶层页，未直达目标站点、帮助主题或一键更新重试 | `AppRouter` 支持带参直达 `loginSite` / `helpTopic`；侧载版提供「更新内核后重试」按钮 | 3 h | 后续 |
| 8 | 已下载检测与重复下载防呆弹窗（桌面+安卓） | 缺失 | 仅显示 `✓ 已下载` 徽标，点下载或「全部下载」直接重复入队，无「打开已有文件 / 重新下载」弹窗 | SwiftUI 原生 `.confirmationDialog` 提供打开/重下选择；`enqueueAllReady()` 自动跳过已下载项 | 2 h | 后续 |

### 2. 视频画质、图文、动图、弹幕与媒体后处理（12 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 9 | 清晰度/编码/HDR 筛选与原画无损混流（桌面+安卓） | 已有且可用 | `QualityPickerSheet.swift` + `AVFoundationMuxer.swift` 零重编码直混 DASH + `PanBridge/remux` 纯 Go 无损 TS→MP4；老机型 AV1 自动兜底存「文件」App | — | — | — |
| 10 | 下载选项菜单：字幕/封面/弹幕开关与持久化（桌面+安卓，2.8.1） | 部分 | `DownloadOptionsPopover.swift`：① **第 50-61 行残留死开关「完成后上传云盘 / 谷歌云盘」**（功能已不做）；② 弹幕区域缺 2.8.1 新增的 **`10%`** 档位；③ 修改不持久化回 `PreferencesStore` | 移除无效谷歌云盘开关；补全 `10%` 弹幕区域档位；选项变更即异步落盘至 `PreferencesStore` | 3 h | **must-have** |
| 11 | 单独保存封面、封面大图预览/复制与离主线程图片缓存（桌面+安卓） | 部分 | ① `ResultCardView.swift:353` 点封面直接保存无大图预览/缩放/复制；② 已写好基于 Nuke 14.0.0（MIT）的 `CoverImageView.swift` 却**全 App 未使用**，`ResultCardView` 与 `GalleryPickerSheet` 仍用无磁盘缓存的 `AsyncImage`（违背 `PLAN.md §6`） | 全量替换为 `CoverImageView`（Nuke 14.0.0）；点封面弹 SwiftUI `.fullScreenCover` + 缩放 + `UIPasteboard`/`ShareLink`/保存相册 | 4 h | 后续 |
| 12 | 同时下载外挂字幕 SRT/VTT（桌面+安卓） | 已有且可用 | `LiveDownloadQueue.swift:604,879` 传 `want_subs` 并写入「文件」App `字幕/` 目录，卡片展示字幕语种徽标 | — | — | — |
| 13 | 图文帖子逐张挑选与实况图（Live Photo）保存（桌面+安卓） | 已有且可用 | `GalleryPickerSheet.swift` 支持多选网格与滑动预览；`PhotosLivePhotoWriter.swift` 用 `PHAssetCreationRequest` 写入真 Apple Live Photo | — | — | — |
| 14 | B站 / YouTube 截取视频片段（桌面+安卓） | 部分 | `ClipRangeSheet.swift` + `AVAssetClipReader.swift` 支持 HTTP Range 无损切片；缺：① `clip_prepare` 返回 `whole: true` 时（`LiveDownloadQueue.swift:567-598`）未做「下完本地裁剪」兜底，直接存整段原片；② B站片段跳过弹幕烧录（第 590 行硬传 `nil`） | `whole == true` 时普通下载后调用 `AVFoundationMuxer`（`AVAssetExportSession` passthrough）本地裁剪；B站片段按起止偏移调用 `danmaku_prepare` 并烧录 | 5 h | 后续 |
| 15 | 视频截取转 GIF（桌面+安卓，2.7.0） | 已有且可用 | `ClipRangeSheet.swift`（480p/360p/240p）+ `ImageIOGifMaker.swift`（后台 `AVAssetImageGenerator` + `CGImageDestination`）存相册 | — | — | — |
| 16 | B站弹幕版视频 GPU 烧录与高级参数（桌面+安卓，2.7.0/2.8.1） | 部分 | `MetalDanmakuComposer.swift`（`CoreText` + `Metal` + `AVAssetReader/Writer`）已跑通并保留 XML；但 `MediaPostProcessorFactory.swift:98-99` 硬编码 `allowHEVCFallback: true`、`preferFPSOverResolution: false`，`SettingsView` 亦未暴露弹幕区域/帧率/HEVC/高帧率优先选项 | 将弹幕区域（含 10%）、帧率上限、HEVC 回退与高帧率优先写入 `AppPreferences`，在 `SettingsView` 原生 `Form` 暴露并透传给 `MetalDanmakuComposer` | 2 h | 后续 |
| 17 | VP9 / WebM 清晰度与 Opus-in-WebM 音频（桌面+安卓） | 有意不做 | `ios/PLAN.md §1 / §5.4 / §10`：iOS `AVFoundation` 与系统相册不支持 WebM/VP9 硬解，避免引入 FFmpeg 体积与软解发热，`ios_bridge.py` 自动隐藏 | — | — | — |
| 18 | 直播实时录制（桌面） | 有意不做 | `ios/PLAN.md §10`：桌面专属，强依赖 FFmpeg 与长时间后台连续录流，受 iOS 后台挂起与无 FFmpeg 约束 | — | — | — |
| 19 | FFmpeg 专属转码/封装：MP3/FLAC/内嵌字幕/封面写入 MP4/ASS 外挂/保留原片/精确帧重编（桌面） | 有意不做 | `ios/PLAN.md §1 / §5.4 / §10`：iOS 零重编码策略（原生 M4A 音频、外挂字幕/XML 存文件 App、关键帧无损截取，与安卓版一致） | — | — | — |
| 20 | 下载后自动备份至 Google Drive（桌面+安卓） | 有意不做 | `ios/PLAN.md §14` 拍板 #7 明确不做 Google Drive 备份（残留开关随 #10 清理） | — | — | — |

### 3. 合集、分 P 与评论区导出（4 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 21 | 多 P / 合集 / 播放列表选集批量下载（桌面+安卓） | 已有且可用 | `EpisodePickerSheet.swift` 支持单选/区间/全选/搜索与批量入队，复用 `collection.py` + `bili_lists.py` | — | — | — |
| 22 | 首页卡片内嵌实时下载进度、暂停与完成后直接打开（桌面+安卓） | 缺失 | `ResultCardView.swift` 点击下载后仅弹 Toast，不显示实时进度条或就地「打开」按钮，须手动切到队列页 | `HomeViewModel` 订阅 ≤4 Hz 节流的队列状态，卡片底部叠加原生 `ProgressView` + 暂停/打开按钮 | 4 h | 后续 |
| 23 | B站 / YouTube 评论区抓取与离线导出（桌面+安卓，2.5.0+） | 部分 | `CommentsExportSheet.swift` 支持抓评、中断保留、YouTube API Key 与单文件嵌入 HTML/Excel/CSV（`android_bridge.py:2038` 强制 `embed=True`）；缺：① 最热/最新排序与楼中楼上限选项；② 应用内直接阅读离线 HTML（仅 `ShareLink`）；③ 历史页入口 | 补原生 `Picker`（最热/最新）；接入 `QuickLook`（`QLPreviewController`）或 `WKWebView` 应用内阅览 HTML；在历史菜单加「抓评论」 | 4 h | 后续 |
| 24 | 网盘/BT 下载批次折叠卡片（桌面+安卓，`pan_batches`） | 部分 | `TasksView.swift` 中网盘任务按单文件平铺，一次下几百个文件会刷屏，缺少按分享批次折叠、批级重试失败与整批管理 | SwiftUI `DisclosureGroup` + 节流批次聚合视图，按分享批次折叠展示并支持批级暂停/重试/删除 | 5 h | 后续 |

### 4. 网盘、磁力/BT 与 Telegram（10 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 25 | 五大网盘分享解析与目录浏览：百度/夸克/123/Mega/PikPak，含 2.8.1 夸克提取码（桌面+安卓，2.8.0/2.8.1） | 已有且可用 | `Pan.xcframework`（Go `panmobile` 复用 2.8.1 引擎）+ `LivePanEngine.swift`（4 Hz 节流）+ `PanShareCardView.swift` 支持目录树、筛选与 `needPassword`/`wrongPassword`/`passwordLabel` 完整交互 | — | — | — |
| 26 | 网盘账号管理与登录：扫码/Token/浏览器/VIP 与过期检测（桌面+安卓） | 部分 | `PanAccountsSheet.swift` 已通扫码轮询与 Token 登录，但**第 242-267 行缺少「保存二维码到相册」按钮**，单台 iPhone 无法自扫登录百度/夸克/123 | 复用原生 `PHPhotoLibrary`（`PHAssetChangeRequest`）在二维码卡片底部加「保存到相册」按钮与打开对应网盘提示 | 2 h | **must-have** |
| 27 | 百度网盘下载验证码弹窗（桌面+安卓） | 部分 | `PanCaptchaSheet.swift` 完整，但**仅挂载在 `PanView.swift:64`**，切回首页或去「下载」页后停止监听，验证码触发时永不弹窗导致任务卡死 | 将 `PanEngineEvent.captchaAsked` 监听与弹窗上移到全局 `RootView` / `AppEnvironment`（SwiftUI `.sheet(item:)`） | 2 h | **must-have** |
| 28 | 磁力链接（`magnet:`）与在线 `.torrent` 网址下载（桌面+安卓，2.7.0） | 已有且可用 | Go 引擎内置纯 Go BT 客户端，粘贴磁力/种子 URL 可选文件下载（切后台按 `PLAN.md §8/§14` 自动暂停，回前台继续） | — | — | — |
| 29 | 本地 `.torrent` 种子文件打开与系统文件关联（桌面+安卓，2.7.0） | 缺失 | Go 引擎原生支持本地 `.torrent` 路径，但 iOS 全无入口：`HomeView`/`PanView` 无 `.fileImporter`；`Info.plist` 未声明 `CFBundleDocumentTypes` / `UTImportedTypeDeclarations`，系统「文件」或微信收到种子无法用本 App 打开 | `Info.plist` 注册 `.torrent` 文档类型；首页与网盘菜单加原生 `.fileImporter`（`UTType(filenameExtension: "torrent")`），拷至缓存目录传给 `panEngine` | 4 h | **must-have** |
| 30 | 网盘与 BT 并发数/连接数/限速设置 UI（桌面+安卓） | 缺失 | `PanEngine.getSettings`/`saveSettings` 已实现，但 `SettingsView` 与 `PanView` 均无设置入口 | 在 `SettingsView` 原生 `Form` 新增网盘并发/连接 `Stepper` 与限速设置，写入 `panEngine.saveSettings` | 3 h | 后续 |
| 31 | Telegram 登录：手机号/扫码/2FA/自定义 API（桌面+安卓，2.6.0/2.7.1） | 部分 | `TelegramLoginSheet.swift` 全流程已通，但：① iPhone 默认落在扫码 Tab 而非 2.7.1 优化的手机号 Tab，且缺发码前「验证码发到 Telegram App 内，不是短信」提示；② 扫码页缺「保存到相册」；③ 未接代理（见 #45） | iPhone 默认选中手机号 Tab + 顶部原生 `Label` 提示；扫码 Tab 补 `PHPhotoLibrary` 保存按钮；联动 #45 代理同步 | 2 h | **must-have** |
| 32 | Telegram 频道/群组/收藏夹浏览、分类扫描与媒体下载（桌面+安卓，2.6.0/2.7.1） | 部分 | `TelegramView`/`TelegramChannelView` 已通对话列表、分类扫描、缩略图与多选下载；缺：①「全部扫描（`limit: 0`）」按钮；② `stopScan()` 取消 Task 走 `cancelRequest` 丢弃已扫条数（未调用 `LivePanEngine.interruptRequest`）；③ 未写入「网盘分区 → Telegram」历史；④ 无本地已下载标记 | `PanEngine` 暴露 `interruptRequest` 保留停止扫描结果；补「扫描全部」按钮；打开频道写入 `Library` 并比对本地目录标已下载 | 5 h | 后续 |
| 33 | BT 下载完成后做种上传（桌面+安卓） | 有意不做 | 上游 2.8.1 与 `ios/PLAN.md §8 / §14` 均明示下完即停不做种，移动端避免耗电与流量消耗 | — | — | — |
| 34 | 网盘引擎 HTTP/HTTPS 文件直链下载（桌面+安卓） | 已有且可用 | `PanProvider.direct` 与 `PanWireParser` 完整支持，直链走 Go 多线程下载 | — | — | — |

### 5. 登录、Cookie 与隐私安全（5 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 35 | B站登录：TV 扫码（含存相册）+ H5 网页登录 + 大会员状态（桌面+安卓） | 部分 | `LoginView.swift` + `BiliQRLoginSheet` + `WebLoginSheet` 完整可用；小缺口：登录成功后未自动刷新首页已打开且带 `locked` 提示的 B站卡片 | `AppEnvironment` 广播登录成功信号，`HomeViewModel` 自动重解析当前受限 B站卡片 | 2 h | 后续 |
| 36 | 内置浏览器网站登录（X/抖音/小红书/微博/腾讯元宝视频号/自定义）（桌面+安卓） | 部分 | `WebLoginSheet.swift` 已用 `WKWebView` + `WKHTTPCookieStore` 自动采集保存（含 2.8.0 视频号所需 `tencent.com`）；缺：① `WebLoginSitePreset.presets` 漏 TikTok/Instagram/Vimeo/快手快捷入口；② `createWebViewWith` 返回 `nil` 会破坏依赖 `window.opener` 的 OAuth 弹窗登录 | 补齐常用站点预设；在 `WebLoginWebView` 支持弹出子 `WKWebView` Sheet 维持 `window.opener` 回调 | 4 h | 后续 |
| 37 | 导入 `cookies.txt` 与登录有效性一键自检（桌面+安卓） | 已有且可用 | `LoginView.swift:114-120` 原生 `.fileImporter` 导入 Netscape Cookie，支持按站/一键测活与清理 | — | — | — |
| 38 | 本地凭据加密存储（桌面+安卓） | 已有且可用 | Keychain 保管 256 位主密钥传入 `panmobile.Start(keyHex:)` 与 Python `secure_store`（AES-256-GCM，`PLAN.md §7`） | — | — | — |
| 39 | 直接读取系统浏览器（Safari/Chrome）Cookie（桌面） | 有意不做 | `ios/PLAN.md §10`：iOS 沙盒严禁读取系统或其他 App Cookie，已由「内置 `WKWebView` 登录 + 导入 `cookies.txt`」替代 | — | — | — |

### 6. 下载队列、后台续传与流量保护（6 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 40 | 下载队列控制、重启续传、完成通知与成品打开（桌面+安卓） | 部分 | `TasksView` + `LiveDownloadQueue` 支持基础暂停/继续/批量管理/本地通知，但有 **2 个核心缺陷**：① **重启 App 后继续暂停任务必崩**：`LiveDownloadQueue.swift:599-610` 直接调 `ios_bridge.download(key, index)`，重启后 Python 内存 `_infos` 为空必抛 `KeyError`；② **完成视频存相册后点「打开」无法播放**：`TasksView.swift:317` 仅弹 Toast 不开 `MediaPlayerSheet` | ① 持久化 `sourceURL`/`optionTag`/`optionResolution`，`_infos` 缺失时自动静默重解析并续传 `.part`/`.vdstate`；② `TasksView` 对 `photos://` 直接弹出原生 `MediaPlayerSheet`（`AVPlayerViewController`） | 8 h | **must-have** |
| 41 | 后台持续下载与 Tier 1 / Tier 2 后台 `URLSession` 交接（安卓前台服务 → iOS `PLAN.md §8`） | 部分 | **P0 自毁 Bug**：`LiveBackgroundTransfer.swift:605-615` 切后台交接 `URLSession` 成功后调 `pythonRuntime.cancelTask(taskID)` 却**未调 `onPauseTask`**，导致 `LiveDownloadQueue.swift:785-814` 误判为用户取消并执行 `cleanupWorkArtifacts` **当场删光 `work/<taskID>/` 与 SQLite `bg_chunks`**；且后台完成后回前台 `reconcilePendingChunks()` 从未触发 `LiveDownloadQueue` 自动续接混流与入库 | 为 `LiveDownloadQueue` 新增 `suspendForBackgroundHandoff` 状态（不删工作目录、不标取消）；在 `URLSessionDidFinishEvents` 与回前台 `reconcilePendingChunks()` 后自动恢复混流、存相册/文件并发送 `UNUserNotificationCenter` 通知 | 10 h | **must-have** |
| 42 | 移动数据流量保护（切蜂窝暂停询问 / 仅 Wi-Fi / 照常）（安卓，2.5.0+） | 部分 | `NWPathMonitor` + `MeteredAlertModifier` 仅挂在 `TasksView.swift:137`，`AppEnvironment.swift:380` 直接 `break` 忽略 `.meteredGuardTriggered`，在首页/网盘/历史页切 5G 时静默暂停永不弹窗 | 将 `netGuard.stateStream()` 监听与原生 SwiftUI `.alert` 上移至 `RootView` 全局承接 | 2 h | **must-have** |
| 43 | 默认保存位置选择（相册 vs 文件 App）与分享导出（桌面+安卓） | 已有且可用 | `SettingsView` 支持切换相册（`PHPhotoLibrary`）或「文件」App（`Documents/Downloads` 已开 `UIFileSharingEnabled`），支持 `ShareLink` | — | — | — |
| 44 | 自动按平台/作者建子目录、自定义命名模板与任意目录写入（桌面） | 有意不做 | `ios/PLAN.md §10` 与 iOS 沙盒限制：相册无目录树概念，沙盒外无法静默写任意路径，已适配为相册 + 文件 App 分类目录 | — | — | — |
| 45 | 网络代理配置与同步（HTTP/SOCKS5 手动代理 + 系统代理热更新）（桌面+安卓） | 部分 | `PyHost.c:111-143` 仅冷启动读一次系统 HTTP 代理给 Python；① **`panEngine.tgConfig(proxy:)` 全 App 从未调用**，Go 引擎内 Telegram/Mega/PikPak 拿不到代理；② `ios_bridge.set_proxy` 从未调用，运行中切代理不生效；③ `SettingsView` 无手动代理填写框 | `SettingsView` 加可选手动代理输入（留空跟随系统）；启动、切前台及保存时读取 `CFNetworkCopySystemProxySettings` 并同步调用 `pythonRuntime.setProxy` 与 `panEngine.tgConfig(proxy:)` | 4 h | **must-have** |

### 7. 历史记录、自定义分区、搜索与详情（5 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 46 | 下载历史 / 解析历史浏览、搜索与上下文操作（桌面+安卓） | 部分 | `LibraryView` + `MediaPlayerSheet` 基础可用，但：① **点击侧边栏任一网盘分区进入时 `LibraryView.swift:234` 固定 `mode = .downloads`，7 个网盘分区永远显示空白**；② 下载记录长按缺「重新解析」「抓评论」；③ 点解析记录回首页不自动提交 | 按 `section.kind == .pan` 自动切 `mode = .parses` 并隐藏无关切换器；上下文菜单补「重新解析（自动提交）」与「抓取评论」 | 3 h | **must-have** |
| 47 | 13 个内置平台分区与自定义分区管理（桌面+安卓，2.8.0 含视频号/PikPak） | 部分 | 分区增删改隐逻辑已通，但**全部 13 个内置分区图标渲染空白**：`app/history.py:26-34` 图标键为 `brand_bilibili`/`brand_baidupan`/`magnet` 等，`RootView.swift:377` 与 `LibraryView.swift:298` 直接传入 `Image(systemName:)` 全部失效 | 新增统一 `SectionIconView`（复用上游 `LineIcons.kt`/`brand_logos.py` 轻量矢量 `Shape` 或映射到有效 SF Symbols + 品牌色）覆盖侧边栏、分区页与编辑器 | 4 h | **must-have** |
| 48 | 历史详细信息面板：编码/分辨率/帧率/码率/HDR/发布数据与简介（桌面+安卓，2.8.0） | 部分 | `HistoryDetailSheet.swift` 已展示元数据与简介，但 `LibraryViewModel.loadDetails` 跳过 `photos://` 相册资产，默认存相册的视频读不到真实媒体轨道规格 | 后台线程通过 `PHImageManager.requestAVAsset(forVideo:)` 获取 `AVAsset` 交给 `AVFoundationMuxer.inspectMedia` 读取参数 | 3 h | 后续 |
| 49 | 全局搜索历史（下载与解析记录）（桌面+安卓） | 已有且可用 | 原生 `.searchable` 实时检索标题、UP 主、平台与链接 | — | — | — |
| 50 | 历史重命名（仅改显示名不动原文件）与批量移动分区（桌面+安卓） | 已有且可用 | `LibraryView.swift` 已完整实现 `custom_title` 改名与多选移入/移出分区 | — | — | — |

### 8. 设置、外观个性化、更新与帮助（8 项）

| # | 上游 2.8.1 功能（来源） | 状态 | iOS 现状与代码依据 | 缺口补齐方案与原生组件 | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | --- | :-: | :-: |
| 51 | 外观主题（浅/深/跟随系统）、OLED 纯黑、首页称呼与头像同步（桌面+安卓） | 部分 | 主题/OLED/称呼/选头像均已可用，但 **`SettingsView.swift:86,163` 换/删头像后未刷新 `env.avatarImageData`**，侧边栏头像保持旧图直到重启 | 保存/移除头像时立即更新 `env.avatarImageData`（驱动侧边栏与设置页即时联动） | 1 h | **must-have** |
| 52 | 头像交互式缩放旋转裁剪器 & 字体/「显示功能说明」开关（桌面+安卓） | 缺失 | 目前仅自动居中裁剪，无双指缩放/拖动/旋转裁剪界面；亦缺字号档位与首页功能说明开关 | SwiftUI 手势裁剪 Sheet（`MagnifyGesture` + `DragGesture` + `RotateGesture`）；字体遵循 Dynamic Type 并补充可选样式/说明开关 | 4 h | 后续 |
| 53 | 解析内核（yt-dlp）在线检查、升级、回退、自检与 Wi-Fi 自动更新（桌面+安卓，2.5.0+） | 部分 | TestFlight 变体按 `PLAN.md §14`（2.5.2）有意禁用在线更新；侧载变体已实现手动检查/升级/恢复内置与内核自检，仅缺 Wi-Fi 后台自动更新 | 侧载变体注册 `BGAppRefreshTask`（仅非蜂窝网络执行检查与静默下载，下次启动生效） | 3 h | 后续 |
| 54 | App 版本更新检查与启动提示条（桌面+安卓，2.8.1） | 部分 | TestFlight 变体按 `PLAN.md §14` 隐藏（由 TestFlight 推送）；侧载变体中 **`ios_bridge.py:1228` 把 `app_check` 直接委派给 `android_bridge.app_check`（查的是上游安卓 APK！）**，且缺启动横幅与跳过此版本 | `ios_bridge.py` 改为请求 iOS 仓库 Releases / `altstore-source.json`；侧载版在 `RootView` 加启动更新横幅与 `skippedVersion`（侧载发布前必做，不阻塞 TestFlight） | 3 h | 后续 |
| 55 | App 内自动下载并覆盖安装新版本（桌面+安卓） | 有意不做 | `ios/PLAN.md §10`：iOS 不允许 App 自装 IPA，由 TestFlight 或 AltStore / SideStore 源更新替代 | — | — | — |
| 56 | 使用帮助文档、首次启动新手引导与开源许可（桌面+安卓） | 部分 | `HelpView` + `LicensesView` 已就绪，但：① `ios_bridge.py` 直接复用了安卓 `help_json()`，**文案满屏出现「安卓设置」「下载/链接解析下载器」「动态照片」「电池优化」**；② 首次启动引导（`tour_shown`）从未触发 | 编写 iOS 专属帮助内容（相册/文件 App/Share Sheet/单机存二维码/后台下载/代理）；首次启动用 3 页原生 `TabView(.page)` Sheet 展示引导并落盘 `UserDefaults` | 5 h | **must-have** |
| 57 | 多语言本地化：简体中文 / 繁體中文 / English（桌面+安卓） | 部分 | 已建 `zh-Hans`/`zh-Hant`/`en.lproj`，但绝大部分 SwiftUI 文案为硬编码简体中文，未接入 String Catalog | 迁移硬编码字符串至 Xcode 原生 `Localizable.xcstrings`，设置页提供跳转系统首选语言入口 | 6 h | 后续 |
| 58 | Android 电池优化白名单引导（安卓） | 有意不做 | `ios/PLAN.md §10`：Android 专属机制，iOS 无对应 API | — | — | — |

### 9. 桌面端专属功能（6 项）

| # | 上游 2.8.1 功能（来源） | 状态 | 依据（`ios/PLAN.md`） | 工时 | 公测阻塞 |
| :-: | --- | :-: | --- | :-: | :-: |
| 59 | 系统托盘最小化 & 后台驻留（桌面） | 有意不做 | `PLAN.md §1 / §10`：桌面窗口管理能力，iOS 无系统托盘 | — | — |
| 60 | 全局快捷键唤起，如 Alt+D（桌面） | 有意不做 | `PLAN.md §1 / §10`：iOS 无系统级第三方全局热键 API | — | — |
| 61 | 切回窗口自动读剪贴板弹下载提示（桌面） | 有意不做 | `PLAN.md §10`：iOS 16+ 自动读剪贴板会反复弹权限框打断用户，已用零弹窗原生 `PasteButton` 替代 | — | — |
| 62 | 窗口拖拽文件/链接 & Ctrl+V 贴图识二维码（桌面） | 有意不做 | `PLAN.md §10`：桌面键鼠交互，手机端已由相机扫码 + 相册选图（+ 后续分享图片）覆盖 | — | — |
| 63 | 独立 Deno JS 运行时下载与管理（桌面） | 有意不做 | `PLAN.md §5.1 / §10`：iOS 禁止下载可执行二进制（2.5.2），已由系统内置 `JavaScriptCore`（`JSRunner.swift`）零外部依赖替代 | — | — |
| 64 | 旧版（2.0 之前）桌面数据目录导入（桌面） | 有意不做 | `PLAN.md §1`：iOS 版自 2.8.1 起步，无旧版桌面数据 | — | — |

---

## 三、公开 TestFlight Beta 阻塞项（Must-Have 清单，共 15 项 / 57 h）

按修复优先级与风险级别分组，不含 2 h 上架合规杂项（`PrivacyInfo.xcprivacy` + `ITSAppUsesNonExemptEncryption`）：

### P0：数据销毁、核心必崩与全局卡死（4 项 · 22 h）

| 优先级 | 对应 # | 缺陷/缺口 | 原生方案与核心改动点 | 预估工时 |
| :-: | :-: | --- | --- | :-: |
| P0 | #41 | **Tier 2 后台交接自毁工作目录且无法自动收尾**：切后台取消 Python 时未标记暂停，队列误删 `work/<taskID>/` 与 `bg_chunks`，后台完成后也不触发混流保存 | `LiveDownloadQueue` 新增 `suspendForBackgroundHandoff` 专用状态；`URLSessionDidFinishEvents` 与回前台 `reconcilePendingChunks()` 后自动恢复混流、写相册/文件并发 `UNUserNotificationCenter` 通知 | 10 h |
| P0 | #40 | **强杀重启后续传必崩 + 队列页相册视频无法打开**：重启后 `_infos` 为空调 `download` 抛 `KeyError`；完成视频点「打开」只弹 Toast | 持久化 `sourceURL` + 清晰度键，缺失时自动静默重解析续传 `.part`/`.vdstate`；`TasksView` 对 `photos://` 直接打开原生 `MediaPlayerSheet`（`AVPlayerViewController`） | 8 h |
| P0 | #27 | **百度网盘验证码仅在网盘页监听**：离开 `PanView` 后验证码永不弹出，任务干等超时 | 将 `PanEngineEvent.captchaAsked` 与 `PanCaptchaSheet` 提升到全局 `RootView`（`.sheet(item:)`） | 2 h |
| P0 | #42 | **移动数据流量保护弹窗仅在队列页生效**：其他页面断 Wi-Fi 切 5G 时静默暂停无提示 | 将 `netGuard.stateStream()` 订阅与 `MeteredAlertModifier`（原生 `.alert`）上移到 `RootView` | 2 h |

### P1：单机可用性阻塞、高频入口断链与首屏穿帮（9 项 · 29 h）

| 优先级 | 对应 # | 缺陷/缺口 | 原生方案与核心改动点 | 预估工时 |
| :-: | :-: | --- | --- | :-: |
| P1 | #47 | **全部 13 个内置平台分区图标渲染空白**：`brand_*` 键直接传给 `Image(systemName:)` 全部不识别 | 新增统一 `SectionIconView`（复用上游矢量路径 `Shape` 或映射到有效 SF Symbols + 平台品牌色） | 4 h |
| P1 | #3 | **首页→网盘丢提取码 + 混合粘贴短路 + 串行解析** | `classifyInput` 拆分混合链接并发分发；路由到 `PanView` 保留 `pwd`；Swift `TaskGroup` 3 并发解析视频 | 4 h |
| P1 | #45 | **代理未同步 Go 引擎且不支持运行中切换/手动配置**：TG/Mega/PikPak 拿不到代理 | `SettingsView` 加可选代理输入框；启动/切前台/保存时用 `CFNetworkCopySystemProxySettings` 同步推送至 `pythonRuntime.setProxy` 与 `panEngine.tgConfig(proxy:)` | 4 h |
| P1 | #29 | **本地 `.torrent` 种子文件无打开入口**（`缺失`） | `Info.plist` 注册 `CFBundleDocumentTypes`（`.torrent`）；首页与网盘菜单加 SwiftUI `.fileImporter` | 4 h |
| P1 | #46 | **点击侧边栏 7 个网盘分区全部显示空白**：固定初始化为 `mode = .downloads` | `LibraryView` 按 `section.kind == .pan` 自动切换 `.parses`；菜单补「重新解析（自动提交）」「抓取评论」 | 3 h |
| P1 | #6 | **系统分享菜单/深链只填入不自动解析 + 缺 `magnet:`/`thunder:` Scheme 与 BV1/infohash** | `Info.plist` 注册 `magnet`/`thunder`；补全 `ShareLinkPayloadBuilder` 正则；主 App 收到后自动触发解析 | 3 h |
| P1 | #10 | **下载选项残留无效「谷歌云盘」死开关 + 缺 2.8.1 弹幕 `10%` 区域 + 不持久化** | 删谷歌云盘开关；补 `10%` 档位；变更写回 `PreferencesStore` | 3 h |
| P1 | #26 | **百度/夸克/123 网盘二维码登录缺「保存到相册」** | 用 `PHPhotoLibrary`（`PHAssetChangeRequest`）增加保存二维码按钮，打通单台 iPhone 登录 | 2 h |
| P1 | #31 | **Telegram 单机默认扫码且缺验证码去向提示** | iPhone 默认切至手机号登录 Tab + 提示「发到 Telegram App 内，非短信」+ 扫码页补存相册 | 2 h |

### P2：公测文案准确性与基础视觉同步（2 项 · 6 h）

| 优先级 | 对应 # | 缺陷/缺口 | 原生方案与核心改动点 | 预估工时 |
| :-: | :-: | --- | --- | :-: |
| P2 | #56 | **帮助页满屏安卓术语 + 首次启动新手引导未触发** | 新增 iOS 专属帮助文案（替换安卓路径/电池优化/动态照片措辞）；首次启动弹 3 页原生 `TabView(.page)` 引导 | 5 h |
| P2 | #51 | **更换/移除头像后侧边栏不实时刷新** | `SettingsView` 保存/删除头像后同步更新 `env.avatarImageData` | 1 h |

- **Must-Have 合计**：**15 项（14 项 `部分` + 1 项 `缺失`），总计 `57 h`**（按 8 h/人日计约 **7.1 人日**；叠加 TestFlight 合规清单 `PrivacyInfo.xcprivacy` + `ITSAppUsesNonExemptEncryption` 约 **59 h**）。

---

## 四、后续版本（Post-Beta）改进清单摘要（18 项 / 65 h）

不阻塞公开 TestFlight Beta，可按用户反馈排期迭代：

| 类别 | 包含项（对应 #） | 项数 | 预估工时 |
| --- | --- | :-: | ---: |
| 体验打磨与性能 | Nuke `CoverImageView` 全量替换 + 封面大图预览（#11，4h）、首页卡片内嵌进度条（#22，4h）、重复下载防呆弹窗（#8，2h）、解析失败直达目标站点/帮助（#7，3h）、相册视频详情 `AVAsset` 规格读取（#48，3h）、头像交互手势裁剪与字体/引导偏好（#52，4h） | 6 | 20 h |
| 进阶媒体与互动 | 片段截取 `whole:true` 兜底与片段弹幕（#14，5h）、弹幕高级设置透传（#16，2h）、评论排序 + 应用内 HTML 阅览器（#23，4h）、分享图片识码（#5，3h） | 4 | 14 h |
| 网盘 / TG / 登录深化 | 网盘批次折叠卡片（#24，5h）、网盘并发/限速设置 UI（#30，3h）、TG 全部扫描/`interruptRequest`/历史分区/已下载检测（#32，5h）、B站登录后自动重解析（#35，2h）、内置登录补 TikTok/IG/Vimeo/快手预设与 OAuth 子窗（#36，4h） | 5 | 19 h |
| 侧载更新与国际化 | 侧载版 Wi-Fi 自动更新内核 `BGAppRefreshTask`（#53，3h）、侧载版修复 iOS `app_check` + 启动更新横幅（#54，3h，**侧载首发必做**）、全量 `Localizable.xcstrings` 简繁英本地化（#57，6h） | 3 | 12 h |
| **合计** | — | **18** | **65 h** |
