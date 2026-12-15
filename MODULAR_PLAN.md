# Apple 版（macOS + iOS）模块化与上游同步方案（MODULAR_PLAN）

> 2026-12-15 起草。基准基线：`upstream/main` = `55027f1`（`v2.8.1`）、`origin/apple` = `871d6dd`（`v2.8.1-mac.2`）、`origin/ios` = `0421004`（合并基 `93e6d7b`）。
> 适用仓库：`KlaraGraff/link-downloader`（GPL-3.0，fork 自 `MoyerZhang-Claude/link-downloader`）。

## 核查结论速览

| 指标 | 现状（实测） | 目标态（仅移出 `a` 类 / 零上游 PR 依赖） | 理想态（`b` 类轻 Hook PR 合入上游） | 终极态（若未来 Mac 转原生 SwiftUI） |
| --- | --- | --- | --- | --- |
| 修改的上游文件数（双端并集） | **37**（`apple` 35 / `ios` 全量 31，纯 iOS 增量 3） | **17**（其中 iOS 仅 2 个 Go 文件共 3 行） | **4**（`README.md` + 3 个 PySide6 Mac UI 文件） | **1**（仅 `README.md` 非官方声明） |
| 改动上游代码行数（并集约计） | `+585 / -137`（不含 `ios/` 新增 5.3 万行） | 约 `+130 / -35` | 约 `+95 / -18` | `+5 / -0`（代码改动 **0 行**） |
| 每次上游常规小/中版跟进耗时 | **4–6 小时 / 版**（双分支分裂 + 8–15 文件冲突） | **0.5–1.5 小时 / 版**（自动合并 + 测试 + 报告） | **0.25–0.75 小时 / 版** | **≤ 0.25 小时 / 版** |
| 每次上游大功能版合并同步耗时 | **4–6 小时**（另加 iOS 新功能 UI 8–14 小时） | **1.5–2.5 小时**（另加 iOS 新功能 UI） | **0.5–1 小时**（另加 iOS 新功能 UI） | **≤ 0.5 小时**（另加双端新功能 UI） |
| 一次性迁移预估工时 | — | **17–23.5 小时**（Step 0–5，不依赖上游） | **+2–3 小时**（Step 6 分批提轻量 PR） | 独立产品立项（另计 2–3 周） |

**对建议方向的现实校验（哪里采纳、哪里劝退）**：
- **劝退 `git subtree` / 固定子目录存放上游**：将 `app/`、`pan/`、`tools/` 迁入 `vendor/upstream/` 会破坏 Python 顶层包路径、上游单测、`build.spec` 与直连上游提 PR 的能力，且 PySide6 Mac v1 仍须携带本地补丁，`git apply` 反而比原生三路合并更脆弱。**推荐「单分支薄 Fork + 目录隔离 + 上游只读边界门禁脚本」**，用自动化门禁实现「冻结上游区」的同等效果而无路径重写代价。
- **提醒上游 PR 边界**：`使用文档/开发说明.md`（§平台支持说明）明确写明原作者无 Apple 设备与精力、不合并平台支持 PR；即使作者支持 Apple 衍生版，也**只能提平台无关、零维护成本的极小 PR**（`.exe` 后缀、R2 fork 保护、Go `ios` 3 行、通用后端钩子），并且方案必须做到**即使上游 0 PR 合入也能独立落地**。
- **合并 `apple` 与 `ios` 为单一主干分支**：现状 `origin/ios` 已落后 `origin/apple` 6 个提交（缺少 `mac.2`、`certifi` SSL 修复、非阻塞 `stay_awake` 等），继续双分支只会让每次上游同步翻倍。

---

## 1. 现状盘点（Git 实测）

### 1.1 分支拓扑与总体计数

通过 `git merge-base`、`git diff --name-status` 与 `--numstat` 实测：
- `upstream/main`（`55027f1`，`v2.8.1`）为共同祖先；`look/main`（`50ba717`，`v2.8.1-mac.1`）在其上加 1 个大提交完成 macOS 移植。
- `origin/apple`（`871d6dd`）= `upstream/main` + 9 个提交；`origin/ios`（`0421004`）自 `origin/apple` 历史点 `93e6d7b` 分叉，继承了基础 Mac 移植后增加 27 个 iOS 提交，但缺少 `93e6d7b..origin/apple` 的 6 个较新 macOS 提交。
- **上游高频冲突实测**：上游迭代极快（`v2.6.0` 到 `v2.8.1` 仅 2 周发 4 版）。在这 2 周的 `v2.6.0..v2.8.1` 中，我们修改的 **37 个上游文件有 27 个（73%）被上游同时修改**；仅 `v2.8.0..v2.8.1` 一个小补丁版就有 **13 个** 文件重叠。

| 对比范围 | 修改上游文件 (`M`) | 改动行 (`+ / -`) | 新增文件 (`A`) | 新增行 | 分类统计 `(a) 可移出 / (b) 轻 Hook PR / (c) 本地补丁` |
| --- | ---: | ---: | ---: | ---: | --- |
| `upstream/main...origin/apple` | **35** | `+582 / -136` | **13** | `+1,078` | **20 / 11 / 4** |
| `upstream/main...origin/ios`（全量） | **31** | `+354 / -100` | **211**（`ios/` 200 + 其余 11） | `+54,453` | **15 / 12 / 4** |
| `93e6d7b...origin/ios`（纯 iOS 增量） | **3** | `+14 / -1` | **201**（`ios/` 200 + iOS 文档 1） | `+53,491` | **1 / 2 / 0**（业务代码仅 2 文件 `+3/-1`） |
| **双分支并集（`apple ∪ ios`）** | **37** | 约 `+585 / -137` | **214**（macOS 13 + iOS 201） | `+54,569` | **20 / 13 / 4** |

### 1.2 全部 37 个修改上游文件逐项分类

分类定义：
- **(a) 可移出至 Apple 层**：借助独立入口、环境变量、已有 `set_backend`、公开符号适配或 `ios/.gitignore`，上游文件恢复 **0 修改**。
- **(b) 可化为轻量 Hook / 跨平台小补丁并提 PR**：平台中性、无 Apple 专属依赖、上游低维护成本（若上游拒收则降级为极薄本地补丁）。
- **(c) 须保留为本地补丁**：fork 声明或 PySide6 Mac 桌面深度 UI 耦合，上游不会合入（PySide6 UI 项在未来若转原生 SwiftUI 时可归零）。

