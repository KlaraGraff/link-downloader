# iOS 版并行拆单与工期评估（WORKORDERS）

> [!WARNING]
> **历史文件，不要照做。** 这是项目早期的派单表。里面的派单方式、提交署名、「不 push」和工期都已过时。现行规矩见仓库根目录的 [AGENTS.md](../AGENTS.md)。

> 2026-12-15 制定。基于 `ios/PLAN.md`（含第 13 节里程碑 M1–M13、第 15 节接口定稿）与已落盘的协议 / Stub 骨架（`ios/Packages/{CoreKit,PanKit,MediaKit}`、`ios/LinkDownloader/Features/*/*ViewModel.swift`）。
>
> **使用方式**：下方「工单总表」用于调度；每个 `## WO-XX` 小节都是**自包含的 worker 任务书**，协调者可直接整节复制粘贴派单。

## 全局开发准则（maple 定，所有工单必守）

1. **原生组件优先**：界面尽量用 iOS 原生组件（`NavigationStack`、`List`、`Form`、`.sheet`、`presentationDetents`、`.searchable`、`Menu`、`ShareLink`、`PasteButton`、`PhotosPicker`、`fileImporter`、`QuickLook`、`VideoPlayer`、`DataScannerViewController`、`WKWebView`）和系统材质，少做自定义组件。
2. **Claude 动效对齐**：所有动画参数统一引用 `LinkDownloader/DesignSystem/Motion.swift` 并尊重 `accessibilityReduceMotion`；触感反馈用 `sensoryFeedback`。
3. **主线程零卡顿**：主线程只做界面状态更新；解析、下载、JSON 解码、SQLite 读写、媒体合并全部放后台；进度更新走三级节流（≤ 4 Hz）且列表按单行 `@Observable` 局部刷新。
4. **成熟组件 & 零改上游**：优先成熟、活跃、GPL-3.0 兼容的组件（见 `PLAN.md` §11）；**禁止修改上游 `app/`、`android/`、`pan/` 文件**；所有本地编译与测试统一经 `mac-ci-turn --build` 排队，禁用 GitHub Actions，禁用宿主机 GUI 自动化；不改已冻结的协议文件（`CoreKit/{Models,Protocols,Fakes}.swift`、`PanKit/{PanModels,PanEngine}.swift`、`MediaKit/MediaKit.swift`）；提交到本地分支、消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，**不 push**。

---

## 工单总表

| ID | 标题 | 覆盖里程碑 | 独占文件 / 目录（Owns） | 依赖（Depends on） | 预估耗时 |
| --- | --- | --- | --- | --- | --- |
| **WO-01** | Python 嵌入运行时、C 桥接、宿主服务与 YouTube JS 验证 | M1, M6, M8 底层 | `ios/Scripts/bootstrap.sh`（Python 段）、`ios/Scripts/sync_python.sh`、`ios/LinkDownloader/Python/`、`ios/Packages/CoreKit/Sources/CoreKit/{Runtime,Parse}/`、`ios/Packages/CoreKit/Tests/CoreKitTests/Runtime/`、`ios/project.yml`（Python Build Phase） | 无（Wave 1；前置 §12 Python 假设通过） | 2.5–3.5 h |
| **WO-02** | 下载队列、GRDB 持久化、三层后台下载与媒体库服务 | M3, M4 后端, M7 | `ios/Packages/CoreKit/Package.swift`、`ios/Packages/CoreKit/Sources/CoreKit/{Queue,Library}/`、`ios/Packages/CoreKit/Tests/CoreKitTests/{Queue,Library}/` | 无（Wave 1） | 2.5–3.5 h |
| **WO-03** | MediaKit 原生媒体管线（直通合并、能力探测、GIF、实况照片、片段裁剪） | M4 媒体, M11 媒体 | `ios/Packages/MediaKit/Sources/MediaKit/Implementation/`、`ios/Packages/MediaKit/Tests/MediaKitTests/Implementation/` | 无（Wave 1） | 2–3 h |
| **WO-04** | Go 网盘/TG/磁力桥接、HLS TS 转封装与 PanKit JSON-RPC 客户端 | M5, M9 引擎, M10 引擎 | `ios/PanBridge/`、`ios/Scripts/build_pan.sh`、`ios/Packages/PanKit/Sources/PanKit/Implementation/`、`ios/Packages/PanKit/Tests/PanKitTests/Implementation/` | 无（Wave 1；前置 §12 gomobile 假设通过） | 2.5–3 h |
| **WO-05** | 首页解析工作流（卡片/清晰度/选集/选图/剪片段/评论）与统一任务页 UI | M2, M3 UI, M11 入口 | `ios/LinkDownloader/Features/Home/`、`ios/LinkDownloader/Features/Tasks/`、`ios/Tests/HomeAndTasksTests.swift` | 无（Wave 1） | 2.5–3 h |
| **WO-06** | 历史媒体库、网盘浏览与 Telegram 频道 UI | M4 UI, M9 UI, M10 UI | `ios/LinkDownloader/Features/Library/`、`ios/LinkDownloader/Features/Pan/`、`ios/LinkDownloader/Features/Telegram/`、`ios/Tests/LibraryPanTelegramTests.swift` | 无（Wave 1） | 2–3 h |
| **WO-07** | 网站与 B站登录、设置与内核更新、扫码与帮助 UI | M8 UI, M11 UI | `ios/LinkDownloader/Features/Login/`、`ios/LinkDownloader/Features/Settings/`、`ios/LinkDownloader/Features/QR/`、`ios/LinkDownloader/Features/Help/`、`ios/Tests/LoginSettingsQRHelpTests.swift` | 无（Wave 1） | 2–2.5 h |
| **WO-08** | 端到端装配、真内核联调回归、未签名归档与发布文档 | 全链路集成, M13 | `ios/LinkDownloader/App/`、`ios/LinkDownloader/DesignSystem/CoverImageView.swift`、`ios/LinkDownloader/Resources/{Info.plist,licenses/}`、`ios/project.yml`（合入 Pan + Nuke）、`ios/Scripts/build_local.sh`、`ios/Tests/IntegrationTests.swift`、`ios/altstore-source.json`、`ios/TESTING.md`、`使用文档/iOS版说明.md` | WO-01, WO-02, WO-03, WO-04, WO-05, WO-06, WO-07（Wave 2） | 2–3 h |
| **WO-09** | 【可选】B站弹幕烧录（Metal/CoreImage）与 Safari 分享扩展 | M12, M11 可选 | `ios/Packages/MediaKit/Sources/MediaKit/Danmaku/`、`ios/Packages/MediaKit/Tests/MediaKitTests/DanmakuTests.swift`、`ios/ShareExtension/` | WO-03（ShareExtension 装配另依赖 WO-08 及 maple 拍板） | 2.5–3.5 h |

### 依赖拓扑（DAG）

