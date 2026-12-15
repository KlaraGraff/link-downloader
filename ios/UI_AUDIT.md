# iOS 端 UI 与流畅度专项审计报告（只读规划）

> **基线分支**：`origin/ios`（`67a9088`）｜**审计日期**：2026-12-15｜**范围**：`ios/PLAN.md`、`ios/LinkDownloader/{App,DesignSystem,Features}/*`、`ios/ShareExtension/` 及影响主线程与节流的 `CoreKit` / `PanKit` / `MediaKit` / `ios_bridge.py` 关键路径（共核查 60+ 源文件及 `ios/docs/screenshots/m0-home.png`；当前工作树未含 `ios/Build/*.xcframework`，未执行耗时的本地编包，全部问题均基于源码精确行号核实）。

### 对照准则与统计总览

- **准则 1（原生组件复用）**：优先复用苹果原生 SwiftUI / UIKit 控件、系统材质（`Material` / `.bar`）与原生样式，少做自定义控件。
- **准则 2（动效对齐 Claude iOS）**：全部动效向 Claude iOS 看齐（克制的 spring 弹簧；覆盖 sheet、列表增删、进度、按钮按压反馈、导航转场、`.sensoryFeedback` 触感与 Reduce Motion 回退）。
- **准则 3（流畅不卡顿）**：主线程零耗时 I/O / 解码 / JSON 解析；解析与下载放后台；列表与进度刷新严格节流（≤ 4 Hz 且按行隔离）。

| 优先级 | 数量 | 预估总工时 | 低风险（`Features`/`DesignSystem`） | 中风险（`App`/`CoreKit`/`PanKit`） | 高风险（`project.yml`/`ios_bridge.py`） |
| --- | ---: | ---: | ---: | ---: | ---: |
| **P1（用户必见 · 划算）** | **9** | 15.0 h | 7 | 2 | 0 |
| **P2（常见流程 · 中等）** | **11** | 20.5 h | 8 | 2 | 1 |
| **P3（细节打磨 / 高冲突）** | **5** | 5.7 h | 4 | 0 | 1 |
| **合计** | **25** | **41.2 h** | **19** | **4** | **2** |

---

## 一、问题汇总总表