| # | 上游文件路径 | `apple` 行数 | `ios` 行数（纯增量） | 修改原因 | 分类 | 迁移 / 收敛做法 |
| --- | --- | --- | --- | --- | :-: | --- |
| 1 | `.gitignore` | `+1/-0` | `+12/-0` (`+11/-0`) | 忽略 `/pan/bin/` 与 iOS XcodeGen/Build 产物 | **(a)** | iOS 规则移入 `ios/.gitignore`；macOS `pan-engine` 改输出至 `/build/pan-engine`（上游已忽略 `/build/`） |
| 2 | `android/app/build.gradle.kts` | `+1/-1` | `+1/-1` (`—`) | 因共享 `app/` 引用 `osutil.py` 被迫加进安卓同步清单 | **(a)** | 去掉上游对 `osutil.py` 的依赖后自动归零 |
| 3 | `app/__init__.py` | `+4/-0` | `—` | 加 `MAC_RELEASE` 与 `DISPLAY_VERSION` | **(a)** | 迁至 `apple/version.json` 与 `apple/macos/version.py` |
| 4 | `app/app_update.py` | `+46/-11` | `—` | 改 `REPO` 为 fork、加 `macos` DMG 正则与 `-mac.N` 版本比较 | **(a)** | 迁至 `apple/shared/app_update_apple.py`，启动层包装 `app_update.check`（保留上游不动） |
| 5 | `app/bili_dialog.py` | `+2/-1` | `+2/-1` (`—`) | 1 处提示文本套 `wording()` | **(a)** | 交由 macOS 启动层 Qt `QEvent.Polish` 文案过滤器统一幂等替换 |
| 6 | `app/bilibili.py` | `+2/-1` | `+2/-1` (`—`) | `APPDATA` 换 `data_base()` | **(a)** | `apple/macos/main_mac.py` 导入 `app` 前设置 `os.environ.setdefault('APPDATA', '~/Library/Application Support')` |
| 7 | `app/comment_ui.py` | `+4/-4` | `+4/-4` (`—`) | 3 处 `os.startfile` 换 `osutil.open_path` | **(a)** | 启动层注入 `os.startfile = mac_open_path` polyfill |
| 8 | `app/fastdl.py` | `+1/-1` | `+1/-1` (`—`) | 仅改 1 处注释加「macOS」，代码 `sys.platform != 'win32'` 原生兼容 | **(a)** | 直接还原，零代码影响 |
| 9 | `app/gdrive.py` | `+4/-0` | `+4/-0` (`—`) | `to_recycle_bin()` 分流到 `mac.trash` | **(a)** | 启动层覆写公开函数 `gdrive.to_recycle_bin = mac.trash`（上游单测本身也采用此方式） |
| 10 | `app/help_guide.py` | `+10/-1` | `+10/-1` (`—`) | 增 1 条 Mac Gatekeeper FAQ 与 `wording()` | **(a)** | 启动层包装 `help_guide.items` / `_text` 注入 Mac FAQ 并替换文案 |
| 11 | `app/hotkey.py` | `+12/-1` | `+12/-1` (`—`) | `parse` / `GlobalHotkey` 分流到 Carbon `mac.HotKey` | **(a)** | 启动层在导入 `gui` 前绑定 `hotkey.parse` 与 `hotkey.GlobalHotkey` |
| 12 | `app/logsafe.py` | `+3/-0` | `+3/-0` (`—`) | 增 `/Users/<user>` 路径脱敏正则 | **(a)** | 启动层包装 `logsafe.redact`（亦可选作为 3 行隐私保护 PR 提上游） |
| 13 | `app/pan_ui.py` | `+8/-9` | `+8/-9` (`—`) | `reveal()`、3 处 `os.startfile`、1 处 `wording()` | **(a)** | `os.startfile` polyfill + 启动层替换 `pan_ui.reveal` + Qt 文案过滤器 |
| 14 | `app/proc_job.py` | `+37/-4` | `+34/-1` (`—`) | `install()`（watchdog + nice）与 `stay_awake(active)` | **(a)** | 适配器替换 `install` 及**无参** `stay_awake()`（非阻塞 `caffeinate` + 35s 空闲自动释放定时器，连带消除 `gui.py` 状态字段改动） |
| 15 | `app/secure_store.py` | `+5/-0` | `+5/-0` (`—`) | 导入时自动装 macOS 钥匙串加解密后端 | **(a)** | 上游**已提供** `secure_store.set_backend(protect, unprotect)`，启动层直接调用 |
| 16 | `app/single_instance.py` | `+9/-0` | `+9/-0` (`—`) | 分流到 `mac.InstanceLock` | **(a)** | `SingleInstance` 仅在入口构造后传入 `gui.run(instance)`，`main_mac.py` 直接传入 `MacSingleInstance()` |
| 17 | `app/tg_ui.py` | `+3/-2` | `+3/-2` (`—`) | 1 处提示文本套 `wording()` | **(a)** | 交由 Qt `QEvent.Polish` 文案过滤器统一替换 |
| 18 | `app/update_ui.py` | `+3/-3` | `—` | 3 处 `APP_VERSION` 换 `DISPLAY_VERSION` | **(a)** | 启动层设 `update_ui.APP_VERSION = DISPLAY_VERSION`（`clean_downloads` 在非 Windows 安装版自动跳过） |
| 19 | `main.py` | `+5/-0` | `—` | 启动前调用 `mac.ensure_ssl_certs()` | **(a)** | macOS 改用独立入口 `apple/macos/main_mac.py` |
| 20 | `tools/test_app_update.py` | `+143/-0` | `—` | 新增 `MacUpdate` 单元测试类 | **(a)** | 完整迁至 `apple/macos/tests/test_mac_update.py` |
| 21 | `.github/workflows/r2-release.yml` | `+2/-1` | `+2/-1` (`—`) | 限制仅原仓触发 R2 上传，避免 fork 发版报错 | **(b)** | 提 1 行通用 fork 保护 PR（惠及全部 GPL fork） |
| 22 | `app/config.py` | `+5/-3` | `+5/-3` (`—`) | `data_base()` + `ffmpeg.exe` 后缀 | **(b)** | `APPDATA` 由入口解决；仅提 1 行 `ffmpeg` 跨平台后缀 PR |
| 23 | `app/core.py` | `+8/-7` | `+8/-7` (`—`) | 4 处 `.exe` 后缀 + 2 处 `os.name != 'nt'` 桌面浏览器判断 | **(b)** | 提跨平台后缀 + 轻量桌面能力判断 PR |
| 24 | `app/danmaku.py` | `+9/-3` | `+9/-3` (`—`) | 2 处 `ffprobe.exe` + 默认弹幕字体 `PingFang SC` | **(b)** | 提 `ffprobe` 后缀 + 模块级 `DEFAULT_FONT` 常量（适配层覆写） |
| 25 | `app/gif.py` | `+2/-1` | `+2/-1` (`—`) | 1 处 `ffprobe.exe` 后缀 | **(b)** | 提 1 行跨平台后缀 PR |
| 26 | `app/library_ui.py` | `+5/-4` | `+5/-4` (`—`) | 1 处 `os.startfile` + 2 处 `ffmpeg/ffprobe.exe` | **(b)** | `os.startfile` 由 polyfill 解决；仅提 2 行可执行后缀 PR |
| 27 | `app/pan.py` | `+9/-4` | `+9/-4` (`—`) | `OLD_PANDL_DIR`、`pan-engine.exe`、`PAN_ENGINE_KEY` 注入 | **(b)** | `APPDATA` 解决旧目录；提可执行后缀 + 可选 `extra_env` 回调钩子 PR |
| 28 | `app/runtime_update.py` | `+7/-5` | `+7/-5` (`—`) | `deno.exe` 后缀、`chmod 0755`、macOS 资产名与支持判定 | **(b)** | 提后缀 + `chmod` + 资产解析钩子 PR |
| 29 | `app/theme.py` | `+5/-3` | `+5/-3` (`—`) | `PingFang SC` / `Menlo` / `Helvetica Neue` 默认字体 | **(b)** | 提 `DEFAULT_SANS` / `MONO` 模块常量 PR（适配层覆写，不写死 macOS 判断） |
| 30 | `app/browser.py` | `+59/-7` | `+59/-7` (`—`) | macOS `/Applications` 扫描、`/bin/ps`、Quartz 窗口检测、`os.kill` | **(b)** | 抽约 10 行平台后端钩子 PR（`set_platform_backend` / `_kill_pid`），将 59 行 macOS 代码全部移出至 `apple/macos/adapters/browser.py` |
| 31 | `pan/internal/provider/telegram/telegram.go` | `—` | `+2/-0` (`+2/-0`) | `switch runtime.GOOS` 补 `case "ios": "iPhone", "iOS"` | **(b)** | 提 2 行 Go stdlib PR（原文件已有 `darwin`/`linux`/`android`） |
| 32 | `pan/internal/provider/torrent/torrent.go` | `—` | `+1/-1` (`+1/-1`) | `runtime.GOOS != "android" && runtime.GOOS != "ios"` 限制 BT 连接数 | **(b)** | 提 1 行移动端连接保护 PR |
| 33 | `tools/test_core_offline.py` | `+10/-8` | `—` | 8 处 `ffmpeg.exe` / `ffprobe.exe` 硬编码 | **(b)** | 提 `_EXE = '.exe' if os.name == 'nt' else ''` PR（顺带修好上游 `ubuntu-latest` CI 跳过测试问题） |
| 34 | `README.md` | `+5/-0` | `+2/-0` (`—`) | 顶部非官方 Apple 版声明与 GPL-3.0 署名 | **(c)** | 永久保留为 fork 置顶声明（6 行，绝不提上游） |
| 35 | `app/gui.py` | `+87/-32` | `+69/-27` (`—`) | 红绿灯侧边栏边距、全屏恢复、Dock 激活、`.app` 重启、`⌘Q` 退出防崩等 | **(c)** | 移出 `os.startfile`/`stay_awake`/`wording` 后瘦身至约 `+40/-10`；PySide6 Mac v1 期间保留本地补丁 |
| 36 | `app/titlebar.py` | `+35/-2` | `+35/-2` (`—`) | `ExpandedClientAreaHint`、红绿灯占位常量、Cocoa 隐标题、标题栏拖动 | **(c)** | PySide6 Mac v1 期间保留本地补丁（未来转原生 SwiftUI 归零） |
| 37 | `app/settings_dialog.py` | `+31/-17` | `+24/-10` (`—`) | 关于页非官方 Mac 说明、版本显示、字体过滤 | **(c)** | 移出 `os.startfile`/`wording`/`app_update` 后瘦身至约 `+15/-6`；PySide6 Mac v1 期间保留 |

