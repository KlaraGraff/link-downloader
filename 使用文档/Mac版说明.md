# Mac 版说明（非官方移植）

> 使用前请先读 [Apple 版使用条款与免责声明](Apple版使用条款与免责声明.md)：只限合法、合理的个人用途，严禁用于侵权和其他违法用途。

在 [MoyerZhang-Claude/link-downloader](https://github.com/MoyerZhang-Claude/link-downloader) 2.8.1 的基础上移植，2026 年 12 月修改。Mac 移植由 [look00002a-web](https://github.com/look00002a-web/link-downloader) 完成，现在由 [KlaraGraff/link-downloader](https://github.com/KlaraGraff/link-downloader) 维护和发布。原作者不提供 Mac 版支持，Mac 上的问题请不要去原项目反馈。许可证仍是 GPL-3.0：把打包好的软件发给别人时，要同时提供这份修改过的源代码，保留原作者署名。

## 安装

需要 Apple 芯片、macOS 15 或更新。到 [发布页](https://github.com/KlaraGraff/link-downloader/releases) 下载对应版本的 `LinkDownloader-<版本>-mac.<N>-macos-arm64.dmg`（同一次 Apple 合并发布 `v<版本>-apple.<N>` 中同时提供 macOS DMG 与 iOS 侧载 IPA），打开后把「链接解析下载器」拖进「应用程序」。

软件没有苹果的开发者签名，从网上下载或别人发来的会被拦住：系统设置 → 隐私与安全性 → 点「仍要打开」。

## 和 Windows 版不一样的地方

| | Mac 版 |
| --- | --- |
| 数据文件夹 | `~/Library/Application Support/VideoDownloader` |
| 登录信息 | AES-256-GCM 加密，密钥在系统钥匙串里（名字是 LinkDownloader）。和 Windows 版的数据不通用，要重新登录 |
| 关闭窗口 | 收到右上角菜单栏，下载继续；点程序坞图标重新打开，⌘Q 退出 |
| 全局快捷键 | 默认 Control + Option + D |
| 网站登录 | 用电脑上的 Edge、Chrome 或 Brave（不支持 Safari） |
| 软件更新 | 没有自动更新；解析内核（yt-dlp）和 YouTube 组件（Deno）照常在线更新 |
| Telegram | 自己编译的没有内置 API 凭据，要在登录窗口里填，申请方法见 [开发说明](开发说明.md#telegram-的-api-凭据) |

## 自己打包

1. Python 3.13：`python3.13 -m venv .venv`，再 `.venv/bin/python -m pip install -r requirements.txt -r apple/macos/requirements-mac.txt`
2. [Go](https://go.dev/dl/)，版本见 `pan/go.mod`
3. 把 `ffmpeg`、`ffprobe` 放进 `ffmpeg/`。要带 libass 的静态版（Homebrew 默认的不带），用的是 [Martin Riedl 的 9.1 版](https://ffmpeg.martin-riedl.de/)
4. 运行 `./apple/macos/package.sh`，结果在 `dist/LinkDownloader-<版本>-mac.<N>-macos-arm64.dmg`

测试：`.venv/bin/python tools/test_mac.py`（移植部分，会短暂打开浏览器窗口），另外两个测试见开发说明。

移植用到的系统接口都在 `app/mac.py` 和 `app/osutil.py`。

## 签名和公证（有 Apple 开发者账号时）

1. 在「钥匙串访问」中安装 `Developer ID Application` 证书，可用 `security find-identity -v -p codesigning` 查看完整证书名称
2. 首次公证前存一次凭据（按提示输入 App 专用密码）：`xcrun notarytool store-credentials linkdownloader-notary --apple-id <你的AppleID> --team-id <TEAMID>`
3. 按上面步骤运行 `./apple/macos/package.sh`，生成 `dist/链接解析下载器.app`
4. 执行签名和公证：`SIGN_ID='Developer ID Application: …' apple/macos/sign_and_notarize.sh`（如自定义了凭据名，可加 `NOTARY_PROFILE=<名称>`）
5. 生成的 `dist/LinkDownloader-<版本>-mac.<N>-macos-arm64.dmg` 已附带公证票据，双击打开不会再弹出 Gatekeeper 拦截提示（完整 Apple 合并发布流程见 `apple/RELEASING.md`）
