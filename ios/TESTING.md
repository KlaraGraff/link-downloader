# iOS 版验收测试清单（TESTING）

> 对应 `ios/PLAN.md` §13 里程碑 M0–M13 与全局开发准则。
> 本机自动化构建与回归统一执行：`mac-ci-turn --build ios/Scripts/build_local.sh`。

## 1. 自动化回归（Simulator + Local Swift Packages）

| 项目 | 测试目标 | 核心验证点 | 命令 |
| --- | --- | --- | --- |
| App 装配与集成回归 | `LinkDownloaderTests/IntegrationTests` | `AppEnvironment.live()` 全真实服务装配、`AppRouter` 目标持久化、`AppDelegate` 后台会话事件转发、主线程 100 ms 看门狗 0 卡顿、真实 `Python.xcframework`（`diagnostics` / `extract_urls` / `help_json` / 结构化解析错误）、`DownloadQueue + GRDB + AVFoundationMuxer + NativeMediaSaver` 端到端合并落盘、后台分块拼回 `SHA-256` 一致性、`Pan.xcframework` `ping`/`listTasks`/`RemuxTS`（WO-04 合入后激活） | `ios/Scripts/build_local.sh` |
| UI ViewModel 与页面单测 | `LinkDownloaderTests/{LinkDownloaderTests,ViewModelContractTests,HomeAndTasksTests,LibraryPanTelegramTests,LoginSettingsQRHelpTests}` | 首页链接分流/多卡片/清晰度/选集/选图/剪片段/评论、下载页 4 Hz 单行局部刷新与流量保护、历史/分区/搜索/导出、网盘/TG 交互、登录/设置/扫码/帮助 | `ios/Scripts/build_local.sh` |
| 核心引擎包单测 | `CoreKitTests` | `EmbeddedPythonRuntime` 并发限流（解析 3 / 队列 1 / 下载 1–3）、AES-256-GCM `VDS1` 加密、`JSRunner`、GRDB 迁移与重启恢复、状态机转移、三层后台下载、`NetGuard`、`NativeMediaSaver` | `cd ios/Packages/CoreKit && xcodebuild test -scheme CoreKit ...` |
| 媒体管线包单测 | `MediaKitTests` | `AVFoundationMuxer` 直通合并（H.264/HEVC + AAC）、fMP4 转常规 MP4、`inspectMedia`、杜比视界 `dvcC` 保留、`VideoToolboxMediaCaps`（VP9 屏蔽）、`ImageIOGifMaker` ≤ 1 MB 压缩、`PhotosLivePhotoWriter` 元数据配对、`AVAssetClipReader` 本地与远程裁剪 | `cd ios/Packages/MediaKit && xcodebuild test -scheme MediaKit ...` |
| 网盘引擎包单测 | `PanKitTests` | JSON-RPC 报文编解码、请求取消/超时、4 Hz 事件合并、自动重连与全方法契约 | `cd ios/Packages/PanKit && xcodebuild test -scheme PanKit ...` |

---

## 2. 真机逐项验收用例表（M0–M13）

> 建议在装有 iOS 17+（以及一台 iOS 26+ 真机用于 Tier 1 后台下载验证）的 iPhone 上逐项勾检。界面类里程碑需配合 Instruments（**Hangs** 与 **Animation Hitches**）及与 Claude iOS App 并排录屏对比动效。

### M0 — 工程、侧载与冷启动

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M0-01 | 未签名 IPA 侧载安装 | 运行 `ios/Scripts/build_local.sh` 生成 `ios/Build/LinkDownloader-unsigned.ipa`，通过 AltStore / SideStore 安装到真机 | 安装与签名成功，桌面图标与显示名「链接解析下载器」正常，冷启动无闪退 | [ ] |
| M0-02 | 冷启动速度与零卡顿 | 杀掉 App 后冷启动，查看 Console `Startup` 日志与 Debug 主线程看门狗 | 冷启动到首屏渲染 `< 1 s`；主线程无 `> 100 ms` 卡顿告警；Python 初始化在后台进行，首屏先出 | [ ] |
| M0-03 | 深链接与状态恢复 | 切换到「下载」页后杀掉 App 重启；在 Safari 地址栏打开 `linkdl://parse?url=https%3A%2F%2Fwww.bilibili.com%2Fvideo%2FBV1GJ411x7h7` | 重启恢复上次停留页；深链接唤起 App 并跳回首页填入目标 URL | [ ] |