### 1.3 新增文件清点（共 214 个，全部与上游零冲突）

| 分支来源 | 文件数 | 位置与内容 | 规划去向 |
| --- | ---: | --- | --- |
| `origin/apple`（macOS） | **13** | `app/mac.py`、`app/osutil.py`、`build_mac.spec`、`打包-mac.sh`、`requirements-mac.txt`、`mac_resources/{en,zh-Hans,zh-Hant}.lproj/InfoPlist.strings`、`scripts/{entitlements.plist,sign_and_notarize.sh}`、`tools/test_mac.py`、`使用文档/Mac版说明.md`、`.github/workflows/mac-build.yml` | 除 `.github/workflows/mac-build.yml` 与 `使用文档/Mac版说明.md` 外，其余 11 个文件整体收拢至 `apple/macos/` |
| `origin/ios`（纯 iOS） | **201** | `ios/` 下 200 个文件（SwiftUI App、`CoreKit`/`PanKit`/`MediaKit`、C/Python/Go 桥接、`Config/*.xcconfig`、`Scripts/*.sh`、`ShareExtension`、`Tests/`、文档）+ `使用文档/iOS版说明.md` | 保留 `ios/` 在根目录（与上游 `android/` 并列），避免无谓改动 200 个已全绿文件的路径 |

---

## 2. 目标结构

### 2.1 上游接入方式对比与选型

| 方案 | 原理 | 对本仓的真实表现 | 结论 |
| --- | --- | --- | --- |
| **A. `git subtree`** | 将上游拉进子目录（如 `vendor/upstream/`） | 破坏 `app/`、`pan/`、`tools/` 顶层导入与测试路径；向上游提 PR 须 `subtree split` 剥离路径；PySide6 Mac 仍有 4–17 个本地补丁，每 3–10 天同步一次会导致历史膨胀且无法 `git diff upstream/main...HEAD` 秒核偏差 | ❌ **不推荐** |
| **B. `git submodule` / 固定子目录 + `patches/*.patch`** | 上游作为只读指针，构建前 `git apply` 补丁 | 对「零改上游」的纯原生 App 很干净，但只要 PySide6 Mac 携带本地补丁，上游改 3 行上下文就会导致 `git apply` 整体失败，失去 Git 三路合并与 `rerere` 记忆优势；且违背 GitHub GPL fork 标准协作拓扑 | ❌ **暂不推荐**（仅在未来 Mac 也转原生 SwiftUI 实现 0 代码补丁后值得重估） |
| **C. 单分支薄 Fork + 目录隔离 + 上游边界门禁** | 根目录保留上游原位；`main` 镜像 `upstream/main`；单一 `apple` 分支承接双端；门禁脚本强制拦截未登记的上游改动 | `git merge --no-ff upstream/main` + `rerere` 冲突处理最稳；`git diff upstream/main...HEAD` 实时核对偏差；上游单测与 `cherry-pick` 提 PR 零摩擦；边界门禁达到「只读上游模块」同等约束 | ✅ **推荐采用** |

> **为什么不用 `rebase` 而是 `merge --no-ff`**：本仓是公开 GPL-3.0 fork 且存在已发布的 `v2.8.1-mac.1` 等历史 tag，多 worktree 并行开发下 `rebase` 会频繁重写公共历史并破坏 tag 追溯；`merge --no-ff` 保留清晰的上游同步节点，配合 `git rerere` 同样干净。

### 2.2 单仓单主干分支的目录与模块布局

- **分支策略**：合并 `origin/apple` 与 `origin/ios` 为单一开发主干 `apple`（设为本 fork 默认分支），退役长期 `ios` 分支；`main` 永远快进镜像 `upstream/main` 不提交任何本地代码。发版 tag 分端命名：`v2.8.1-mac.N`、`v2.8.1-ios.N`（仅打 tag 触发对应发布 workflow）。
- **目录布局**（上游目录保持原位只读约定，Apple 资产集中收拢）：

