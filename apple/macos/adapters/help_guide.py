"""macOS adapter for upstream `app/help_guide.py` (Gatekeeper FAQ + wording rewrite)."""

from __future__ import annotations

from apple.macos.wording import wording

_installed = False

_WIN_SMARTSCREEN_PREFIX = "Windows 提示「已保护你的电脑」"
_AI_PREFIX = "让 AI 工具帮你下载"          # the helper program exists for Windows only (app/ai_assistant.py)
_MAC_GATEKEEPER_ITEM = {
    "t": "macOS 提示「无法验证开发者」/ 打不开",
    "pc": (
        "· 软件没有苹果的开发者签名。第一次打开被拦住时：系统设置 → 隐私与安全性，往下找到「链接解析下载器」，点「仍要打开」。\n"
        "· 弹出「想要使用钥匙串中的机密信息」：里面是加密登录信息用的密钥，点「始终允许」。重新打包或换了新版本会再问一次。\n"
        "· 这是非官方的 Mac 移植版，需要 Apple 芯片和 macOS 15 或更新的系统。"
    ),
}

_UPDATE_PREFIX = "更新软件：在哪里更新？"
_MAC_UPDATE_TEXT = (
    "· 在设置 → 关于 → 致谢，点「查看或收起」可离线阅读随包许可原文。\n"
    "· 有新版本时，左下角头像上面会出现「新版本 … · 查看」；也可以到 设置 → 关于 点「检查更新」。\n"
    "· Mac 版在浏览器里打开下载页，下载新的 DMG，退出软件后把新版拖进「应用程序」，选「替换」。设置、登录、历史记录都还在。"
)
# Lines about parts that only the Windows version has.
_WIN_ONLY_LINES = ("· 下载时，任务栏的软件图标上显示总进度",)


def install() -> None:
    global _installed
    if _installed:
        return
    from app import help_guide

    orig_text = help_guide._text

    def mac_text(e, platform):
        text = orig_text(e, platform)
        if platform != "pc":
            return text
        return wording("\n".join(x for x in text.split("\n") if not x.startswith(_WIN_ONLY_LINES)))

    def mac_items(entries, platform):
        if platform == "pc":
            mapped = []
            for e in entries:
                if str(e.get("t", "")).startswith(_AI_PREFIX):
                    continue
                if str(e.get("t", "")).startswith(_WIN_SMARTSCREEN_PREFIX):
                    mapped.append({**e, **_MAC_GATEKEEPER_ITEM})
                elif str(e.get("t", "")).startswith(_UPDATE_PREFIX):
                    mapped.append({**e, "pc": _MAC_UPDATE_TEXT})
                else:
                    mapped.append(e)
            entries = mapped
        return [(e["t"], mac_text(e, platform)) for e in entries if mac_text(e, platform)]

    help_guide._text = mac_text
    help_guide.items = mac_items
    _installed = True