### M1 / M2 — Python 内核与首页解析工作流

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M1-01 | 内核自检 | 进入「设置 → 内核自检」，点击运行自检 | 显示 Python `3.13.x`、yt-dlp 版本、提取器数量（上千）与 `preload` 耗时；界面不卡顿 | [ ] |
| M1-02 | B站真实链接解析 | 首页粘贴 `https://www.bilibili.com/video/BV1GJ411x7h7` 并提交 | 成功弹出结果卡片，含封面（Nuke 缩略图）、标题、时长与清晰度列表（无 VP9/WebM 选项） | [ ] |
| M1-02a | 点封面播放 | 解析一个视频：下载前、下载中、下载后各点一次结果卡片的封面；再到「照片」或「文件」删掉它点一次 | 下载前和下载中只提示，不存封面；下载后直接在 App 内播放；删掉后提示文件不存在；卡片下方的「保存封面」按钮照常存封面 | [ ] |
| M2-01 | 多站点解析覆盖 | 依次解析 10 个不同站点链接（B站、YouTube、抖音、快手、X、小红书、微博、西瓜/头条等） | 均返回正常卡片或清晰的 `explain.py` 错误指引卡片（带对应「登录 / 检查更新 / 帮助 / 重试」按钮） | [ ] |
| M2-02 | 合集选集与多来源 | 解析 B站多 P 视频或合集，打开选集 sheet 切换来源并批量入队 | 支持来源切换、多选与一键批量加入下载队列 | [ ] |
| M2-03 | 连续解析流畅度 | 连续提交 20 个链接解析并滚动卡片列表，跑 Instruments `Animation Hitches` | 滚动与输入不掉帧，`Animation Hitches < 5 ms/s`，抽屉拖拽与弹窗动效和 Claude App 一致 | [ ] |

### M3 / M4 — 前台下载、无损合并、保存与媒体库

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M3-01 | 并发下载与 4 Hz 节流 | 同时开启 2 个下载任务（各 8 条连接），观察下载页 | 列表保持 60 fps；进度更新不超过 4 Hz，单行局部刷新不抖动；总速度显示准确 | [ ] |
| M3-02 | 杀 App 断点续传 | 下载到约 40% 时从多任务强杀 App，重新打开后在下载页点击「继续」 | 任务自动恢复为「已暂停」，继续后从断点 `.part` / `.vdstate` 接着下，无需重头下载 | [ ] |
| M4-01 | H.264 / H.265 直通合并 | 下载 B站 1080P（H.264 与 H.265 各一）及 YouTube 1080p（H.264 + AAC） | 合并无重编码、速度快；保存到「照片」App 后音画同步可正常播放 | [ ] |
| M4-02 | 大文件合并零卡顿 | 合并约 1 GB 的音视频分离任务期间切换页面与滚动列表 | 合并在 `.utility` 后台队列完成，主线程无卡顿 | [ ] |
| M4-03 | 杜比视界与 HDR | 下载杜比视界样片并在历史页点击「详细信息」 | `dvcC` 元数据保留，系统照片可按 HDR / 杜比视界播放 | [ ] |
| M4-04 | 历史、分区与侧边栏联动 | 在侧边栏和历史页新建/编辑/隐藏/删除分区，移动历史项，点击侧边栏「最近下载」 | 侧边栏分区实时同步；点击最近下载直接播放或定位历史；搜索、重命名、导出到「文件」正常 | [ ] |

### M5 / M6 — HLS 转封装与 YouTube JS 验证

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M5-01 | HLS TS → MP4（需 WO-04） | 下载一个真实 HLS（MPEG-TS）视频链接 | `RemuxTS` 无损转封装为 MP4，存入「照片」App 可播，音画时长一致 | [ ] |
| M6-01 | YouTube JS 验证耗时 | 导入 YouTube Cookie 后连续解析两个 YouTube 视频，查看日志 JS 耗时 | 首次无 JIT 求解成功拿到完整清晰度；同一播放器版本第二次解析 `< 2 s` | [ ] |

### M7 — 三层后台下载与流量保护

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M7-01 | 锁屏 10 分钟后台下载 | 开始下载约 1 GB 的 B站直链视频，切到后台并锁屏 10 分钟后解锁回到 App | 进度显著前进（iOS 26 走 Tier 1 `BGContinuedProcessingTask` 或退到 Tier 2 URLSession 后台分块）；回前台自动拼回并合并 | [ ] |
| M7-02 | 断网恢复 | 下载中途开关飞行模式 | 断网不崩溃，恢复网络后自动续传完成 | [ ] |
| M7-03 | 流量保护弹窗 | 流量保护设为「询问」，下载中途关闭 Wi-Fi 切到蜂窝移动网络 | 视频和网盘任务自动暂停并弹原生确认框（「继续用流量下载 / 等连上 Wi-Fi」） | [ ] |
| M7-04 | 后台拼回完整性 | 对比后台分块拼回的文件与前台完整下载的文件 | 文件 `SHA-256` 完全一致（自动化回归已在 `IntegrationTests` 强制验证） | [ ] |

### M8 — 登录、Cookie 与钥匙串加密

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M8-01 | B站扫码 / 网页登录 | 通过电视端二维码或内嵌网页登录 B站，重启 App | 账号与大会员状态持久保留；可解析大会员高清晰度 | [ ] |
| M8-02 | 网站登录与 `VDS1` 加密 | 通过网页登录或 `fileImporter` 导入 `cookies.txt`，检查沙盒 `Application Support/cookies/*.bin` | 文件以 `VDS1` 魔数开头（AES-256-GCM 密钥存钥匙串）；「检查全部登录」有效；登出后文件删除 | [ ] |