```text
link-downloader/
├── app/  pan/  android/  tools/  main.py  requirements.txt   # 【上游区】除 PATCHES.json 登记项外严禁修改
├── .github/workflows/
│   ├── ci.yml  r2-release.yml                                # 上游 CI（r2-release.yml 仅 P03 一行 fork 保护）
│   ├── mac-build.yml                                         # 仅 v*-mac.* tag / 手动触发
│   └── ios-release.yml                                       # 仅 v*-ios.* tag / 手动触发（M13）
├── 使用文档/{Mac版说明.md, iOS版说明.md}                        # 纯新增用户文档，与上游零冲突
├── apple/                                                    # 【Apple 统一基础设施与 macOS 层】
│   ├── version.json                                          # 单一真相源：mac_release、ios_build、fork_repo
│   ├── shared/                                               # macOS + iOS 共用纯 Python 逻辑
│   │   ├── python_core_manifest.json                         # 共享 app/*.py 清单（与 android build.gradle.kts 校验）
│   │   ├── core_policy.py                                    # 2.5.2 分发合规策略（sideload/direct vs testflight/mas）
│   │   └── app_update_apple.py                               # KlaraGraff fork Release 解析（macOS DMG + iOS IPA/AltStore）
│   ├── macos/                                                # macOS 桌面适配与打包（取代根目录散落 11 个文件）
│   │   ├── main_mac.py                                       # macOS 独立入口（不改上游 main.py）
│   │   ├── bootstrap.py                                      # 启动装配：env / SSL / os.startfile / 各适配器注册
│   │   ├── mac_native.py                                     # 原 app/mac.py（Keychain / Carbon HotKey / Watchdog / AppKit）
│   │   ├── wording.py                                        # 原 app/osutil.py 文案表 + Qt QEvent.Polish 过滤器
│   │   ├── adapters/                                         # 按上游模块一一对应的薄适配器
│   │   │   ├── proc_job.py   hotkey.py   single_instance.py
│   │   │   ├── browser.py    help_guide.py  app_update.py   logsafe.py
│   │   ├── resources/{en,zh-Hans,zh-Hant}.lproj/             # 原 mac_resources/
│   │   ├── build_mac.spec  requirements-mac.txt              # PyInstaller 配置与 PyObjC 依赖
│   │   ├── package.sh  sign_and_notarize.sh  entitlements.plist
│   │   └── tests/                                            # test_mac.py + test_mac_update.py + test_upstream_contracts.py
│   ├── patches/
│   │   ├── PATCHES.md  patches.json                          # 人类可读 + 机器可验的补丁白名单登记簿
│   │   └── check_upstream_boundary.py                        # 门禁脚本：禁止未登记的上游文件修改
│   └── sync/
│       ├── sync_upstream.sh                                  # 跟上游自动同步编排（worktree + mac-ci-turn）
│       ├── analyze_sync.py                                   # 冲突、接口漂移、新功能影响分析与报告生成
│       ├── last_synced.json                                  # 上次同步上游 commit / tag 记录
│       └── reports/                                          # 每次同步报告（.gitignore 或仅归档里程碑）
└── ios/                                                      # 【iOS 原生层，与上游 android/ 并列，保持现有 200 文件结构】
    ├── .gitignore                                            # 承接原根 .gitignore 的 11 行 iOS 忽略规则
    ├── Config/{Base,TestFlight,Local.example}.xcconfig       # 编译期 LD_DISTRIBUTION 开关
    ├── LinkDownloader/Python/{PyHost.c,PyHost.h,ios_bridge.py}
    ├── PanBridge/{mobile.go,prepare_pan.py,remux/}
    ├── Packages/{CoreKit,PanKit,MediaKit}/                   # 已声明 .iOS(.v17) + .macOS(.v14)，可供未来原生 Mac 共享
    └── Scripts/{bootstrap,sync_python,build_pan,build_local,archive_testflight,package_sideload}.sh
```

### 2.3 三条核心适配接口设计

```text
                ┌────────────────────────── Apple 层（我们完全掌控）──────────────────────────┐
                │  macOS (apple/macos/)                       iOS (ios/)                     │
                │  main_mac.py → bootstrap.py                 SwiftUI + CoreKit/PanKit/MediaKit
                │  ├─ env/SSL/os.startfile                    ├─ PyHost.c (C ABI, 释放 GIL 回调)
                │  ├─ adapters/* + qt_wording                 ├─ ios_bridge.py (JSON 白名单)
                │  └─ apple/shared/{core_policy,app_update}   └─ PanBridge (gomobile + remux)
                └──────────────┬───────────────────────────────────────┬─────────────────────┘
                               │ 显式公开接口 + 契约单测校验              │ 构建期只读复制 + JSON 协议
                ┌──────────────▼───────────────────────────────────────▼─────────────────────┐
                │                  上游只读核心（app/ + android_bridge.py + pan/）              │
                │   解析/下载/历史/加密框架 (Python)       │      网盘/BT/Telegram 引擎 (Go)     │
                └──────────────────────────────────────────┴─────────────────────────────────┘
```

1. **Python 适配面（macOS 桌面端）**：
   - `apple/macos/main_mac.py` 在导入任何 `app.*` 前依次完成：`mac_native.ensure_ssl_certs()` → 设置 `APPDATA` 指向 `~/Library/Application Support` → 注入 `os.startfile` → 依据 `core_policy` 决定是否调用 `core_update.install_override()` → 调用 `bootstrap.install_adapters()` 注册 `secure_store.set_backend`、`proc_job`（非阻塞无参 `stay_awake` + 35s 空闲自动释放定时器）、`hotkey`、`gdrive.to_recycle_bin`、`logsafe.redact`、`help_guide`、`app_update`、`pan_ui.reveal`、`browser`（若 `P05` 落地）与 Qt `QEvent.Polish` 文案过滤器 → 实例化 `MacSingleInstance()` 传入 `app.gui.run(instance)`。
   - 配套 `apple/macos/tests/test_upstream_contracts.py` 用 `inspect.signature` 断言全部被适配上游函数的签名，上游改接口时秒级红灯，杜绝运行时静默漂移。
2. **Python 适配面（iOS 嵌入 CPython 3.13）**：
   - 保持零修改上游 `app/*.py` 与 `android_bridge.py` 的既有设计；`ios/Scripts/sync_python.sh` 改从上游 `requirements.txt` 动态读取 `yt-dlp` 与 `yt-dlp-ejs` 锁定版本，并与 `android/app/build.gradle.kts` 自动比对 `syncPythonCore` 清单，杜绝上游新增模块或升内核版本时漏同步。
   - 修复现存小缺口：`ios_bridge.py` 的 `_fn_app_check` 不再透传 `android_bridge.app_check()`（误查上游 Android APK），改为调用 `apple/shared/app_update_apple.py` 检查 fork 的 iOS 版本 / `altstore-source.json`。
3. **Go `pan/` 适配面（macOS 子进程 + iOS `gomobile`）**：
   - **macOS**：将 `pan/cmd/pan-engine` 编译到 `build/pan-engine`（不再写入 `pan/bin/`），通过 `PAN_ENGINE_KEY` 注入钥匙串派生密钥，经 `stdin/stdout` JSON Lines 协议通信。
   - **iOS**：保持 `build_pan.sh` 在 `ios/Build/pan/` 副本内执行 `prepare_pan.py` + `gomobile bind -tags nowebtorrent,purego_utp` 产出静态 `Pan.xcframework`（`embed: false`，含 `panmobile` + `remux`）。建议向上游提可选重构 PR（`P10`）：将 `cmd/pan-engine/main.go` 入口抽成 `Run(dataDir, downloadDir, appVersion string, in io.Reader, out io.Writer) error`，彻底取代 `prepare_pan.py` 的文本锚点替换。

### 2.4 解析内核独立更新与 App Review 2.5.2 开关

上游 `app/core_update.py` 已将解析内核（`yt-dlp` + 配套 `yt-dlp-ejs` 纯 Python wheel）设计为独立覆盖模块（`sys.meta_path` 最前的 `_OverrideFinder` + `versions.json` SHA-256 逐文件校验 + `.next` 原子切换 + `NeedsNewApp` 依赖门槛）。Apple 层通过**编译期 + 启动期 + Python 层 + UI 层四重门锁**统一管控 2.5.2：