| 编号 | 优先级 | 页面 / 核心位置 | 违反准则 | 一句话问题与推荐原生 API | 工时 | 重构冲突风险 |
| --- | :---: | --- | :---: | --- | ---: | :---: |
| **P1-01** | P1 | 下载页 `TasksView.swift:31,84,181-208` | 准则 3 | 4 Hz 总速率写入 `.navigationTitle(.large)` 导致整表每 250 ms 重排；固定标题并拆分独立子视图 | 1.0 h | 低 |
| **P1-02** | P1 | 首页 / 选图 `ResultCardView.swift:333,380`、`GalleryPickerSheet.swift:143,318` | 准则 3 | 绕过已建好的 Nuke `CoverImageView`（全仓 0 引用），裸用 `AsyncImage` 无缓存无下采样；切换 `CoverImageView` + 预取 | 1.5 h | 低 |
| **P1-03** | P1 | 启动 `AppEnvironment.swift:47,146`、`AppDelegate.swift:43` | 准则 3 | 首帧前主线程同步建目录、开 GRDB `DatabasePool` 并迁移 Schema；改为后台 `Task.detached` 惰性初始化 | 2.0 h | 中 |
| **P1-04** | P1 | 首页 / 网盘 / TG `HomeView.swift:294`、`PanShareCardView.swift:88,330`、`TelegramChannelView.swift:157` | 准则 2 | 4 处空壳 `withAnimation { // comment }` 导致卡片删除、目录展开、分类切换全无动画；把实际状态修改包进 `withAnimation` | 1.0 h | 低 |
| **P1-05** | P1 | 全局数字与进度 `TaskRowView.swift:116,125,132` 等 11 处 | 准则 2 | 全仓 0 处 `.contentTransition(.numericText())` 且 `ProgressView(value:)` 无插值，进度每 250 ms 硬跳；补齐数字过渡与轻量弹簧插值 | 1.5 h | 低 |
| **P1-06** | P1 | TG / 网盘 / 侧栏 / 设置 `TelegramChannelView.swift:129,328`、`TelegramView.swift:362`、`RootView.swift:284` 等 | 准则 3 | `body` 内主线程每次重绘同步 Base64 + `UIImage(data:)` 解码；改后台预解码 + `NSCache` 缓存 `UIImage` | 2.0 h | 低 |
| **P1-07** | P1 | 首页与全局按钮 `HomeView.swift:25-39,420-578`、`ResultCardView.swift:221,311,446`、`ToastOverlay.swift:15-28` | 准则 1、2 | 空态↔列表硬切无过渡；底栏纯色块割裂（`m0-home.png`）且 10+ 处手搓主按钮/芯片；改 `.safeAreaInset` + `.regularMaterial`/`.bar`、`.borderedProminent`、`Toggle(.button)` | 2.5 h | 低 |
| **P1-08** | P1 | 侧边栏与根导航 `SidebarContainer.swift:20-88`、`RootView.swift:38-46,81-102,332`、`HomeView.swift:14` | 准则 1、2 | 仅首页可右滑抽屉、拖出不收键盘、缺速度弹簧、手搓红点而非 `.badge()`、切页硬切且销毁 `HomeViewModel` 丢卡片 | 2.5 h | 中 |
| **P1-09** | P1 | 首页批量解析 `HomeViewModel.swift:423-440,451-461` | 准则 3 | `submitVideoURLs` 与 `retryAllFailed` 用 `for ... await` 串行解析，浪费后端 3 路并发池；改 `withTaskGroup` 并发派发 | 1.0 h | 低 |
| **P2-01** | P2 | 事件监听 `AppEnvironment.swift:373-395`、`TasksViewModel.swift:393-409,443-506,638-656`、`PanViewModel.swift:145`、`TelegramViewModel.swift:90` | 准则 3 | 侧栏刷新无防抖触发 4 路重查询；`TasksViewModel` 在主线程重复写入 `progressStore` 且每次操作全量 `reload`；事件流改后台过滤防抖 | 2.5 h | 中 |
| **P2-02** | P2 | 弹窗体系 `RootView.swift:62,188,193`、`PanCaptchaSheet.swift:82`、`HomeView.swift:142,162,193`、`LoginView.swift:102,111`、`GalleryPickerSheet.swift:95` | 准则 1、2 | 扫码半屏挤压取景框、验证码 `.medium` 被键盘挡住、全屏播放器/大图未用 `.fullScreenCover`、`WebLoginSheet` 缺 `.presentationContentInteraction(.scrolls)` | 2.0 h | 低 |
| **P2-03** | P2 | 评论 / 内核更新 / 扫描 `ios_bridge.py:228-252`、`HomeViewModel.swift:660`、`SettingsViewModel.swift:109`、`LivePanEngine.swift:925-933` | 准则 3 | 评论抓取、内核更新及网盘/TG 扫描进度未做 4 Hz 节流直接刷主线程；补齐 250 ms 合并节流 | 2.0 h | 高（仅改 Swift 侧为低/中） |
| **P2-04** | P2 | 全局触感与按压 `Motion.swift:49-54`、`ResultCardView.swift`、`HomeView.swift`、`ClipRangeSheet.swift`、`CommentsExportSheet.swift` 等 | 准则 2 | 触感几乎全用 `buttonTap` 未区分 `.selection`/`.success`/`.warning`；卡片工具栏、剪片段、复制详情等缺失按压态与 `.sensoryFeedback` | 2.0 h | 低 |
| **P2-05** | P2 | 列表交互 `LibraryView.swift:355,525`、`TelegramView.swift:332,407`、`TelegramChannelView.swift:229`、`PanShareCardView.swift:391`、`RootView.swift:125` | 准则 1、2 | 行点击用 `.onTapGesture` 丢原生高亮与无障碍语义；手画 `chevron.right` 替代 `NavigationLink`；iPad 侧栏未用 `List(selection:)` | 2.5 h | 低 |
| **P2-06** | P2 | 列表/状态动效 `LibraryView.swift:232`、`TasksView.swift:31,79`、`TaskRowView.swift:146`、`GalleryPickerSheet.swift:134`、`ToastOverlay.swift:14-27` 等 | 准则 2 | 模式切换/删行/横幅/按钮态切换与选图勾选缺动画；`ToastOverlay` 缺 `.id(message)` 且硬编码 `bottomPadding: 124` 易被键盘遮挡 | 2.5 h | 低 |
| **P2-07** | P2 | 图集大图预览 `GalleryPickerSheet.swift:301-377` | 准则 1、2 | 手搓「上一张/下一张」按钮切图，不支持滑动翻页与缩放；改原生 `TabView(.page)` + 缩放或 `.quickLookPreview` | 1.5 h | 低 |
| **P2-08** | P2 | 主线程同步 I/O `HomeViewModel.swift:614,652`、`CommentsExportSheet.swift:197`、`TasksView.swift:312`、`MediaPlayerSheet.swift:105`、`PageFetcher.swift:253,375` 等 | 准则 3 | `@MainActor` 与 `body` 内同步调 `FileManager`、`PHAsset.fetchAssets` 及 3 MB HTML `JSONSerialization`；全部下沉 `Task.detached` | 2.0 h | 中 |
| **P2-09** | P2 | 品牌加载动画 `SparkMark.swift:16-24`、`RootView.swift:219`、`SidebarContainer.swift:48`、`ResultCardView.swift:61` | 准则 2、3 | 离屏侧边栏与多张排队卡片各自常驻 60 fps `TimelineView` 重绘矢量 `Canvas`；引入 `paused` 参数，排队态换原生 `ProgressView()` | 1.0 h | 低 |
| **P2-10** | P2 | 下载页播放相册视频 `TasksView.swift:308-322` | 准则 1 | 默认保存至相册，但在下载页点已完成视频却仅弹 Toast 劝去历史页播；直接复用原生 `MediaPlayerSheet`（`AVKit.VideoPlayer`） | 0.5 h | 低 |
| **P2-11** | P2 | 卡片滑动/表单细节 `HomeView.swift:241-334`、`HistoryDetailSheet.swift:170-206`、`ClipRangeSheet.swift:225`、`TelegramLoginSheet.swift:118,216` | 准则 1 | 详情页手写键值行应改 `LabeledContent`；数字键盘缺 `ToolbarItemGroup(placement: .keyboard)`「完成」键；首页卡片可评估原生 `List` + `.swipeActions` | 2.0 h | 低 |
| **P3-01** | P3 | 触控热区与字体 `TaskRowView.swift:156,171`、`ResultCardView.swift:279`、`HomeView.swift:358,489`、`GalleryPickerSheet.swift:195` | 准则 1 | 任务行暂停/取消圆钮仅 `30×30 pt`（间距 `6 pt`）易误触取消；固定 `.system(size:)` 不跟随 Dynamic Type；选图格缺无障碍标签 | 1.5 h | 低 |
| **P3-02** | P3 | 渲染期重复格式化/投影 `Greetings.swift:139`、`LibraryViewModel.swift:262`、`PanShareCardView.swift:153,385`、`TelegramViewModel.swift:74`、`HelpView.swift:242` | 准则 3 | `body` 内重复创建 `ByteCountFormatter` / `DateFormatter`、反复解析 Markdown `AttributedString` 与拍平树；改静态复用 / `.formatted(.byteCount)` / 缓存 | 1.5 h | 低 |
| **P3-03** | P3 | 次级空态与无效开关 `PanShareCardView.swift:158,238`、`TelegramView.swift:148,325`、`LoginView.swift:353`、`DownloadOptionsPopover.swift:50-61` | 准则 1 | 空目录/空对话/空 Cookie 用裸文本而非 `ContentUnavailableView`；网盘卡片手搓搜索框；`DownloadOptionsPopover` 暴露已决定不做的谷歌云盘开关 | 1.5 h | 低 |
| **P3-04** | P3 | 剪贴板按钮本地化与对比度 `HomeView.swift:498-514`、`PanView.swift:169`、`TelegramView.swift:277`、`project.yml:3` | 准则 1 | `m0-home.png` 实见系统 `PasteButton` 在英文回退下显示 `"Paste"` 且空剪贴板浅粉底白字对比度过低；统一本地化回退与按钮对比度 | 1.0 h | 高 |
| **P3-05** | P3 | 废弃包装文件 `Login/Pan/QR/TelegramPlaceholderView.swift` | 准则 1 | Wave 1 残留的 4 个零引用过渡包装文件；重构合入后清理删除 | 0.2 h | 低 |

---

## 二、P1 明细（用户必见 · 低成本高收益）

### P1-01｜下载页整表 4 Hz 级联重绘与大标题跳动
- **位置**：`ios/LinkDownloader/Features/Tasks/TasksView.swift:31, 84-85, 181-208, 295-306`
- **现状**：`TasksView.body` 直接读取每 250 ms 更新的 `viewModel.totalSpeedBytesPerSecond` 来拼接 `.navigationTitle(navigationTitleText)`（搭配 `.navigationBarTitleDisplayMode(.large)`）以及 `if viewModel.activeCount > 0 || viewModel.totalSpeedBytesPerSecond > 0`。这导致每次 4 Hz tick 都让整棵 `TasksView.body`、系统大标题导航栏、3 次 `filterTitle` 遍历和 `List` 整体重新求值，彻底抵消了 `PLAN.md §6` 精心设计的每行 `@Observable TaskRowModel` 隔离。
- **违反准则**：准则 3（列表与进度更新节流及局部刷新）
- **建议改动**：固定 `.navigationTitle("下载")` 不再拼速度；将 `speedSummaryBanner` 抽为独立 `struct SpeedSummaryBannerView: View` 单独观察 `viewModel.totalSpeedBytesPerSecond`；`TasksView` 条件只看 `viewModel.activeCount > 0`。
- **预估工时**：1.0 h｜**重构冲突风险**：低

