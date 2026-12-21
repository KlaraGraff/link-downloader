"""Optional macOS playback actions shared by the task and history menus."""

import os
import sys
from typing import NamedTuple


class _Option(NamedTuple):
    kind: str
    convert: str


class _Task(NamedTuple):
    status: str
    option: _Option
    filepath: str
    burned_path: str
    danmaku_xml: str


class _History(NamedTuple):
    kind: str
    count: int
    filepath: str
    quality: str
    exists: bool
    missing: bool


def _status(window, status):
    if status == "requestQuit":
        window._quit()
    elif status == "missing":
        window.notify("无法读取视频，请检查文件是否已移动或删除", "error")
    elif status in ("unavailable", "invalidRequest", "noMovie", "unplayable", "playbackFailed"):
        window.notify("播放器不可用，请在任务列表中选择「打开文件」，或在历史记录中选择「打开」", "error")


def _play(window, snapshot):
    from apple.macos.player_client import PlayerClient

    if getattr(window, "_shutting_down", False):
        return
    if getattr(window, "_player_client", None) is None:
        window._player_client = PlayerClient(window.bridge.ui_call.emit, lambda status: _status(window, status))
    # PlayerClient resolves paths and XML on its own worker.
    window._player_client.play(snapshot)


def _add_play_action(self, menu, source, record, exists=None):
    from apple.macos.player_target import candidate
    from app import icons
    from app.theme import c

    if source == "task":
        option = _Option(record.option.kind, record.option.convert)
        snapshot = _Task(record.status, option, record.filepath, record.burned_path, record.danmaku_xml)
    else:
        snapshot = _History(record.get("kind"), record.get("count", 0), record["filepath"],
                            record.get("quality"), exists, record.get("missing", False))
    if candidate(snapshot):
        menu.addAction(icons.icon("play", c("text2")), "播放", lambda: _play(self, snapshot))


def _stop_player(self):
    client = getattr(self, "_player_client", None)
    if client is not None:
        self._player_client = None
        client.stop()


def install(window_class):
    if sys.platform == "darwin" and os.environ.get("LD_MAC_PLAYER") != "0":
        window_class._add_play_action = _add_play_action
        window_class._stop_player = _stop_player