| 分发变体 (`LD_DISTRIBUTION`) | 适用目标 | 在线更新解析内核 (`yt-dlp` / `yt-dlp-ejs`) | `core_update.install_override()` | App 版本检查 |
| --- | --- | --- | --- | --- |
| `sideload`（iOS 默认） | AltStore / SideStore / 自签 IPA | ✅ 允许（stable/nightly，SHA-256 校验） | ✅ 启用 | 查 `KlaraGraff` iOS Release / AltStore 源 |
| `testflight`（iOS 内测/审核） | TestFlight / App Store Connect | ❌ **编译期硬禁用**（`TestFlight.xcconfig` → `LD_DISTRIBUTION_TESTFLIGHT` → `PyHost.c` 置 `LD_DISABLE_CORE_UPDATE=1` → `ios_bridge.py` 置空 `install_override` 并拦截 `core_latest`/`core_update`/`core_reset` → SwiftUI 隐藏入口），跟随 App 内置内核 | ❌ 永不加载 | 隐藏侧载入口，走 TestFlight |
| `direct`（macOS 默认） | 官网/GitHub 直发 DMG（已公证或未签名） | ✅ 允许（解析内核 + Deno 均照常在线更新） | ✅ 启用 | 查 `KlaraGraff` macOS ARM64 DMG |
| `mas` / `testflight`（macOS 预留） | 未来若上 Mac App Store / TestFlight | ❌ 复用 `apple/shared/core_policy.py` 同款开关，同时禁用 `core_update` 与 `runtime_update`（Deno 下载） | ❌ 禁用 | 走 App Store / TestFlight |

### 2.5 苹果版开发准则（maple 定）对本方案的直接影响与组件选型

| 准则 | 对模块化架构的具体约束与落实 |
| --- | --- |
| **1. 原生 Apple 组件优先** | iOS 已全量采用 SwiftUI 原生控件；**现状 37 个修改上游文件中有 35 个来自 PySide6 macOS**，其中全部 3 个代码级 `(c)` 本地补丁均因耦合 PySide6 窗口/设置页。本方案采用**两阶段务实路线**：Stage 1 先收拢隔离 PySide6 Mac 立即止血；保留 `ios/Packages/{CoreKit,PanKit,MediaKit}` 已声明的 `.macOS(.v14)` 跨平台能力，为 Stage 2（若后续立项原生 SwiftUI/AppKit macOS）实现共享后端、上游零 UI 补丁铺路。 |
| **2. 动效对齐 Claude 手机端** | 动效参数集中冻结在 Apple 原生层 `DesignSystem/Motion.swift`（尊重 `accessibilityReduceMotion`、`sensoryFeedback`），与上游 Python/Go 彻底解耦，上游同步绝不破坏动效调参。 |
| **3. 后端整体规划 + 主线程零卡顿** | macOS 适配器严格杜绝主线程阻塞：`proc_job.stay_awake()` 维持后台线程回收 `caffeinate`，`browser`/`app_update` 保持后台线程，`QEvent.Polish` 过滤器单次触发且子串短路；iOS 维持既有三级 4 Hz 进度节流、Python 后台初始化 + GIL 释放回调、Go 串行队列、MediaKit `.utility` 队列与 GRDB WAL 异步库。 |
| **4. 成熟活跃 GPL-3.0 兼容组件** | 所有选型与许可证见下表，不造轮子、不引归档/GPL 冲突库（如停维护的 `ffmpeg-kit`）。 |

**全部 Apple 端与同步基建依赖清单（均已核对与 GPL-3.0 兼容）**：

| 组件 | 链接 | 许可证 | 用途与选型理由 |
| --- | --- | --- | --- |
| CPython 3.13 | https://github.com/python/cpython | PSF-2.0 | 与上游同版本（PEP 730 官方支持 iOS），上游共用模块零改运行 |
| BeeWare Python-Apple-support | https://github.com/beeware/Python-Apple-support | MIT（内含 OpenSSL/libffi/xz 等兼容许可） | 预编译 `Python.xcframework`（真机 + 模拟器），省去自编 CPython/OpenSSL 维护 |
| yt-dlp & yt-dlp-ejs | https://github.com/yt-dlp/yt-dlp · https://github.com/yt-dlp/ejs | Unlicense | 上游解析核心与 YouTube JS 验证脚本，版本自动对齐上游 `requirements.txt` |
| certifi | https://github.com/certifi/python-certifi | MPL-2.0 | macOS/iOS 打包版统一 TLS 根证书（解决打包 Python 不读钥匙串 CA 问题） |
| PySide6-Essentials | https://code.qt.io/cgit/pyside/pyside-setup.git/ | LGPL-3.0 | macOS Stage 1 沿用上游桌面界面框架 |
| PyObjC（Cocoa/Quartz/Security） | https://github.com/ronaldoussoren/pyobjc | MIT | macOS 钥匙串、废纸篓、窗口检测与 Cocoa 菜单桥接，成熟稳定 |
| PyInstaller | https://github.com/pyinstaller/pyinstaller | GPL-2.0-or-later（带引导程序例外） | macOS `.app` 打包，与上游 Windows `build.spec` 管线一致 |
| FFmpeg 静态版（含 libass） | https://ffmpeg.martin-riedl.de/ | GPL-3.0 | 仅 macOS 桌面版用于弹幕压制与音视频合并（iOS 端已用 AVFoundation + mediacommon 替代） |
| gomobile (`golang.org/x/mobile`) | https://github.com/golang/mobile | BSD-3-Clause | Go 官方移动端绑定，将 `pan/` 与 `remux` 编为静态 `Pan.xcframework` |
| mediacommon | https://github.com/bluenviron/mediacommon | MIT | 纯 Go 实现 iOS HLS MPEG-TS → MP4 无损转封装，避免引入已归档的 ffmpeg-kit |
| GRDB.swift | https://github.com/groue/GRDB.swift | MIT | iOS 下载队列与后台 URLSession 分块高频 WAL SQLite 持久化（较 SwiftData 更稳） |
| Nuke / NukeUI | https://github.com/kean/Nuke | MIT | iOS 封面按显示尺寸降采样解码与磁盘缓存，保障列表 60 fps |
| XcodeGen | https://github.com/yonaskolb/XcodeGen | MIT | 用 `project.yml` 声明生成 `.xcodeproj`，根治工程文件合并冲突 |
| GitHub CLI (`gh`) | https://github.com/cli/cli | MIT | 本机跟上游流水线在低冲突全绿时自动创建 Draft PR（不增加重型编排框架） |
| *(Stage 2 备选)* Sparkle 2 | https://github.com/sparkle-project/Sparkle | MIT | 仅当未来 macOS 转原生 SwiftUI 且需直发 DMG 应用内自动更新时引入 |

---

## 3. 补丁清单模板与初始登记簿

### 3.1 补丁登记模板（`apple/patches/PATCHES.md` + 机器校验 `patches.json`）

每条必须保留的上游修改都按以下固定字段登记，`check_upstream_boundary.py` 在每次测试与同步时核对 `git diff --name-only upstream/main...HEAD` 是否严格落在此白名单内：

```yaml
- id: P0X                        # 唯一递增编号
  title: <一句话说明>
  category: b_upstream_pr | c_local_only
  platforms: [macos, ios]        # 影响端
  files:                         # 精确上游文件路径（门禁白名单来源）
    - path/to/upstream_file
  max_changed_lines: 20          # 改动行数预算（超限触发告警，防止补丁膨胀）
  reason: <为何无法移入 apple/ 或 ios/>
  upstream_pr:                   # none | planned | open (#123) | merged | declined
    status: planned
    pitch: <如何表述为零维护、平台中性改进>
  conflict_risk: low | medium | high
  verified_by:                   # 必须覆盖该补丁的本地测试命令
    - ".venv/bin/python tools/test_core_offline.py"
  removal_condition: <满足何条件时可从清单删除>
```

### 3.2 初始补丁清单（完成 `a` 类 20 个文件移出后的全部 17 个留存文件 → 9 条主补丁 + 1 条可选重构）