### P1-02｜封面图与图文网格绕过 Nuke 下采样管线，退回裸 `AsyncImage`
- **位置**：`ios/LinkDownloader/Features/Home/ResultCardView.swift:333-342, 379-386`、`ios/LinkDownloader/Features/Home/GalleryPickerSheet.swift:143-153, 318-329`（对比已实现但零引用的 `ios/LinkDownloader/DesignSystem/CoverImageView.swift:9-146`）
- **现状**：`CoverImageView` 已按 `PLAN.md §6 / §11` 接好 Nuke 14.0.0（128 MB 磁盘缓存 + `ImageProcessors.Resize` 后台按显示尺寸下采样 + `CoverImagePipeline.startPrefetching`），但全仓 grep 0 处调用。首页 112×64 封面、36×36 图文预览条、选图 `LazyVGrid` 全部直用 `AsyncImage`，无持久化磁盘缓存、滚动离屏即重下，且大图直接以原分辨率解码进内存。
- **违反准则**：准则 3（缩略图后台下采样、预取与滚动流畅）
- **建议改动**：全部替换为 `CoverImageView(url:size:cornerRadius:)`；在 `HomeViewModel` 返回多卡结果与 `GalleryPickerSheet.onAppear` 时调用 `CoverImagePipeline.startPrefetching(urls:targetSize:)`。
- **预估工时**：1.5 h｜**重构冲突风险**：低

### P1-03｜冷启动首帧前在主线程同步打开并迁移 GRDB SQLite
- **位置**：`ios/LinkDownloader/App/AppEnvironment.swift:47, 64, 144-150`、`ios/LinkDownloader/App/AppDelegate.swift:43`、`ios/LinkDownloader/App/LinkDownloaderApp.swift:12`、`ios/Packages/CoreKit/Sources/CoreKit/Queue/GRDBDownloadStore.swift:10-27`
- **现状**：`AppEnvironment` 为 `@MainActor`，其静态单例 `sharedLive = AppEnvironment.live()` 在 `didFinishLaunchingWithOptions` 与 `LinkDownloaderApp` 初始化时同步触发 `GRDBDownloadStore(paths:)`，在主线程同步执行 `FileManager.createDirectory`、打开磁盘 WAL `DatabasePool`、执行 Schema 迁移并写 `isExcludedFromBackup` 文件属性，直接拖慢冷启动首帧。
- **违反准则**：准则 3（主线程不做磁盘文件与数据库 I/O；违背 `PLAN.md §6`）
- **建议改动**：用轻量的 `LazyGRDBDownloadStore` actor 包装 `DownloadStore`，在 `AppEnvironment.live()` 仅保存 `StoragePaths` 零 I/O 返回，首次调用或 `bootstrapInBackgroundIfNeeded()` 的 `Task.detached(priority: .utility)` 内再异步打开并迁移 `DatabasePool`。
- **预估工时**：2.0 h｜**重构冲突风险**：中

### P1-04｜4 处「空壳 `withAnimation {}`」导致核心操作完全无动画
- **位置**：`ios/LinkDownloader/Features/Home/HomeView.swift:294-297`、`ios/LinkDownloader/Features/Pan/PanShareCardView.swift:88-91, 330-333`、`ios/LinkDownloader/Features/Telegram/TelegramChannelView.swift:157-160`
- **现状**：4 处代码均写成了 `withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) { // 注释 }`，而真正修改 `@Observable` 状态的 `await viewModel.removeCard(...)` / `closeShare(...)` / `toggleExpand(...)` / `switchKind(...)` 全在闭包外面执行，导致卡片删除、网盘目录折叠展开、TG 分类切换实际零动画。
- **违反准则**：准则 2（列表增删、展开与切换弹簧动效）
- **建议改动**：删除空壳 `withAnimation`，将实际数组移除与 `node.isExpanded.toggle()` / `selectedKind = kind` 赋值放在 `@MainActor` 的 `withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion))` 内；网盘文件夹箭头使用单个 `"chevron.right"` + `.rotationEffect(.degrees(node.isExpanded ? 90 : 0))` 实现平滑旋转。
- **预估工时**：1.0 h｜**重构冲突风险**：低

### P1-05｜全局缺失 `.contentTransition(.numericText())` 与进度条平滑插值
- **位置**：`ios/LinkDownloader/Features/Tasks/TaskRowView.swift:116, 125, 132`、`ios/LinkDownloader/Features/Tasks/TasksView.swift:194, 199`、`ios/LinkDownloader/Features/Home/HomeView.swift:68, 344`、`ios/LinkDownloader/App/RootView.swift:333`、`ios/LinkDownloader/Features/Home/ClipRangeSheet.swift:96, 121, 166`、`EpisodePickerSheet.swift:148, 302`、`GalleryPickerSheet.swift:123, 247`、`PanShareCardView.swift:230, 291`、`TelegramChannelView.swift:350, 354`、`CommentsExportSheet.swift:117`、`RuntimeSelfCheckView.swift:184, 188`
- **现状**：全仓 0 处使用 SwiftUI 原生 `.contentTransition(.numericText())`；下载百分比、速度、字节数、角标、勾选计数和滑块时间每跳一次生硬替换；`TaskRowView` 的线性 `ProgressView(value:)` 无插值动画，在 4 Hz 采样下呈明显阶梯卡顿感。
- **违反准则**：准则 2（进度与数字变化对齐 Claude iOS 细腻质感）
- **建议改动**：在所有高频变化数值文本上添加 `.contentTransition(.numericText())` + `.monospacedDigit()` 搭配短弹簧 `.animation(Motion.resolve(.snappy(duration: 0.22), reduceMotion: reduceMotion), value: ...)`；给 `ProgressView(value:)` 叠加 `.animation(Motion.resolve(.spring(duration: 0.28, bounce: 0), reduceMotion: reduceMotion), value: row.fractionCompleted)`。
- **预估工时**：1.5 h｜**重构冲突风险**：低

### P1-06｜SwiftUI `body` 在主线程同步执行 Base64 与 `UIImage(data:)` 图像解码
- **位置**：`ios/LinkDownloader/Features/Telegram/TelegramChannelView.swift:129, 328`、`ios/LinkDownloader/Features/Telegram/TelegramView.swift:362`、`ios/LinkDownloader/Features/Pan/PanAccountsSheet.swift:243`、`ios/LinkDownloader/Features/Pan/PanCaptchaSheet.swift:89`、`ios/LinkDownloader/Features/Telegram/TelegramLoginSheet.swift:162`、`ios/LinkDownloader/App/RootView.swift:284`、`ios/LinkDownloader/Features/Settings/SettingsView.swift:400`、`ios/LinkDownloader/Features/Pan/PanViewModel.swift:94-108`
- **现状**：`DataURIImageDecoder.decode(_:)` 毫无缓存，直接在 SwiftUI `body` 同步执行 `Data(base64Encoded:)` + `UIImage(data:)`。在 `TelegramChannelView` 中，用户每勾选 1 个媒体项触发 `selectedItemIDs` 变化，屏幕上所有可见行都会重新在主线程 Base64 解码缩略图与头像；在 `PanCaptchaSheet` 每输入一个验证码字符就会重解码一次验证码图；`RootView` 与 `SettingsView` 每次重绘也都同步把 512×512 头像 `Data` 解码为 `UIImage`。
- **违反准则**：准则 3（主线程禁止同步图像解码）
- **建议改动**：在 `DataURIImageDecoder` 增加 `NSCache<NSString, UIImage>` 内存缓存与异步解码组件 `DataURIImageView`（缓存未命中时在 `Task.detached` 解码并通过 `preparingForDisplay()` 预解压）；`AppEnvironment` 与 `SettingsViewModel` 在后台加载头像时直接存 `UIImage?`（或由后台预解码后发布）。
- **预估工时**：2.0 h｜**重构冲突风险**：低

