"""电脑版下载状态变化。界面只提供存盘、上传、提示等动作，这里不加载 Qt。"""
import logging

from . import core

log = logging.getLogger(__name__)


def update(host, task):
    """旧任务的延迟通知不应影响同 ID 的新任务。"""
    if host.manager.contains(task):
        cards = host._task_cards
        try:
            if not cards.defer:
                cards.ensure(task)  # 旧路径先插卡片，状态回调（含存盘定时器）才能看到它们
        finally:
            # 卡片创建失败也要处理状态变化，尤其是启动存盘计时器。
            advance(host._prev_status, task, host._on_status_changed)
            if task.files.unsaved:      # 连接慢时，隐藏目录和清单在状态变化那次存盘之后才建
                task.files.unsaved = False
                host._tasks_save_timer.start()
        if task.id in host._dropping and task.status not in (core.QUEUED, core.PAUSED, core.RUNNING, core.MERGING):
            host._dropping.discard(task.id)
            if task.status == core.CANCELED:        # 来不及停、还是下完了的，或者失败了的，留在列表里
                host._remove_task(task)
                return
        if cards.defer:
            cards.ensure(task)
        host._follow(task)
        cards.refresh(task)


def remove(host, task):
    if not host.manager.remove(task):
        return False
    # 刚写完就清空已完成时，排队的刷新会忽略已移除的任务。先处理这一次完成。
    if task.status == core.DONE and task.id in host._prev_status:
        advance(host._prev_status, task, host._on_status_changed)
    host._prev_status.pop(task.id, None)
    host._tasks_save_timer.start()
    host._task_cards.remove(task)
    return True


def advance(previous, task, on_change):
    s = task.status
    prev = previous.get(task.id)
    if prev != s:
        previous[task.id] = s
        on_change(task, prev)


def on_status_changed(host, task, prev, warning, *, status=None):
    pending = getattr(host, '_restored_failures', None)
    if pending is not None:
        pending.discard(task.id)
    host._tasks_save_timer.start()
    s = task.status if status is None else status
    task.in_history = False             # 重新下的，写过的是上一次的
    if s in (core.DONE, core.EXISTS) and prev is not None and prev not in (core.DONE, core.EXISTS):
        host._first_time_hint(task)
    if s in (core.DONE, core.EXISTS) and prev not in (core.DONE, core.EXISTS):
        if host.history and task.filepath:
            # 写历史（要读文件大小、写数据库）放到后台，写完再更新「已下载」标记、侧边栏和历史页
            host._bg(lambda: _record(host, task), lambda _r: host._download_recorded(task), '写入下载历史')
        if getattr(task, 'cloud', False) and task.cloud_account and task.cloud_account == host.cloud_account():
            host.cloud_upload_task(task)
        if s == core.DONE:
            host._batch_done += 1
            if host.settings.notify_done and not host.isActiveWindow():
                host._tray_message('直播录好了' if task.live else '下载完成', task.video.title)
    elif s == core.FAILED and prev != core.FAILED:
        _notify_failed(host, task, warning)
    if s in (core.DONE, core.EXISTS, core.FAILED, core.CANCELED, core.PAUSED):
        host._check_all_done()


def _record(host, task):
    host.history.add(task)
    task.in_history = True


def record_finished(host):
    """退出时：最后几秒才下完的，界面收不到通知；还排着没写的历史也不会再写。补上，不然任务列表和下载历史里都没有它。"""
    for task in list(host.manager.tasks):
        if host.history and task.status in (core.DONE, core.EXISTS) and task.filepath and not getattr(task, 'in_history', False):
            try:
                _record(host, task)
            except Exception as exc:
                log.warning('退出时写入下载历史失败：%s', type(exc).__name__)


def _notify_failed(host, task, warning):
    try:
        if host.settings.notify_done and not host.isActiveWindow():
            host._tray_message('下载失败', f'{task.video.title}\n{task.error}', warning)
    except Exception as exc:
        log.warning('无法显示下载失败通知：%s', type(exc).__name__)


def restore_batch(host, tasks, warning):
    """恢复的状态是初始值。保留失败提示，整批只存盘、检查完成一次。"""
    # 界面回调可能抛错，也可能触发退出存盘。先登记整批，避免只存下前几项。
    host._restored_failures = set()
    for task in tasks:
        host.manager.register_restored(task, host._prev_status)
        if task.status == core.FAILED:
            host._restored_failures.add(task.id)
    host._tasks_registered = True
    if not tasks:
        return
    for task in tasks:
        try:
            host.manager.on_update(task)
        except Exception as exc:
            log.warning('无法显示恢复的任务：%s', type(exc).__name__)
        # 前一条通知期间可能继续下载，实时状态变化已接管该任务的提示。
        if task.id in host._restored_failures:
            host._restored_failures.remove(task.id)
            _notify_failed(host, task, warning)
    # 旧版 tasks.json 里可能有明文 Cookie，立即按新格式重写。
    host._save_tasks(wait=False)
    host._check_all_done()