| 编号 | 分类 | 涉及上游文件（17 个，零遗漏） | 瘦身后预估行数 | 保留原因 | 向上游提 PR 策略 | 冲突风险 | 删除条件 |
| :-: | :-: | --- | --- | --- | --- | :-: | --- |
| **P01** | `(b)` | `app/config.py`, `app/danmaku.py`, `app/gif.py`, `app/library_ui.py`, `tools/test_core_offline.py`（另含 `app/core.py`, `app/runtime_update.py` 中的 `.exe` 部分） | 约 `+20/-18` | 上游硬编码 `ffmpeg.exe`/`ffprobe.exe`/`deno.exe`，无法从外部零修改绕过 | **优先提 PR**：纯 stdlib `'.exe' if os.name == 'nt' else ''`，同时让上游自身 `ubuntu-latest` CI 跑通 ffmpeg 测试 | 低 | 上游合入后即删 |
| **P02** | `(b)` | `pan/internal/provider/telegram/telegram.go`, `pan/internal/provider/torrent/torrent.go` | `+3/-1` | iOS 设备显示名 `iPhone / iOS` 与 BT 移动端连接数限制（防 iOS 内存与 fd 耗尽） | **优先提 PR**：3 行 Go `runtime.GOOS == "ios"`，零依赖零维护 | 极低 | 上游合入后 `pan/` 归零 |
| **P03** | `(b)` | `.github/workflows/r2-release.yml` | `+2/-1` | fork 仓库无 Cloudflare R2 Secret，发版会触发无意义红灯 | **优先提 PR**：1 行 `github.repository == 'MoyerZhang-Claude/link-downloader'`，保护所有 GPL fork | 极低 | 上游合入后即删 |
| **P04** | `(b)` | `app/core.py`, `app/pan.py`, `app/runtime_update.py`, `app/theme.py` | 约 `+18/-10` | 跨平台桌面能力开关、`pan-engine` 路径与 env 钩子、`deno` 资产解析与 `chmod`、`MONO`/`DEFAULT_SANS` 常量 | **分批提 PR**：仅提供平台中性钩子与常量，不写入 `darwin` 业务逻辑；若拒收则保留为极小本地补丁 | 中 | 上游合入钩子后即删 |
| **P05** | `(b)` | `app/browser.py` | 约 `+10/-4`（由 `+59/-7` 瘦身） | `Browser.close()` 与 `close_plain()` 内部硬编码 `taskkill` 且依赖 WMI 查进程 | **建议提 PR**：抽出 `_kill_pid` 与 `set_platform_backend` 钩子，将 59 行 macOS 代码全迁 `apple/macos/adapters/browser.py` | 中 | 上游合入钩子后即删 |
| **P06** | `(c)` | `README.md` | `+5/-0` | GPL-3.0 要求的非官方 fork 声明与原作者署名置顶 | **不提上游**（永久 fork 专属） | 低（仅第 3 行） | 永不删除 |
| **P07** | `(c)` | `app/gui.py` | 约 `+40/-10`（由 `+87/-32` 瘦身） | PySide6 macOS 红绿灯边距、全屏防退、Dock 激活、`.app` 重启、`⌘Q` 退出防崩 | **不提上游**（PySide6 Mac 专属窗口生命周期） | **高**（上游最高频变动文件） | 仅当 Mac 转原生 SwiftUI（Stage 2）时归零 |
| **P08** | `(c)` | `app/titlebar.py` | `+35/-2` | PySide6 macOS 无边框标题栏与红绿灯避让、窗口拖动/双击缩放 | **不提上游**（PySide6 Mac 专属） | 低 | 同 P07 |
| **P09** | `(c)` | `app/settings_dialog.py` | 约 `+15/-6`（由 `+31/-17` 瘦身） | 关于页非官方 Mac 版说明、版本号显示与默认中文字体过滤 | **不提上游**（fork 文案 + Mac 专属） | 中 | 同 P07 |
| *(可选)* **P10** | `(b)` | `pan/cmd/pan-engine/main.go`（当前 0 改动） | 约 `+8/-4` | 消除 `ios/PanBridge/prepare_pan.py` 对 `main.go` 的 4 处文本替换脆弱依赖 | **择机提 PR**：把 `main()` 核心逻辑抽成 `Run(dataDir, downloadDir, appVersion, in, out)` | 低 | 仅作上游稳定性加固 |

---

## 4. 迁移步骤（有序执行、工时与本地验收）

所有构建与测试统一在本机 Mac 经 `mac-ci-turn` 排队执行，独立 worktree 操作，绝不推远端或触发 GitHub Actions。

| 步骤 | 目标与关键动作 | 预估工时 | 风险 | 本地验收命令与通过标准 |
| --- | --- | ---: | :-: | --- |
| **Step 0：分支合并与基线对齐** | 以 `origin/apple` 为主干建统一分支 `apple`，合入 `origin/ios`（补齐 `ios` 缺失的 6 个 macOS 提交），确保 `main` 与 `upstream/main` 逐位一致；确认双端全量基线全绿 | 1.5–2 h | 低 | `.venv/bin/python tools/test_core_offline.py`；`.venv/bin/python tools/test_app_update.py`；`.venv/bin/python tools/test_mac.py`；`(cd pan && go test -tags nowebtorrent,purego_utp ./...)`；`mac-ci-turn --build ios/Scripts/build_local.sh --distribution sideload` 与 `--distribution testflight`（均 147/147 XCTest 绿） |
| **Step 1：建立 `apple/` 骨架、边界门禁与版本单一真相源** | 新建 `apple/{macos,shared,patches,sync}`；落盘 `apple/version.json`、`apple/shared/python_core_manifest.json`、`apple/shared/core_policy.py`、`apple/patches/{PATCHES.md,patches.json,check_upstream_boundary.py}`；改造 `ios/Scripts/sync_python.sh` 从上游 `requirements.txt` 读取 `yt-dlp`/`yt-dlp-ejs` 版本并校验 `android/app/build.gradle.kts` 同步清单 | 2–3 h | 低 | `python3 apple/patches/check_upstream_boundary.py` 产出基线报表；`ios/Scripts/sync_python.sh` 校验清单无漏项；`python3 ios/LinkDownloader/Python/test_ios_bridge.py` 全绿 |
| **Step 2：收拢 macOS 散落新增文件 + 根 `.gitignore` 归零** | 将 `app/mac.py`、`app/osutil.py`、`build_mac.spec`、`打包-mac.sh`、`requirements-mac.txt`、`mac_resources/`、`scripts/`、`tools/test_mac.py` 迁入 `apple/macos/`；把 iOS 忽略项迁至 `ios/.gitignore`、macOS `pan-engine` 输出改至 `build/pan-engine`，还原根 `.gitignore`；更新 `.github/workflows/mac-build.yml` 路径 | 2–3 h | 中 | `mac-ci-turn --build apple/macos/package.sh` 成功产出 `.app` 与 DMG；打包产物 `--selftest` 冒烟通过；`apple/macos/tests/test_mac.py` 全绿；`git diff upstream/main -- .gitignore` 为空 |
| **Step 3：剥离 `(a)` 类 20 个上游文件 → 启动层适配器与契约单测** | 实现 `apple/macos/main_mac.py`、`bootstrap.py`、`wording.py`（Qt `QEvent.Polish` 过滤器）、`adapters/*`（含无参自续期 `stay_awake`）、`apple/shared/app_update_apple.py`、`test_mac_update.py`、`test_upstream_contracts.py`；逐批 `git checkout upstream/main -- <file>` 还原全部 20 个 `(a)` 类上游文件（含 `main.py`、`android/app/build.gradle.kts`、`tools/test_app_update.py`）；切换 `ios_bridge.py` `_fn_app_check` 至 `app_update_apple.py` | 6–8 h | 中 | 上游 `tools/test_core_offline.py` + `tools/test_app_update.py` 原文件零改全绿；`apple/macos/tests/` 全部测试绿；`ios/Scripts/build_local.sh` 双变体 147+ XCTest 全绿；`check_upstream_boundary.py` 核验修改上游文件从 **37 → 17** |
| **Step 4：瘦身 `gui.py` / `settings_dialog.py` / `browser.py` 补丁** | 清理 `gui.py`、`settings_dialog.py` 中已由适配器接管的改动；将 `browser.py` 59 行 macOS 实现迁至 `apple/macos/adapters/browser.py`、上游仅留约 10 行平台钩子；锁定 `P01`–`P09` 行数预算 | 3–4 h | 中 | 全部 Python 离线测试 + `test_mac.py`（浏览器 Cookie、watchdog、stay_awake、hotkey、Keychain 加密）+ 本机打包 `.app` 手工回归（关闭收进菜单栏、`⌘Q` 退出无崩、主线程无阻塞） |
| **Step 5：落地跟上游自动化脚本并干跑演练** | 实现 `apple/sync/sync_upstream.sh`、`analyze_sync.py` 与可选 `launchd` 监控配置；在独立临时 worktree 执行 `--dry-run` 演练（模拟合并与契约漂移检测） | 2.5–3.5 h | 低 | `apple/sync/sync_upstream.sh --dry-run` 完整跑通并生成结构化报告，临时 worktree 正确清理 |
| **Step 6（可选并行）：分批向上游提 `(b)` 类轻量 PR** | 与原作者对齐零维护原则后，按接受度分 4 个独立小 PR：`P03` → `P02` → `P01` → `P04`/`P05`/`P10`；每合入 1 笔则在下次同步后从 `PATCHES.md` 划销 | 2–3 h | 低 | 每个 PR 独立基于 `upstream/main` 切出并通过上游 `.github/workflows/ci.yml`（Windows + Ubuntu + Go） |

