"""macOS adapter for the About page: adds the Terms of Use / Disclaimer summary
and a native in-app Markdown viewer without growing upstream patch P09.
"""

from __future__ import annotations

import os

TERMS_GITHUB_URL = (
    "https://github.com/KlaraGraff/link-downloader/blob/apple/"
    "%E4%BD%BF%E7%94%A8%E6%96%87%E6%A1%A3/"
    "Apple%E7%89%88%E4%BD%BF%E7%94%A8%E6%9D%A1%E6%AC%BE%E4%B8%8E%E5%85%8D%E8%B4%A3%E5%A3%B0%E6%98%8E.md"
)
TERMS_LINK_LABEL = "完整的使用条款与免责声明"
TERMS_SECTION_TITLE = "使用条款与免责声明"
TERMS_REL_PATH = os.path.join("使用文档", "Apple版使用条款与免责声明.md")

TERMS_SUMMARY_LINES = (
    "· 仅限合法个人用途：仅可下载本人依法享有权利、获权利人明确授权，或法律允许的少量个人学习/研究内容。",
    "· 严禁侵权传播、绕过 DRM/付费墙/会员或地区限制、批量抓取爬虫、侵犯他人隐私及下载传播违法内容。",
    "· 本软件仅作为工具，不提供或存储第三方内容，使用产生的一切法律责任由用户自行承担。",
    "· 软件按「现状」免费提供，不提供任何担保；下载、安装或使用即表示同意本条款。",
)
TERMS_SUMMARY_TEXT = "\n".join(TERMS_SUMMARY_LINES)

_installed = False


def resolve_relative_links(markdown_text: str) -> str:
    return (
        markdown_text.replace(
            "(../README.md#使用条款与免责声明)",
            "(https://github.com/KlaraGraff/link-downloader/blob/apple/README.md#%E4%BD%BF%E7%94%A8%E6%9D%A1%E6%AC%BE%E4%B8%8E%E5%85%8D%E8%B4%A3%E5%A3%B0%E6%98%8E)",
        ).replace(
            "(../LICENSE)",
            "(https://github.com/KlaraGraff/link-downloader/blob/apple/LICENSE)",
        )
    )


def find_terms_markdown_path() -> str | None:
    """Locate the bundled `使用文档/Apple版使用条款与免责声明.md` in dev or frozen builds."""
    from app.config import ROOT

    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    for base in (ROOT, repo_root):
        candidate = os.path.join(base, TERMS_REL_PATH)
        if os.path.isfile(candidate):
            return candidate
    return None


def load_terms_markdown() -> str:
    path = find_terms_markdown_path()
    if not path:
        return ""
    try:
        with open(path, encoding="utf-8") as f:
            return resolve_relative_links(f.read())
    except OSError:
        return ""


def open_terms_url() -> None:
    from PySide6.QtCore import QUrl
    from PySide6.QtGui import QDesktopServices

    QDesktopServices.openUrl(QUrl(TERMS_GITHUB_URL))


def build_terms_dialog(host, markdown_text: str | None = None):
    """Build a native themed in-app Dialog displaying the full terms Markdown."""
    from PySide6.QtWidgets import QTextBrowser

    from app import theme, ui

    md = load_terms_markdown() if markdown_text is None else markdown_text
    if not md:
        return None

    dlg = ui.Dialog(host, TERMS_SECTION_TITLE, width=640)
    viewer = QTextBrowser()
    viewer.setObjectName("termsViewer")
    viewer.setReadOnly(True)
    viewer.setOpenExternalLinks(True)
    viewer.setMarkdown(md)
    viewer.setMinimumHeight(380)
    viewer.setMaximumHeight(460)
    p = theme.P
    viewer.setStyleSheet(
        f"QTextBrowser#termsViewer {{ "
        f"background: {p['subtle']}; color: {p['text']}; "
        f"border: 1px solid {p['border']}; border-radius: 10px; "
        f"padding: 12px 14px; font-size: {theme.fs(13)}px; "
        f"}}"
    )
    dlg.terms_viewer = viewer
    dlg.body.addWidget(viewer)
    dlg.add_button("在 GitHub 查看", "github", "link", left=True)
    dlg.add_button("关闭", "close", "primary")
    return dlg


def show_terms_dialog(panel) -> None:
    host = getattr(getattr(panel, "win", None), "central", None)
    if host is None:
        open_terms_url()
        return
    dlg = build_terms_dialog(host)
    if dlg is None:
        open_terms_url()
        return
    if dlg.exec() == "github":
        open_terms_url()


def _build_terms_section(panel):
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QHBoxLayout, QPushButton, QVBoxLayout

    from app import settings_dialog, theme

    box = settings_dialog._clear()
    box.setObjectName("aboutTermsSection")
    v = QVBoxLayout(box)
    v.setContentsMargins(0, 22, 0, 0)
    v.setSpacing(0)

    v.addWidget(settings_dialog._label(TERMS_SECTION_TITLE, "sectionTitle"))
    v.addSpacing(8)

    summary = settings_dialog._label(TERMS_SUMMARY_TEXT, "dialogText", wrap=True)
    summary.setTextInteractionFlags(Qt.TextSelectableByMouse)
    summary.setStyleSheet(f"font-size: {theme.fs(13)}px;")
    v.addWidget(summary)
    v.addSpacing(8)

    row = QHBoxLayout()
    row.setContentsMargins(0, 0, 0, 0)
    row.setSpacing(10)

    link_btn = QPushButton(TERMS_LINK_LABEL)
    link_btn.setObjectName("aboutTermsLink")
    link_btn.setCursor(Qt.PointingHandCursor)
    link_btn.setFocusPolicy(Qt.NoFocus)
    link_btn.setStyleSheet(
        f"QPushButton#aboutTermsLink {{ "
        f"background: transparent; border: none; padding: 2px 0; "
        f"color: {theme.P['accent']}; font-size: {theme.fs(13)}px; font-weight: 500; "
        f"text-decoration: underline; text-align: left; "
        f"}} "
        f"QPushButton#aboutTermsLink:hover {{ color: {theme.P['accent_hover']}; }}"
    )
    link_btn.clicked.connect(lambda: show_terms_dialog(panel))
    row.addWidget(link_btn, 0, Qt.AlignLeft)
    row.addStretch(1)
    v.addLayout(row)

    panel.about_terms_summary = summary
    panel.about_terms_link = link_btn
    return box


def _find_insert_index(lay) -> int:
    """Insert right after the intro paragraph (before '致谢'), or before the bottom buttons."""
    from PySide6.QtWidgets import QLabel

    for i in range(lay.count()):
        item = lay.itemAt(i)
        w = item.widget() if item is not None else None
        if isinstance(w, QLabel) and w.objectName() == "sectionTitle" and w.text() == "致谢":
            # Keep the spacing item right before '致谢' so spacing stays uniform
            return max(0, i - 1) if i > 0 and lay.itemAt(i - 1).spacerItem() is not None else i
    return max(0, lay.count() - 2)


def install() -> None:
    """Wrap `SettingsPanel._page_about` to inject the Terms & Disclaimer section."""
    global _installed
    if _installed:
        return
    from app import settings_dialog

    orig_page_about = settings_dialog.SettingsPanel._page_about

    def mac_page_about(self, lay):
        orig_page_about(self, lay)
        section = _build_terms_section(self)
        lay.insertWidget(_find_insert_index(lay), section)

    settings_dialog.SettingsPanel._page_about = mac_page_about
    _installed = True