### P1-07｜首页空态↔结果页无过渡，且底栏与主按钮弃用系统材质与原生样式
- **位置**：`ios/LinkDownloader/Features/Home/HomeView.swift:25-39, 377-394, 420-578`、`ios/LinkDownloader/Features/Home/ResultCardView.swift:221-246, 311-325, 446-462, 517-530`、`ios/LinkDownloader/Features/Home/EpisodePickerSheet.swift:294-332`、`GalleryPickerSheet.swift:240-289`、`PanShareCardView.swift:286-303`、`TelegramChannelView.swift:155-174, 362-384`、`QRScannerView.swift:222-230`、`ios/LinkDownloader/DesignSystem/ToastOverlay.swift:15-28`（对照 `ios/docs/screenshots/m0-home.png`）
- **现状**：
  1. `HomeView` 首次提交链接从 `emptyHero` 切到 `resultCardList` 时外层 `VStack` 无 `.animation`/`.transition`，画面瞬间硬闪；输入框右侧 `xmark.circle.fill` 无过渡；`ResultCardView` 内部 4 种态切换无 `.transition(.opacity)`。
  2. 全 App（除 `QRScannerView:92` 与 `ShareViewController:104`）几乎零使用系统 `Material`，从 `m0-home.png` 可见 iOS 26/27 顶部导航栏按钮已自带原生玻璃材质，而底部输入栏和所有页底工具栏仍用 `VStack` + 死白 `palette.surface` 拼装，缺乏内容穿透感与材质统一性。
  3. 全仓 10 余处手搓圆角/胶囊主按钮及 `flagToggleChip`，而另一半页面又用原生 `.borderedProminent`，视觉与禁用态割裂。
- **违反准则**：准则 1（复用原生 `ButtonStyle`、`ToggleStyle(.button)`、`.safeAreaInset`、系统材质）、准则 2（对齐 Claude iOS 首页核心动效）
- **建议改动**：
  - `HomeView` 空态↔列表加 `.transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))` 与 `Motion.cardAppear`；清除按钮加 `.transition(.scale(scale: 0.75).combined(with: .opacity))`；`ResultCardView` 四态子视图分别加 `.transition(.opacity)`。
  - `HomeView`、`EpisodePickerSheet`、`GalleryPickerSheet`、`TelegramChannelView` 底栏改用原生 `.safeAreaInset(edge: .bottom)` + `.background(.regularMaterial)` / `.background(.bar)`。
  - `ResultCardView.flagToggleChip` 改原生 `Toggle(title, systemImage: ..., isOn: ...).toggleStyle(.button).buttonBorderShape(.capsule).controlSize(.small)`；手搓主按钮和芯片统一改为原生 `.buttonStyle(.borderedProminent)` / `.bordered` + `.buttonBorderShape(.capsule / .roundedRectangle)`。
- **预估工时**：2.5 h｜**重构冲突风险**：低

### P1-08｜侧边栏手势范围受限、拖出不收键盘、切页硬切且销毁首页状态
- **位置**：`ios/LinkDownloader/DesignSystem/SidebarContainer.swift:15-95`、`ios/LinkDownloader/App/RootView.swift:38-46, 81-102, 332-339, 382-386`、`ios/LinkDownloader/Features/Home/HomeView.swift:14`
- **现状**：
  1. `RootView.swift:40` 传入 `edgeDragEnabled: router.destination == .home`，导致切到下载/历史/网盘/设置/帮助页后无法从左边缘滑出侧边栏，与 Claude iOS 全局手势不一致。
  2. `SidebarContainer` 拖拽结束未利用 `value.velocity.width`（iOS 17 原生速度值）调整弹簧响应，且用户从首页左缘滑出抽屉时不自动收起软键盘，键盘会盖在抽屉之上。
  3. 侧边栏活跃任务红点（`RootView.swift:332-339`）和分区计数（`382-386`）手搓 UI，而非使用 SwiftUI `List` 原生 `.badge(...)`。
  4. `RootView.destinationView` 用 `switch` 直接销毁重建页面，不仅切页完全无过渡动画，更导致用户点右上角看一眼「下载列表」再回首页时，`HomeView` 的 `@State private var viewModel = HomeViewModel()` 被重建，**所有已解析卡片全部丢失**（`PanView` 同理）。
- **违反准则**：准则 1（复用 `.badge()`）、准则 2（对齐 Claude iOS 抽屉交互与切页过渡）
- **建议改动**：所有一级页面开启 `edgeDragEnabled`；抽屉打开时自动调用 `UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)` 收起键盘，并参考 `value.velocity.width` 触发弹簧回弹；侧边栏行数字改 `.badge(...)`；为 `destinationView` 容器加轻量交叉淡入，并将 `HomeViewModel`（及 `PanViewModel`）提升至 `RootView`/`AppEnvironment` 保活。
- **预估工时**：2.5 h｜**重构冲突风险**：中

### P1-09｜多链接与批量选集串行 `await` 解析，浪费 3 路并发池
- **位置**：`ios/LinkDownloader/Features/Home/HomeViewModel.swift:423-440, 451-461`
- **现状**：`submitVideoURLs` 先在一个 `for` 循环中串行 `await parseService.needsQueue(url:)`（全部查完才插卡片），随后又在 `for card in newCards { await parseCard(...) }` 中**逐个串行等待**解析完成；`retryAllFailed()` 同样串行。尽管 `EmbeddedPythonRuntime` 已实现 3 路解析并发信号量（`parseSemaphore(3)`）和队列型站点 1 路信号量（`queuedParseSemaphore(1)`），首页完全没有发挥出来。
- **违反准则**：准则 3（解析并发与响应速度，违背 `PLAN.md §6` 并发设计）
- **建议改动**：收到多链接后立即生成占位卡片插入列表，再用 `withTaskGroup(of: Void.self)` 并行调度每张卡片的 `needsQueue` + `parseCard`（由底层 `EmbeddedPythonRuntime` 信号量自然控流），`retryAllFailed` 同理并行。
- **预估工时**：1.0 h｜**重构冲突风险**：低

---

## 三、P2 明细（常见流程 · 中等投入）

### P2-01｜事件监听风暴与双写：侧栏 4 路无防抖重查、下载页主线程双写 `progressStore`
- **位置**：`ios/LinkDownloader/App/AppEnvironment.swift:295-312, 373-395`、`ios/LinkDownloader/Features/Tasks/TasksViewModel.swift:393-409, 443-506, 638-656`、`ios/LinkDownloader/Features/Pan/PanViewModel.swift:145-152`、`ios/LinkDownloader/Features/Telegram/TelegramViewModel.swift:90-97`
- **现状**：
  1. `AppEnvironment` 每收到一次 `.taskUpdated` / `.tasksUpdated` 就无防抖启动 `refreshSidebarMetadata()`，并发拉取 `downloadQueue.tasks()`、`pan.listTasks()`（Go RPC）、`library.recentDownloads(12)`（Python SQLite）与 `library.sections()`（Python SQLite），批量入队时瞬间爆发数十次重复跨语言调用。
  2. `PanEngineSeam.startEventRelay`（`PanEngineSeam.swift:174-191`）已在后台把网盘进度写入 `progressStore`，而 `TasksViewModel.startObserving()`（`402-409, 638-656`）在 `@MainActor` 再次订阅同一流并把每个 `.progress` 项在主线程 map 一遍**重复写进 `progressStore`**。
  3. `TasksViewModel` 的 `pause`/`resume`/`cancel`/`retry`/`remove` 每次单行操作后都全量 `await reload()`（含 Go RPC）。
  4. `PanViewModel` 与 `TelegramViewModel` 在 `@MainActor` 上直接 `for await` 消费 `panEngine.events()`，即便丢弃 `.progress` 事件，每 250 ms 仍会唤醒主线程。