### M9 / M10 — 网盘、Telegram 与磁力（需 WO-04）

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M9-01 | 网盘分享与下载 | 扫码登录百度/夸克网盘，打开分享链接输入提取码、多选文件加入下载页 | 文件下载到「文件 → 链接解析下载器 → 网盘」，校验通过；重启 App 后任务表恢复 | [ ] |
| M9-02 | 验证码弹窗 | 触发网盘验证码场景 | 弹出 `PanCaptchaSheet` 展示验证码图片，提交/刷新/取消均正常 | [ ] |
| M10-01 | Telegram 频道下载 | 填写自定义 `api_id`/`api_hash` 并扫码登录，扫描公开频道并下载文件 | 分类筛选、扫描进度/停止、批量下载均正常，进入统一任务页 | [ ] |
| M10-02 | 合法磁力前台下载 | 提交合法公开磁力（如开源 Linux 镜像种子）并在前台完成下载 | 前台正常下载保存；切后台自动暂停、回前台恢复 | [ ] |

### 播放器画中画（默认关闭，只能在真机验）

`Info.plist` 还没有声明后台音频，正式包里画中画用不了。只在一次性的工作目录里做测试包，不要提交这处改动，也不要上传 TestFlight：

```bash
plutil -insert UIBackgroundModes.0 -string audio ios/LinkDownloader/Resources/Info.plist
```

用 Xcode 装到 iPhone，在 Scheme → Run → Arguments 里加 `-LD_GLASS_PIP YES`。从桌面图标打开时不带这个参数，画中画仍是关的，可以用来对比。

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| PIP-01 | 画面层 | 打开视频，横竖屏各转一次，拖动进度 | 画面正常，没有黑屏、重影或错位 | [ ] |
| PIP-02 | 进出小窗 | 点「…」→「画中画」，再从小窗返回；另试一次直接上滑回桌面 | 两种方式都能进小窗；返回后画面、控件和弹幕恢复 | [ ] |
| PIP-03 | 关闭 | 小窗播放时关闭小窗；另试一次回到 App 关闭播放器 | 都停止播放，没有残留声音 | [ ] |
| PIP-04 | 静音开关与锁屏 | 静音模式下播放；播放时和小窗时各锁屏一次 | 静音模式下有声音；记录锁屏后是否继续播放 | [ ] |
| PIP-05 | 其他声音 | 先放音乐再开视频；播放时来电并挂断 | 音乐停下；来电时暂停，记录挂断后能否继续 | [ ] |
| PIP-06 | AirPlay | 从控制中心投到电视；带参数和不带参数各一次 | 记录画面、声音和切到后台后的表现 | [ ] |
| PIP-07 | 保存进度 | 小窗播放 1 分钟以上，在多任务界面划掉 App，再打开同一个视频 | 从划掉前约 5 秒内的位置继续（再往前退 2 秒） | [ ] |

### M11 / M12 / M13 — 特色工具、弹幕与发布更新

| 编号 | 场景 | 操作步骤 | 预期结果 | 结果 |
| --- | --- | --- | --- | --- |
| M11-01 | 只下一段（Clip） | 解析长视频，打开「只下一段」选择 15 秒区间下载 | 按需拉取片段并直通裁剪，输出视频时长准确、可播放 | [ ] |
| M11-02 | X 动图 → GIF | 下载 X 动图并选择 GIF 导出 | `ImageIOGifMaker` 输出动图且大小 `≤ 1 MB` | [ ] |
| M11-03 | 抖音实况照片 | 解析含实况图的抖音图文并下载 | 存入系统「照片」后显示「实况」角标，长按可播放动态画面 | [ ] |
| M11-04 | 封面、评论与扫码 | 保存封面、抓取导出评论（HTML/CSV）、使用相机扫码与相册识码 | 封面/评论落盘至「文件」对应目录；扫码后自动填回首页链接 | [ ] |
| M11-05 | 内核在线更新与设置 | 切换稳定/预览通道检查更新、编辑昵称与头像（`PhotosPicker`）、切换深色/OLED 纯黑、查阅帮助页 | 全部生效且重启持久化；帮助页搜索流畅 | [ ] |
| M12-01 | 【可选】弹幕烧录 | 若合入 WO-09，前台为 B站 1080P60 视频生成弹幕版 | 前台硬件编码速度 `≥ 1x`，弹幕排版与同步准确 | [ ] |
| M13-01 | AltStore / SideStore 源更新 | 在 AltStore / SideStore 中添加 `ios/altstore-source.json` 源地址 | 正确识别应用信息、权限说明与版本记录；发布新版本后收到更新提示 | [ ] |
| M13-02 | 开源许可与非官方声明 | 打开「设置 → 开源许可与声明」 | 清晰展示 GPL-3.0 声明、原作者署名、非官方说明及全部第三方开源组件许可 | [ ] |