**迁移总工时汇总**：核心模块化落地（Step 0–5）**17–23.5 小时**（中位约 **20 小时**）；含 Step 6 上游 PR 沟通与拆分共 **19–26.5 小时**。

---

## 5. 跟上游流程（自动化设计与改前/改后对比）

### 5.1 自动化架构（全本机运行，零 GitHub Actions 浪费）

- **运行环境**：全部在本机 Mac 独立 `git worktree` 中执行，编译与 XCTest 经 `mac-ci-turn` 排队；不新增任何 GitHub Actions 定时/push CI（GitHub Actions 仅保留给 `v*-mac.*` / `v*-ios.*` 发版 tag）。
- **触发方式**：
  1. **定时轻检测**：本机 `launchd`（`~/Library/LaunchAgents/io.github.klaragraff.link-upstream-watch.plist`），每天早晚各运行 1 次 `git ls-remote --tags upstream`（仅数 KB 流量），发现比 `apple/sync/last_synced.json` 更新的 `v*` tag 时自动拉起 `sync_upstream.sh --tag <tag>`。
  2. **手动触发**：随时运行 `apple/sync/sync_upstream.sh --tag v2.8.2` 或 `--ref upstream/main`。
- **执行流水线**：
  1. **Fetch & 建隔离 Worktree**：`git fetch upstream --tags` → `git worktree add ../worktrees/sync-<tag> -b sync/upstream-<tag> origin/apple`（启用 `git config rerere.enabled true` 复用冲突解）。
  2. **试合并 & 差异体检（`analyze_sync.py`）**：执行 `git merge --no-ff --no-commit <ref>`，同步扫描 4 类信号：
     - **直接合并冲突**：精确到文件路径、冲突块数及对应 `P0X` 编号；
     - **隐性接口漂移（无 Git 冲突但会破坏 Apple 端）**：对比 `android/app/src/main/python/android_bridge.py` 新增/改签函数 vs `ios_bridge.py`、对比 `android/app/build.gradle.kts` `syncPythonCore` 清单 vs `python_core_manifest.json`、校验 `pan/cmd/pan-engine/main.go` 锚点是否被 `prepare_pan.py` 全部命中、检查 `requirements.txt` 的 `yt-dlp` / `yt-dlp-ejs` / 依赖变化；
     - **上游新功能摘要**：解析 `发布说明/<ver>.md`，自动列出「macOS 自动继承 / iOS 需评估补界面 / 仅 Windows-Android」。
  3. **全套本地验证（无未解冲突时经 `mac-ci-turn` 顺序/分层执行）**：
     - 门禁与契约：`python3 apple/patches/check_upstream_boundary.py` + `apple/macos/tests/test_upstream_contracts.py`
     - 上游 Python 回归：`.venv/bin/python -m compileall -q app android/app/src/main/python tools apple` + `tools/test_core_offline.py` + `tools/test_app_update.py`
     - macOS 专项：`apple/macos/tests/test_mac_update.py` + `test_mac.py`（无头快速项，不抢焦点）
     - Go 引擎：`(cd pan && test -z "$(gofmt -l .)" && go vet -tags nowebtorrent,purego_utp ./... && go test -tags nowebtorrent,purego_utp ./...)`
     - iOS 桥接与双变体：`python3 ios/LinkDownloader/Python/test_ios_bridge.py` + `ios/Scripts/build_local.sh --distribution sideload --skip-archive` + `--distribution testflight --skip-archive`（仅当 `git diff --name-only HEAD...<ref> -- pan/` 非空时自动设 `REBUILD_PAN=1` 重编 `Pan.xcframework`）。
  4. **输出结构化同步报告**（落盘 `apple/sync/reports/sync-<tag>.md`）：

```markdown
# 上游同步报告：v2.8.1 → v2.8.2

## 1. 结论与门禁
- 合并状态：✅ 无冲突 / ⚠️ 冲突 N 处（列表）
- 自动开 PR：✅ 已建 Draft PR #XX / ⏸️ 暂停（需人工介入）
- 验证矩阵：Boundary ✅ | Contracts ✅ | Python Offline ✅ | Mac Tests ✅ | Go pan ✅ | iOS sideload (147/147) ✅ | iOS testflight (147/147) ✅

## 2. 上游变更概览（来自 发布说明/2.8.2.md + git diff）
- 修改文件：XX 个（app/ XX, pan/ XX, android/ XX）
- 解析内核版本：yt-dlp 2026.12.12 → ... | yt-dlp-ejs 0.9.0 → ...
- 上游新功能双端影响表：[条目 | macOS 影响 | iOS 影响]

## 3. 冲突与隐性漂移清单
- 直接冲突：[文件 | 对应补丁 P0X | 冲突块数]
- android_bridge.py 新增/变更函数：[...]
- syncPythonCore 新增文件：[...]
- prepare_pan.py 锚点检查：✅ 4/4 命中 / ❌ 缺失项
```

  5. **自动开 PR 阈值与红线**：
     - **同时满足 4 项** → 自动 push `sync/upstream-<tag>` 并以 `gh pr create --draft --base apple` 打开 **Draft PR**（正文贴报告），等待人工审阅合入：
       1. 代码合并冲突 **= 0**（或 ≤ 2 个纯文档/版本号冲突且已被 `rerere` 自动解开）；
       2. `check_upstream_boundary.py` 与 `test_upstream_contracts.py` **全绿**；
       3. 上述 6 组本地测试套件 **100% 通过**；
       4. 无 `android_bridge.py` 破坏性签名变更且 `prepare_pan.py` 锚点全命中。
     - **任一不满足** → 不 push、不开残破 PR，保留隔离 worktree 路径与报告，提醒人工解冲突。**严禁自动合并至 `apple`，更严禁自动打 tag 发版**（发版须等 maple 明确文字确认）。