- **违反准则**：准则 3（主线程事件负载与跨语言调用节流）
- **建议改动**：给 `refreshSidebarMetadata()` 加 300 ms 合并防抖并取消未完成前序任务，且仅在 `.taskCompleted`/分区改动时查 `library`；移除 `TasksViewModel.handlePanEvent` 重复的 `.progress` 写入，改为直接增量更新；三个 ViewModel 的事件流先在 `Task.detached(priority: .utility)` 过滤无关事件再回 `@MainActor`。
- **预估工时**：2.5 h｜**重构冲突风险**：中

### P2-02｜多处 `.sheet` 挡位（detents）与呈现方式不合理，存在挤压与遮挡
- **位置**：`ios/LinkDownloader/App/RootView.swift:60-63, 188-189, 192-194`、`ios/LinkDownloader/Features/Pan/PanCaptchaSheet.swift:82`、`ios/LinkDownloader/Features/Home/HomeView.swift:142, 162, 193-201`、`ios/LinkDownloader/Features/Login/LoginView.swift:100-113`、`ios/LinkDownloader/Features/Library/LibraryView.swift:118-120`、`ios/LinkDownloader/Features/Home/GalleryPickerSheet.swift:95-101`
- **现状**：
  - `QRScannerView`（`RootView.swift:62`）设 `[.medium, .large]` 默认半屏打开，220×220 取景框 + 底部提示 + 相册按钮被严重挤压。
  - `PanCaptchaSheet`（`PanCaptchaSheet.swift:82`）锁死单一 `.medium`，点击输入框弹出软键盘后按钮被挤出可视区。
  - `EpisodePickerSheet`、`GalleryPickerSheet`、`BiliQRLoginSheet`、`WebLoginSheet` 均设单一 `.presentationDetents([.large])` 却开启 `.presentationDragIndicator(.visible)`（无法拖出多挡位，且 `WebLoginSheet` 缺 `.presentationContentInteraction(.scrolls)` 易与网页下拉冲突）。
  - 黑底全屏的 `MediaPlayerSheet` 与 `GalleryImagePreviewSheet` 均用普通 `.sheet`，边缘露出亮色背景卡片条。
  - `DownloadOptionsPopover` 在 iPad（regular 宽屏）上仍弹 `.sheet` 而未用原生 `.popover`；`RootView.swift:188` 对 `SectionEditorSheet` 重复叠加了已内建的 `.presentationDetents`。
- **违反准则**：准则 1（原生 `.sheet` / `.fullScreenCover` / `.popover` 正确用法）、准则 2（Sheet 体验对齐 Claude iOS）
- **建议改动**：`QRScannerView`、`MediaPlayerSheet`、`GalleryImagePreviewSheet` 改 `.fullScreenCover`（或默认 `.large` + `.presentationBackground(.black)`）；`PanCaptchaSheet` 改 `[.medium, .large]`；`WebLoginSheet` 补 `.presentationContentInteraction(.scrolls)`；移除单 `.large` 的冗余 detent 及 `RootView` 重复声明；iPad 下载选项用 `.popover`；统一所有常规 Sheet 使用 `.presentationCornerRadius(24)` 对齐 Claude 柔和圆角。
- **预估工时**：2.0 h｜**重构冲突风险**：低

### P2-03｜评论抓取、内核更新及网盘/TG 扫描进度未做 4 Hz 节流
- **位置**：`ios/LinkDownloader/Python/ios_bridge.py:228-252`、`ios/LinkDownloader/Features/Home/HomeViewModel.swift:660-664`、`ios/LinkDownloader/Features/Settings/SettingsViewModel.swift:109-111`、`ios/Packages/PanKit/Sources/PanKit/Implementation/LivePanEngine.swift:925-933`
- **现状**：`ios_bridge.py` 中下载进度 `_Progress` 做了 0.25 s 节流，但 `_CoreUpdateProgress`（228–230 行）与 `_CommentsCallback`（238–252 行）零节流，每次回调直接经 `HomeViewModel:661` / `SettingsViewModel:110` 派发 `Task { @MainActor }`；同时 `LivePanEngine`（925–933 行）只合并了 `tasksUpdated` 和 `progress`，`addProgress`、`listProgress`、`tgScanProgress` 均未合并直接透传到主线程。
- **违反准则**：准则 3（所有高频进度更新必须节流 ≤ 4 Hz）
- **建议改动**：先在 Swift 层（低冲突）给 `HomeViewModel.startCommentsExport` 与 `SettingsViewModel.installCoreUpdate` 增加基于 `ContinuousClock` 的 250 ms 节流器（阶段文字变化立即放行）；同步在 `LivePanEngine` 为 3 种扫描/添加进度补齐 250 ms 合并；待仓库重构落地后再补 `ios_bridge.py` 源头节流。
- **预估工时**：2.0 h｜**重构冲突风险**：高（改 `ios_bridge.py` 为高；若拆分为仅改 Swift ViewModel 为低、`LivePanEngine` 为中）

### P2-04｜触感反馈（`.sensoryFeedback`）语义混用，高频操作缺少按压与触感反馈
- **位置**：`ios/LinkDownloader/DesignSystem/Motion.swift:49-54`、`ResultCardView.swift:221, 268, 288, 299, 447`、`HomeView.swift:352, 365, 517, 538`、`ClipRangeSheet.swift:100-138`、`CommentsExportSheet.swift:163`、`HistoryDetailSheet.swift:36`、`PanCaptchaSheet.swift:50`、`SectionEditorSheet.swift:286`、`TelegramLoginSheet.swift:126, 239, 273`
- **现状**：`Motion.Feedback` 仅有 4 个 token，全 App 几乎清一色用 `buttonTap`（包括删除/退出登录/清空等破坏性操作、勾选框切换和复制成功）；首页卡片的清晰度选择/保存封面/剪片段/移除/快捷开关芯片、剪片段滑块与确认、评论抓取、复制全部详情、验证码提交、TG 登录提交等均无按压态与 `.sensoryFeedback`。
- **违反准则**：准则 2（按压与触感反馈对齐 Claude iOS 的轻快、克制、分语义）
- **建议改动**：在 `Motion.Feedback` 补齐 `.selection`（筛选/勾选/分段/图标选择）、`.success`（下载入队/复制/保存/登录成功）、`.warning`（删除/清空/校验失败）；给缺失处补齐原生 `.buttonStyle` / `ClaudePressButtonStyle` 与语义匹配的 `.sensoryFeedback`。
- **预估工时**：2.0 h｜**重构冲突风险**：低