```
Wave 1（7 单文件完全不重叠，4–6 个 worker 可直接并发开跑）:
  WO-01 (Python + PyHost + JSRunner + Parse/Auth/Update/Help)  ─┐
  WO-02 (GRDB + DownloadQueue + 3-Tier BG + NetGuard + Library) ├──▶ Wave 2: WO-08 (装配 + 集成回归 + Archive + M13)
  WO-03 (MediaKit: Muxer/Caps/GIF/LivePhoto/Clip) ──────────────┤       │
  WO-04 (PanBridge Go + RemuxTS + PanKit LivePanEngine) ────────┤       └──▶ [可选] WO-09 (ShareExtension 接入)
  WO-05 (Home + Tasks UI) ──────────────────────────────────────┤
  WO-06 (Library + Pan + Telegram UI) ──────────────────────────┤
  WO-07 (Login + Settings + QR + Help UI) ──────────────────────┘
  WO-03 ──▶ [可选] WO-09 (MediaKit/Danmaku 弹幕烧录，可随时并行)
```

---

## WO-01：Python 嵌入运行时、C 桥接、宿主服务与 YouTube JS 验证（M1 + M6 + M8 底层）

- **ID**: `WO-01`
- **标题**: Python 嵌入运行时、C 桥接、宿主服务与 YouTube JS 验证
- **预估耗时**: `2.5–3.5 小时`
- **依赖**: 无（Wave 1 立即启动；假设 `PLAN.md` §12 的 iOS CPython 3.13 验证通过，若个别 `app/*.py` 导入报错则在 `ios_bridge.py` 打补丁而不改上游）
- **独占文件 / 目录（Owns）**:
  - `ios/Scripts/bootstrap.sh`（仅补全 `Python.xcframework` 下载、sha256 校验与解压逻辑，不动 Pan 相关注释/段）
  - `ios/Scripts/sync_python.sh`（新建）
  - `ios/LinkDownloader/Python/`（`PyHost.h`、`PyHost.c`、`CPythonHostTransport.swift`、`ios_bridge.py`）
  - `ios/Packages/CoreKit/Sources/CoreKit/Runtime/`（`EmbeddedPythonRuntime.swift`、`KeychainStore.swift`、`JSRunner.swift`、`PageFetcher.swift`、`HostServicesImpl.swift`）
  - `ios/Packages/CoreKit/Sources/CoreKit/Parse/`（`PythonParseService.swift`、`PythonAuthService.swift`、`PythonCoreUpdateService.swift`、`PythonHelpService.swift`）
  - `ios/Packages/CoreKit/Tests/CoreKitTests/Runtime/`（单元测试）
  - `ios/project.yml`（仅此单在 Wave 1 修改 `project.yml`：移除 `Python/**` 排除中的 C/Swift 桥接源码、挂入 `Build/Python.xcframework`、添加 BeeWare 标准库/二进制扩展 Build Phase 与 `sync_python.sh` Build Phase）
  - **禁止修改**：`ios/Packages/CoreKit/Package.swift`、`ios/Packages/CoreKit/Sources/CoreKit/{Models,Protocols,Fakes}.swift`、`ios/LinkDownloader/App/*`、`ios/LinkDownloader/Features/*`、上游 `app/` 与 `android/`。
- **实现与消费的接口（`PLAN.md` §15.1）**:
  - **实现**：`PyHost.h`（`pyhost_start` / `pyhost_call` / `pyhost_free` / `pyhost_set_host`）、`CPythonHostTransport: PyHostTransport`、`EmbeddedPythonRuntime: PythonRuntime`、`HostServicesImpl: HostServices`、`PythonParseService: ParseService`、`PythonAuthService: AuthService`、`PythonCoreUpdateService: CoreUpdateService`、`PythonHelpService: HelpService`。
  - **消费**：`CoreKit` 已定稿类型（`StoragePaths`, `PythonBridgeFunction`, `HostCallbackKind`, `ParseOutcome`, `ParseErrorInfo`, `HandoffExportPayload`, `ProgressStore`）。
- **核心任务清单**:
  1. 补全 `ios/Scripts/bootstrap.sh` 下载 BeeWare `Python-3.13-iOS-support.b19.tar.gz`（带固定 sha256 与断点续传）解压到 `ios/Build/Python.xcframework`；编写 `ios/Scripts/sync_python.sh` 同步 `android/app/build.gradle.kts` 同清单的 `app/*.py`、`android_bridge.py`、`ios_bridge.py`，生成 `_bundled.py`，安装纯 Python wheels（`yt-dlp==2026.12.12`、`yt-dlp-ejs==0.9.0`、`requests`、`urllib3`、`idna`、`charset-normalizer`、`certifi`、`segno`）并 `compileall` 预编译。
  2. 编写 `PyHost.h` / `PyHost.c`（`PyConfig` 隔离 UTF-8、`write_bytecode=0`、系统代理读取、`_ldhost` 内建模块释放 GIL 回调、`PyEval_SaveThread`）与 `ios_bridge.py`（全白名单 `dispatch`、纯 Python `threading.Event` 取消、0.25 s 进度节流、覆盖 `_join_motion` 输出 `live_pairs`、实现 `handoff_export` / `handoff_import` 读写 `.part.vdstate`、注册 `IosJscJCP` 接管 YouTube JS 验证）。
  3. 在 `CoreKit/Runtime/` 实现 `EmbeddedPythonRuntime`（专用后台初始化线程、解析并发 3 / `needs_queue` 串行 1 信号量、下载并发控制）、`KeychainStore`（AES-256-GCM、`AfterFirstUnlockThisDeviceOnly`）、`JSRunner`（专用串行队列 `JSVirtualMachine` + 120 s 超时，含隐藏 `WKWebView` 后备封装）、`PageFetcher`（主线程隐藏 `WKWebView` 抓源码 + 注入 hook 找视频地址）。
  4. 在 `CoreKit/Parse/` 实现 `PythonParseService`、`PythonAuthService`、`PythonCoreUpdateService`、`PythonHelpService` 的全部 JSON 编解码与错误映射（对齐 `android_bridge.py`）。
  5. 编写单元测试：Mock `PyHostTransport` 验证并发队列、取消信号、错误映射、加密往返（`VDS1` 格式）、`JSRunner` 执行真实 `v8_script` 片段；以及 `ios_bridge.py` 在宿主 Python 3 下的 `handoff_export`/`handoff_import` 单元测试。
