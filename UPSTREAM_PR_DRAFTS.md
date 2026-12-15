# 上游 PR 草稿（4 个独立分支）

基准基线：`upstream/main`（`55027f1`，`v2.8.1`）。4 个分支彼此独立、均保持平台中性与零维护成本，不含任何平台专属业务逻辑。

| 序号 | 分支 | 提交 | 变更规模 |
| :-: | --- | --- | --- |
| 1 | `upstream-pr/exe-suffix` | `011c765` | 8 files changed, +117 / -27 |
| 2 | `upstream-pr/go-ios` | `6741a54` | 2 files changed, +3 / -1 |
| 3 | `upstream-pr/fork-r2-guard` | `c5acc72` | 1 file changed, +2 / -1 |
| 4 | `upstream-pr/hooks` | `356b3c9` | 6 files changed, +102 / -9 |

---

## PR 1：`upstream-pr/exe-suffix`

### 标题

统一可执行文件后缀判断（`os.name == 'nt'` 时带 `.exe`）

### 正文

#### 改了什么
- 在 `app/config.py` 新增 3 行纯标准库辅助函数 `exe_name(name)`：`name + ('.exe' if os.name == 'nt' else '')`。
- 把 `app/config.py`、`app/core.py`、`app/danmaku.py`、`app/gif.py`、`app/library_ui.py`、`app/pan.py`、`app/runtime_update.py` 中硬编码的 `ffmpeg.exe`、`ffprobe.exe`、`deno.exe`、`pan-engine.exe` 替换为 `exe_name(...)`。
- `app/runtime_update.py` 解压 Deno 时，仅在 `os.name != 'nt'` 分支补一步 `os.chmod(tmp_exe, 0o755)`。
- `tools/test_core_offline.py` 中调用 `ffmpeg` / `ffprobe` 的 8 处测试路径改用 `config.exe_name(...)`，并新增 `ExeSuffixTest` 离线单元测试（用 `mock.patch.object(os, 'name', ...)` 同时覆盖 Windows 与非 Windows 两条分支）。

#### 为什么
- 当前代码里有多处直接拼接 `.exe`，导致在非 Windows 环境（包括本仓库自己的 `ubuntu-latest` GitHub Actions CI）里即使准备了 `ffmpeg`，相关离线测试也会跳过，社区 GPL fork 也要在 7 个文件里持续维护重复的小补丁。
- 用标准库 `os.name == 'nt'` 统一收口后，代码更整洁，没有引入任何平台专属逻辑或新依赖，后续零维护成本。

#### 为什么不影响 Windows 和安卓
- **Windows**：`os.name == 'nt'` 为真，`exe_name('ffmpeg')` 等结果与原先字符串逐字完全一致；`runtime_update.install()` 中的 `chmod` 不会在 Windows 上执行。
- **安卓**：`app/config.py` 本来就在 `android/app/build.gradle.kts` 的 `syncPythonCore` 同步清单里，没有新增模块文件；`AndroidSyncListTest` 通过；安卓端不使用外部 `.exe` 二进制，运行时行为完全不变。

#### 怎么测的
- `python -m compileall -q app android/app/src/main/python tools`：通过。
- `python tools/test_app_update.py`：44 / 44 通过。
- `python tools/test_core_offline.py`（挂载本地 `ffmpeg` / `ffprobe`）：265 项运行全部通过（`skipped=6`；原先因 `.exe` 硬编码跳过的 11 项 `ffmpeg` 测试与新增的 4 项 `ExeSuffixTest` 双分支单测全部实际执行并通过）。

---

## PR 2：`upstream-pr/go-ios`

### 标题

网盘引擎：补齐 `runtime.GOOS == "ios"` 的设备名与 BT 连接上限

### 正文

#### 改了什么
- `pan/internal/provider/telegram/telegram.go`：`Manager.device()` 的 `switch runtime.GOOS` 中，在已有 `android` / `darwin` / `linux` 分支旁补上 `case "ios": model, system = "iPhone", "iOS"`（+2 行）。
- `pan/internal/provider/torrent/torrent.go`：`Manager.getClient()` 中把 `if runtime.GOOS != "android"` 改为 `if runtime.GOOS != "android" && runtime.GOOS != "ios"`（+1/-1 行），让 `ios` 与 `android` 一样保持保守的 BT 单任务已建立连接数上限。

#### 为什么
- `telegram.go` 原先已经按 `runtime.GOOS` 区分了 `windows`（默认）、`android`、`darwin`、`linux`，只差 `ios` 会回落成 `PC / Windows`。
- `torrent.go` 原本已针对移动端（`android`）避免把 `EstablishedConnsPerTorrent` 提到 100；`ios` 同样受移动端内存和文件描述符限制，复用同一判断最合理。
- 全部仅 3 行 Go 标准库常量判断，零新依赖、零维护成本。

#### 为什么不影响 Windows 和安卓
- **Windows**：`runtime.GOOS == "windows"`，Telegram 仍为 `PC / Windows`，BT 仍设置 `EstablishedConnsPerTorrent = 100`，编译产物与运行时行为完全不变。
- **安卓**：`runtime.GOOS == "android"`，两条逻辑命中原分支，完全不变。
- `pan/go.mod` 与 `pan/go.sum` 未做任何修改。

