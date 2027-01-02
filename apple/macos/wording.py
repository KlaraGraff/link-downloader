"""各系统不一样的小事都放在这里：数据放哪、程序文件名、打开文件、界面上的说法。

macOS 移植版新增的文件。别的模块只调这里的函数，不自己判断系统；要用到 macOS 系统接口的在 mac.py。
这个文件电脑版和安卓版共用，只能用标准库。
"""
import os
import subprocess
import sys

WIN = os.name == 'nt'
MAC = sys.platform == 'darwin'
DESKTOP = WIN or MAC                # 有内置浏览器、Deno 等电脑版才有的功能
EXE = '.exe' if WIN else ''         # 自带程序的文件名后缀


def data_base():
    """放用户数据的地方：Windows 是 %APPDATA%，macOS 是 ~/Library/Application Support。
    设了环境变量 APPDATA 就用它（测试、想把数据放别处时用，三个系统都认）。"""
    if os.environ.get('APPDATA'):
        return os.environ['APPDATA']
    home = os.path.expanduser('~')
    return os.path.join(home, 'Library', 'Application Support') if MAC else home


def open_path(path):
    """用默认程序打开文件、文件夹或网址（相当于双击）"""
    if not path:
        return
    if WIN:
        os.startfile(path)
    else:
        path = os.fspath(path)
        if not path.startswith(('http://', 'https://')):
            path = os.path.abspath(path)        # 不会被当成 open 的参数
        subprocess.Popen(['/usr/bin/open' if MAC else 'xdg-open', path],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def select_file(path):
    """在资源管理器 / 访达里显示这个文件并选中它"""
    if WIN:
        subprocess.Popen(['explorer', '/select,', os.path.normpath(path)])
    elif MAC:
        subprocess.Popen(['/usr/bin/open', '-R', os.path.abspath(path)],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        open_path(os.path.dirname(path))


# ---------------------------------------------------------------- 界面文字
# 原文是照 Windows 写的。按顺序替换，长的在前面。
# 「回收站」不能整个换掉：PikPak 的网盘里也有一个回收站。
_MAC_WORDS = (
    ('关着时下到的是没有弹幕的原视频；打开后下成什么样，由下面几项决定。和输入框下面的「弹幕」是同一个开关',
     '默认开启，下载原视频和单独的 .danmaku.ass 弹幕文件。Mac 内置播放器读取同名 XML 弹幕数据；IINA、VLC 等外部播放器加载 .danmaku.ass。与输入框下面的「弹幕」开关同步'),
    ('把弹幕按高帧率画进视频，任何播放器都和网页一样顺滑。关掉后另存一份 .danmaku.ass 弹幕文件，'
     'PotPlayer、VLC 打开视频时自动显示，可以在播放器里关',
     '默认关闭，可在 IINA 或 VLC 里加载 .danmaku.ass。打开后把弹幕画进视频，播放时无法关闭弹幕'),
    ('PotPlayer、VLC 打开视频时自动显示', '内置播放器读取同名 XML；外部播放器（如 IINA、VLC）加载该 .danmaku.ass 文件'),
    ('默认下的是**没有弹幕的原视频**。想要弹幕就点亮「弹幕」开关：下成**弹幕版**——弹幕画进视频里，任何播放器都能看到，'
     '而且和网页版一样顺滑，不另外留原视频。',
     '默认下载**原视频和单独的 .danmaku.ass 弹幕文件**。Mac 内置播放器读取同名 XML 弹幕数据；外部播放器（如 IINA、VLC）加载 .danmaku.ass。只要原视频就关掉「弹幕」。'),
    ('想两个都留、想在播放器里随时开关弹幕、嫌弹幕太多挡画面', '想把弹幕画进视频，或调整弹幕显示范围'),
    ('2.8.0 起，新安装的默认只下原视频。从旧版升级上来的保持原来的设置（旧版默认是橙色），所以下到的可能还带着弹幕。',
     'Mac 默认下载原视频和单独的 .danmaku.ass 弹幕文件。内置播放器读取同名 XML；外部播放器（如 IINA、VLC）加载 .danmaku.ass。升级后保留已保存的设置。'),
    ('要弹幕：点亮「弹幕」，下成**弹幕版**：弹幕画进视频里，什么播放器都能看到，不另外留原视频。',
     '要**弹幕版**：点亮「弹幕」，再到 设置 → 字幕与弹幕 打开「生成『弹幕版』视频」，把弹幕画进视频。'),
    ('两个都要：设置 → 字幕与弹幕 → 打开「生成弹幕版后保留原视频」。',
     '弹幕版和原视频都要：再打开「生成弹幕版后保留原视频」。'),
    ('PotPlayer、VLC 打开视频时会自动显示，在播放器的字幕菜单里关掉就没有了。',
     'Mac 内置播放器读取同名 XML；外部播放器（如 IINA、VLC）加载 .danmaku.ass，在播放器的字幕菜单里开关弹幕。'),
    ('安装版请用完整安装包修复，免安装版请重新解压整个压缩包。请保留所有配套文件。', '请重新下载 DMG，把软件拖进「应用程序」替换。'),
    ('请用完整安装包修复，免安装版请重新解压整个压缩包', '请重新下载 DMG，把软件拖进「应用程序」替换'),
    ('WinError 或退出码、Windows 版本和处理器型号', '退出码、macOS 版本和处理器型号'),
    ('多半是安全软件拦了它，或者开了 Windows 的「受控制的文件夹访问」。', '多半是安全软件拦了它，或者没有允许软件访问这个文件夹。'),
    ('指定已安装的 .exe 程序', '指定已安装的应用'),
    ('用 Windows 自带的加密保存在本机，只有当前 Windows 用户能解开', '加密保存在本机，密钥放在系统的「钥匙串」里，只有当前 Mac 用户能解开'),
    ('用 Windows 自带的加密（只有当前 Windows 用户能解开）', '加密保存，密钥放在系统的「钥匙串」里（只有当前 Mac 用户能解开）'),
    ('电脑上用 Windows 加密保存', '电脑上加密保存，密钥在系统的「钥匙串」里'),
    ('只有当前 Windows 用户能解开', '只有当前 Mac 用户能解开'),
    ('Windows 防火墙可能问要不要允许', 'macOS 可能问要不要允许'),
    ('Windows 自带的「电影和电视」「媒体播放器」', 'macOS 自带的 QuickTime Player'),
    ('Windows 自带的「媒体播放器」、VLC', 'IINA、VLC'),
    ('Windows 自带的播放器要在字幕菜单里手动选这个文件', 'QuickTime Player 不支持外挂字幕'),
    ('PotPlayer、VLC、MPC-HC', 'IINA、VLC'),
    ('PotPlayer、VLC', 'IINA、VLC'),
    ('PotPlayer', 'IINA'),
    ('%APPDATA%\\VideoDownloader', '~/Library/Application Support/VideoDownloader'),
    ('下载\\链接解析下载器', '下载/链接解析下载器'),
    ('Windows 用户名', 'Mac 用户名'),
    ('用 Windows 的系统代理', '用 macOS 的系统代理'),
    ('跟随 Windows 的', '跟随 macOS 的'),
    ('微软雅黑', '苹方'),
    ('移到回收站（可以从回收站恢复）', '移到废纸篓（可以从废纸篓恢复）'),
    ('资源管理器缩略图', '访达的缩略图'),
    ('资源管理器', '访达'),
    ('缩小到右下角托盘', '收起来，图标留在右上角菜单栏'),
    ('缩小到托盘', '收到菜单栏'),
    ('右键托盘图标选', '点菜单栏图标选'),
    ('托盘菜单', '菜单栏图标'),
    ('托盘图标', '菜单栏图标'),
    ('托盘', '菜单栏'),
    ('窗口右上角的关闭', '窗口左上角的关闭'),
    ('Ctrl / Alt / Win', 'Ctrl / Option / Cmd'),
    ('Ctrl+Alt+', 'Ctrl+Option+'),          # 全局快捷键：Mac 上就是 Control + Option
    ('Ctrl+V', '⌘V'),
    ('Ctrl+K', '⌘K'),
    ('Ctrl+L', '⌘L'),
    ('Ctrl+C', '⌘C'),
    ('Ctrl+F', '⌘F'),
    ('Ctrl+,', '⌘,'),
    ('做完以后窗口会自己收起来，接着往下走。没有弹出验证、网页能正常看的，或者做完了窗口还在：', '做完以后，'),       # Mac 上读不到别的软件的窗口标题
    ('电脑版会单独开一个浏览器窗口，做完自己收起来', '会单独开一个浏览器窗口，做完后关掉它'),
)


def wording(text):
    """把照 Windows 写的说明换成这个系统的说法；不是 macOS 时原样返回。"""
    if MAC and text:
        for a, b in _MAC_WORDS:
            if a in text:
                text = text.replace(a, b)
    return text


_WORDING_HINTS = (
    'Windows', 'PotPlayer', 'APPDATA', '下载\\', '微软雅黑', '回收站', '资源管理器',
    '托盘', '右上角的关闭', 'Ctrl', '弹幕', '安装包修复', 'WinError', '.exe', '自己收起来',
)


def needs_wording(text):
    return bool(text) and any(h in text for h in _WORDING_HINTS)


def install_qt_wording_filter(qt_app):
    """在 QApplication 上安装轻量级 QEvent.Polish 过滤器，幂等替换未改写的 Windows 文案。
    每个控件首次显示前仅触发一次，且无命中关键词时直接短路，不阻塞主线程。"""
    if not MAC or qt_app is None or getattr(qt_app, '_ld_wording_filter', None) is not None:
        return getattr(qt_app, '_ld_wording_filter', None)
    from PySide6.QtCore import QEvent, QObject
    from PySide6.QtWidgets import QAbstractButton, QComboBox, QLabel, QLineEdit, QWidget

    class _WordingFilter(QObject):
        def eventFilter(self, obj, ev):
            if ev.type() == QEvent.Polish and isinstance(obj, QWidget):
                if isinstance(obj, (QLabel, QAbstractButton)):
                    t = obj.text()
                    if needs_wording(t):
                        nt = wording(t)
                        if nt != t:
                            obj.setText(nt)
                elif isinstance(obj, QLineEdit):
                    pt = obj.placeholderText()
                    if needs_wording(pt):
                        npt = wording(pt)
                        if npt != pt:
                            obj.setPlaceholderText(npt)
                elif isinstance(obj, QComboBox):
                    for i in range(obj.count()):
                        it = obj.itemText(i)
                        if needs_wording(it):
                            nit = wording(it)
                            if nit != it:
                                obj.setItemText(i, nit)
                tip = obj.toolTip()
                if needs_wording(tip):
                    ntip = wording(tip)
                    if ntip != tip:
                        obj.setToolTip(ntip)
            return False

    flt = _WordingFilter(qt_app)
    qt_app.installEventFilter(flt)
    qt_app._ld_wording_filter = flt
    return flt