### P2-05｜列表行用 `.onTapGesture` 和手画 `chevron.right` 替代原生 `Button` / `NavigationLink` / `List(selection:)`
- **位置**：`ios/LinkDownloader/Features/Library/LibraryView.swift:355, 525`、`ios/LinkDownloader/Features/Telegram/TelegramView.swift:332-338, 407-409`、`ios/LinkDownloader/Features/Telegram/TelegramChannelView.swift:229-232`、`ios/LinkDownloader/Features/Pan/PanShareCardView.swift:391-394`、`ios/LinkDownloader/Features/Settings/SettingsView.swift:297-312`、`ios/LinkDownloader/Features/Login/LoginView.swift:267-301`、`ios/LinkDownloader/App/RootView.swift:125-175`
- **现状**：`LibraryView`、`TelegramChannelView`、`PanShareCardView` 在列表行上用 `.onTapGesture`，导致点击时完全没有 iOS 原生列表行按压变灰高亮、键盘导航和 VoiceOver 按钮角色；`TelegramView` 手画 `chevron.right` + `Button` 驱动异步 `openChannel` 后再设 `isChannelPresented = true`，点击后网络请求期间行上无任何选中/加载态反馈；iPad `NavigationSplitView` 左栏未用原生 `List(selection:)`，丢失系统侧栏材质选中态与外接键盘上下切换。
- **违反准则**：准则 1（复用原生列表行交互组件）、准则 2（原生导航推入与按压高亮）
- **建议改动**：将 `.onTapGesture` 列表行替换为 `Button`（保留原生 list row highlight）或 `NavigationLink(value:)`；`TelegramView` 改用 `NavigationLink(value: dialog)` 并在目标页 `.task` 加载频道（即时推入无卡顿等待）；iPad 侧栏改为 `List(selection: $selection)`。
- **预估工时**：2.5 h｜**重构冲突风险**：低

### P2-06｜列表增删、横幅、行内状态按钮及 Toast 切换缺少连贯动效
- **位置**：`ios/LinkDownloader/Features/Library/LibraryView.swift:232-278`、`ios/LinkDownloader/Features/Tasks/TasksView.swift:31-42, 79-83`、`ios/LinkDownloader/Features/Tasks/TaskRowView.swift:146-268`、`ios/LinkDownloader/Features/Home/GalleryPickerSheet.swift:134-197`、`ios/LinkDownloader/Features/Home/DownloadOptionsPopover.swift:78-90`、`ios/LinkDownloader/Features/Login/LoginView.swift:64-78`、`ios/LinkDownloader/Features/Settings/RuntimeSelfCheckView.swift:20-34, 160-200`、`ios/LinkDownloader/DesignSystem/ToastOverlay.swift:14-27`
- **现状**：
  - `LibraryView` 切换下载/解析模式或左滑删除后数组整体硬替换无过渡；`TasksView` 的总速度横幅、流量提示横幅、`emptyStateView` 及 `TaskRowView` 暂停↔继续↔完成按钮切换均无 `.animation`/`.transition`。
  - `GalleryPickerSheet` 勾选蒙层与边框硬闪；`DownloadOptionsPopover` 弹幕子选项展开、`LoginView` / `RuntimeSelfCheckView` 状态与错误横幅显隐无动画。
  - `ToastOverlay` 连续弹两条不同消息时，因缺少 `.id(message)` 直接生硬换字；且 `RootView.swift:51` 硬编码 `bottomPadding: 124`，首页多行输入展开或弹出软键盘时 Toast 会被输入框/键盘遮住。
- **违反准则**：准则 2（列表增删、控件显隐与 Toast 动效对齐 Claude iOS）
- **建议改动**：为上述状态变化补 `Motion.resolve(Motion.cardAppear / Motion.composerExpand, reduceMotion: reduceMotion)` 与 `.transition(.opacity)`；给 `ToastOverlay` 增加 `.id(message)`，并改用 `.safeAreaInset` 或动态避让键盘/底部栏高度。
- **预估工时**：2.5 h｜**重构冲突风险**：低

### P2-07｜图集大图预览手搓上下张按钮，缺少原生滑动翻页与缩放
- **位置**：`ios/LinkDownloader/Features/Home/GalleryPickerSheet.swift:301-377`
- **现状**：`GalleryImagePreviewSheet` 每次只放一张 `AsyncImage`，靠底部「上一张」「下一张」按钮切图，既不能左右滑动翻页也不能双指缩放查看细节。
- **违反准则**：准则 1（复用原生 `TabView(.page)` / `.quickLookPreview`）、准则 2（手势跟手过渡）
- **建议改动**：用 `TabView(selection: $currentIndex) { ... }.tabViewStyle(.page(indexDisplayMode: .automatic))` 承载全部图片实现跟手左右滑页（内嵌 `CoverImageView` 按屏幕尺寸解码，配合 `MagnifyGesture` 或提供原生 QuickLook 预览）。
- **预估工时**：1.5 h｜**重构冲突风险**：低

### P2-08｜多处 `@MainActor` 与 `body` 同步调用 `FileManager`、`PHAsset.fetchAssets` 及大 HTML JSON 解析
- **位置**：`ios/LinkDownloader/Features/Home/HomeViewModel.swift:614, 652`、`ios/LinkDownloader/Features/Home/CommentsExportSheet.swift:153, 192-203`、`ios/LinkDownloader/Features/Tasks/TasksView.swift:312`、`ios/LinkDownloader/Features/Library/LibraryView.swift:148`、`ios/LinkDownloader/Features/Login/LoginView.swift:502`、`ios/LinkDownloader/Features/Library/MediaPlayerSheet.swift:81, 105`、`ios/Packages/CoreKit/Sources/CoreKit/Runtime/PageFetcher.swift:253-259, 371-386`
- **现状**：
  - `CommentsExportSheet.swift:153 -> 197` 在 SwiftUI `body` 渲染期间同步调 `FileManager.default.fileExists(atPath:)`；`HomeViewModel`、`TasksView`、`LibraryView`、`LoginView` 多处在 `@MainActor` 同步执行 `createDirectory` / `fileExists` / `removeItem`。
  - `MediaPlayerSheet.loadMedia()` 在 `@MainActor` 同步执行 `PHAsset.fetchAssets(withLocalIdentifiers:options:)`（可能触发相册数据库 IPC 阻塞主线程）。
  - `PageFetcher.swift` 的 `PageWatchSession`（`@MainActor`）截取最高 **3 MB** `outerHTML` 后，在主线程同步执行 `JSONSerialization.jsonObject` 与 `JSONSerialization.data`；`PageFetchSession` 每 400 ms 在主线程对整页 HTML 做 `marks.allSatisfy({ html.contains($0) })`。
- **违反准则**：准则 3（主线程严禁文件 I/O、相册同步查询、大字符串扫描与 JSON 编解码）
- **建议改动**：将所有 `FileManager` 调用与 `PHAsset.fetchAssets` 移入 `Task.detached(priority: .utility)`；`CommentsExportSheet` 改为在 `commentResult` 变更时异步计算一次 `shareFileURL`；`PageFetcher` 仅在 `@MainActor` 调 `evaluateJavaScript` 取回字符串，拿到后立刻抛进后台线程做 `marks` 匹配与 `JSONSerialization`。
- **预估工时**：2.0 h｜**重构冲突风险**：中（`Features/*` 为低，`CoreKit/Runtime/PageFetcher.swift` 为中）

