import sys

APP_NAME = '链接解析下载器'
APP_VERSION = '2.8.1'
MAC_RELEASE = 2
DISPLAY_VERSION = f'{APP_VERSION}-mac.{MAC_RELEASE}' if sys.platform == 'darwin' else APP_VERSION