- **开发准则**: 主线程严禁做 Python 初始化或 JSON 解码；宿主回调严禁同步重入 `pyhost_call`；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**（无 GitHub Actions、无宿主机 GUI 自动化）:
  ```sh
  # 1. CoreKit 单元测试（Runtime / JSRunner / Crypto / Parse / Auth）
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "cd ios/Packages/CoreKit && xcodebuild test -scheme CoreKit -destination 'platform=iOS Simulator,id=$SIM_UDID' CODE_SIGNING_ALLOWED=NO"
  # 2. 工程生成与 Simulator 构建 + App 测试（含 Python.xcframework 嵌入与 C 桥接链接）
  mac-ci-turn --build bash -c "ios/Scripts/bootstrap.sh && xcodegen generate --spec ios/project.yml --project ios && xcodebuild test -project ios/LinkDownloader.xcodeproj -scheme LinkDownloader -destination 'platform=iOS Simulator,id=$SIM_UDID' -derivedDataPath ios/Build/DerivedData CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-02：下载队列、GRDB 持久化、三层后台下载与媒体库服务（M3 + M4 后端 + M7）

- **ID**: `WO-02`
- **标题**: 下载队列、GRDB 持久化、三层后台下载与媒体库服务
- **预估耗时**: `2.5–3.5 小时`
- **依赖**: 无（Wave 1 立即启动；通过协议消费 `PythonRuntime`、`MediaServices`、`TSRemuxer`，测试注入 Stub/Fake）
- **独占文件 / 目录（Owns）**:
  - `ios/Packages/CoreKit/Package.swift`（仅此单修改：添加 `GRDB.swift` v7.12.1 依赖，并在需要时引用本地 `MediaKit` 或通过回调闭包注入合并/转封装）
  - `ios/Packages/CoreKit/Sources/CoreKit/Queue/`（`GRDBDownloadStore.swift`、`LiveProgressStore.swift`、`LiveDownloadQueue.swift`、`LiveBackgroundTransfer.swift`、`LiveNetGuard.swift`、`UserDefaultsPreferencesStore.swift`、`LocalNotifier.swift`）
  - `ios/Packages/CoreKit/Sources/CoreKit/Library/`（`NativeMediaSaver.swift`、`PythonLibraryService.swift`）
  - `ios/Packages/CoreKit/Tests/CoreKitTests/Queue/`（GRDB 迁移与恢复、状态机调度、4 Hz 脏快照、后台分块拼回 sha256 校验、NetGuard 策略测试）
  - `ios/Packages/CoreKit/Tests/CoreKitTests/Library/`（`NativeMediaSaver` 文件名清洗与落盘、`PythonLibraryService` 测试）
  - **禁止修改**：`ios/project.yml`、`ios/Packages/CoreKit/Sources/CoreKit/{Models,Protocols,Fakes}.swift`、`ios/Packages/CoreKit/Sources/CoreKit/{Runtime,Parse}/`、`ios/LinkDownloader/*`。
- **实现与消费的接口（`PLAN.md` §15.2 / §15.3 / §15.4）**:
  - **实现**：`GRDBDownloadStore: DownloadStore`、`LiveProgressStore: ProgressStore`、`LiveDownloadQueue: DownloadQueue`、`LiveBackgroundTransfer: BackgroundTransfer`、`LiveNetGuard: NetGuard`、`NativeMediaSaver: MediaSaver`、`PythonLibraryService: Library`、`UserDefaultsPreferencesStore: PreferencesStore`。
  - **消费**：`PythonRuntime`, `DownloadStateMachine`, `StoragePaths`, `MediaPostProcessor`（函数/闭包桥接 `MediaKit.Muxer`/`TSRemuxer`/`GifMaker`/`LivePhotoWriter`/`ClipReader`，保持 `CoreKit` 与 `MediaKit` 无循环依赖）。
- **核心任务清单**:
  1. 在 `CoreKit/Package.swift` 接入 `GRDB.swift`（`from: "7.12.1"`，MIT）；实现 `GRDBDownloadStore`（WAL 模式、`ios.sqlite` Schema v1 `downloads` + `bg_chunks` 迁移、全部 CRUD 与 `resetInterruptedTasksToPaused`）。
  2. 实现 `LiveProgressStore`（非主线程锁保护字典 + `dirtyIDs` 脏集合，支持 `video:<id>` 与 `pan:<id>` 统一键空间）。
  3. 实现 `LiveDownloadQueue`：严格遵守 `DownloadStateMachine` 合法转移、`finishing` 不可取消、并发上限 1–3（默认 2）、重启恢复、编排 `download` → 合并 / TS 转封装 / GIF / 实况照片 → `NativeMediaSaver` → `history_add` → 删 `work/<taskId>`（标记 `isExcludedFromBackup = true`）→ 发完成事件与本地通知。
  4. 实现 `LiveBackgroundTransfer` 三层机制：
     - Tier 1：`#available(iOS 26.0, *)` 提交 `BGContinuedProcessingTaskRequest`（`.queue`），实时更新 `task.progress`，`expirationHandler` 自动触发 Tier 2；
     - Tier 2：调用 `handoff_export` → 切片 ≤ 8 MB（或 `http_chunk_size`）→ 批量建后台 `URLSessionDownloadTask`（`isDiscretionary = false`, `sessionSendsLaunchEvents = true`）→ `didFinishDownloadingTo` 同步移至 `work/<id>/bg/` 记入 `bg_chunks` → 唤醒/回前台 `reconcilePendingChunks` 按偏移写回 `.part` 并调 `handoff_import`；
     - Tier 3：`beginBackgroundTask` 兜底暂停并推送本地通知。
  5. 实现 `LiveNetGuard`（`NWPathMonitor` 监听 `isExpensive`/`isConstrained`，`ask`/`allow`/`wifiOnly` 三模式）与 `NativeMediaSaver`（`PHPhotoLibrary` `.addOnly`、`Documents/链接解析下载器/` 分类目录、不可播编码降级存文件）及 `PythonLibraryService`（桥接 `history_*`、`parse_*`、`section_*`）。
  6. 单元测试必须包含：**构造真实分块文件和 `.part` + `.vdstate` 的后台交接合并测试，验证拼回后的 `.part` 与原始完整文件 `SHA-256` 完全一致**；GRDB 重启恢复测试；状态机并发与取消测试。
- **开发准则**: 所有数据库与文件 I/O 禁止在主线程执行；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "cd ios/Packages/CoreKit && xcodebuild test -scheme CoreKit -destination 'platform=iOS Simulator,id=$SIM_UDID' CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-03：MediaKit 原生媒体管线（M4 合并 + M11 Clip / GIF / LivePhoto）

- **ID**: `WO-03`
- **标题**: MediaKit 原生媒体管线（直通合并、能力探测、GIF、实况照片、片段裁剪）
- **预估耗时**: `2–3 小时`
- **依赖**: 无（Wave 1 立即启动；独立 Swift Package）
- **独占文件 / 目录（Owns）**:
  - `ios/Packages/MediaKit/Sources/MediaKit/Implementation/`（`AVFoundationMuxer.swift`、`VideoToolboxMediaCaps.swift`、`ImageIOGifMaker.swift`、`PhotosLivePhotoWriter.swift`、`AVAssetClipReader.swift`、`DolbyVisionPatcher.swift`）
  - `ios/Packages/MediaKit/Tests/MediaKitTests/Implementation/`（合并、fMP4 转封装、媒体探测、GIF 1 MB 压缩、Clip 裁剪、MediaCaps 单元测试）
  - **禁止修改**：`ios/Packages/MediaKit/Package.swift`、`ios/Packages/MediaKit/Sources/MediaKit/MediaKit.swift`、`ios/Packages/MediaKit/Tests/MediaKitTests/MediaKitTests.swift`、`ios/project.yml`。
- **实现与消费的接口（`PLAN.md` §5.4 / §15.6）**:
  - **实现**：`AVFoundationMuxer: Muxer`、`VideoToolboxMediaCaps: MediaCaps`、`ImageIOGifMaker: GifMaker`、`PhotosLivePhotoWriter: LivePhotoWriter`、`AVAssetClipReader: ClipReader`。
  - **消费**：系统框架 `AVFoundation`、`VideoToolbox`、`CoreMedia`、`ImageIO`、`Photos`、`UniformTypeIdentifiers`；`ClipByteSource` 协议。
- **核心任务清单**:
  1. 实现 `AVFoundationMuxer`（参考 `ios/spikes/avfoundation/merge_spike.swift`）：
     - `merge`: `AVAssetReader` + `AVAssetWriter` 直通（`outputSettings: nil`），音视频轨各自独立 `.utility` 串行队列通过 `requestMediaDataWhenReady` 并行喂送；实时计算写入进度（`pts / duration`）；响应 `Task.isCancelled` 立即中止并清理未完成文件；检测并保留杜比视界 `dvcC`（若输出丢失则在 MP4 atom 层补回）。
     - `remuxFragmentedMP4`: fMP4 直通重封装为普通 MP4。
     - `inspectMedia`: 提取宽、高、帧率、时长、FourCC、码率、`isHDR`、`hasDolbyVisionDVCC`、`isPlayable`、文件大小。
     - `isMPEGTS`: 检测 `0x47` 同步字节（偏移 0 / 188 / 376）。
  2. 实现 `VideoToolboxMediaCaps`：通过 `VTIsHardwareDecodeSupported` 判定 H.264/H.265/AV1 硬解能力；VP9 一律返回 `nil` / `false`。
  3. 实现 `ImageIOGifMaker`：`AVAssetImageGenerator` 取帧 + `CGImageDestination` 写 GIF，按电脑版 `app/gif.py` 规则（减色 → 降帧 → 缩尺寸）压至 `maxBytes`（默认 1 MB）。
  4. 实现 `PhotosLivePhotoWriter`：给图片写 `com.apple.quicktime.content.identifier`（CGImageDestination）+ 给配对视频写 QuickTime content identifier metadata + `PHAssetCreationRequest`（`.photo` + `.pairedVideo`）写入系统相册（单元测试覆盖 metadata 注入与配对校验，相册写入封装为可注入提交层避免无权限弹窗）。
  5. 实现 `AVAssetClipReader`：支持本地文件 `timeRange` 直通裁剪与远程按需读取（自定义 scheme `ldclip://` + `AVAssetResourceLoaderDelegate` 回调 `ClipByteSource.readRange`）。
  6. 单元测试：在测试内用 `AVAssetWriter` 合成真实 H.264/HEVC 视频轨 + AAC 音频轨（不依赖外部 ffmpeg），在 iOS Simulator 中实测 `merge`、`remuxFragmentedMP4`、`inspectMedia`、`makeGIF`（校验 ≤ `maxBytes`）与 `exportClip` / `exportRemoteClip`（校验输出时长与可播放性）。
- **开发准则**: 全部媒体处理跑在 `.utility` 后台队列，严禁阻塞主线程；不使用 ffmpeg；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "cd ios/Packages/MediaKit && xcodebuild test -scheme MediaKit -destination 'platform=iOS Simulator,id=$SIM_UDID' CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-04：Go 网盘/TG/磁力桥接、HLS TS 转封装与 PanKit JSON-RPC 客户端（M5 + M9 引擎 + M10 引擎）

- **ID**: `WO-04`
- **标题**: Go 网盘/TG/磁力桥接、HLS TS 转封装与 PanKit JSON-RPC 客户端
- **预估耗时**: `2.5–3 小时`
- **依赖**: 无（Wave 1 立即启动；假设 `PLAN.md` §12 的 gomobile 验证通过，若失败则改用 `GOOS=ios go build -buildmode=c-archive` 退路保持 Swift `PanBinaryTransport` 与 `TSRemuxer` 不变）
- **独占文件 / 目录（Owns）**:
  - `ios/PanBridge/`（`mobile.go`、`prepare_pan.py`、`remux/remux.go`、`remux/remux_test.go`）
  - `ios/Scripts/build_pan.sh`（新建）
  - `ios/Packages/PanKit/Sources/PanKit/Implementation/`（`LivePanEngine.swift`、`PanJSONWireTypes.swift`、`GomobilePanTransport.swift`、`GomobileTSRemuxer.swift`）
  - `ios/Packages/PanKit/Tests/PanKitTests/Implementation/`（JSON-RPC 编解码、请求取消/超时、4 Hz 事件合并、重连与全方法单元测试）
  - **禁止修改**：上游 `pan/`（任何文件！构建必须在 `ios/Build/pan/` 副本中进行）、`ios/project.yml`、`ios/Packages/PanKit/Sources/PanKit/{PanModels,PanEngine}.swift`、`ios/Packages/PanKit/Tests/PanKitTests/PanKitTests.swift`。
- **实现与消费的接口（`PLAN.md` §5.2 / §5.4 / §15.5）**:
  - **实现**：Go `panmobile`（`Start`/`Send`/`Stop`/`LineHandler`）、Go `remux`（`RemuxTS`）、Swift `LivePanEngine: PanEngine`、`GomobilePanTransport: PanBinaryTransport`（`#if canImport(Pan)`）、`GomobileTSRemuxer`（供 WO-08 注入 `MediaServices.tsRemuxer`）。
  - **消费**：`pan/cmd/pan-engine`（只读复制）、`github.com/bluenviron/mediacommon/v2@v2.10.1`、`PanKit` 已定稿模型。
- **核心任务清单**:
  1. 编写 `ios/PanBridge/mobile.go`（正式版，基于 `ios/spikes/gomobile/mobile.go`，增加退出回调与状态重置）与 `ios/PanBridge/remux/remux.go`（使用 `mediacommon/v2` 的 `mpegts` 读 TS、`pmp4` 写 MP4，>4 GB 自动写 fMP4 供 `Muxer.remuxFragmentedMP4` 转常规 MP4）。
  2. 编写 `ios/Scripts/build_pan.sh`：复制 `pan/` 到 `ios/Build/pan/`（跳过 `.git`），运行 `prepare_pan.py` 改写副本中的 `cmd/pan-engine` 为 `mobile` 包，拷贝 `ios/PanBridge/mobile.go` 与 `ios/PanBridge/remux/`，在副本中 `go get golang.org/x/mobile/bind github.com/bluenviron/mediacommon/v2@v2.10.1` 并执行 `gomobile bind -target ios,iossimulator -iosversion 17.0 -tags nowebtorrent,purego_utp -trimpath -ldflags "-s -w" -o ../Pan.xcframework ./mobile ./mobile/remux`（找不到替换点直接报错退出）。
  3. 编写 `ios/PanBridge/remux/remux_test.go`，使用仓库现成样片 `ios/spikes/remux/samples/h264_aac.ts` 实测 TS→MP4，并在 iOS Simulator 验证产物可被 `AVFoundation` 打开、音画时长一致。
  4. 在 `PanKit/Sources/PanKit/Implementation/` 实现 `LivePanEngine`（照 `android/.../PanEngine.kt` 翻译：请求 ID 表 + `CheckedContinuation` + `cancel`/`interrupt`、专用串行队列解析 `OnLine` JSON、8 类事件完整解码、`progress` / `tasks` ≤ 4 Hz 合并、异常退出自动重启最多 3 次、全部网盘 + 账号 + 验证码 + Telegram + 队列方法）。
  5. 编写完整的 `PanKitTests`（使用 `FakePanBinaryTransport` 驱动真实 JSON-RPC 报文回归），并运行 `Pan.xcframework` 的模拟器冒烟测试（`ping` + `listTasks` + `RemuxTS`）。
- **开发准则**: 上游 `pan/` 零修改；`OnLine` 在 Go 线程收到后立即抛给 Swift 串行队列，严禁同步阻塞 Go goroutine；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  # 1. Go 桥接与 Pan.xcframework 编译 + RemuxTS 样片测试
  mac-ci-turn --build bash -c "ios/Scripts/build_pan.sh && (cd ios/Build/pan && go test -v ./mobile/remux)"
  # 2. PanKit Swift 单元测试
  mac-ci-turn --build bash -c "cd ios/Packages/PanKit && xcodebuild test -scheme PanKit -destination 'platform=iOS Simulator,id=$SIM_UDID' CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-05：首页解析工作流与统一任务页 UI（M2 + M3 UI + M11 入口）

- **ID**: `WO-05`
- **标题**: 首页解析工作流（卡片/清晰度/选集/选图/剪片段/评论）与统一任务页 UI
- **预估耗时**: `2.5–3 小时`
- **依赖**: 无（Wave 1 立即启动；面向已定稿协议与 Stubs 开发，零阻塞）
- **独占文件 / 目录（Owns）**:
  - `ios/LinkDownloader/Features/Home/`（完善 `HomeViewModel.swift`、`HomeView.swift`，新增 `ResultCardView.swift`、`QualityPickerSheet.swift`、`EpisodePickerSheet.swift`、`GalleryPickerSheet.swift`、`ClipRangeSheet.swift`、`CommentsExportSheet.swift`、`DownloadOptionsPopover.swift`）
  - `ios/LinkDownloader/Features/Tasks/`（完善 `TasksViewModel.swift`、`TasksView.swift`，新增 `TaskRowView.swift`、`MeteredAlertModifier.swift`）
  - `ios/Tests/HomeAndTasksTests.swift`（覆盖链接分流、多卡片排序、错误卡片按钮动作、清晰度/选集/选图/剪片段入队、4 Hz 节流刷新与流量保护交互）
  - **禁止修改**：`ios/project.yml`、`ios/LinkDownloader/App/*`、`ios/LinkDownloader/DesignSystem/*`、`ios/Packages/*`、其他 `Features/*`。
- **实现与消费的接口（`PLAN.md` §2 / §15.7）**:
  - **实现**：`HomeView` 及其全部子 sheet、`TasksView` 及其每行独立 `@Observable` 渲染与 4 Hz 进度更新。
  - **消费**：`CoreServices`（`ParseService`, `DownloadQueue`, `ProgressStore`, `NetGuard`）、`PanEngine`、`AppRouter`、`AppEnvironment`、`Motion`、`Palette`、`AppTypography`、`SparkMark`。
- **核心任务清单**:
  1. **首页（`Features/Home/`）**：
     - 保留 M0 问候语空状态 + Claude 风格底部多行输入栏 + 原生 `PasteButton` + `+` `Menu`；提交时先走 `HomeViewModel.classifyInput` 智能分流（视频留在首页解析卡片；网盘跳转 `.pan` 传链接；Telegram 跳转 `.telegram` 传链接；无法识别用 `noLinkReason` 提示 Toast）。
     - 解析中卡片（带 `SparkMark(busy: true)`、排队/重试提示 `note`、取消按钮）；解析成功卡片（封面、标题、平台/UP 主、时长、「已下载过」标记、清晰度一行按钮打开 `.sheet` + `.presentationDetents([.medium, .large])`、字幕/封面/弹幕开关、一键下载按钮、合集选集入口、图文选图入口、只下一段入口、评论导出入口、封面保存入口）。
     - 解析错误卡片：完整对接 `ParseErrorInfo`（`title`、`body`、`action` 按钮：`login`/`again`/`maybe`/`import` 打开登录 sheet，`isOutdated` 提示检查内核更新，`helpTopic` 跳转帮助，非 `isDead` 显示重试按钮）。
     - 子 sheet：`QualityPickerSheet`、`EpisodePickerSheet`（含 B站多来源 `sources` 切换与批量选集+自动下载）、`GalleryPickerSheet`（`LazyVGrid` 多选 + 实况存法切换）、`ClipRangeSheet`（起止时间滑块与精确时间输入）、`CommentsExportSheet`（抓取选项 + 实时进度 + 停止）。
  2. **下载页（`Features/Tasks/`）**：
     - 统一展示视频任务 + 网盘/TG 任务，支持全部 / 进行中 / 已完成分段筛选；总速度标题栏与「清理已完成」「全部暂停/继续」菜单。
     - 每行 `TaskRowView` 只观察独立的 `TaskRowModel`（`@Observable`），页面 `.task` 启停 4 Hz `startProgressTicker()` / `stopProgressTicker()`，绝不重画未变行。
     - 单行原生操作：暂停 / 继续 / 取消（`finishing` 禁取消）/ 重试 / 删除 / 左滑操作 / 已完成项打开与 `ShareLink`；监听流量保护状态弹原生 `confirmationDialog` / `alert`（「继续用流量下载」「等连上 Wi-Fi」）。
  3. 动效全部采用 `Motion.*` 并尊重 `accessibilityReduceMotion`；零主线程重计算。
- **开发准则**: 严格遵守原生组件优先 + Claude 动效 + 主线程零卡顿；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "xcodegen generate --spec ios/project.yml --project ios && xcodebuild test -project ios/LinkDownloader.xcodeproj -scheme LinkDownloader -destination 'platform=iOS Simulator,id=$SIM_UDID' -only-testing:LinkDownloaderTests/HomeAndTasksTests -only-testing:LinkDownloaderTests/ViewModelContractTests -derivedDataPath ios/Build/DerivedData CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-06：历史媒体库、网盘浏览与 Telegram 频道 UI（M4 UI + M9 UI + M10 UI）

- **ID**: `WO-06`
- **标题**: 历史媒体库、网盘浏览与 Telegram 频道 UI
- **预估耗时**: `2–3 小时`
- **依赖**: 无（Wave 1 立即启动；面向已定稿协议与 Stubs 开发）
- **独占文件 / 目录（Owns）**:
  - `ios/LinkDownloader/Features/Library/`（完善 `LibraryViewModel.swift`、`LibraryView.swift`，新增 `HistoryDetailSheet.swift`、`SectionEditorSheet.swift`、`MediaPlayerSheet.swift`）
  - `ios/LinkDownloader/Features/Pan/`（完善 `PanViewModel.swift`，用正式 `PanView.swift` 替换/封装 `PanPlaceholderView.swift` 保持 `PanPlaceholderView` 类型名或同步兼容以免改动 `RootView.swift`，新增 `PanShareCardView.swift`、`PanAccountsSheet.swift`、`PanCaptchaSheet.swift`）
  - `ios/LinkDownloader/Features/Telegram/`（完善 `TelegramViewModel.swift`，用正式 `TelegramView.swift` 封装于 `TelegramPlaceholderView.swift` 内或保持入口类型名兼容，新增 `TelegramLoginSheet.swift`、`TelegramChannelView.swift`）
  - `ios/Tests/LibraryPanTelegramTests.swift`
  - **禁止修改**：`ios/LinkDownloader/App/RootView.swift`（保留 `PanPlaceholderView` / `TelegramPlaceholderView` 包装入口转发至新视图，避免与 Wave 2 冲突）、`ios/project.yml`、`ios/Packages/*`、其他 `Features/*`。
- **实现与消费的接口（`PLAN.md` §10 / §15.7）**:
  - **实现**：`LibraryView`、`PanView`、`TelegramView` 及其完整交互与子 sheet。
  - **消费**：`Library`, `MediaSaver`, `Muxer`, `PanEngine`, `AppRouter`, `AppEnvironment`, `Motion`, `Palette`。
- **核心任务清单**:
  1. **历史与分区页（`Features/Library/`）**：
     - 原生 `List` + `.searchable` + 分段切换（下载记录 / 解析记录）+ 分区筛选胶囊栏。
     - 单条记录 `contextMenu` 与操作：打开播放（相册资产走 `AVKit.VideoPlayer`，本地文件走 `.quickLookPreview`）、`ShareLink` 分享、`.fileExporter` 导出到任意位置、查看「详细信息」（`HistoryDetailSheet` 展示 `history_details` + 编码/码率/HDR）、重命名、移入/移出分区、删除；解析记录点击一键送回首页重新解析。
     - `SectionEditorSheet`：新建、编辑名称与图标、隐藏/显示内置分区、删除自定义分区。
  2. **网盘页（`Features/Pan/`）**：
     - 顶部链接输入与 `PasteButton` + 账号管理按钮（打开 `PanAccountsSheet`：显示百度/夸克/123/Mega/PikPak 登录状态、扫码二维码展示 + 轮询、PikPak 浏览器授权、登出）。
     - `PanShareCardView`：提取码输入框、目录树懒加载展开、三态勾选（全选/部分选/不选）、目录内文件名搜索（触发 `listTree`）、临时转存空间提醒（`stageNote`）、批量加入下载队列。
     - `PanCaptchaSheet`：监听 `captchaAsked` 弹窗展示验证码图片、提交 / 刷新 / 取消。
  3. **Telegram 页（`Features/Telegram/`）**：
     - 未登录引导：支持自定义 `api_id`/`api_hash` 配置、扫码登录（QR 图片展示 + 轮询）与手机号 + 验证码 + 两步验证密码登录。
     - 已登录视图：「我的对话」列表（含收藏夹 `tg://saved`）与链接输入框；频道媒体视图按分类（`post`/`video`/`audio`/`voice`/`round`/`file`）切换、扫描进度与停止、关键字过滤、多选批量下载。
  4. **重要防冲突技巧**：在 `PanPlaceholderView.swift` 与 `TelegramPlaceholderView.swift` 中保留原 `struct` 名字作为薄壳直接渲染 `PanView` / `TelegramView`（Wave 2 `WO-08` 再把 `RootView.swift` 的引用改名为正式视图名），确保零触碰 `RootView.swift`！
- **开发准则**: 原生组件优先 + Claude 动效 + 主线程零卡顿；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "xcodegen generate --spec ios/project.yml --project ios && xcodebuild test -project ios/LinkDownloader.xcodeproj -scheme LinkDownloader -destination 'platform=iOS Simulator,id=$SIM_UDID' -only-testing:LinkDownloaderTests/LibraryPanTelegramTests -only-testing:LinkDownloaderTests/ViewModelContractTests -derivedDataPath ios/Build/DerivedData CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-07：网站与 B站登录、设置与内核更新、扫码与帮助 UI（M8 UI + M11 UI）

- **ID**: `WO-07`
- **标题**: 网站与 B站登录、设置与内核更新、扫码与帮助 UI
- **预估耗时**: `2–2.5 小时`
- **依赖**: 无（Wave 1 立即启动；面向已定稿协议与 Stubs 开发）
- **独占文件 / 目录（Owns）**:
  - `ios/LinkDownloader/Features/Login/`（完善 `LoginViewModel.swift`，在 `LoginPlaceholderView.swift` 保持入口壳转发至 `LoginView.swift`，新增 `WebLoginSheet.swift` 封装 `WKWebView` 提取 Cookie）
  - `ios/LinkDownloader/Features/Settings/`（完善 `SettingsViewModel.swift`、`SettingsView.swift`，新增 `LicensesView.swift`、`RuntimeSelfCheckView.swift`）
  - `ios/LinkDownloader/Features/QR/`（完善 `QRScannerViewModel.swift`，在 `QRPlaceholderView.swift` 保持入口壳转发至 `QRScannerView.swift`，封装 `DataScannerViewController` + `PhotosPicker` + `VNDetectBarcodesRequest`）
  - `ios/LinkDownloader/Features/Help/`（完善 `HelpViewModel.swift`、`HelpView.swift`）
  - `ios/Tests/LoginSettingsQRHelpTests.swift`
  - **禁止修改**：`ios/LinkDownloader/App/*`、`ios/project.yml`、`ios/Packages/*`、其他 `Features/*`。
- **实现与消费的接口（`PLAN.md` §10 / §15.7）**:
  - **实现**：`LoginView` + `WebLoginSheet`、`SettingsView` + `RuntimeSelfCheckView` + `LicensesView`、`QRScannerView`、`HelpView`。
  - **消费**：`AuthService`, `PythonRuntime`, `CoreUpdateService`, `HelpService`, `PreferencesStore`, `NetGuard`, `ParseService`, `AppRouter`, `AppEnvironment`。
- **核心任务清单**:
  1. **登录与 Cookie（`Features/Login/`）**：
     - B站登录卡片：展示当前账号/大会员/过期状态；支持电视端扫码（生成二维码展示、存相册按钮、定时轮询 `pollBiliQR`）与网页/短信登录（`WebLoginSheet` 使用 `WKWebView` + `WKHTTPCookieStore` 提取 `SESSDATA` 保存）及退出登录。
     - 网站登录管理：支持 `.fileImporter` 导入 `cookies.txt`、预设网站（X、抖音、小红书、微博、腾讯元宝等）通过 `WebLoginSheet` 登录后按域名收集 Cookie 调 `saveSiteCookies`、一键检查所有登录有效性（`checkAllLogins`）、单个测试（`testLogin`）、按站点或全部清除。
  2. **设置页（`Features/Settings/`）**：
     - 保持原生 `Form`：个人称呼 + `PhotosPicker` 选头像裁剪保存；外观主题 + OLED 纯黑；默认保存位置（相册 / 文件 / 双存）；编码偏好（`CodecPreference`）、HDR 开关、每文件连接数（1–32 Stepper）、同时下载任务数（1–3）；默认附加项（字幕 / 封面 / 弹幕）；流量保护模式。
     - 「内核自检与更新」区块：一键跑 `runRuntimeSelfCheck()` 展示 Python 版本、yt-dlp 版本、提取器数量与 `preload` 耗时；通道选择（稳定版 / 预览版）、检查更新、在线更新进度条与恢复内置版本；检查 App 新版本（提示 + 跳转发布页 / AltStore 源，不做 APK 下载）；「开源许可」子页（展示 GPL-3.0 声明、原作者署名、非官方说明及第 11 节全部依赖许可）。
  3. **扫码页（`Features/QR/`）**：
     - 实时相机扫描：`VisionKit.DataScannerViewController`（`recognizedDataTypes: [.barcode(symbologies: [.qr])]`），模拟器或无权限时优雅降级提示。
     - 相册图片识码：`PhotosPicker` + `Vision.VNDetectBarcodesRequest` 离线解码二维码，提取链接后写入 `router.pendingInputText` 并切回 `.home`。
  4. **帮助页（`Features/Help/`）**：
     - 从 `HelpService.loadHelpGuide()` 动态加载 `tour`、`usage`、`faq`（与 `app/help_guide.py` 共用），支持 `.searchable` 搜索与新手引导卡片。
  5. 保留 `LoginPlaceholderView` 与 `QRPlaceholderView` 薄包装壳避免改动 `RootView.swift`。
- **开发准则**: 原生组件优先 + Claude 动效 + 主线程零卡顿；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "xcodegen generate --spec ios/project.yml --project ios && xcodebuild test -project ios/LinkDownloader.xcodeproj -scheme LinkDownloader -destination 'platform=iOS Simulator,id=$SIM_UDID' -only-testing:LinkDownloaderTests/LoginSettingsQRHelpTests -only-testing:LinkDownloaderTests/ViewModelContractTests -derivedDataPath ios/Build/DerivedData CODE_SIGNING_ALLOWED=NO"
  ```

---

## WO-08：端到端装配、真内核联调回归、未签名归档与发布文档（集成 + M13）

- **ID**: `WO-08`
- **标题**: 端到端装配、真内核联调回归、未签名归档与发布文档
- **预估耗时**: `2–3 小时`
- **依赖**: `WO-01`, `WO-02`, `WO-03`, `WO-04`, `WO-05`, `WO-06`, `WO-07`（全部 Wave 1 合入后启动）
- **独占文件 / 目录（Owns）**:
  - `ios/LinkDownloader/App/`（`AppEnvironment.swift`、`AppDelegate.swift`、`AppRouter.swift`、`RootView.swift`、`LinkDownloaderApp.swift`）
  - `ios/LinkDownloader/DesignSystem/CoverImageView.swift`（接入 Nuke 14.0.0 按尺寸缩放解码封面）
  - `ios/LinkDownloader/Resources/Info.plist`、`ios/LinkDownloader/Resources/licenses/`
  - `ios/project.yml`（合入 `Build/Pan.xcframework` 与 `Nuke` SPM 依赖）
  - `ios/Scripts/build_local.sh`（串起 `bootstrap.sh` + `build_pan.sh` + `xcodegen` + Simulator Build & XCTest + Release unsigned archive & IPA）
  - `ios/Tests/IntegrationTests.swift`
  - `ios/altstore-source.json`、`ios/TESTING.md`、`使用文档/iOS版说明.md`
  - **禁止修改**：上游 `app/`、`android/`、`pan/`。
- **实现与消费的接口**:
  - 装配全部真实服务实现：`EmbeddedPythonRuntime(transport: CPythonHostTransport())`、`HostServicesImpl`、`PythonParseService`、`GRDBDownloadStore`、`LiveProgressStore`、`LiveDownloadQueue`、`LiveBackgroundTransfer`、`LiveNetGuard`、`NativeMediaSaver`、`PythonLibraryService`、`PythonAuthService`、`PythonCoreUpdateService`、`PythonHelpService`、`UserDefaultsPreferencesStore`、`LivePanEngine(transport: GomobilePanTransport())`、`AVFoundationMuxer`、`GomobileTSRemuxer`、`VideoToolboxMediaCaps`、`ImageIOGifMaker`、`PhotosLivePhotoWriter`、`AVAssetClipReader`。
- **核心任务清单**:
  1. **工程与权限装配**：在 `ios/project.yml` 挂入 `Build/Pan.xcframework` 与 `Nuke`（`14.0.0`，MIT）；在 `Info.plist` 补齐 `NSCameraUsageDescription`、`NSPhotoLibraryAddUsageDescription`、`NSPhotoLibraryUsageDescription`、`BGTaskSchedulerPermittedIdentifiers`、`UIBackgroundModes`（`fetch` / `processing`）。
  2. **App 生命周期装配**：
     - `AppEnvironment.live()` 组装全部真实服务，保留 `.preview` / `.emptyPreview` 供 SwiftUI Previews 使用；启动时先出首屏，再在后台串行 `pythonRuntime.start()` → `downloadQueue.recoverAfterLaunch()` → `panEngine.start()` → `pythonRuntime.preload()`。
     - `AppDelegate` 注册 `BGTaskScheduler` 标识符并将 `handleEventsForBackgroundURLSession` 转发至 `BackgroundTransfer.handleBackgroundSessionEvents`。
     - `RootView` 去掉旧 `*PlaceholderView` 名称引用、直连正式视图，补齐侧边栏分区增删改与最近下载点击联动；Debug 版加入主线程 100 ms 看门狗与 MetricKit hang 诊断日志。
  3. **端到端集成测试（`IntegrationTests.swift`）**：
     - 验证真实 `Python.xcframework` 在 Simulator 中初始化、执行 `extract_urls` / `diagnostics` / `help_json` / `parse` 错误结构；
     - 验证真实 `Pan.xcframework` 在 Simulator 中 `ping` / `listTasks` / `RemuxTS(ios/spikes/remux/samples/h264_aac.ts)` 且输出 MP4 可被 `AVFoundation` 打开、音画时长一致；
     - 验证 `DownloadQueue` + `GRDBDownloadStore` + `AVFoundationMuxer` 端到端链路与后台分块拼回 sha256 一致性；
     - 验证冷启动到首屏渲染不触发主线程阻塞。
  4. **M13 发布文档**：编写 `ios/altstore-source.json` 模板、`使用文档/iOS版说明.md`（侧载安装步骤、非官方 GPL-3.0 声明）、`ios/TESTING.md`（逐项真机验收用例表）并收齐 `ios/LinkDownloader/Resources/licenses/` 开源许可文本。
- **开发准则**: 全链路零修改上游源码；验证 `build_local.sh` 全绿并产出 `ios/Build/LinkDownloader.xcarchive` 与 `ios/Build/LinkDownloader-unsigned.ipa`；提交消息末尾带 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`，不 push。
- **本地验收命令**:
  ```sh
  mac-ci-turn --build ios/Scripts/build_local.sh
  ```

---

## WO-09：【可选】B站弹幕烧录（M12）与 Safari 分享扩展（M11 可选）

- **ID**: `WO-09`
- **标题**: 【可选】B站弹幕烧录（Metal/CoreImage）与 Safari 分享扩展
- **预估耗时**: `2.5–3.5 小时`
- **依赖**: `MetalDanmakuComposer` 仅依赖 `WO-03`（可提前独立开发）；`ShareExtension` 接入 `project.yml` 依赖 `WO-08` 及 maple 对免费侧载 App Group 方案的拍板。
- **独占文件 / 目录（Owns）**:
  - `ios/Packages/MediaKit/Sources/MediaKit/Danmaku/`（`MetalDanmakuComposer.swift`、`DanmakuLayoutParser.swift`）
  - `ios/Packages/MediaKit/Tests/MediaKitTests/DanmakuTests.swift`
  - `ios/ShareExtension/`（`ShareViewController.swift`、`Info.plist`）
- **实现与消费的接口（`PLAN.md` §5.4 / §15.6）**:
  - **实现**：`MetalDanmakuComposer: DanmakuComposer`（解析 Python `danmaku_prepare` 产出的 `danmaku_layout.json`，通过 `AVMutableVideoComposition` 自定义合成器 + CoreImage/Metal 渲染弹幕，硬件 H.264/HEVC `AVAssetWriter` 前台编码）。
  - **实现**：`ShareExtension`（从 Safari / 系统分享菜单提取 URL/文本，通过 `linkdl://parse?url=...` 唤起主 App）。
- **核心任务清单**:
  1. 实现 `DanmakuLayoutParser` 对接 `app/danmaku.py` 的 `layout()` JSON 结构与 `MetalDanmakuComposer`（支持 60/120 fps、HEVC 回退、实时进度与取消、后台进入检测安全暂停/报错提示）。
  2. 编写 `DanmakuTests.swift` 在 Simulator 上用合成短视频 + 样板 `danmaku_layout.json` 验证渲染成功、输出帧数与时长正确。
  3. 编写 `ios/ShareExtension/` 最小原生视图，完成 URL 提取与 URL Scheme 唤起主 App（仅在 maple 确认启用后于 `WO-08` 或追加提交写入 `ios/project.yml`）。
- **本地验收命令**:
  ```sh
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ps=[x for k,v in d.items() if "iOS" in k for x in v if x.get("isAvailable") and x["name"].startswith("iPhone ")]; print(([x for x in ps if x["state"]=="Shutdown"] or ps)[0]["udid"])')"
  mac-ci-turn --build bash -c "cd ios/Packages/MediaKit && xcodebuild test -scheme MediaKit -destination 'platform=iOS Simulator,id=$SIM_UDID' -only-testing:MediaKitTests/DanmakuTests CODE_SIGNING_ALLOWED=NO"
  ```

---

## 今晚能否完成

**评估结论：不能**（指在摩洛哥时间 ~07:00 前达成“全部功能完整、所有本地测试全绿、archive 构建好、仅等作者回复就能直接推 TestFlight”这一完整终点）。

### 1. 时间账与瓶颈（当前 ~00:15 → 目标 07:00，有效窗口约 6–6.5 小时）

假设给 iOS 分配 **4–6 个并行 worker**（全机 18 worker 上限与其他项目共享），且本机编译/模拟器测试经 `mac-ci-turn` 排队（默认 2 个并行编译槽）：

| 阶段 | 涉及工单 | 并发度 | 预计起止（摩洛哥时间） | 关键路径与摩擦因素 |
| --- | --- | --- | --- | --- |
| Wave 1 首批 | WO-01 ~ WO-06（或 4 核先跑 WO-01~04） | 4–6 worker | 00:35 → 03:30–04:30 | `WO-01`（Python.xcframework 下载 + C 桥接 + Build Phase）、`WO-02`（GRDB + 3 层后台交接）、`WO-04`（gomobile bind + mediacommon）均为 2.5–3.5 h 重单；多 worker 抢 `mac-ci-turn` 编译槽会拉长收尾 20–40 分钟 |
| Wave 1 补位 | WO-07 | 释放出的空闲 worker 接力 | 03:00 → 05:30 | 2–2.5 h，通常能在 Wave 1 尾声合入 |
| Wave 2 集成 | WO-08 | 1 worker（串行汇总） | 04:30–05:45 → 07:00–08:30 | 必须等 WO-01~07 全量合入；真实 Python/Go 运行时与 UI 首次打通必然暴露 JSON 字段/时序边界问题，加上全套 Simulator 回归与 Release Archive，2–3 h 很容易跨过 07:00 |

### 2. 即使时间卡点赶完，仍有 3 项非编码阻塞使今晚无法“只等回复就推 TestFlight”

1. **TestFlight 政策与签名现实（见 `PLAN.md` §14）**：
   - App Store 审核条款 **5.2.3（禁止从第三方下载音视频）+ GPL-3.0 授权冲突** 导致 **TestFlight 外部测试几乎不可能过审**（仅付费开发者账号下的「内部测试」或侧载 AltStore/SideStore 可绕开外测审核）。
   - 当前本地构建产出的是 **未签名** `LinkDownloader.xcarchive` / `LinkDownloader-unsigned.ipa`；要推 TestFlight（哪怕内部测试）还需要付费开发者账号的签名证书、Provisioning Profile 与 `ios/Config/Local.xcconfig` 实配，以及 maple 对 Bundle ID 和分发路径的最终确认。
2. **真机专属验收无法由过夜模拟器替代**：
   - 锁屏 10 分钟三层后台下载（`BGContinuedProcessingTask` + `URLSession` 后台唤醒）、真机相册播放 H.264/H.265/AV1 与杜比视界 `dvcC`、真机相机 `DataScannerViewController` 扫码、真机 YouTube JS 无 JIT 耗时（决定是否启用 WKWebView 后备）、以及与 Claude iOS App 并排录屏调参和 Instruments（Hangs / Animation Hitches）检测。
3. **待 maple 拍板的未决项（`PLAN.md` §14）与 §12 实测变量**：
   - 默认保存位置、是否保留 BT/Telegram、弹幕版（WO-09）/ 分享扩展 / 谷歌云盘去留、上游 2 行小改动是否接受尚未拍板；并行进行的 §12（`gomobile` / iOS CPython）若遇到依赖编译坑，会直接增加 `WO-01` 或 `WO-04` 1–2 小时排障。

### 3. 明早 07:00 的实际交付盘点

**到明早 07:00 能完成的（高概率，覆盖约 80%–85% 工程量）**：
- **Wave 1 全部 7 张核心工单（WO-01 ~ WO-07）完成并合入本地 `ios` 分支**，各包独立单元测试全绿：
  - Python 3.13 嵌入宿主 + `PyHost.c` + `ios_bridge.py` + `JSRunner`（M1 / M6）
  - GRDB `ios.sqlite` + 下载队列 + 4 Hz 进度节流 + 三层后台交接代码 + NetGuard + MediaSaver/Library（M3 / M4 后端 / M7）
  - MediaKit 全套原生管线：直通 Muxer、VideoToolbox MediaCaps、ImageIO GIF、LivePhoto、ClipReader（M4 / M11 媒体）
  - Go `Pan.xcframework`（含网盘 / TG / 磁力 + mediacommon `RemuxTS`）与 `LivePanEngine`（M5 / M9 / M10 引擎）
  - 全部 9 个原生 SwiftUI 屏幕与 ViewModel（M2–M11 界面）
- 若 §12 零踩坑且网络顺畅，**`WO-08` 可推进到全量编译通过、主链路集成测试通过并产出初版未签名 `.xcarchive` / `.ipa`**。

**明早 07:00 后还剩什么**：
1. **`WO-08` 联调收尾（预计 1–2.5 小时，视 Wave 1 尾声耗时而定）**：修清真实 Python/Go 与 UI 对接边界、跑完完整 `ios/Scripts/build_local.sh` 回归并补全 M13 文档（`altstore-source.json`、`iOS版说明.md`、`TESTING.md`）。
2. **`WO-09` 可选项（预计 2.5–3.5 小时，等 maple 确认是否做）**：M12 B站弹幕烧录（Metal/CoreImage）与 M11 Safari 分享扩展。
3. **maple 拍板 + 真机实测 + 签名发布**：
   - 拍板 `PLAN.md` §14 的 8 项决定（明确走「未签名 IPA + AltStore/SideStore 源」还是「付费账号 TestFlight 内部测试」）；
   - 按 `ios/TESTING.md` 做 1 轮真机验收（后台 10 分钟、相册播放/HDR、相机扫码、YouTube 无 JIT 耗时、Claude 动效录屏对齐与 Instruments 帧率检查）；
   - 若走 TestFlight 内部测试：配置真机签名团队与 App Store Connect 上传（需 maple 明确文字确认后执行）。