### 5.2 每次上游发版的工作量对比（改前 vs 改后）

| 上游发版类型（历史占比） | 环节拆解 | 改造前（现状） | 改造后（Stage 1 零 PR 基线） | 改造后（`b` 类 PR 合入后） |
| --- | --- | --- | --- | --- |
| **常规小/中版本**（如 `v2.8.0→v2.8.1`、`v2.6.0→v2.7.0`，约 80%） | 拉取合并 + 双分支同步 + 解冲突 | 2.5–4.0 h（双分支各合 1 次，8–15 文件冲突） | 0.25–0.75 h（单分支自动试合，0–2 处轻冲突） | 0.1–0.3 h（仅偶尔碰 `gui.py`） |
| | 漏同步排查 + 双端本地构建测试 | 1.5–2.0 h（手工核对清单与重跑） | 0.25–0.75 h（脚本后台跑 10 min，人工审报告） | 0.15–0.45 h |
| | **单版合计（人工耗时）** | **4–6 小时 / 版** | **0.5–1.5 小时 / 版（降幅 ~75–85%）** | **0.25–0.75 小时 / 版** |
| **大型功能版本**（如 `v2.7.0→v2.8.0`，约 20%） | 合并同步与回归测试 | 4–6 h | **1.5–2.5 h（降幅 ~65%）** | **0.5–1 h** |
| | iOS 原生新功能 UI 补齐 | 8–14 h（按功能量） | 4–10 h（后端自动继承，仍需原生 UI） | 4–10 h |

---

## 6. 风险与待 maple 拍板事项

### 6.1 主要技术与维护风险

| 风险 | 影响 | 缓解措施 |
| --- | --- | --- |
| **PySide6 运行时适配的隐蔽回归**（如 `os.startfile` 注入、`QEvent.Polish` 文案替换、无参 `stay_awake` 定时器） | 上游内部重构调用方式时可能不会触发 Git 冲突，却导致运行期失效 | 配套 `test_upstream_contracts.py` 锁死函数签名与行为 + 打包后 `--selftest` 冒烟 + 禁止用 monkey-patch 侵入 `gui.py` 私有方法（`gui.py` 明确保留为显式局部补丁） |
| **原作者拒绝部分 `(b)` 类 PR** | 仍需本地携带最多 13 个轻量跨平台补丁 | 方案核心收益来自 `(a)` 类移出（37 → 17）+ 单分支 + 自动同步，**零依赖上游是否合 PR**；即便全拒收仍可省 75% 同步工时 |
| **`app/gui.py` 仍是最高冲突热点** | 只要 macOS 停留在 PySide6，上游大改 `gui.py` 时 `P07` 仍有中高频冲突 | Step 4 先将 `gui.py` 补丁从 119 行砍半至 ~50 行；长期若拍板 Stage 2 原生 SwiftUI macOS 可彻底归零 |
| **`ios/PanBridge/prepare_pan.py` 锚点失效** | 上游改写 `pan/cmd/pan-engine/main.go` 启动代码会导致 `build_pan.sh` 报错 | `prepare_pan.py` 已采用 fail-fast 报错，并在 `analyze_sync.py` 提前检查；同时择机向上游提 `P10`（抽 `Run(...)` 函数）根治 |
| **无网络 / 慢网环境下 `sync_upstream.sh` 拉包超时** | iOS 依赖 `Python.xcframework` / `Nuke` / `GRDB` / `gomobile` | `build_local.sh`、`sync_python.sh`、`build_pan.sh` 均已支持复用本机离线缓存与 `file://` mirror；仅 `pan/` 改动时才触发 `REBUILD_PAN=1` |

### 6.2 待 maple 拍板的开放问题（附推荐答案）

| # | 开放问题 | 选项对比 | 推荐决定 |
| :-: | --- | --- | --- |
| **Q1** | **是否将 `origin/apple` 与 `origin/ios` 合并为单一主干分支 `apple`？** | A. 合并为单一 `apple` 分支（`main` 纯镜像 `upstream/main`），用 `v*-mac.*` / `v*-ios.*` tag 分端发版<br>B. 继续保持 `apple` 与 `ios` 两个长期分支 | **推荐 A**：立刻消除当前已出现的 6 提交漂移，同步工作量直接减半 |
| **Q2** | **目录归位：`ios/` 留在根目录还是迁入 `apple/ios/`？** | A. 保持 `ios/` 在根目录（与上游 `android/` 并列），新增 `apple/{macos,shared,patches,sync}`<br>B. 把 `ios/` 200 个文件整体移到 `apple/ios/` | **推荐 A**：零破坏已全绿的 147/147 iOS 工程与缓存路径；将来若启动 Stage 2 原生 macOS，再将 `ios/Packages/` 提升为 `apple/Packages/` |
| **Q3** | **macOS 长期形态：先止血（Stage 1 PySide6 隔离）还是直接重写原生 SwiftUI macOS？** | A. 先用 ~20 h 完成 Stage 1 模块化与自动同步，待 iOS 真机打磨稳固后再评估是否立项 Stage 2 原生 macOS<br>B. 放弃 PySide6 整理，直接开工原生 SwiftUI macOS | **推荐 A**：先用极小投入止住高频跟上游的出血，同时 `CoreKit`/`PanKit`/`MediaKit` 已具备 `.macOS(.v14)` 声明，Stage 1 成果（`apple/shared`、`sync`、`patches`）在 Stage 2 100% 复用不浪费 |
| **Q4** | **向上游提 `(b)` 类 PR 的节奏与沟通方式** | A. 先礼貌向原作者确认接受边界，仅提平台中性、零维护的小 PR（`P03`→`P02`→`P01`→`P04/P05`），绝不提苹果专属业务代码<br>B. 暂不提 PR，全部留在 fork | **推荐 A**：呼应原作者对 Apple 衍生版的支持，同时尊重 `开发说明.md` 不给作者增维护负担的底线；且无论是否合入都不阻塞迁移 |
| **Q5** | **iOS 软件内更新检查（`app_check`）指向哪里？** | A. `sideload` 查 `KlaraGraff/link-downloader` 的 `v*-ios.*` Release / AltStore 源；`testflight` 隐藏应用内检查<br>B. 沿用现行透传 `android_bridge.app_check` | **推荐 A**：现行透传会误用上游 Android APK 版本对比，属明显缺陷，应在 Step 3 顺手修正 |
| **Q6** | **跟上游自动化触发频率与自动建 PR 策略** | A. 本机 `launchd` 每日 2 次轻查 `ls-remote --tags`；发现新 tag 在隔离 worktree 自动试合并 + 全量本地测试，**仅 0 冲突全绿时自动开 Draft PR**，绝不自动合入或发版<br>B. 仅纯手动运行脚本 | **推荐 A**：轻检查几乎零流量（几 KB），新版本到来时省去人工盯梢，同时严守不自动合入、不自动发版的安全红线 |
