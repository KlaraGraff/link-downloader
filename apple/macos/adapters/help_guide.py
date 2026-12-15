"""macOS adapter for upstream `app/help_guide.py` (Gatekeeper FAQ + wording rewrite)."""

from __future__ import annotations

from apple.macos.wording import wording

_installed = False

_WIN_SMARTSCREEN_PREFIX = "Windows 提示「已保护你的电脑」"
_MAC_GATEKEEPER_ITEM = {
    "t": "macOS 提示「无法验证开发者」/ 打不开",
    "pc": (
        "· 软件没有苹果的开发者签名。第一次打开被拦住时：系统设置 → 隐私与安全性，往下找到「链接解析下载器」，点「仍要打开」。\n"
        "· 弹出「想要使用钥匙串中的机密信息」：里面是加密登录信息用的密钥，点「始终允许」。重新打包或换了新版本会再问一次。\n"
        "· 这是非官方的 Mac 移植版，需要 Apple 芯片和 macOS 15 或更新的系统。"
    ),
}


def install() -> None:
    global _installed
    if _installed:
        return
    from app import help_guide

    orig_text = help_guide._text

    def mac_text(e, platform):
        text = orig_text(e, platform)
        return wording(text) if platform == "pc" else text

    def mac_items(entries, platform):
        if platform == "pc":
            mapped = []
            for e in entries:
                if str(e.get("t", "")).startswith(_WIN_SMARTSCREEN_PREFIX):
                    mapped.append({**e, **_MAC_GATEKEEPER_ITEM})
                else:
                    mapped.append(e)
            entries = mapped
        return [(e["t"], mac_text(e, platform)) for e in entries if mac_text(e, platform)]

    help_guide._text = mac_text
    help_guide.items = mac_items
    _installed = True