#### 怎么测的
- `gofmt -l .`：无格式差异。
- `go vet -tags nowebtorrent,purego_utp ./...`（本机及 `GOOS=windows GOARCH=amd64`）：全部通过。
- 交叉编译校验：`GOOS=windows GOARCH=amd64`、`GOOS=android GOARCH=arm64 CGO_ENABLED=0`、`GOOS=ios GOARCH=arm64 CGO_ENABLED=0` 下 `go build -tags nowebtorrent,purego_utp ./internal/provider/telegram ./internal/provider/torrent` 全部通过。
- `go test -tags nowebtorrent,purego_utp ./...`：全部 13 个测试包通过（其中无缓存复跑 `telegram` 16 项、`torrent` 14 项全部通过）。

---

## PR 3：`upstream-pr/fork-r2-guard`

### 标题

仅在原仓库运行 R2 安装包镜像同步工作流

### 正文

#### 改了什么
- `.github/workflows/r2-release.yml`：给 `mirror` job 的 `if` 条件加上 `github.repository == 'MoyerZhang-Claude/link-downloader' && (...)`。

#### 为什么
- 按 GPL-3.0 协议 fork 本项目的衍生仓库在 GitHub 上发布自己的 Release 时，会自动触发继承下来的 `r2-release.yml`，而 fork 仓库没有也不可能配置原仓库的 Cloudflare R2 密钥（`R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY`），每次发版都会产生一次无意义的红灯报错。
- 加上一行仓库名判断即可让所有 fork 干净跳过，不需要每个 fork 单独改删工作流文件。

#### 为什么不影响 Windows 和安卓
- 不修改任何客户端代码或构建脚本。
- 在原仓库 `MoyerZhang-Claude/link-downloader` 下，`github.repository == 'MoyerZhang-Claude/link-downloader'` 恒为真，无论是正式 Release 触发还是手动 `workflow_dispatch` 触发，判断结果与改动前完全等价。

#### 怎么测的
- 使用 Ruby 内置 YAML 解析器校验 `.github/workflows/r2-release.yml` 语法及 `jobs.mirror.if` 表达式无误。
- `python tools/test_app_update.py`：44 / 44 通过。

---

## PR 4：`upstream-pr/hooks`

### 标题

抽出默认字体常量、网盘引擎环境变量钩子与浏览器结束辅助函数

### 正文

#### 改了什么
- **默认字体提取为模块级常量**：
  - `app/theme.py`：新增 `DEFAULT_SANS = SANS = 'Microsoft YaHei UI'` 与 `MONO = 'Consolas'`，日志框样式表的 `font-family` 引用 `{MONO}, "{SANS}"`。
  - `app/settings_dialog.py`：中文字体下拉列表过滤默认字体时改用 `theme.DEFAULT_SANS`（不再重复写死字符串）。
  - `app/danmaku.py`：新增 `DEFAULT_FONT = 'Microsoft YaHei'`，`to_ass()` 的 `font` 参数默认为 `None` 并在函数内取 `DEFAULT_FONT`。
- **网盘引擎可选环境变量钩子**：
  - `app/pan.py`：新增模块级可选回调 `extra_env = None`（`callable() -> dict`）；`Engine.start()` 仅在 `extra_env` 返回非空字典时合并进子进程 `env`，否则仍传 `env=None`。
- **浏览器进程结束逻辑收口**：
  - `app/browser.py`：将 `Browser.kill()` 和 `close_plain()` 中 3 处重复的 `subprocess.run(['taskkill', ...])` 提取为统一的 `_kill_pid(pid, force=False)` 辅助函数。
- **离线单测**：
  - `tools/test_core_offline.py`：新增 `NeutralHooksTest`（4 项），覆盖上述默认值、覆盖行为与 `taskkill` 参数不变性。

#### 为什么
- 这些都是平台中性的小整理：消除重复字符串与重复 `taskkill` 调用，同时参考本仓库 `app/secure_store.py` 已有 `set_backend()` 的轻量扩展思路，让衍生版本可以通过外部装配覆写默认字体、注入网盘引擎环境变量或替换进程结束方式，而无需直接改动这 5 个上游文件。
- 全文无任何平台判断或非 Windows 业务逻辑，零维护负担。

#### 为什么不影响 Windows 和安卓
- **Windows**：
  - 默认字体仍为 `Microsoft YaHei UI` / `Consolas` / `Microsoft YaHei`，生成的样式表和 ASS 文件与改动前逐字一致；
  - `pan.extra_env` 默认为 `None`，`subprocess.Popen` 仍收到 `env=None`；
  - `_kill_pid(pid)` / `_kill_pid(pid, force=True)` 执行的 `taskkill /PID <pid>` 与 `taskkill /F /T /PID <pid>` 参数及 `CREATE_NO_WINDOW` 标志与改动前完全一致。
- **安卓**：`app/theme.py`、`app/settings_dialog.py`、`app/pan.py` 不在安卓端运行；`app/danmaku.py` 与 `app/browser.py` 无新增导入，默认行为完全不变，`AndroidSyncListTest` 通过。

#### 怎么测的
- `python -m compileall -q app android/app/src/main/python tools`：通过。
- `python tools/test_app_update.py`：44 / 44 通过。
- `python tools/test_core_offline.py`：265 项运行全部通过（`skipped=17`，新增的 4 项 `NeutralHooksTest` 全部实际执行并通过）。
