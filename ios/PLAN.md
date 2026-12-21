# 链接解析下载器 iOS 版：实施计划（非官方 fork）

> 2026-12-14 起草。仓库 KlaraGraff/link-downloader（GPL-3.0，MoyerZhang-Claude/link-downloader 2.8.1 + look00002a-web 的 macOS 移植），分支 `ios`。
> 原作者明确不接受 iOS 的 PR（见 `使用文档/开发说明.md`「平台支持说明」）：**只在 fork 里做，不向上游推送、提 PR 或 issue**。
> 本文件是给执行的 worker 看的：按「里程碑」一节的顺序做，每步的验收标准写在里面。可行性验证的脚本在 `ios/spikes/`。

## 目录

1. [结论](#1-结论)
2. [苹果版开发准则](#2-苹果版开发准则maple-2026-12-15-定)
3. [总体架构](#3-总体架构)
4. [目录和模块](#4-目录和模块)
5. [三种语言的边界](#5-三种语言的边界)
6. [线程模型](#6-线程模型)
7. [数据流：解析 → 队列 → 下载 → 合并 → 媒体库](#7-数据流解析--队列--下载--合并--媒体库)
8. [后台下载](#8-后台下载)
9. [存储](#9-存储)
10. [功能对照：安卓 → iOS](#10-功能对照安卓--ios)
11. [选用的组件](#11-选用的组件)
12. [可行性验证](#12-可行性验证)
13. [里程碑](#13-里程碑按顺序做)
14. [风险和未定事项](#14-风险和未定事项)
15. [接口定稿](#15-接口定稿)

---

## 1. 结论

- **能做**，做法和安卓版一样：界面原生重写（SwiftUI），解析和下载的核心复用电脑版的 Python 代码，网盘 / 磁力 / Telegram 复用 Go 引擎。
- Python：嵌入官方支持 iOS 的 **CPython 3.13**（BeeWare 打包好的 `Python.xcframework`），跑安卓版同一份 `android_bridge.py` 和 `app/` 里的共用模块，**一行都不改**；iOS 自己的差异放在新文件 `ios_bridge.py` 里。
- Go：iOS 不能启动子进程，网盘引擎改成 **gomobile bind 出来的 `Pan.xcframework`**，在同一个进程里跑；协议（一行一个 JSON）和电脑版、安卓版完全一样。
- 合并：**AVFoundation 直通（不重新编码）**，已验证 H.264 / H.265 / AV1 + AAC。iOS 的 AVFoundation **打不开 MPEG-TS 和 WebM**（已在 iOS 模拟器里验证），所以 HLS 下下来的 TS 用 Go 的 mediacommon 转成 MP4，VP9 / WebM 的清晰度不列出来。**不用 ffmpeg**。
- YouTube 的 JS 验证：**JavaScriptCore**（App 里没有 JIT，只有解释器），太慢时退到隐藏的 WKWebView。
- 后台下载分三层：iOS 26 起用 `BGContinuedProcessingTask` 让整个下载继续跑；做不到时把直链剩下的部分交给 **URLSession 后台会话**；再不行就暂停，回到 App 接着下。
- **上不了 App Store**（5.2.3 条 + GPL 冲突），只能侧载（AltStore / SideStore / 自签）。

## 2. 苹果版开发准则（maple 2026-12-15 定）

原文（macOS 和 iOS 都适用，写进每个 worker 的任务说明）：

> 1. 界面尽量复用苹果原生组件（SwiftUI/AppKit/UIKit 自带控件），少做自定义组件。
> 2. 所有动效以 Claude 手机端为参考对齐。
> 3. 后端（解析、下载引擎、队列、存储）先整体规划，写好再执行；整体流畅不卡顿：主线程不做耗时活，下载和解析放后台，列表和进度更新要节流。
> 4. 优先框架性方案和成熟组件，模块化复用；动手前先去 GitHub 找成熟、维护活跃、许可证兼容 GPL-3.0 的组件，少从头写。选用的组件在 PLAN.md 里列出名称、链接、许可证和理由。

本计划怎么落实：

| 准则 | 落实 |
| --- | --- |
| 1 原生组件 | 页面用 `NavigationStack`、`List`、`Form`（设置）、`.sheet` + `presentationDetents`（选清晰度、选集、登录）、`.searchable`、`Menu` / `contextMenu`、`confirmationDialog`、`alert`、`ShareLink`、`PasteButton`（读剪贴板不弹权限提示）、`PhotosPicker`（头像）、`fileImporter`（导入 cookies.txt）、`.quickLookPreview` 和 AVKit `VideoPlayer`（打开下载好的文件）、`ProgressView`。扫码用系统 `DataScannerViewController`，相册里的图片用 Vision 识别二维码，网页登录用 `WKWebView`，谷歌授权用 `ASWebAuthenticationSession`。只有两处自定义：侧边栏（iOS 没有现成的抽屉）和 Toast，都做成很薄的一层。 |
| 2 Claude 动效 | 所有动画参数集中在 `DesignSystem/Motion.swift`（侧边栏拖出、卡片出现、输入框展开、sheet、按钮按下、触感反馈 `sensoryFeedback`），对照 Claude iOS App 录屏调参；系统「减弱动态效果」打开时换成淡入淡出。每个界面里程碑的验收都包括「和 Claude App 并排录屏对比」。安卓版本来就是照 Claude 做的（抽屉、底部输入框、问候语），布局照搬安卓版。 |
| 3 流畅 | 第 6 节：主线程只做界面；Python、Go、JS、合并各有自己的线程；进度在后台合并，界面每秒最多刷新 4 次，列表每行单独观察；启动时先出界面，Python 在后台初始化。每个里程碑的验收都有性能项（Instruments 的 Hangs / Animation Hitches、MetricKit）。后端（第 5–9 节）在这里一次规划完，实现时不改结构。 |
| 4 成熟组件 | 第 11 节列出每个组件的链接、许可证、最新版本和理由，以及看过但没选的。核心逻辑全部复用仓库里已有的 Python / Go 代码，iOS 端新写的主要是界面和平台接口。 |

## 3. 总体架构

```
┌──────────────────────────── SwiftUI 界面（主线程，@Observable 模型）────────────────────────────┐
│ 首页 · 下载 · 历史 / 分区 · 网盘 · Telegram · 设置 · 帮助 · 登录 · 扫码 · 选集 / 选图 / 剪片段      │
└──────────────▲───────────────────────────────▲──────────────────────────────▲──────────────────┘
               │ 每秒最多 4 次快照              │                              │
┌──────────────┴──────────────┐  ┌──────────────┴──────────────┐  ┌───────────┴───────────────┐
│ CoreKit（Swift 服务层）       │  │ PanKit                      │  │ MediaKit                  │
│ PythonRuntime  ParseService │  │ PanEngine（JSON-RPC 客户端）  │  │ Muxer（AVFoundation 直通）  │
│ DownloadQueue  ProgressStore│  │ 任务表 / 事件节流             │  │ MediaCaps（VideoToolbox）   │
│ BackgroundTransfer  NetGuard│  └──────────────▲──────────────┘  │ GifMaker（ImageIO）        │
│ Library（保存、相册、历史）    │                 │                 │ LivePhoto · Clip · 弹幕版   │
│ HostServices（JS、网页、加密） │                 │                 └───────────▲───────────────┘
└──────▲───────────────▲──────┘                 │                              │
       │ C 接口 + JSON  │ 回调（释放 GIL）         │ gomobile                     │
┌──────┴───────────────┴──────┐  ┌───────────────┴────────────────┐            │
│ 嵌入的 CPython 3.13          │  │ Pan.xcframework（Go）            │◀── RemuxTS ┘
│ ios_bridge.py（iOS 差异）     │  │ panmobile：Start / Send / Stop   │
│ android_bridge.py（原样同步）  │  │ internal/core：网盘、磁力、Telegram │
│ app/*.py（电脑版共用模块）     │  │ remux：TS → MP4（mediacommon）    │
│ yt-dlp + yt-dlp-ejs          │  └─────────────────────────────────┘
└─────────────────────────────┘
```

原则：

- **上游文件不改**。Python 共用模块、`android_bridge.py`、`pan/` 都在构建时同步或生成，iOS 的东西都放在 `ios/` 下，以后合并上游新版本时冲突最少。唯一建议的上游小改动见第 14 节。
- Swift 和 Python、Go 之间只传 **JSON 字符串**（安卓版就是这么做的），接口和安卓的 `PyBridge.kt`、`PanEngine.kt` 一一对应，Kotlin 代码可以照着翻译。

## 4. 目录和模块

```
ios/
  PLAN.md                     本文件
  project.yml                 XcodeGen 工程描述（.xcodeproj 不进 Git）
  Scripts/
    bootstrap.sh              一次性：下载 Python.xcframework（固定版本 + sha256）、装 gomobile
    sync_python.sh            构建阶段：复制 app/ 共用模块（清单和安卓 syncPythonCore 一样）、
                              android_bridge.py、ios_bridge.py；pip 装纯 Python 包到 app_packages；
                              生成 _bundled.py（yt-dlp 版本号）；compileall 预编译 .pyc
    build_pan.sh              复制 pan/ 到 Build/pan、生成 mobile 包（见 5.2）→ gomobile bind → Build/Pan.xcframework
  PanBridge/                  mobile.go（Start / Send / Stop）、remux/（TS → MP4），构建时复制进 Build/pan
  Build/                      构建产物（不进 Git）：Python.xcframework、Pan.xcframework、pan 副本、python 资源
  LinkDownloader/             App 本体
    App/                      @main、AppDelegate（后台会话事件、BGTask 注册）、场景、深链接
    DesignSystem/             颜色、字体（复用 app/fonts 的 VD 字体，OFL）、Motion.swift、侧边栏容器、Toast
    Features/
      Home/                   输入框、结果卡片、清晰度、选集、选图、剪片段、评论、封面
      Tasks/                  下载列表（视频 + 网盘 + Telegram 合在一起）
      Library/                历史记录、分区、搜索、详细信息、打开 / 分享
      Pan/  Telegram/         分享浏览、扫码登录、验证码、频道扫描
      Settings/  Help/  Login/  QR/
    Python/
      PyHost.c / PyHost.h     嵌入 Python 的 C 接口（约 200 行，见 5.1）
      ios_bridge.py           iOS 适配层
    Resources/                Info.plist、图标、Assets、licenses/
  Packages/                   本地 Swift Package，每个可单独测试
    CoreKit/                  PythonRuntime、ParseService、DownloadQueue、ProgressStore、
                              BackgroundTransfer、NetGuard、Library、HostServices
    PanKit/                   PanEngine（包装 Pan.xcframework）
    MediaKit/                 Muxer、MediaCaps、GifMaker、LivePhotoWriter、ClipReader、DanmakuComposer
  Tests/                      XCTest：桥接、队列状态机、合并、后台交接
  spikes/                     可行性验证（第 12 节）
.github/workflows/ios-release.yml  M13 新增（仅 tag 触发）：构建未签名 IPA 发布到 fork Releases（日常构建与测试均在本机跑）
```

界面层只依赖 `CoreKit` / `PanKit` / `MediaKit` 的协议，方便预览（SwiftUI Preview 用假数据）。

## 5. 三种语言的边界

### 5.1 Python（嵌入 CPython 3.13）

**打包**：`Python.xcframework` 来自 BeeWare Python-Apple-support `3.13-b19`。按它 README 的「在 Xcode 里使用」加两个 Build Phase：安装标准库、把二进制扩展模块（`_ssl`、`_sqlite3`、`_lzma` 等）转成 Frameworks 里的 `.framework`（App Store 和侧载都要求可执行代码在 Frameworks 里）。Python 代码放在 App 包里的 `python/`：

```
python/lib/python3.13/          标准库（只读）
python/src/                     加进 sys.path：ios_bridge.py、android_bridge.py、app/（共用模块包，含构建时生成的 _bundled.py）
python/app_packages/            yt-dlp、yt-dlp-ejs、requests、urllib3、idna、charset-normalizer、certifi、segno
```

pip 用 `--only-binary=:all: --platform any --python-version 3.13 --implementation py` 只装纯 Python 的 wheel（和安卓 Chaquopy 装的是同一组包）。构建时 `compileall` 预编译，冷启动快一些。

**初始化**（`PyHost.c`，参考 BeeWare iOS 模板里的 main.m 和 CPython testbed 的写法）：`PyConfig` 隔离模式、UTF-8、`home` 指向 `python/`、`write_bytecode=0`（App 包只读）、`site.addsitedir(app_packages)`。环境变量和安卓 `android_bridge.init` 一样：`APPDATA`、`HOME` = Application Support，`TMPDIR` = Caches/tmp；系统代理（`CFNetworkCopySystemProxySettings`）有设置时写进 `HTTPS_PROXY` / `HTTP_PROXY`（iOS 上 Python 读不到系统代理；VPN 类的代理 App 不受影响）。

**C 接口**（Swift 只调这三个函数）：

```c
int   pyhost_start(const char *pythonHome, const char *appSupport, const char *caches, char **error);
char *pyhost_call(const char *fn, const char *argsJson);      // 拿 GIL → ios_bridge.dispatch(fn, argsJson) → 返回 JSON（malloc，调用方 free）
void  pyhost_set_host(char *(*host)(const char *kind, const char *json));   // Python → Swift
```

Python 调 Swift 走内置模块 `_ldhost.call(kind, json) -> str`（`PyImport_AppendInittab` 注册），**调用期间释放 GIL**，所以 Swift 那边等网页、跑 JS 时别的 Python 线程照常下载。Swift 的 host 函数不能反过来同步调 Python（会死锁），只能记下数据、马上返回，或者在别的线程上等。

**`ios_bridge.py`**（新文件，iOS 的差异都在这里）：

- `dispatch(fn, args_json)`：白名单里的函数名 → 调 `android_bridge` 同名函数（`parse`、`download`、`collection_entries`、`history_*`、`parse_*`、`section_*`、`cookies_*`、`qr_*`、`bili_*`、`core_*`、`comments_fetch`、`cover`、`clip_*`、`danmaku_prepare`、`extract_urls`、`unwrap_links`……，和 `PyBridge.kt` 一一对应），或者 iOS 新增的函数。
- 安卓里由 Kotlin 对象提供的东西，换成 Python 里的代理对象，内部走 `_ldhost.call`：

  | 安卓（Kotlin 对象） | iOS 代理 | Swift 实现 |
  | --- | --- | --- |
  | `SecureStore.encrypt/decrypt` | `_Crypto` | CryptoKit AES-256-GCM，密钥在钥匙串（`AfterFirstUnlockThisDeviceOnly`，后台唤醒时也能读） |
  | `MediaCaps.container_for` | `_Caps`（结果缓存） | VideoToolbox：AV1 看 `VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)`；VP9 一律返回 `''`（AVFoundation 打不开 WebM） |
  | `JsEngine.evaluate` | `_Js` | JavaScriptCore（5.3） |
  | `PageFetcher.fetch/watch` | `_Pages` | 隐藏的 `WKWebView`（主线程），抓源码；找视频地址靠注入脚本挂住 `fetch` / `XMLHttpRequest` / `<video>`（iOS 不能拦截 WKWebView 的网络请求） |
  | `DownloadCallback` | `_Progress(task_id)` | 见下 |
  | `ParseNote.show` | `_Note(card_id)` | 卡片上显示一句话，返回卡片还在不在 |

- **取消不走跨语言调用**：`is_cancelled()` 被 yt-dlp 和多连接下载频繁调用，所以 Swift 用 `pyhost_call("cancel", id)` 在 Python 里设一个 `threading.Event`，代理直接查它。进度在 Python 代理里先节流（同一任务 0.25 秒一次，阶段文字变了立即发），再 `_ldhost.call("progress", …)`。
- 动态照片：安卓的 `gallery+motion` 是谷歌的 Motion Photo，iOS 改成「存成实况照片」：替换 `android_bridge._join_motion`，不合成，返回照片和视频的配对，由 Swift 写成实况照片（5.4）。
- 后台交接（第 8 节）：`handoff_export(task_id)`、`handoff_import(task_id, done_ranges)`，读写 `app/fastdl.py` 的进度文件（`.part.vdstate`：`{"total", "segments": [[start, end, done]]}`）。
- 启动顺序照搬安卓：`init` → `set_media_caps` → `set_js_engine` → `set_page_fetcher`；界面出来以后在后台 `preload()`。

### 5.2 Go 网盘引擎（gomobile bind）

- iOS 不能 `fork/exec`，所以不用 `pan-engine` 进程。新的包 `pan/mobile`（包名 `panmobile`）导出三个函数：

  ```go
  type LineHandler interface { OnLine(line string) }      // Swift 实现，收到回复和事件
  func Start(dataDir, downloadDir, appVersion, keyHex string, h LineHandler) error
  func Send(line string) error                            // 一行 JSON 请求
  func Stop()                                             // 关输入 → 引擎保存进度后退出
  ```

  内部用两条 `io.Pipe` 代替标准输入输出，协议和 `pan/cmd/pan-engine/main.go` 开头写的完全一样。
- `mobile` 包由 `ios/Scripts/build_pan.sh` **在构建时生成**（`ios/spikes/gomobile/prepare.py` 的正式版），上游的 `pan/` 一个字都不动：
  1. 把 `pan/` 复制到 `ios/Build/pan/`（`ios/Build/` 不进 Git）；
  2. 在副本里生成 `mobile/`：复制 `cmd/pan-engine` 的源码，命令行参数改成函数参数，`os.Stdin/os.Stdout` 换成管道，`os.Exit` 换成 `runtime.Goexit`，再放进手写的 `mobile.go`（在 `ios/PanBridge/`）；找不到要替换的代码就报错停下（上游改了 main.go 时能马上发现）；
  3. 在副本里 `go get golang.org/x/mobile/bind github.com/bluenviron/mediacommon/v2@v2.10.1`（只改副本的 go.mod），然后 bind。
- 编译（在 `ios/Build/pan/` 里）：`gomobile bind -target ios,iossimulator -iosversion 17.0 -tags nowebtorrent,purego_utp -trimpath -ldflags "-s -w" -o ../Pan.xcframework ./mobile ./mobile/remux`（和安卓同样的 tags；两个包进同一个 framework）。
- 账号加密密钥：和安卓一样 64 位十六进制，Swift 生成后放钥匙串，`Start` 时传入（替代 `PAN_ENGINE_KEY` 环境变量）。
- Swift 端 `PanEngine`（照 `PanEngine.kt` 翻译）：`actor` 持有请求 id → `CheckedContinuation` 的表；`OnLine` 在 Go 的线程上进来，丢给一个串行队列解析 JSON，事件（`tasks`、`progress`、`addProgress`、`listProgress`、`tgScanProgress`、`captcha`）合并后每秒最多 4 次推给界面（引擎自己已经按 50 ms 合并过一次）。
- 同一个 xcframework 里再放一个小包 `mobile/remux`（源码在 `ios/PanBridge/remux/`，构建时复制进副本）：`RemuxTS(in, out string) error`，用 mediacommon 读 TS、写 MP4（5.4）。

### 5.3 YouTube JS 验证（JavaScriptCore）

- 照安卓的 `AndroidV8JCP` 在 `ios_bridge.py` 里注册一个 yt-dlp 的 JS 验证提供者（`EJSBaseJCP` 子类，优先级 1000），`_run_js_runtime(stdin)` → `_Js.evaluate(android_bridge.v8_script(stdin))`。`v8_script` 已经补好了 `console.log` 和 `structuredClone`，JavaScriptCore 直接能用。
- Swift 端 `JSRunner`：一个专用串行队列 + 一个 `JSVirtualMachine` / `JSContext`，每次执行完丢掉 context（脚本 2–3 MB，常驻占内存）。设超时（`JSContextGroupSetExecutionTimeLimit`，120 秒）。
- **App 里的 JavaScriptCore 没有 JIT**（没有 `dynamic-codesigning` 权限），只有解释器。实测（第 12 节）无 JIT 首次约 3 秒、之后 0.13 秒，够用：yt-dlp 会缓存预处理过的播放器脚本（`preprocessed_player`），同一个播放器版本第二次起很快。只有真机上首次超过 10 秒时，才加后备：隐藏的 `WKWebView` 的 `callAsyncJavaScript`（网页进程有 JIT），代价是要在主线程创建网页组件。

### 5.4 合并、转封装和其它媒体处理（MediaKit）

| 下载到的东西 | 处理 | 说明 |
| --- | --- | --- |
| 视频流 + 音频流（B站、YouTube 的 DASH，H.264 / H.265 / AV1 + AAC） | `Muxer.merge`：`AVAssetReader` + `AVAssetWriter`，`outputSettings: nil` 直通 | 已验证（第 12 节）。两条轨道**必须并行喂**（`requestMediaDataWhenReady` 各一个队列），顺序写会卡死。进度按已写的时间算，能取消 |
| HLS 下下来的 MPEG-TS | `RemuxTS`（Go，mediacommon）→ MP4 | iOS 的 AVFoundation 打不开 TS（已验证）。mediacommon 的 `pmp4` 用 32 位偏移，超过 4 GB 的改写 fMP4 再用 `Muxer` 转一次 |
| HLS 的 fMP4 分片 | 不用处理，或 `Muxer` 转成普通 MP4 | AVFoundation 能读 fMP4（已验证） |
| VP9 / WebM、Opus in WebM | **不提供**这些清晰度 | AVFoundation 打不开 WebM，系统播放器也不放 VP9。YouTube 的 2K / 4K 只在支持 AV1 硬解的 iPhone（A17 Pro 起）上列出 |
| 杜比视界 / HDR | 直通，验收时确认 `dvcC` 保留 | 不保留时参考安卓 `DolbyVision.kt` 的办法手工补回 |
| X 的动图 → GIF | `GifMaker`：`AVAssetImageGenerator` 取帧 + ImageIO 写 GIF | 压到 1 MB 的规则和电脑版 `app/gif.py` 一样（先减颜色、再降帧率、最后缩小） |
| 抖音实况图 | `LivePhotoWriter`：照片写入 `com.apple.quicktime.content.identifier` 配对信息 → `PHAssetCreationRequest`（`.photo` + `.pairedVideo`） | 替代安卓的 Motion Photo |
| 只下一段 | `ClipReader`：`AVURLAsset` + `AVAssetResourceLoaderDelegate`（自定义 scheme），按需调 Python `clip_read` 拿字节，`AVAssetReader` 设 `timeRange` 直通写出 | 和安卓「要哪块下哪块」同一个思路；HLS / DASH 由 Python `app/clip.py` 只下用到的分片 |
| 弹幕版 | `AVMutableVideoComposition` + 自定义合成器（Core Image / Metal 画弹幕）→ `AVAssetWriter`（硬件 H.264 / HEVC 编码） | 弹幕位置仍由 Python `danmaku.layout()` 排好。GPU 在后台不能用，只能在前台生成。放最后做 |
| 字幕、弹幕 XML、封面 | 原样存文件 | — |

**不用 ffmpeg**：ffmpeg-kit 2025 年已停止维护，自己编 libavformat 维护成本高；上面的组合覆盖了安卓版用到的所有情形。

## 6. 线程模型

| 谁 | 在哪里跑 | 规则 |
| --- | --- | --- |
| SwiftUI 界面、`@Observable` 模型 | 主线程（`@MainActor`） | 只读快照、只改界面状态。不在主线程做 JSON 解码、文件读写、数据库查询 |
| `PythonRuntime` | 一个 actor；初始化在专用线程上，之后释放 GIL | App 启动先出界面，Python 在后台初始化（约 1 秒），`preload()` 在第一屏之后。每个 `pyhost_call` 在调用方的后台线程上拿 GIL。并发上限：解析 3 个（抖音这类 `needs_queue` 的单独排队 1 个），下载 2 个任务（和安卓 `Semaphore(2)` 一样，设置里可改 1–3），每个任务内部 Python 自己开多连接线程（1–32，默认 8） |
| Go 引擎 | 自己的 goroutine | `OnLine` 回调在 Go 线程上，立即转交 PanKit 的串行队列 |
| JavaScriptCore | `JSRunner` 专用串行队列 | 一次一个；Python 那边等它时 GIL 已释放 |
| WKWebView（登录、抓网页） | 主线程（WebKit 要求） | 只做创建和回调，等待在后台线程（Python 线程释放 GIL 后阻塞在信号量上） |
| 合并、GIF、转封装、实况照片 | `MediaKit` 每个任务一个串行队列，QoS `.utility` | 可取消，进度按时间算 |
| 下载记录数据库（GRDB） | GRDB 自带的读写队列（WAL） | 主线程只读快照 |
| `URLSession` 后台会话 | 系统；代理回调在专用 `OperationQueue` | `didFinishDownloadingTo` 里同步把文件挪走，再异步处理 |

**进度节流**（三级）：Python 代理 0.25 秒一次 → `ProgressStore`（加锁的字典，不碰主线程）→ 主线程上一个 0.25 秒的定时器，只在有活动任务时运行，把变化的任务的数值写进各自的 `@Observable TaskRowModel`。列表的每一行只观察自己的模型，一个任务变了不会重画整个列表。网盘任务同样走 `ProgressStore`。缩略图用 Nuke 按显示尺寸缩小解码并预取。

**卡顿监测**：Debug 版打开 MetricKit 的 hang 诊断，再加一个主线程看门狗（主线程卡住超过 100 ms 写日志）；每个界面里程碑验收时跑 Instruments 的 Hangs 和 Animation Hitches。

## 7. 数据流：解析 → 队列 → 下载 → 合并 → 媒体库

1. **输入**：输入框（`PasteButton` 粘贴）、扫码、从别的 App「分享」进来（M11 的分享扩展，可选）、URL Scheme `linkdl://parse?url=`。`LinkIntake` 先调 Python `unwrap_links` / `extract_urls`；网盘链接、磁力交给 Go 的 `detect`，Telegram 链接交给 `tgDetect`；都不是时用 `no_link_reason` 说明原因。
2. **解析**：`ParseService.parse(url)` → Python `parse(url, probe, note)` → `{key, title, options, subs, collection, …}` 或 `{error, body, act}`（`explain.py` 给的「怎么办」）→ 首页卡片。播放列表 / 合集 → 选集 sheet（`collection_entries`、`collection_switch`）。解析记录写 `parse_add`（历史页用）。
3. **加入队列**：用户点清晰度 → `DownloadQueue.enqueue(item, optionIndex, flags)`（字幕、封面、弹幕版、上传云盘这些开关在加入时定下来，和安卓 `DownloadTask` 一样）。任务写进 GRDB 的 `downloads` 表：`id, key, option, flags, status, workDir, savedTo, error, createdAt`。状态机照搬安卓：`queued → running → merging/converting/burning → saving → finishing → done`，以及 `paused / failed / cancelled`。App 被杀后重启，`running` 的改成 `paused`，点继续时 Python 用 `.part` 和 `.vdstate` 接着下（解析信息过期了 `download()` 自己会重新解析）。
4. **下载**：`Python download(key, index, workDir, cb, wantSubs, pick)`，`workDir = Application Support/work/<taskId>/`。重试、地址过期重新解析、自动换清晰度、断网等待、分片缺失跳过，全部是 `android_bridge.download` 原有的逻辑。后台时见第 8 节。
5. **合并 / 转换**：返回的文件交给 MediaKit（5.4 的表）。
6. **保存**（`Library`）：
   - 视频：默认**存到相册**（`PHPhotoLibrary` 只申请「添加」权限），同时可选存一份到「文件」App 的「链接解析下载器」文件夹；系统播放不了的（如老 iPhone 上的 AV1）只存文件。图文、实况图 → 相册。字幕、弹幕 XML、评论存档 → 文件。设置里可以改（待 maple 定默认值，第 14 节）。
   - 文件名规则照安卓 `Storage.safeName`：`标题 [清晰度].mp4`。
   - `history_add(key, index, uri, size, suffix)`：`uri` 用 `photos://<localIdentifier>` 或 `file://…`。
7. **媒体库**：历史页 / 分区 / 搜索都读 Python 的 `history.db`（和电脑版、安卓版同一套表）。打开：相册里的用 `PHAsset` 取出来放 `VideoPlayer`，文件用 QuickLook；分享用 `ShareLink`；「详细信息」= `history_details` + AVFoundation 读出的编码、码率、HDR。
8. **收尾**：删掉 `work/<taskId>`，发本地通知（App 在后台时），刷新「最近下载」。

网盘 / 磁力 / Telegram：Go 引擎直接写到 `Documents/链接解析下载器/网盘/`，任务表在引擎自己的数据目录里；Swift 只负责显示和发命令，下载完成后由 Swift 补一条历史记录（和安卓一样）。

## 8. 后台下载

iOS 不允许 App 在后台一直跑。三层，从好到差：

1. **iOS 26 起：`BGContinuedProcessingTask`**。用户点下载时（App 在前台）提交一个 `BGContinuedProcessingTaskRequest`（标识 `…download.<taskId>`，策略 `.queue`），系统在锁屏 / 灵动岛上显示进度，Python 下载、合并在后台照常进行。要持续更新 `task.progress`，没有进展系统会收回。开发者论坛上有「锁屏后暂停」「过期时间不可预测」的反馈，所以只当作尽力而为，`expirationHandler` 里转到第 2 层。
2. **URLSession 后台会话（直链）**：App 进后台（或第 1 层过期）时，`BackgroundTransfer` 先申请约 30 秒的 `beginBackgroundTask`，然后对每个正在下的任务：
   - 让 Python 停下（取消标志），调 `handoff_export(taskId)` 拿到剩下的工作：每条直链流的 `url`（含备用地址）、`headers`（含 Cookie、Referer、UA）、`.part` 路径和没下完的区间；
   - 每个区间切成 ≤ 8 MB（YouTube 用 yt-dlp 给的 `http_chunk_size`）的块，**一次性**全部建成后台会话的 `downloadTask`（带 `Range` 头；`taskDescription` 记 `{taskId, stream, start, end}`）；`isDiscretionary = false`、`sessionSendsLaunchEvents = true`，按流量保护的设置设 `allowsExpensiveNetworkAccess`；
   - 每块下完，`didFinishDownloadingTo` 里同步挪到 `work/<id>/bg/`，记进 GRDB 的 `bg_chunks` 表；
   - App 被系统唤醒（`handleEventsForBackgroundURLSession`）或回到前台时，`reconcile()`：在后台队列里把块按偏移写进 `.part`，调 `handoff_import(taskId, doneRanges)` 把 `.vdstate` 里的剩余区间改掉，再让 Python 接着下（剩下的很少或没有），然后合并、保存。全部下完时发本地通知「下载完成」。
   - HLS / DASH 分片流（数量多、要解密、要按顺序拼）第一版不交接，走第 3 层。
3. **都不行**：在 `beginBackgroundTask` 的时间里把能下的下完，然后暂停（已经下的留着），发通知「回到 App 继续下载」。

网盘、磁力、Telegram（Go 引擎）只有第 1 层和第 3 层：进后台时发 `pauseAll`，回到前台 `resumeAll`（引擎本来就会接着下）。

**流量保护**（`NetGuard`，照搬安卓的三种模式）：`NWPathMonitor` 看 `isExpensive` / `isConstrained`；换到移动数据时暂停视频和网盘任务，弹窗问「继续用流量下载 / 等连上 Wi-Fi」。

## 9. 存储

```
Application Support/VideoDownloader/      Python 的 APPDATA（和电脑版同名）：config.json、history.db、bilibili.bin、
                                          cookies/*.bin、core_update/、gdrive/、logs/、cache/covers/
Application Support/pan/                  Go 引擎的数据目录（任务、加密的账号、设置）
Application Support/ios.sqlite            Swift 的 GRDB 数据库：downloads、bg_chunks
Application Support/work/<taskId>/        下载中的临时文件（标记「不备份」）
Documents/链接解析下载器/                  「文件」App 里看得到（UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace）
          网盘/ 字幕/ 弹幕/ 评论/ 封面/
Caches/tmp                                Python 的 TMPDIR；Nuke 的缩略图缓存
钥匙串                                     登录信息的 AES 密钥、网盘账号的密钥、Telegram API 凭据（自己填的）
```

- 登录信息加密：Python `secure_store.set_backend` 换成 `_Crypto`（AES-256-GCM），文件格式仍是 `VDS1` 开头，和安卓同一套代码。
- 电脑版的 `tasks.json`（未完成任务）在 iOS 上由 GRDB 的 `downloads` 表代替，因为后台交接要按块记账。
- 用户在设置里也能把文件「导出到…」任意位置（`fileExporter` / 文件夹选择器 + 安全书签），相当于安卓的「自己选文件夹」。

## 10. 功能对照：安卓 → iOS

✅ 能做　🟡 能做但有限制　❌ 做不了 / 不做

| 安卓的功能（文件） | iOS | 怎么做 / 限制 |
| --- | --- | --- |
| 首页：输入框、问候语、结果卡片、清晰度（MainActivity、Greetings） | ✅ | SwiftUI，问候语规则照 `Greetings.kt` |
| 侧边栏、最近下载、分区列表 | ✅ | 自定义侧边栏容器，动效对齐 Claude |
| 播放列表 / 合集 / 选集 / B站 收藏夹（EpisodeDialog） | ✅ | Python 原样 |
| 图文选图（GalleryUi） | ✅ | `LazyVGrid` |
| 下载队列、暂停 / 继续 / 重试（DownloadRepo、DownloadService） | ✅ | 第 7 节 |
| 切到后台继续下载（前台服务） | 🟡 | 第 8 节三层；HLS 分片和网盘不能交给系统下 |
| 流量保护（NetGuard） | ✅ | `NWPathMonitor` |
| 合并音视频（Muxer、MediaCaps、DolbyVision） | 🟡 | AVFoundation；**没有 VP9 / WebM** |
| HLS 的 TS 转 MP4 | ✅ | Go mediacommon |
| 只下载一段（Clip） | ✅ | `AVAssetResourceLoader` 按需读 |
| X 动图转 GIF（GifMaker） | ✅ | ImageIO |
| 抖音实况图 → 动态照片 | ✅ | 改成 iOS 实况照片 |
| 弹幕版（DanmakuBurner、DanmakuGl） | 🟡 | 只能在前台生成；工作量大，放最后 |
| 字幕、封面、弹幕 XML | ✅ | — |
| 评论区抓取和导出（CommentUi） | ✅ | Python 原样，存到「文件」 |
| 历史记录、分区、搜索、重命名、移动、详细信息 | ✅ | Python `history.db` |
| 保存位置：下载 / 影片 / 自选文件夹（Storage） | 🟡 | 相册 + 「文件」里的 App 文件夹 + 导出到任意位置；不能静默写到任意文件夹 |
| B站 扫码 / 短信登录（BiliLoginActivity） | ✅ | 二维码存相册后再删时系统会让用户确认 |
| 网站登录（SiteLoginActivity）、导入 cookies.txt、登录管理 | ✅ | `WKWebView` 读 Cookie；`fileImporter` |
| 读电脑浏览器的 Cookie | ❌ | 电脑版才有；iOS 不能读 Safari / Chrome 的 Cookie |
| 微信视频号（借腾讯元宝网页） | ✅ | 同网站登录 |
| 网页里找视频（PageFetcher.watch） | 🟡 | 注入脚本找，拦不到所有请求 |
| YouTube JS 验证（JsEngine） | 🟡 | JavaScriptCore 无 JIT，第一次慢 |
| 扫二维码（QrUi，Camera2 + ZXing） | ✅ | `DataScannerViewController` + Vision |
| 网盘：百度、夸克、123、Mega、PikPak（PanEngine、PanUi） | ✅ | gomobile；后台只能暂停 |
| 磁力 / BT | 🟡 | 只在前台（或第 1 层后台）下载；不做种；耗电 |
| Telegram 频道下载（TgModel、TgUi） | 🟡 | 能做；自己编译的没有内置 API 凭据，用户要填 |
| 谷歌云盘备份（Cloud、cloud_bridge.py） | 🟡 | Python 原样；授权要新的 iOS 类型 OAuth 客户端，待定 |
| 解析内核在线更新（core_update） | 🟡 | 侧载能用；App Store 不允许（2.5.2） |
| 软件内更新安装包（AppUpdate） | ❌ | iOS 不能自己装；改成「有新版本」提示 + AltStore / SideStore 源自动更新 |
| 录直播（2.8.0，电脑版） | ❌ | 安卓也没有；依赖 ffmpeg，不做 |
| 头像编辑、主题、字号、新手帮助、引导（AvatarEditor、HelpUi） | ✅ | `PhotosPicker`；帮助文字仍来自 `app/help_guide.py` |
| 电池优化提示（BatteryDialog） | ❌ | iOS 没有这个设置，不需要 |

## 11. 选用的组件

都在 2026-12-14 查过 GitHub（许可证、最近一次发布或提交）。全部和 GPL-3.0 兼容（MIT、BSD、Apache-2.0、PSF、Unlicense、MPL-2.0）。

| 组件 | 链接 | 许可证 | 最新版本（日期） | 用在哪、为什么选 |
| --- | --- | --- | --- | --- |
| CPython 3.13（官方支持 iOS，PEP 730） | https://github.com/python/cpython | PSF-2.0 | 3.13.x | 和电脑版、安卓版同一个 Python 版本，共用代码不用改 |
| Python-Apple-support（BeeWare） | https://github.com/beeware/Python-Apple-support | MIT（内含 CPython、OpenSSL、libffi、xz、bzip2、mpdecimal 各自的许可证） | 3.13-b19（2026-12-09） | 编译好的 `Python.xcframework`（真机 + 模拟器）和 Xcode 集成说明，Briefcase 也用它；省掉自己交叉编译 Python 和 OpenSSL |
| CPython iOS testbed | https://github.com/python/cpython/tree/3.13/iOS/testbed | PSF-2.0 | 跟 3.13 分支 | 本机模拟器里跑 Python 测试（第 12 节用的就是它） |
| yt-dlp | https://github.com/yt-dlp/yt-dlp | Unlicense | 2026.12.12（2026-12-13） | 解析核心，版本和安卓版一致 |
| yt-dlp-ejs | https://github.com/yt-dlp/ejs | Unlicense | 0.9.0（2026-12-05） | YouTube JS 验证脚本，必须和 yt-dlp 配套 |
| requests、urllib3、idna、charset-normalizer、certifi、segno | PyPI | Apache-2.0 / MIT / BSD-3 / MIT / MPL-2.0 / BSD-3 | 和安卓同版本 | 和安卓 Chaquopy 装的同一组纯 Python 包 |
| gomobile（golang.org/x/mobile） | https://github.com/golang/mobile | BSD-3 | 不打标签，最近提交 2026-12-10 | Go 官方的移动端绑定工具，直接生成 xcframework 和 Swift 能用的头文件 |
| mediacommon | https://github.com/bluenviron/mediacommon | MIT | v2.10.1（2026-12-01） | 纯 Go 的 MPEG-TS 读取 + MP4 写入（`mpegts`、`pmp4`），MediaMTX 用的就是它；编进同一个 Pan.xcframework，不用 ffmpeg。依赖 go-astits（MIT）、abema/go-mp4（MIT，v1.8.0，2026-12-08） |
| Eyevinn/mp4ff | https://github.com/Eyevinn/mp4ff | MIT | v0.65.0（2026-12-10） | 专注 ISO BMFF / DASH fMP4 的零运行时依赖纯 Go 库；支持 `DecModeLazyMdat` 惰性跳过 `mdat` 实现 O(N) 低内存双轨合并，原生 64 位 `co64`（>4 GiB）、`hev1→hvc1` 规范化与 `dvcC`/`colr`/`elst`/`tkhd` 保留，绕开 Apple CoreMedia 对千级 `moof` 分片的 O(fragments²) 退化；仅引入 iOS 构建副本，不改上游 `pan/` |
| GRDB.swift | https://github.com/groue/GRDB.swift | MIT | v7.12.1（2026-11-30） | Swift 端的下载记账（频繁写、后台唤醒时也要写），WAL、并发读写安全、可观察查询；SwiftData 不适合这种高频写入 |
| Nuke（含 NukeUI） | https://github.com/kean/Nuke | MIT | 14.0.0（2026-11-22） | 列表里的封面：按显示尺寸缩小解码、预取、磁盘缓存，滚动流畅 |
| XcodeGen | https://github.com/yonaskolb/XcodeGen | MIT | 2.49.1（2026-12-10） | 用 `project.yml` 生成工程，避免 `.xcodeproj` 合并冲突；比 Tuist 轻 |
| 系统框架 | — | — | iOS 17+ | SwiftUI、Observation、AVFoundation、VideoToolbox、JavaScriptCore、WebKit、BackgroundTasks、Photos、VisionKit / Vision、CryptoKit / Security、Network、QuickLook、ImageIO、UserNotifications、AuthenticationServices |

### Mac 播放器与弹幕组件

macOS 15+、Apple Silicon。PySide6 保留「播放」入口，随包的 Swift 辅助应用在独立窗口里播放本地视频。Mac 和 iPhone 共用弹幕解析、排版、字图和时间轴，Mac 按已发布文件名查找同目录下的 `弹幕数据/<视频文件主名>.xml`。识别到 `[弹幕版]` 就跳过 XML。播放器不联网，不做二次压制。

| 组件 | 链接 | 许可证或使用条款 | 用在哪、为什么选 |
| --- | --- | --- | --- |
| AppKit、AVKit、AVFoundation | [NSWindow](https://developer.apple.com/documentation/appkit/nswindow) · [AVPlayerView](https://developer.apple.com/documentation/avkit/avplayerview) · [AVPlayer](https://developer.apple.com/documentation/avfoundation/avplayer) | Apple SDK 与 macOS 系统框架条款 | 原生窗口、解码、控制条、倍速、全屏和媒体时钟。系统提供，不随包复制框架。 |
| Core Animation、Core Graphics、Core Text | [CALayer](https://developer.apple.com/documentation/quartzcore/calayer) · [NSView display link](https://developer.apple.com/documentation/appkit/nsview/displaylink(target:selector:)) · [Core Graphics](https://developer.apple.com/documentation/coregraphics) · [Core Text](https://developer.apple.com/documentation/coretext) | Apple SDK 与 macOS 系统框架条款 | 后台生成文字位图，按视频实际显示区域裁剪，按播放时间只移动可见图层。 |
| 本仓库 MediaKit 与共用时间轴 | [MediaKit](https://github.com/KlaraGraff/link-downloader/tree/apple/ios/Packages/MediaKit) · [现有时间轴](https://github.com/KlaraGraff/link-downloader/blob/7ebabd5c355de5f9ff994660c7c80a31eb880ccb/ios/LinkDownloader/Features/Library/DanmakuTimeline.swift) | [GPL-3.0](https://github.com/KlaraGraff/link-downloader/blob/apple/LICENSE) | SwiftPM 本地依赖。复用 B 站 XML、权重、抽样、轨道避让、正反向滚动和顶底固定模式，减少两端行为差异。 |
| CPython 标准库与现有 PySide6 Essentials | [subprocess](https://docs.python.org/3/library/subprocess.html) · [Qt for Python](https://doc.qt.io/qtforpython-6/licenses.html) | PSF-2.0 · PySide6 开源版 LGPL-3.0/GPL-3.0，具体模块按随包许可 | 已有依赖。Qt 只加菜单，后台通过子进程管道发送播放请求和收取状态，无需增加 Qt Multimedia 或本地端口。 |
| Swift Package Manager、PyInstaller | [SwiftPM](https://github.com/swiftlang/swift-package-manager) · [PyInstaller 许可](https://github.com/pyinstaller/pyinstaller/blob/develop/COPYING.txt) | SwiftPM 为 Apache-2.0（含 Swift 例外） · PyInstaller 为 GPL-2.0-or-later（含 bootloader 例外） | SwiftPM 编译本地 helper，PyInstaller 继续生成外层应用，签名前嵌入 helper。构建工具无需随包分发。 |

看过没选的：

| 组件 | 许可证 | 为什么不选 |
| --- | --- | --- |
| ffmpeg-kit（arthenica） | LGPL-3.0 | 2025 年起归档、不再维护；mobile-ffmpeg 也已归档 |
| PythonKit（pvieito） | Apache-2.0 | 没有发布版本，靠 `dlopen` 动态找 libpython，主要面向 macOS / Linux；我们只需要 3 个 C 函数，自己写更可控 |
| rubicon-objc（BeeWare） | BSD-3 | 成熟（v0.6.0，2026-11-16），让 Python 直接调 ObjC；第一版用 JSON 接口就够，以后 Python 要直接调系统接口时再加 |
| Briefcase（BeeWare） | BSD-3 | 整套打包工具，假设界面也用 Python（Toga）；我们是 SwiftUI 宿主，只参考它的 iOS 模板里初始化 Python、处理二进制模块的做法 |
| Kingfisher | MIT | 也很成熟（8.17.1）；选 Nuke 是因为解码 / 缩放管线更细、更轻 |
| KeychainAccess | MIT | 2024-05 后没有更新；钥匙串用系统 API 写一个小封装 |
| CodeScanner（twostraws） | MIT | 系统自带 `DataScannerViewController` 就够 |
| Tuist | MIT | 功能多但重；XcodeGen 足够 |

## 12. 可行性验证

脚本都在 `ios/spikes/`，可以重跑。

| 验证 | 结果 | 在哪里跑的 |
| --- | --- | --- |
| AVFoundation 能打开哪些文件、能不能直通合并 | **iOS 模拟器（iOS 27.2）**：H.264、H.265、AV1 的 MP4，AAC 的 M4A，fMP4（DASH）都能打开；**MPEG-TS、WebM 打不开**（`-11828 Cannot Open`）。直通合并成功：H.264 + AAC、H.265 + AAC、AV1 + AAC、fMP4 视频 + fMP4 音频、VP9(MP4) + Opus(MP4)。AV1 在模拟器里 `isPlayable = false`（没有解码器），真机看硬件。macOS 27.3 上 TS 能打开，所以**不能拿 Mac 的结果代替 iOS** | 本机，`ios/spikes/avfoundation/` |
| gomobile bind 网盘引擎，在模拟器里调用 | **通过（2026-12-15）**：`ios/Scripts/build_pan.sh` 在 Go 1.27.5 下 1m06s 编出 `ios/Build/Pan.xcframework`（109 MB：`ios-arm64` 37 MB + `ios-arm64_x86_64-simulator` 72 MB），包含 `panmobile` 与 `remux` 两个 Go 包；在 `ios/project.yml` 以静态框架（`embed: false`）接入后，模拟器 `IntegrationTests.testPanEngineSeamAndEventRelayToProgressStore` 实测 `LivePanEngine` `ping` + `listTasks` 通过（9–13 ms），见 12.1 | 本机，iOS 模拟器 |
| iOS 版 CPython 3.13 里导入 yt-dlp 和共用模块、解析链接 | **通过（2026-12-15）**：`Python-3.13-iOS-support.b19.tar.gz`（34.5 MB）已落地并安装到 `ios/Build/Python.xcframework`；模拟器 `IntegrationTests.testRealEmbeddedPythonRuntimeDiagnosticsExtractHelpAndStructuredParseError` 实测 CPython 3.13、`yt-dlp`（1755 提取器，预热 312 ms）、`extract_urls`、`help_json` 与结构化解析错误全部通过 | 本机，iOS 模拟器 |
| YouTube JS 验证在无 JIT 的 JavaScriptCore 上的耗时 | **能用**。播放器 6a2b8527（3083 KB），脚本和安卓给 V8 的完全一样，n 参数解出正确结果。GitHub 的 M1 虚拟机上：**无 JIT 首次 3.02 秒、缓存了预处理播放器后 0.13 秒**；有 JIT 0.93 秒 / 0.16 秒。iPhone（A15 起）单核和 M1 相近，预计首次 3–6 秒；WKWebView 后备可以先不做，M6 真机实测超过 10 秒再加 | GitHub Actions `jsc`，macOS 上用 `JSC_useJIT=false` 模拟 App 里的解释器 |
| TS → MP4（mediacommon） | **通过（2026-12-15）**：Go `pandl/mobile/remux` 3/3 单测通过（0.27s），模拟器 `IntegrationTests.testPanFrameworkRemuxTSAndAVFoundationOpen` 用真实 `Pan.xcframework`（`RemuxRemuxTS`）转封 `ios/spikes/remux/samples/h264_aac.ts` 并由 `AVFoundation` 打开校验音视频轨与时长通过（8 ms） | 本机，iOS 模拟器 |

### 12.1 已完成：gomobile bind 网盘引擎与 `Pan.xcframework` 接入

**2026-12-15 本机实测结果（全部通过）**：

- **产物与用时**：复用 `/Users/OA/Creation/link/.toolchain/go`（Go 1.27.5）、`build/gopath/bin/{gomobile,gobind}` 与本地文件代理 `/Users/OA/Creation/.goproxy`，经 `ios/Scripts/build_pan.sh`（`-target ios,iossimulator -iosversion 17.0 -tags nowebtorrent,purego_utp -trimpath -ldflags "-s -w"`）耗时 **1m06s** 离线编出 `ios/Build/Pan.xcframework`（总计 **109 MB**：`ios-arm64` **37 MB**、`ios-arm64_x86_64-simulator` **72 MB**），导出 `Panmobile*` 与 `Remux*` Objective-C / Swift 符号。
- **构建脚手架修正**：
  1. `golang.org/x/mobile` 的 `gomobile bind` 会将 `go list -m all` 全部传递依赖写入临时 `gobind/go.mod` 并跑 `go mod tidy`（缺少 `go.sum` 且扫描全部依赖的 `*.test`）。`ios/Scripts/build_pan.sh` 已内置临时 `go` shim，仅保留裁剪后 `go.mod` 中的模块、复用 `go.sum` 并用 `go list -mod=mod` 解析实际导入，使 `gomobile bind` 可在 1 分钟内纯离线完成。
  2. `gomobile` 生成的静态 `Pan.framework/Info.plist` 将 `MinimumOSVersion` 设为 `100.0`；`ios/project.yml` 中 `Build/Pan.xcframework` 已启用并设置为 `embed: false`（仅静态链接到主二进制，不嵌入 `.app/Frameworks/`），避免 TestFlight / 侧载校验失败。
  3. 修正 `PanEngineSeam.swift` 中首次启用 `#if canImport(Pan)` 暴露的 `paths.documentsCategoryDir(.pan)` 路径引用，以及 `IntegrationTests` 复用进程级单例 `AppEnvironment.sharedLive.panEngine`。
- **测试与打包验收**：
  - `pan/`：`go vet ./...`、`go vet -tags nowebtorrent,purego_utp ./...`、`go test -tags nowebtorrent,purego_utp ./...` 全部通过（14 个测试包全绿，确认 `torrent.go` 与 `telegram.go` 两处 iOS 改动）；`ios/Build/pan` 内 `go test -tags nowebtorrent,purego_utp ./mobile/remux` 3/3 通过。
  - `ios/Scripts/build_local.sh --distribution sideload`：全量 **147/147 XCTest 通过**（`LinkDownloaderTests` 50、`CoreKitTests` 42、`PanKitTests` 21、`MediaKitTests` 34，含 live `PanEngine` `ping`/`listTasks` 9 ms 与 `RemuxTS + AVFoundation` 8 ms），未签名归档 197 MB，未签名 IPA **46 MB**（经 `ios/Scripts/package_sideload.sh` 刷新为 **47,814,569 bytes** 并同步 `ios/altstore-source.json`）。
  - `ios/Scripts/build_local.sh --distribution testflight`：全量 **147/147 XCTest 通过**（live `PanEngine` `ping`/`listTasks` 13 ms，`RemuxTS + AVFoundation` 8 ms），未签名归档 197 MB，未签名 IPA **46 MB**（**47,814,629 bytes**）。
  - 上游 `pan/` 仅保留已批准的两行 iOS 改动，未污染 `pan/go.mod`、`pan/go.sum` 或 `pan/mobile`。

**后续重编命令**（如需重建 `Pan.xcframework`）：

```sh
export PATH="/Users/OA/Creation/link/.toolchain/go/bin:$PATH"
export GOPATH="/Users/OA/Creation/link/.toolchain/gopath"
export GOFLAGS="-modcacherw"
export GOPROXY="file:///Users/OA/Creation/.goproxy,https://proxy.golang.org,https://goproxy.cn"
ios/Scripts/build_pan.sh
```

### 12.2 等网络接续：iOS 版 CPython 3.13 + yt-dlp + 共用模块

**2026-12-15 本机进展**：

- 状态：**等网络：需下载 `Python-3.13-iOS-support.b19.tar.gz`（34.5 MB），已下 21 MB**（断点保留在 `build/pyios/support.tgz.part`，约 21.2 MB）。
- 已完成：
  1. CPython 3.13 `iOS/testbed` 已稀疏克隆到 `build/pyios/cpy/`；
  2. 纯 Python 依赖已用 `/Users/OA/.local/bin/python3.13` 装到 `build/pyios/app_packages_stage/`（29 MB：`yt-dlp==2026.12.12`、`yt-dlp-ejs==0.9.0`、`requests==2.34.2`、`segno==1.6.6`、`certifi==2026.11.20`、`charset_normalizer==3.5.3`、`idna==3.22`、`urllib3==2.8.0`）。
- 未完成：本机部分受限 worker 的 `curl` 命中 deny 规则，由协调者代下至 21 MB 后暂停大下载；待断点续传完 `support.tgz` 后即可直接克隆 testbed 并在模拟器里跑验证。

**网络恢复后的接续命令**（在仓库根目录执行，复用已有断点与依赖）：

```sh
cd build/pyios
curl -fL -C - -o support.tgz.part \
  https://github.com/beeware/Python-Apple-support/releases/download/3.13-b19/Python-3.13-iOS-support.b19.tar.gz \
  && mv support.tgz.part support.tgz
mkdir -p support && tar -xzf support.tgz -C support
ls support support/Python.xcframework
# 若 support/testbed 存在可用 support/testbed，否则直接用已克隆的 cpy/iOS/testbed
/Users/OA/.local/bin/python3.13 cpy/iOS/testbed clone --framework support/Python.xcframework \
  --app ../../ios/spikes/python/spike --app ../../app tb
mkdir -p tb/iOSTestbed/app_packages
cp -R app_packages_stage/. tb/iOSTestbed/app_packages/
/Users/OA/.local/bin/python3.13 tb run --simulator 'iPhone 17e' -- spike 2>&1 | tee run.log | grep SPIKE
cd ../..    # 确认结果并写回 PLAN.md 后再清理 build/
```

`--simulator` 填本机有的、没被别人占用的机型。`tb run` 会用 `xcodebuild test` 编译并启动 testbed，第一次要几分钟。

- **通过**：`SPIKE python 3.13… sys.platform = ios`；`ssl`、`sqlite3`、`lzma`、`ctypes`、`requests`、`segno` 都是 `import ok`；`SPIKE yt_dlp 2026.12.12`；`SPIKE extractors` 数量上千；29 个 `SPIKE app ok`，没有 `app FAIL`；`SPIKE core.new_ydl ok`、`SPIKE history.db ok`；`https://www.bilibili.com/video/BV1GJ411x7h7` 是 `parse ok`；最后有 `SPIKE done`。`subprocess FAIL` 是预期的（iOS 不能开子进程）；YouTube 那条失败也可以接受（这里没有 JS 验证，模拟器的网络可能被拦）。记下 yt-dlp 导入和登记提取器的秒数，写回上面的表（决定 `preload()` 要不要提前）。
- **不通过**：某个 `app FAIL` → 记下模块和错误，判断是在 `ios_bridge.py` 里打补丁（推荐，不改上游）还是不同步这个模块；`yt_dlp` 或 `ssl` / `sqlite3` 导入失败 → Python.xcframework 的二进制模块没装好，先查 testbed 的输出，问题写进第 14 节；testbed 跑不起来 → 记下 `xcodebuild` 的报错。

### 12.3 重跑另外两项

- AVFoundation：`bash ios/spikes/avfoundation/gen_samples.sh <目录>`（要 Homebrew 的 ffmpeg），再按 `ios/spikes/avfoundation/merge_spike.swift` 开头的注释编译成模拟器程序，`xcrun simctl spawn` 运行。
- JavaScriptCore：装好 `yt-dlp==2026.12.12` 和 `yt-dlp-ejs==0.9.0` 后 `python3 ios/spikes/jsc/jsc_timing.py`（要能连 YouTube）。

可行性验证和日常构建测试在本机跑（已删除 `.github/workflows/ios-spike.yml`）。除打 tag 正式发布外，GitHub Actions 还会在目标分支为 `apple` 的 PR 上运行 CoreKit 单元测试，无需模拟器。

## 13. 里程碑（按顺序做）

每个里程碑结束时：本机编译与测试全绿、在 iPhone 真机上过一遍验收、更新本文件的「进度」。界面类里程碑都要和 Claude App 并排录屏对比动效，并跑一次 Instruments（Hangs、Animation Hitches）。

| # | 内容 | 验收 |
| --- | --- | --- |
| M0 | 工程骨架：`project.yml`、`Scripts/bootstrap.sh`、空的 SwiftUI App（侧边栏 + 首页空状态）、本机编译与 XCTest 脚本（日常构建测试全部本机跑，不设 push CI） | 本机模拟器构建 + XCTest 全绿；本机打出的未签名 IPA 能用 AltStore 装到真机并打开；冷启动到第一屏 < 1 秒 |
| M1 | Python 内核（前置：网络恢复后先补完 12.2）：`Python.xcframework` 两个 Build Phase、`PyHost.c`、`ios_bridge.py`、`sync_python.sh`；设置里加「内核自检」（Python 版本、yt-dlp 版本、提取器数量、`preload` 耗时） | 真机上解析 `https://www.bilibili.com/video/BV1GJ411x7h7` 拿到清晰度列表；XCTest 覆盖 `extract_urls`、`parse` 出错返回 `{error}`；Python 初始化不在主线程（Instruments 里主线程无 > 100 ms 的卡顿） |
| M2 | 首页和解析：输入框（`PasteButton`）、卡片、清晰度 sheet、选集、错误卡片（`explain.py` 的按钮）、问候语、侧边栏和动效 | 10 个不同网站的链接（B站、YouTube、抖音、快手、X、小红书……）能解析；连续解析 20 个时滚动和输入不卡（Animation Hitches < 5 ms/s） |
| M3 | 前台下载：`DownloadQueue`、`ProgressStore`、下载页、暂停 / 继续 / 取消 / 重试、GRDB 持久化、App 被杀后恢复 | 两个任务同时下（各 8 条连接）时列表 60 帧；下到一半杀掉 App 再打开，点继续从断点接着下；进度刷新不超过每秒 4 次（日志计数） |
| M4 | 合并和保存：`Muxer`、`MediaCaps`、存相册 / 文件、`history_add`、历史页、分区、搜索、详细信息、打开和分享 | B站 1080P（H.264 和 H.265 各一个）、YouTube 1080p（H.264 + AAC）下载后在「照片」里能播；合并 1 GB 文件时界面不卡；杜比视界样片的 `dvcC` 还在 |
| M5 | HLS：`RemuxTS`（mediacommon）编进 Pan.xcframework | 样片 `ios/spikes/remux/samples/h264_aac.ts` 在模拟器里转成 MP4 后 AVFoundation 能打开、音画时长一致；一个真实的 HLS 网站能下载并在「照片」里播放 |
| M6 | YouTube JS 验证：JavaScriptCore 提供者 + WKWebView 后备 | 导入 YouTube 登录信息后能拿到完整清晰度；日志记录 JS 耗时；第二次解析同一播放器版本 < 2 秒 |
| M7 | 后台下载：第 8 节三层 + 流量保护 + 本地通知 | 真机：开始下一个 1 GB 的 B站 视频后锁屏 10 分钟，回来时进度有明显前进（第 1 或第 2 层）；飞行模式开关后自动接着下；换到移动数据时弹窗；后台交接后的文件和前台下的一致（sha256 对比，测试里构造） |
| M8 | 登录：B站 扫码 / 短信、网站登录（WKWebView）、导入 cookies.txt、登录管理、登录检查；钥匙串 + AES-GCM | 登录后重启 App 仍有效；`cookies/*.bin` 以 `VDS1` 开头；登出后文件删除 |
| M9 | 网盘（前置：网络恢复后先补完 12.1）：`build_pan.sh`、`PanEngine`、分享浏览、扫码登录、验证码、网盘任务并入下载页 | 打开百度 / 夸克分享，下载一个文件到「文件」App 的「网盘」文件夹，校验通过；重启后任务列表恢复 |
| M10 | Telegram 和磁力 | Telegram 扫码登录、扫描一个公开频道并下载一个文件；一个合法的磁力（如公开的 Linux 镜像种子）在前台下完 |
| M11 | 其余：只下一段、GIF、实况照片、封面、评论导出、扫码、内核在线更新、新版本提示、设置 / 帮助 / 引导 / 头像、分享扩展（可选） | 每项各有一条手工用例写进 `ios/TESTING.md`；分享扩展在 Safari 分享菜单里出现并把链接送进 App |
| M12 | 弹幕版（可选，最后） | B站 视频生成弹幕版，前台 1080P60 生成速度 ≥ 1 倍速 |
| M13 | 发布：`.github/workflows/ios-release.yml`（仅打 tag 触发，构建未签名 IPA 挂到 fork Releases），AltStore / SideStore 源（`ios/altstore-source.json`），`使用文档/iOS版说明.md`，设置里的「开源许可」页 | 打 tag 后工作流产出未签名 IPA；新手照说明能装上；源的自动更新能提示新版本 |

## 14. 风险和未定事项

**App Store / TestFlight 与分发建议**

- **5.2.3（音视频下载）**：明确禁止「未经授权从第三方来源（YouTube 等）保存、转换、下载媒体」的 App。本软件的核心功能即媒体下载，**正式上架 App Store 基本不可能过审；TestFlight 外部测试（External Testing）同样需要经过 Beta App Review，大概率会因 5.2.3 被拒**。
- **TestFlight 内部测试（Internal Testing）**：**无需苹果审核**，只要通过自动校验处理完成即可直接推送给开发者团队内成员（最多 100 人，单版有效期 90 天），适合自用与小范围真机测试。
- **GPL-3.0 和 App Store**：App Store 的使用条款对用户加了额外限制，自由软件基金会认为和 GPL 第 10 条冲突（VLC 2011 年因此下架）。要公开上架需所有 GPL 代码版权人（原作者 MoyerZhang-Claude、look00002a-web 等）另外授权。
- **2.5.2（禁止动态下发可执行代码）**：解析内核在线更新会下载并执行新的 Python 代码，App Store / TestFlight 不允许；侧载没有这个限制。工程已拆成两个编译期变体（`LD_DISTRIBUTION = sideload | testflight`，默认 `sideload`）：`testflight` 版在编译期关闭 `PythonCoreUpdateService` 在线更新、在 Python 层禁止加载覆盖层，并在设置与错误卡片中隐藏内核在线更新及侧载更新入口，**内置 `yt-dlp` 照常可用**。
- **推荐策略**：本机同时构建 **TestFlight 版**（自用 / 内部测试免审核，导出脚本 `ios/Scripts/archive_testflight.sh`）与 **未签名侧载 IPA + AltStore / SideStore 源**（外部/长期分发兜底，打包脚本 `ios/Scripts/package_sideload.sh`）。当前仅做本地构建，不自动对外发布或上传；**最终对外发布渠道由 maple 本人拍板**。若对外分发，须按 GPL-3.0 提供完整修改源码（本 fork），保留原作者署名，并在 App 内和说明中写明「非官方、原作者不提供支持」。

**侧载本身的限制**

- 免费 Apple ID 签名 7 天过期（AltStore / SideStore 会自动续签），最多 3 个 App；付费开发者账号（每年 99 美元）可以签一年、100 台设备。
- 分享扩展、App Group 在免费账号下能不能用取决于 AltStore / SideStore 的处理，M11 再验证，做成可选。
- 欧盟的 AltStore PAL 要过苹果的「公证」，公证会看哪些条款没查清楚，暂不考虑。

**技术风险**

- **gomobile bind（12.1）与 iOS 版 Python（12.2）均已于 2026-12-15 完成本机编译与 iOS 模拟器实测验证**（`Pan.xcframework` 109 MB 静态链接 `embed: false`，`Python.xcframework` 3.13-b19；`sideload` 与 `testflight` 两个变体均通过 147/147 XCTest 与无签名归档）。剩余风险集中在真机运行表现（内存峰值、后台续传、无 JIT YouTube JS 解密耗时）。
- `BGContinuedProcessingTask` 是 iOS 26 的新接口，论坛反馈有锁屏暂停、过期不可预测的问题；所以第 2 层（URLSession）必须做。
- JavaScriptCore 没有 JIT，第一次解 YouTube 验证可能要十几秒以上（看第 12 节的实测）；内存峰值也要在真机上看。
- 后台交接只覆盖直链；HLS 为主的网站在后台会停。
- 上游更新时：`android_bridge.py` 的函数签名变了要同步改 `ios_bridge.py` 的白名单；`cmd/pan-engine/main.go` 改了，`build_pan.sh` 的替换会报错，要跟着改。
- iOS 上 `sys.platform == 'ios'`：`app/osutil.py` 的 `MAC`、`DESKTOP` 都是 False，走的是和安卓一样的分支（待 12.2 网络恢复后在模拟器实测导入，见第 12 节）。

**产品与工程决策（暂定已采纳，待 maple 最终确认发布渠道）**

1. **分发方式（待 maple 拍板）**：本地同时产出 **TestFlight 版**（内部测试免审核，外部测试大概率因 5.2.3 被拒）与 **未签名侧载 IPA + AltStore / SideStore 源**；对外是否发布及选哪个渠道由 maple 决定（当前不做任何线上发布或上传）。
2. **Bundle ID、显示名与 App Group（暂定采纳）**：`io.github.klaragraff.linkdownloader`、显示名「链接解析下载器」、App Group `group.io.github.klaragraff.linkdownloader`，图标沿用 `图标设计/`。统一维护在 `ios/Config/Base.xcconfig`（可通过 `ios/Config/Local.xcconfig` 覆盖），主 App、ShareExtension 与全部打包脚本共用同一处配置。
3. **最低系统版本（暂定采纳）**：iOS 17+（用 `@Observable` 和原生 SwiftUI 接口；iOS 26+ 自动启用 Tier 1 后台续传）。
4. **默认保存位置（暂定采纳）**：默认保存到系统「照片」（相册），设置中提供「文件」App 目录与「同时保存」作为可选项。
5. **磁力 / BT 和 Telegram（暂定采纳）**：BT / 磁力保留但仅前台下载（切后台自动暂停，不做种）；Telegram 保留且不内置凭据，由用户自行填写 `api_id` / `api_hash`。
6. **弹幕版（暂定采纳）**：保留（`MetalDanmakuComposer` 前台硬件编码）。
7. **谷歌云盘备份（暂定采纳）**：不做（不新建 iOS OAuth 客户端）。
8. **上游小改动（暂定采纳并已落盘）**：在 `pan/internal/provider/torrent/torrent.go` 将安卓连接数限制扩展至 `runtime.GOOS == "ios"`，在 `pan/internal/provider/telegram/telegram.go` 为 `ios` 增加设备名 `iPhone / iOS`（Windows / Android 行为不变）。

---

## 15. 接口定稿

> 2026-12-15 定稿。本节锁定所有模块间的跨语言 ABI、协议、数据模型、状态机、GRDB Schema、文件布局与页面 ViewModel 契约；对应的 Swift 协议、数据类型与 Stub 已落盘于 `ios/Packages/{CoreKit,PanKit,MediaKit}` 与 `ios/LinkDownloader/Features/*/*ViewModel.swift`，所有模块均可独立编译与单元测试。
>
> **并行可行性前提假设（对应第 12 节并行验证）**：
> - 假设 **iOS 版 CPython 3.13（BeeWare `Python.xcframework`）** 与纯 Python 依赖（`yt-dlp`、`yt-dlp-ejs`、`requests`、`segno`、`certifi`）及共用 `app/*.py` 均可正常加载运行；若个别 `app/*.py` 模块在 iOS 导入异常，统一在 `ios_bridge.py` 注入补丁，不改上游 `app/` 与 `android_bridge.py`。
> - 假设 **Go `gomobile bind`** 可产出含 `panmobile` 与 `remux` 双包的 `Pan.xcframework`（真机 + 模拟器）；若 `gomobile` 受阻，退路为 `GOOS=ios go build -buildmode=c-archive` 导出同等 4 个 C 函数，Swift 端 `PanBinaryTransport` 与 `TSRemuxer` 协议无需变动。

### 15.1 Python 核心调用接口（Swift ↔ `PyHost` ↔ `ios_bridge.py`）

#### C ABI（`ios/LinkDownloader/Python/PyHost.h` / `PyHost.c`）

```c
int   pyhost_start(const char *pythonHome, const char *appSupport, const char *caches, char **errorOut);
char *pyhost_call(const char *fn, const char *argsJson);
void  pyhost_free(char *ptr);
void  pyhost_set_host(char *(*host)(const char *kind, const char *json));
```

- **线程与 GIL 纪律**：
  - `pyhost_start` 仅在专用后台初始化线程调用一次（严禁主线程）：以 `PyConfig` 隔离模式 + UTF-8 + `write_bytecode=0` 启动，注册内建模块 `_ldhost`，读取 `CFNetworkCopySystemProxySettings` 写入 `HTTP_PROXY`/`HTTPS_PROXY`，完成后调用 `PyEval_SaveThread()` 释放主线程 GIL。
  - `pyhost_call` 可被任意后台线程并发调用：内部 `PyGILState_Ensure()` → `ios_bridge.dispatch(fn, argsJson)` → `strdup` UTF-8 JSON → `PyGILState_Release()`；调用方必须用 `pyhost_free` 释放返回值与 `errorOut`。
  - `_ldhost.call(kind, payload_json)` 在 Python 调入 Swift 期间**必须以 `Py_BEGIN_ALLOW_THREADS` / `Py_END_ALLOW_THREADS` 释放 GIL**；Swift 回调返回 `strdup` 字符串由 `PyHost.c` 释放，且**严禁在宿主回调内同步重入 `pyhost_call`**（防死锁）。
- **Swift 传输解耦（`CoreKit`）**：`PyHostTransport` 协议隔离 CPython 二进制框架；`EmbeddedPythonRuntime: PythonRuntime` 负责并发限流（解析并发 3，`needs_queue` 如抖音串行 1，下载并发 1–3 默认 2）与异步桥接。

#### 统一 JSON 封包与错误约定

- **调用入参**：`argsJson` 一律为 JSON Object，字段名与 `ios_bridge.py` 函数参数同名。
- **桥接层出参**：
  - 正常返回：`{"ok": true, "data": <payload>}`
  - 桥接/白名单/未捕获异常：`{"ok": false, "code": "<code_id>", "error": "<可读报错>"}` → Swift 映射为 `PythonBridgeError`。
- **业务层错误与格式（与 `android_bridge.py` 1:1 对齐）**：
  - `parse` 成功返回 4 种形态（对应 `ParseOutcome`）：
    1. 单视频：`{key, url, title, platform, uploader, duration, thumbnail, locked, subs, danmaku, comment_count, history, collection?, gallery, images, options}`
    2. 多视频：`{videos: [单视频, ...]}`
    3. 列表/合集：`{playlist: {key?, kind, title, platform, uploader, label, summary, current, entries, episodes?, source?, sources?}}`
    4. 同时存在：`{videos: [...], playlist: {...}}`
  - `options[]` 单项字段：`{label, tag, kind("video"|"audio"|"gallery"), size, res, streams, save}`（iOS 端 `_Caps` 对 VP9 返回 `""`，故选项中不含 VP9/WebM）。
  - `parse` 失败返回（映射为 `ParseErrorInfo`）：`{error, body, act(""|"login"|"again"|"maybe"|"import"|"sniff"), site, dead, help, outdated, latest_error, raw, log}`。
  - `download` 返回：`{files, subs, title, tag, index, fallback, ext, nodes, note, gallery?, count?, images?, gif?, live_pairs?}` 或 `{error, cancelled?: bool}`。

#### 白名单函数清单（`PythonBridgeFunction`）

| 分类 | 函数名（Swift → `ios_bridge.dispatch`） |
| --- | --- |
| 生命周期与设置 | `init`, `preload`, `diagnostics`, `set_codec_pref`, `set_show_hdr`, `set_connections`, `set_proxy` |
| 链接识别与解析 | `unwrap_links`, `extract_urls`, `no_link_reason`, `needs_queue`, `parse`（带 `card_id`）, `cancel_parse`, `collection_entries`, `collection_switch`, `bili_favorites` |
| 下载、取消与后台交接 | `download`（带 `task_id`）, `cancel_task`, `handoff_export`, `handoff_import` |
| 片段、封面、评论、弹幕 | `clip_prepare`, `clip_read`（base64 字节块）, `clip_error`, `clip_close`, `cover`, `comments_fetch`, `cancel_comments`, `danmaku_prepare` |
| 历史、解析记录与分区 | `history_add`, `history_list`, `history_details`, `history_rename`, `history_move`, `history_delete`, `history_clear`, `history_sections`, `section_create`, `section_update`, `section_hidden`, `section_delete`, `parse_add`, `parse_list`, `parse_counts`, `parse_rename`, `parse_move`, `parse_delete`, `parse_clear` |
| 登录与 Cookie | `bili_status`, `bili_logout`, `save_bilibili_cookies`, `qr_start`, `qr_poll`, `cookies_import`, `cookies_status`, `cookies_clear`, `site_cookies_save`, `logins_check`, `login_test` |
| 内核更新与帮助 | `core_info`, `core_latest`, `core_update`, `core_reset`, `app_check`, `help_json` |

#### 进度回调、取消与 iOS 专有覆盖

- **取消机制**：不走跨语言轮询。`download` / `parse` / `comments_fetch` 在 `ios_bridge.py` 内登记 `task_id` / `card_id` / `job_id → threading.Event`；Swift 调 `cancel_task` / `cancel_parse` / `cancel_comments` 仅触发对应 `Event.set()`，Python 代理的 `is_cancelled()` 零开销读取本地 `Event.is_set()`。
- **进度节流（第一级）**：Python `_Progress(task_id)` 代理按 **0.25 秒**节流调用 `_ldhost.call("progress.download", ...)`，仅在 `stage` 阶段文本变化时立即发送。
- **反向宿主调用（`HostCallbackKind` → Swift `HostServices`）**：

| `kind` | Python → Swift 入参 JSON | Swift 返回 JSON |
| --- | --- | --- |
| `crypto.encrypt` / `crypto.decrypt` | `{"b64": "..."}` | `{"ok": true, "b64": "..."}` |
| `caps.container_for` | `{"codec", "width", "height", "fps", "hdr"}` | `{"container": "mp4" \| ""}`（Python 侧按五元组缓存） |
| `js.available` / `js.evaluate` | `{"script", "timeoutSec": 120}` | `{"ok": true, "output": "..."}` / `{"ok": false, "error": "..."}` |
| `page.fetch` / `page.watch` | `{"url", "marks"?, "script"?}` | `{"html": "..."}` / `{title, url, html, ua, drm, hits}` |
| `progress.download` | `{"task_id", "done", "total", "speed", "stage"}` | `{"ok": true}` |
| `progress.core_update` | `{"fraction": Double}` | `{"ok": true}` |
| `progress.comments` | `{"job_id", "stage", "fetched_main", "fetched_sub", "fetched_pictures"}` | `{"ok": true}` |
| `parse.note` | `{"card_id", "text"}` | `{"alive": Bool}`（`false` 时终止重试） |
| `clip.retry` | `{"task_id", "text"}` | `{"ok": true}` |

- **`ios_bridge.py` 专有覆盖（不改 `android_bridge.py`）**：
  1. 替换 `android_bridge._join_motion`：不合成 Google Motion Photo，返回 `live_pairs: [{photo, video}]` 由 Swift `LivePhotoWriter` 写入系统实况照片。
  2. `handoff_export(task_id)` → `HandoffExportPayload`：解析 `work/<taskId>/*.part.vdstate`（`{"total": Int64, "segments": [[start, end, done]]}`），返回未完成直链流的 `urlCandidates`、`headers`（合并 Cookie）、`partFilePath`、`totalBytes`、`maxChunkBytes`（≤ 8 MB 或 yt-dlp `http_chunk_size`）及 `remainingRanges`；HLS/DASH 返回 `supportsBackgroundHandoff: false`。
  3. `handoff_import(task_id, done_ranges)`：原子更新 `.part.vdstate` 中已完成区间（从 `segments` 扣减 `[start, end)` 并 `os.replace` 写回），无剩余区间时删除 `.vdstate` 并将 `.part` 重命名为正式流文件。

---

### 15.2 DownloadQueue / ProgressStore / 任务状态机

#### 任务状态机（`DownloadStatus` 与 `DownloadStateMachine`）

```
queued ──▶ running ──▶ merging ──▶ converting ──▶ burning ──▶ saving ──▶ finishing ──▶ done
  │           │           │            │             │           │           │
  ├──▶ paused ◀───────────┴────────────┴─────────────┘           │           └──▶ failed
  │      │                                                       │
  │      └──▶ queued (resume) / cancelled                        └──▶ failed / cancelled
  └──▶ cancelled
failed ──▶ queued (retry) / cancelled
```

- **合法转移规则**（由 `CoreKit.DownloadStateMachine.canTransition(from:to:)` 锁定并单测）：
  - `finishing` 阶段主文件已保存，**禁止取消或暂停**（`DownloadStatus.finishing.isCancellable == false`），只允许转入 `done` 或 `failed`。
  - `done` 与 `cancelled` 为终态，不可直接回活跃态（重下需新建 `enqueue`）。
  - **重启恢复（`statusAfterAppRestart`）**：App 启动恢复时，`queued`/`running`/`merging`/`converting`/`burning`/`saving` 统一置为 `paused` 并保留 `work/<taskId>/`；`finishing` 若 `saved_uri` 非空则置 `done`，否则置 `paused`。
  - **临时目录清理（`preservesWorkDirectory`）**：`paused` 或下载阶段失败保留 `work/<taskId>/` 供断点续传；`done`、`cancelled` 或合并/保存阶段失败删除临时目录。

#### 关键协议（`CoreKit/Protocols.swift`）

- **`DownloadQueue`**：`tasks()`, `enqueue(media:optionIndex:flags:clipRange:pickedImageIndices:)`, `pause(taskID:reason:)`, `resume(taskID:bypassMeteredGuard:)`, `cancel(taskID:)`, `retry(taskID:)`, `remove(taskID:)`, `clearFinished()`, `recoverAfterLaunch()`, `pauseAll(reason:)`, `resumeHeldByNetwork()`, `events() -> AsyncStream<DownloadQueueEvent>`。
- **`ProgressStore`（二级非主线程存储 + 三级 4 Hz 刷新）**：
  - `update(_:)`, `updateBatch(_:)`, `snapshot()`, `consumeDirtySnapshot()`, `remove(taskID:)`。
  - 统一键空间：视频任务用 `video:<taskID>`，网盘/TG 任务用 `pan:<taskID>`。主线程 `TasksViewModel` 仅在 `activeCount > 0` 时以 250 ms（4 Hz）周期调用 `consumeDirtySnapshot()` 并定向更新单行 `@Observable TaskRowModel`。
- **`BackgroundTransfer`（三层后台下载）**：
  - Tier 1（iOS 26+）：`beginContinuedProcessing(taskID:title:)`, `updateContinuedProgress(...)`, `endContinuedProcessing(...)`；过期回调自动降级 Tier 2。
  - Tier 2（URLSession 后台会话）：`prepareHandoff(taskID:)` → `handleBackgroundSessionEvents(identifier:completionHandler:)` → `reconcilePendingChunks(forTaskID:)`。
  - Tier 3（兜底）：`beginBackgroundTask` 限时内暂停并发送本地通知。
- **`NetGuard`**：`policy`（`ask` / `allow` / `wifiOnly`）、`isBlocked`、`currentState()`、`setPolicy(_:)`、`stateStream()`。

---

### 15.3 存储（GRDB Schema 与文件位置）

#### 沙盒目录布局（`CoreKit.StoragePaths`）

> 注意：`android_bridge.init(files_dir, cache_dir, crypto)` 保持原样不改，其内部设 `APPDATA = files_dir`（使 `app/config.DATA = <files_dir>/VideoDownloader`），并在 `files_dir` 下建 `history.db` 与 `cookies/`。iOS 统一传入 `files_dir = Application Support`，由此确定下列唯一路径：

| 路径 | 归属与用途 | 备份策略 |
| --- | --- | --- |
| `Application Support/VideoDownloader/` | Python `app/config.DATA`：`config.json`、`bilibili.bin`、`core_update/`、`gdrive/`、`logs/` | 默认 |
| `Application Support/history.db` | Python `app/history.py` SQLite（Schema v9：`downloads`/`sections`/`parses`/`pan_batches`） | 默认 |
| `Application Support/cookies/*.bin` | AES-256-GCM 加密网站 Cookie（`VDS1` 头） | 默认 |
| `Application Support/pan/` | Go 引擎数据目录（`accounts.dat`、`telegram.dat`、任务状态） | 默认 |
| `Application Support/ios.sqlite` | Swift GRDB 数据库（WAL 模式：`downloads`、`bg_chunks`） | 不备份 |
| `Application Support/work/<taskId>/` | 下载临时文件（`.part`、`.part.vdstate`、`bg/`、合并中间件） | `isExcludedFromBackup = true` |
| `Documents/链接解析下载器/{网盘,视频,字幕,弹幕,评论,封面}/` | 「文件」App 可见目录（`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`） | 用户可见 |
| `Caches/tmp/` | Python `TMPDIR` + Nuke 磁盘缩略图缓存 | 系统可清理 |
| Keychain（`service = io.github.klaragraff.linkdownloader`） | `crypto.aes256.key`、`pan.engine.key`、`telegram.api.creds`（访问级别 `AfterFirstUnlockThisDeviceOnly`） | 设备本地 |

#### GRDB `ios.sqlite` Schema v1（对应 `CoreKit.DownloadStore`）

```sql
CREATE TABLE downloads (
    id TEXT PRIMARY KEY NOT NULL,
    media_key TEXT NOT NULL,
    source_url TEXT NOT NULL,
    title TEXT NOT NULL,
    platform TEXT NOT NULL,
    option_index INTEGER NOT NULL,
    option_label TEXT NOT NULL,
    saved_tag TEXT,
    flags_json TEXT NOT NULL,
    clip_start REAL,
    clip_end REAL,
    pick_indices_json TEXT,
    status TEXT NOT NULL,
    held_by_net INTEGER NOT NULL DEFAULT 0,
    exempt_net INTEGER NOT NULL DEFAULT 0,
    work_dir TEXT NOT NULL,
    downloaded_bytes INTEGER NOT NULL DEFAULT 0,
    total_bytes INTEGER,
    saved_uri TEXT,
    saved_where TEXT,
    note TEXT,
    error_message TEXT,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX idx_downloads_status_created ON downloads(status, created_at DESC);

CREATE TABLE bg_chunks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id TEXT NOT NULL REFERENCES downloads(id) ON DELETE CASCADE,
    stream_index INTEGER NOT NULL,
    part_path TEXT NOT NULL,
    start_offset INTEGER NOT NULL,
    end_offset INTEGER NOT NULL,
    state TEXT NOT NULL,         -- pending | downloading | completed | reconciled | failed
    local_file TEXT,
    session_task_id INTEGER,
    retry_count INTEGER NOT NULL DEFAULT 0,
    updated_at REAL NOT NULL
);
CREATE INDEX idx_bg_chunks_task_state ON bg_chunks(task_id, state);
```

- **偏好设置分工**：任务与后台块记账走 `ios.sqlite`（`DownloadStore`）；轻量界面与下载选项（`AppPreferences`）走 `PreferencesStore`（`UserDefaults` 持久化并同步至 `PythonRuntime.applyPreferences` 与 `NetGuard.setPolicy`）。

---

### 15.4 Library（媒体保存与历史/分区）

- **`MediaSaver`（Swift 原生落盘）**：
  - `safeFilename(_:maxLength:)`：清洗 `/:\?*"<>|` 与换行，对齐安卓 `Storage.safeName`。
  - `saveVideo(fileURL:suggestedFilename:destination:)`：检查 `AVAsset.isPlayable`；可播且策略含相册时以 `PHPhotoLibrary` `.addOnly` 写入返回 `photos://<localIdentifier>`，不可播编码（如老机型 AV1）自动降级存入 `Documents/链接解析下载器/视频/` 返回 `file://...`。
  - `saveGallery(files:livePhotoPairs:albumTitle:)`：普通图片写相册，实况配对委派 `MediaKit.LivePhotoWriter`。
  - `saveExtra(fileURL:category:filename:)`：字幕 / 弹幕 XML / 评论 / 封面写入 `Documents/链接解析下载器/<分类>/`。
  - `resolveAsset(savedURI:)`：解析 `photos://` → `PHAsset`、`file://` → 本地 `URL` 或 `.missing`。
- **`Library`（桥接 Python `history.db`）**：
  - 下载记录：`recentDownloads(limit:)`, `searchHistory(query:sectionID:)`, `recordDownload(...)`, `historyDetails(id:mediaInfoJSON:locationLabel:)`, `renameHistory`, `moveHistory`, `deleteHistory`, `clearHistory`。
  - 解析记录：`addParseRecord`, `listParseRecords`, `parseCounts`, `renameParseRecord`, `moveParseRecord`, `deleteParseRecord`, `clearParseRecords`。
  - 分区管理：`sections`, `createSection`, `updateSection`, `setSectionHidden`, `deleteSection`（内置分区禁止删除，只允许隐藏）。

---

### 15.5 PanEngine（Swift ↔ `Pan.xcframework` JSON-RPC）

- **Go 导出接口**（`ios/PanBridge/mobile.go` + `ios/PanBridge/remux/remux.go`）：
  - `panmobile.Start(dataDir, downloadDir, appVersion, keyHex string, h LineHandler) error`
  - `panmobile.Send(line string) error`
  - `panmobile.Stop()`
  - `remux.RemuxTS(inputPath, outputPath string) error`
- **Swift 契约（`PanKit`）**：
  - `PanBinaryTransport`：低层传输协议（`GomobilePanTransport` 条件编译 `#if canImport(Pan)` 实现，单测使用 `FakePanBinaryTransport`）。
  - `PanProvider` 原始值与 Go 引擎 100% 一致：`baidu`、`quark`、`pan123`（`.cloud123`）、`mega`、`pikpak`、`direct`、`torrent`、`telegram`。
  - `PanTaskStatus` 与 Go `queue.Status` 一致：`queued`、`running`、`paused`、`completed`、`failed`。
  - `PanEngine` 完整覆盖 `pan/cmd/pan-engine/main.go` 全部方法组：生命周期（`start`/`stop`/`ping`/`events`/`cancelRequest`）、链接识别与分享浏览（`detect`/`detectAll`/`openShare`/`listDir`/`listTree`/`addShareTasks`/`closeShare`/`downloadNote`/`stageNote`）、账号与验证码（`accounts`/`startQRLogin`/`pollQRLogin`/`loginWithToken`/`refreshAccount`/`logout`/`pendingCaptchas`/`submitCaptcha`/`cancelCaptcha`/`refreshCaptcha`）、任务队列与设置（`listTasks`/`pause*`/`resume*`/`removeMany`/`clearCompleted`/`retryFailed`/`getSettings`/`saveSettings`）、Telegram 全部 `tg*` 方法。
  - `PanEngineEvent` 覆盖全部 8 种推送事件：`ready`、`tasksUpdated`、`progress`、`addProgress`、`listProgress`、`tgScanProgress`、`captchaAsked`、`fatal`；`OnLine` 在 Go 线程收到后立即抛入 `PanKit` 串行队列解码，事件合并后按 ≤ 4 Hz 推给 `ProgressStore` / UI。

---

### 15.6 MediaKit（Muxer 与媒体处理服务）

- **`Muxer`**：
  - `merge(_ request: MuxRequest, onProgress:)`：`AVAssetReader` + `AVAssetWriter` 直通（`outputSettings: nil`），视频轨与音频轨必须在两条独立 `.utility` 串行队列通过 `requestMediaDataWhenReady` 并行喂送，防止交错死锁；按写入时间戳汇报进度并支持 `Task` 取消；保留 HDR / 杜比视界 `dvcC`（若系统丢弃 `dvcC`，在 MP4 box 层补回）。
  - `remuxFragmentedMP4(inputURL:outputURL:onProgress:)`：将 fMP4 直通封装为标准 MP4。
  - `inspectMedia(at:) -> MediaFileInfo`：读取分辨率、帧率、音视频 FourCC、码率、时长、`isHDR`、`hasDolbyVisionDVCC`、`isPlayable` 供历史详情与播放降级判定。
  - `isMPEGTS(at:) -> Bool`：校验偏移 0 / 188 / 376 处的 `0x47` 同步字节。
- **`TSRemuxer`**：`remuxTS(inputURL:outputURL:)`，由 `Pan.xcframework` 的 `remux.RemuxTS`（Go `mediacommon`）实现；超过 4 GB 的 TS 写 fMP4 后交给 `Muxer.remuxFragmentedMP4`。
- **`MediaCaps`**：`container(for:width:height:fps:isHDR:) -> String?` 与 `isHardwareDecodeSupported(for:)`；通过 VideoToolbox 查询硬件解码，VP9 固定返回 `nil` / `false`。
- **`GifMaker`**：`makeGIF` / `makeGIFDetailed`（`AVAssetImageGenerator` + `ImageIO`，按先减色、再降帧、最后缩分辨率的规则压至 `maxBytes`，默认 1 MB）。
- **`LivePhotoWriter`**：`saveLivePhoto(_:) -> String`，写入配对 `com.apple.quicktime.content.identifier` 元数据并通过 `PHAssetCreationRequest` 保存为系统实况照片，返回 `photos://<localIdentifier>`。
- **`ClipReader`**：支持本地分片裁剪（`exportClip`）与远程按需读取裁剪（`exportRemoteClip`，通过自定义 scheme `AVAssetResourceLoaderDelegate` 回调 `ClipByteSource` 即 Python `clip_read`）。
- **`DanmakuComposer`（M12 可选）**：`render` / `renderWithLayout`（`AVMutableVideoComposition` + CoreImage/Metal 前台硬件编码）。

---

### 15.7 各页面 ViewModel 契约（`ios/LinkDownloader/Features/*`）

所有 ViewModel 均为 `@Observable @MainActor final class`，仅注入协议类型（严禁直接引用具体实现或 C/Go 底层），确保任意页面均可使用 Stub 独立编译、预览与单测：

| 页面 | ViewModel 文件 | 消费的服务协议 | 核心状态与动作 |
| --- | --- | --- | --- |
| 首页 | `Features/Home/HomeViewModel.swift` | `ParseService`, `DownloadQueue`, `PanEngine` | `inputText`, `cards: [HomeResultCard]`, `activeEpisodeSheet`；`classifyInput`, `submitVideoURLs`, `retryCard`, `removeCard`, `selectOption`, `updatePickedImages`, `enqueueCard`, `openEpisodeSheet`, `switchEpisodeSource` |
| 下载 | `Features/Tasks/TasksViewModel.swift` | `DownloadQueue`, `ProgressStore`, `PanEngine`, `NetGuard` | `filter`, `rows: [TaskRowModel]`（每行独立 `@Observable`）, `totalSpeedBytesPerSecond`, `isMeteredPromptPresented`；`reload`, `startProgressTicker`（4 Hz）, `applyDirtyProgress`, `pause`/`resume`/`cancel`/`retry`/`remove`, `clearFinished`, `allowCellularAndResumeAll` |
| 历史与分区 | `Features/Library/LibraryViewModel.swift` | `Library`, `MediaSaver`, `Muxer` | `mode`, `selectedSectionID`, `searchQuery`, `historyItems`, `parseRecords`, `sections`, `selectedDetailRows`；`reload`, `loadDetails`, `resolveOpenAsset`, `renameHistory`, `moveHistory`, `deleteHistory`, `createSection`, `deleteSection` |
| 网盘 | `Features/Pan/PanViewModel.swift` | `PanEngine`, `Library` | `shares: [PanShareSessionModel]`, `accounts`, `activeQRLogin`, `activeCaptcha`；`refreshAccounts`, `openShare`, `submitPassword`, `enqueueSelected`, `closeShare`, `startQRLogin`, `pollQRLogin`, `submitCaptcha` |
| Telegram | `Features/Telegram/TelegramViewModel.swift` | `PanEngine` | `status`, `loginState`, `dialogs`, `activeChannel`, `selectedKind`, `itemsByKind`, `selectedItemIDs`, `filterText`；`refreshStatus`, `saveAPICredentials`, `startQRLogin`, `sendPhoneCode`, `submitCode`, `submitPassword`, `logout`, `loadDialogs`, `openChannel`, `scan`, `enqueueSelected` |
| 登录与 Cookie | `Features/Login/LoginViewModel.swift` | `AuthService` | `biliAccount`, `biliQRImageURL`, `biliQRPollStatus`, `cookieSites`, `loginCheckResults`, `activeWebLoginSite`；`reload`, `startBiliQR`, `pollBiliQR`, `saveBiliWebCookies`, `logoutBili`, `importCookiesFile`, `saveSiteCookies`, `clearCookies`, `checkAllLogins`, `testLogin` |
| 设置 | `Features/Settings/SettingsViewModel.swift` | `PythonRuntime`, `CoreUpdateService`, `NetGuard`, `PreferencesStore` | `preferences`, `diagnostics`, `coreInfo`, `latestCoreCheck`, `coreUpdateProgress`, `latestAppRelease`；`load`, `savePreferences`, `runRuntimeSelfCheck`, `checkLatestCore`, `installCoreUpdate`, `resetCoreOverride`, `checkAppUpdate` |
| 扫码 | `Features/QR/QRScannerViewModel.swift` | `ParseService` | `isCameraAvailable`, `lastDetectedPayload`, `extractedLinks`；`handleDetectedPayload` |
| 帮助 | `Features/Help/HelpViewModel.swift` | `HelpService` | `guide`, `searchQuery`, `filteredFAQ`；`load` |