### P2-09｜离屏侧边栏与多张排队卡片并发跑多条 60 fps `SparkMark` `TimelineView`
- **位置**：`ios/LinkDownloader/DesignSystem/SparkMark.swift:16-24`、`ios/LinkDownloader/App/RootView.swift:219`、`ios/LinkDownloader/DesignSystem/SidebarContainer.swift:48-55`、`ios/LinkDownloader/Features/Home/ResultCardView.swift:61`
- **现状**：`SidebarContainer` 关闭态仍将 `sidebar()` 挂载在屏幕外，启动阶段与首页同时跑 60 fps `Canvas` 矢量重绘；用户一次粘贴 10 条链接时，每张处于「排队中」或「解析中」的 `ResultCardView` 都会各起一个独立的 60 fps `TimelineView` 每帧重算 9 条射线 + 三角路径。
- **违反准则**：准则 2（克制动效）、准则 3（避免无意义的离屏/多实例 60 fps 主线程绘图）
- **建议改动**：为 `SparkMark` 增加 `paused` 开关并利用 `TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: ...))` 及 `context.cadence`；侧边栏仅在 `router.isSidebarOpen` 为真时启用动画；卡片排队态改用静态图标或系统原生 `ProgressView()`，仅活跃解析卡片播放动效。
- **预估工时**：1.0 h｜**重构冲突风险**：低

### P2-10｜下载页已完成相册视频未复用现成原生 `MediaPlayerSheet`
- **位置**：`ios/LinkDownloader/Features/Tasks/TasksView.swift:308-322`（对比 `ios/LinkDownloader/Features/Library/MediaPlayerSheet.swift:19`）
- **现状**：`PLAN.md §14` 已定默认保存位置为系统「照片」，但用户在「下载」页点已完成视频的「打开」按钮时，`openCompletedRow` 对 `.photoLibrary` 仅弹 Toast「已保存至系统照片，也可在历史记录页播放」，未直接复用同仓库已实现的原生 `AVKit.VideoPlayer`（`MediaPlayerSheet`）。
- **违反准则**：准则 1（复用原生播放器并保持全 App 一致体验）
- **建议改动**：在 `TasksView` 增加 `@State private var playerTarget: MediaPlayerTarget?` 并挂 `.fullScreenCover(item: $playerTarget)` 复用 `MediaPlayerSheet`，实现下载完成即点即播。
- **预估工时**：0.5 h｜**重构冲突风险**：低

### P2-11｜详情页缺少 `LabeledContent`、数字键盘无「完成」键、首页卡片缺原生滑动操作
- **位置**：`ios/LinkDownloader/Features/Library/HistoryDetailSheet.swift:170-206`、`ios/LinkDownloader/Features/Home/ClipRangeSheet.swift:225-226`、`ios/LinkDownloader/Features/Telegram/TelegramLoginSheet.swift:118, 216, 235`、`ios/LinkDownloader/Features/Home/HomeView.swift:241-334`
- **现状**：`HistoryDetailSheet` 的 `detailRowView` 与 `specRow` 手写 `HStack { Text; Spacer; Text }`，在大号辅助字体下容易左右挤占截断；`ClipRangeSheet` 与 `TelegramLoginSheet` 使用 `.keyboardType(.numberPad / .phonePad)` 但没有键盘顶部收起工具栏，iPhone 上只能盲点空白；`HomeView` 卡片用 `ScrollView + LazyVStack` 只能点小圆叉移除，缺少 iOS 原生 `.swipeActions`。
- **违反准则**：准则 1（复用 `LabeledContent`、`ToolbarItemGroup(placement: .keyboard)`、`List` + `.swipeActions`）
- **建议改动**：`HistoryDetailSheet` 改用原生 `LabeledContent`；所有数字/电话键盘页加 `ToolbarItemGroup(placement: .keyboard)`「完成」按钮；评估将 `HomeView` 结果列表迁至 `.listStyle(.plain)` + `.listRowSeparator(.hidden)` 以支持原生左滑移除、右滑快速下载及 Cell 复用。
- **预估工时**：2.0 h｜**重构冲突风险**：低

---

## 四、P3 明细（细节打磨 / 高冲突风险）

### P3-01｜任务行操作按钮热区仅 30×30 pt 且多处字号不跟随 Dynamic Type
- **位置**：`ios/LinkDownloader/Features/Tasks/TaskRowView.swift:156, 171, 192, 214, 241`、`ios/LinkDownloader/Features/Home/ResultCardView.swift:279, 292, 303`、`ios/LinkDownloader/Features/Home/HomeView.swift:69, 358, 371, 489, 555`、`ios/LinkDownloader/Features/Home/GalleryPickerSheet.swift:195`
- **现状**：`TaskRowView` 中的暂停与取消圆形按钮仅 `30×30 pt`、间距仅 `6 pt`，远小于 Apple HIG `44×44 pt` 建议热区，下载中点暂停极易误触取消；多处图标使用硬编码 `.font(.system(size: ...))`；`GalleryPickerSheet` 图片格使用 `.onTapGesture` 且缺少 `.accessibilityLabel` / `.accessibilityAddTraits([.isButton, .isSelected])`。
- **违反准则**：准则 1（遵循苹果 HIG 命中热区、Dynamic Type 与无障碍原生规范）
- **建议改动**：按钮热区至少扩至 `44×44 pt`（或拉开暂停与取消按钮间距并将取消收进 `.swipeActions` / 长按菜单）；固定字号改为语义样式或 `@ScaledMetric`；补齐选图格 VoiceOver 标注。
- **预估工时**：1.5 h｜**重构冲突风险**：低

### P3-02｜主线程 `body` 内高频重复创建 Formatter 与重算列表投影
- **位置**：`ios/LinkDownloader/Features/Home/Greetings.swift:139`、`ios/LinkDownloader/Features/Library/LibraryViewModel.swift:260-263`、`ios/LinkDownloader/Features/Pan/PanShareCardView.swift:153-154, 385, 464`、`ios/LinkDownloader/Features/Telegram/TelegramChannelView.swift:298, 354`、`ios/LinkDownloader/Features/Telegram/TelegramViewModel.swift:74-84`、`ios/LinkDownloader/Features/Help/HelpView.swift:242-270`、`ios/LinkDownloader/Features/Help/HelpViewModel.swift:29-46`
- **现状**：多处 `List`/`LazyVStack` 每行渲染都直接调 `ByteCountFormatter.string(...)`（每次内部构造 formatter）；`Greetings.holidays` 每次新建 `DateFormatter()`；`PanShareCardView` 每次按键/重绘全树遍历 `visibleNodes` 与 `selectedSummary`；`TelegramViewModel.selectedBytesTotal` 每次勾选 `flatMap` 全部媒体字典；`HelpRichBodyView` 每次重绘重新解析 Markdown `AttributedString`。
- **违反准则**：准则 3（减少主线程渲染期分配与 O(N) 重复计算）
- **建议改动**：使用静态复用 `ByteCountFormatter` / `DateFormatter` 或 Swift 原生 `bytes.formatted(.byteCount(style: .file))`；在 ViewModel/子视图中缓存已拍平的树节点、已选体积和 `AttributedString` 数组。
- **预估工时**：1.5 h｜**重构冲突风险**：低

### P3-03｜次级空态与表单未统一用原生组件，且残留未实现的「上传云盘」开关
- **位置**：`ios/LinkDownloader/Features/Pan/PanShareCardView.swift:158-190, 238-243`、`ios/LinkDownloader/Features/Telegram/TelegramView.swift:148-228, 325-329`、`ios/LinkDownloader/Features/Login/LoginView.swift:353-356`、`ios/LinkDownloader/App/RootView.swift:140-143`、`ios/LinkDownloader/Features/Home/DownloadOptionsPopover.swift:50-61`
- **现状**：网盘空目录、TG 无对话、登录无 Cookie 等使用裸 `Text` 占位；网盘分享卡片内手写搜索栏；`DownloadOptionsPopover` 仍展示「完成后上传云盘（已授权谷歌云盘时自动备份）」，但 `PLAN.md §14` 已明确 iOS 不做谷歌云盘备份。
- **违反准则**：准则 1（统一 `ContentUnavailableView` / 原生表单，清理无效界面元素）
- **建议改动**：空列表/无匹配态统一改用 `ContentUnavailableView` / `ContentUnavailableView.search`；隐藏或移除未实现的谷歌云盘开关。
- **预估工时**：1.5 h｜**重构冲突风险**：低

### P3-04｜`PasteButton` 英文回退与空剪贴板低对比度
- **位置**：`ios/LinkDownloader/Features/Home/HomeView.swift:498-514`、`ios/LinkDownloader/Features/Pan/PanView.swift:169-180`、`ios/LinkDownloader/Features/Telegram/TelegramView.swift:277-283`、`ios/project.yml:3`（实测见 `ios/docs/screenshots/m0-home.png`）
- **现状**：`m0-home.png` 实测可见，当设备/模拟器回退至 `project.yml` 的 `developmentLanguage: en` 时，`PasteButton` 在全中文界面中显示 `"Paste"`；且剪贴板为空处于禁用态时，`.tint(palette.accent)` 呈现极低对比度浅粉底白字，与右侧自定义胶囊按钮高度也不齐平。
- **违反准则**：准则 1（系统原生控件本地化与可读性适配）
- **建议改动**：核查 `zh-Hans` 本地化配置确保中文环境下系统控件全部汉化；统一 `PasteButton` 与相邻控件的 `.controlSize(.regular)` / `.tint` 对比度。
- **预估工时**：1.0 h｜**重构冲突风险**：高（触及 `ios/project.yml`）

### P3-05｜清理 4 个零引用的 `*PlaceholderView.swift` 遗留包装文件
- **位置**：`ios/LinkDownloader/Features/Login/LoginPlaceholderView.swift`、`ios/LinkDownloader/Features/Pan/PanPlaceholderView.swift`、`ios/LinkDownloader/Features/QR/QRPlaceholderView.swift`、`ios/LinkDownloader/Features/Telegram/TelegramPlaceholderView.swift`
- **现状**：Wave 1 隔离期间创建的薄转发壳，`RootView.swift` 及全部测试已直连正式 View，全仓无任何代码引用。
- **违反准则**：准则 1（代码克制，清理多余包装）
- **建议改动**：直接删除这 4 个文件。
- **预估工时**：0.2 h｜**重构冲突风险**：低

---

## 五、主线程耗时与节流专项核查结论（代码级）

| 检查维度 | 结果 | 涉及位置与说明 |
| --- | :---: | --- |
| **冷启动首帧 I/O** | ⚠️ 存在阻塞 | **P1-03**：`AppEnvironment.sharedLive` → `AppEnvironment.live()` 在 `@MainActor` 同步执行 `GRDBDownloadStore(paths:)` 开库与迁移。Python / Pan 启动本身已正确放进 `bootstrapInBackgroundIfNeeded()` 的 `Task.detached`。 |
| **图片解码与缓存** | ⚠️ 存在瓶颈 | **P1-02**（全仓 0 处使用 Nuke `CoverImageView`，封面/选图全裸用 `AsyncImage`）；**P1-06**（Telegram 列表、网盘二维码/验证码、侧栏与设置头像在 `body` 同步执行 Base64 / `UIImage(data:)`）。 |
| **下载进度 4 Hz 节流** | ⚠️ 局部穿透 | Python `_Progress`（0.25 s）、`LiveProgressStore`、`TasksViewModel` 4 Hz tick、`AVFoundationMuxer`、`MetalDanmakuComposer` 本身节流正确；但 **P1-01**（`TasksView.body` 与大标题被 4 Hz 速率拖着整表重绘）、**P2-01**（`TasksViewModel` 在主线程重复写 `progressStore`、`AppEnvironment` 侧栏刷新无防抖）。 |
| **其它进度流节流** | ⚠️ 缺失 | **P2-03**：Python `_CommentsCallback` / `_CoreUpdateProgress`、`LivePanEngine` 的 `addProgress` / `listProgress` / `tgScanProgress` 均未做 4 Hz 合并节流。 |
| **后台并发与主线程 I/O** | ⚠️ 局部违例 | **P1-09**（首页多链接解析串行 `await`）；**P2-08**（`PageFetcher` 主线程解析 3 MB HTML JSON、`MediaPlayerSheet` 主线程 `PHAsset.fetchAssets`、多处 `@MainActor` 与 `body` 同步 `FileManager` 调用）；**P3-02**（渲染期重复创建 Formatter 与重算树/Markdown）。 |

---

## 六、现有合规基线（做得好的部分，改造时保持）

以下模块已较好落实三条准则，无需推倒重来：
- **原生设置与表单**：`SettingsView`（`Form` + `LabeledContent` + `Stepper` + `Picker` + `PhotosPicker`）、`LicensesView`（`List` + `DisclosureGroup` + 后台读 `fonts-OFL.txt`）、`MeteredAlertModifier`（`.confirmationDialog`）、`HelpView`（`.searchable` + `DisclosureGroup` + `TabView(.page)`）。
- **原生系统能力接入**：`QRScannerView`（`DataScannerViewController` + `PhotosPicker` + 后台 `Vision` + `.ultraThinMaterial`）、`LibraryView`（`.searchable` + `ContentUnavailableView.search` + `.quickLookPreview` + `ShareLink` + `.fileExporter` + `.swipeActions`）、`ShareViewController`（`UIVisualEffectView(.systemMaterial)` + `UIButton.Configuration` + 弹簧入场 + Reduce Motion 判断）。
- **底层隔离与监控**：`Motion.swift` 集中维护弹簧参数并统一走 `Motion.resolve(..., reduceMotion:)`；`LiveProgressStore` 锁保护不碰主线程；`EmbeddedPythonRuntime` 专用队列释放 GIL；`MainThreadWatchdog`（100 ms 阈值）与 `MetricKitHangObserver` 已接入 Debug。

---

## 七、配合并行仓库重构的分批落地建议

当前另一名 worker 正在重构仓库目录与构建配置，建议严格按冲突风险分三批推进：

1. **第一批（低冲突，可立即并行，共 19 项 / 29.2 h）**
   - 仅修改 `ios/LinkDownloader/Features/*` 与 `ios/LinkDownloader/DesignSystem/*`：
   - 优先落完 7 项低风险 P1：**P1-01、P1-02、P1-04、P1-05、P1-06、P1-07、P1-09**（合计 10.5 h，用户体验提升最显著）。
   - 接着推进低风险 P2/P3：**P2-02、P2-03（Swift 侧先做）、P2-04、P2-05、P2-06、P2-07、P2-09、P2-10、P2-11** 及 **P3-01、P3-02、P3-03、P3-05**。
2. **第二批（中冲突，待仓库重构合入后，共 4 项 / 9.0 h）**
   - 涉及 `App/`、`CoreKit`、`PanKit`：**P1-03、P1-08、P2-01、P2-08（`PageFetcher` 部分）**。
3. **第三批（高冲突，最后收尾，共 2 项 / 3.0 h）**
   - 涉及 `ios/project.yml` 与 `ios/LinkDownloader/Python/ios_bridge.py`：**P2-03（Python 侧补齐）**、**P3-04**。
