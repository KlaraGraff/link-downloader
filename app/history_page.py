"""解析和下载历史、分区菜单、筛选与已下载标记。"""
import bisect
import datetime
import logging
import os
import shiboken6
from PySide6.QtCore import QItemSelection, QItemSelectionModel, QPoint, Qt, QTimer
from PySide6.QtGui import QGuiApplication, QKeySequence, QShortcut
from PySide6.QtWidgets import QApplication, QFrame, QHBoxLayout, QLineEdit, QListView, QVBoxLayout
from . import comments, core, icons, ui
from .folder_dialog import FolderDialog, TextDialog
from .history import PAN, VIDEO
from .task_files import renumbered, signature
from .theme import c
from .titlebar import MAC
from .ui import Chip, HLine
from .fmt import fmt_ago
from .ui_kit import COLUMN, button, label, clear_widget, centered, scroll_area
from .history_rows import HistoryRow, ParseRow
from .history_bounded import HistoryDelegate, HistoryListView, HistoryModel, prepare_rows, enabled as bounded_history_enabled

log = logging.getLogger('app')


class HistoryPage:
    def _item_menu(self, h, pos, after=None):
        """一条下载记录的菜单（侧边栏、历史记录、搜索里通用）：打开、重命名、移至分区……"""
        m = ui.popup_menu(self)
        ic = lambda name: icons.icon(name, c('text2'))   # noqa: E731
        exists = bool(h['filepath']) and os.path.exists(h['filepath'])
        if add_play := getattr(self, '_add_play_action', None):
            add_play(m, 'history', h, exists)
        a = m.addAction(ic('play_circle'), '打开', lambda: self._open_recent(h))
        a.setEnabled(exists)
        a = m.addAction(ic('folder'), '打开所在文件夹', lambda: self.reveal(h['filepath']))
        a.setEnabled(exists)
        if h.get('id') and (h.get('kind') or VIDEO) == VIDEO:
            m.addAction(ic('info'), '详细信息…', lambda: self._show_details(h))
        m.addSeparator()
        m.addAction(ic('edit'), '重命名…', lambda: self._rename_record(h))
        sub = m.addMenu(ic('folder_move'), '移至分区')
        kind = h.get('kind') or VIDEO
        for s in (self.history.sections(kind) if self.history else []):
            here = h.get('section_id') == s['id']
            a = sub.addAction(ic(s['icon']), s['name'] + ('（当前）' if here else ''),
                              lambda sid=s['id']: self._move_record(h, sid))
            a.setEnabled(not here)
        sub.addSeparator()
        sub.addAction(ic('folder_plus'), '新建分区…', lambda: self._new_section(move=h, kind=kind))
        if h.get('section_id'):
            sub.addAction(ic('x'), '移出分区', lambda: self._move_record(h, None))
        m.addSeparator()
        m.addAction(ic('refresh'), '重新解析', lambda: self._reparse_url(h['url'], renew=True))
        m.addAction(ic('copy'), '复制原链接', lambda: QGuiApplication.clipboard().setText(h['url']))
        if comments.supported(h['url']):
            m.addAction(ic('chat'), '抓取评论…', lambda: self.open_comments(h['url'], h.get('title') or ''))
        self.cloud_record_menu(m, h)
        m.addSeparator()
        m.addAction(ic('trash'), '从历史中删除', lambda: self._delete_history(h['id']))
        m.exec(pos)
        if after:
            after()

    def _show_details(self, h):
        from . import library_ui
        library_ui.show_details(self, h)

    def _parse_menu(self, rec, pos, after=None):
        """一条解析记录的菜单（历史记录、网盘分区、搜索里通用）：重新解析、重命名、移至分区……"""
        m = ui.popup_menu(self)
        ic = lambda name: icons.icon(name, c('text2'))   # noqa: E731
        m.addAction(ic('refresh'), '重新解析', lambda: self._reparse_record(rec, renew=True))
        m.addAction(ic('copy'), '复制链接', lambda: QGuiApplication.clipboard().setText(rec['url']))
        if rec['kind'] != PAN and comments.supported(rec['url']):
            m.addAction(ic('chat'), '抓取评论…', lambda: self.open_comments(rec['url'], rec.get('title') or ''))
        m.addSeparator()
        m.addAction(ic('edit'), '重命名…', lambda: self._rename_parse(rec))
        if rec['kind'] == PAN:
            sub = m.addMenu(ic('folder_move'), '移至分区')
            for s in (self.history.sections(PAN) if self.history else []):
                here = rec.get('section_id') == s['id']
                a = sub.addAction(ic(s['icon']), s['name'] + ('（当前）' if here else ''),
                                  lambda sid=s['id']: self._move_parse(rec, sid))
                a.setEnabled(not here)
            sub.addSeparator()
            sub.addAction(ic('folder_plus'), '新建分区…', lambda: self._new_section(kind=PAN, move_parse=rec))
            if rec.get('section_id'):
                sub.addAction(ic('x'), '移出分区', lambda: self._move_parse(rec, None))
        m.addSeparator()
        m.addAction(ic('trash'), '删除这条记录', lambda: self._delete_parse(rec))
        m.exec(pos)
        if after:
            after()

    def _reparse_record(self, rec, renew=False):
        if self.search_panel is not None and self.search_panel.isVisible():
            self.search_panel.close_panel()
        self._reparse_url(rec['url'], renew)

    def _rename_parse(self, rec):
        what = '网盘分享' if rec['kind'] == PAN else '视频'
        dlg = TextDialog(self, '重命名', rec['title'] or '', placeholder=rec.get('orig_title') or '',
                         hint=f'只改软件里显示的名字。留空 = 恢复成{what}原来的标题。')
        if dlg.exec():
            self.history.rename_parse(rec['id'], dlg.value)
            self._after_history_change()
            self.notify('已重命名' if dlg.value else '已恢复原标题', 'ok')

    def _move_parse(self, rec, sid):
        self.history.move_parses([rec['id']], sid)
        self._after_history_change()
        name = self.sections.get(sid, {}).get('name') if sid else None
        self.notify(f'已移至「{name}」' if name else '已移出分区', 'ok')

    def _delete_parse(self, rec):
        self.history.delete_parse(rec['id'])
        self._remove_bounded_history_id(rec['id'], 'parses')
        self._after_history_change()

    def _record_parse(self, kind, pkey, title, platform, uploader, url, info='', count=0, size=0, soon=False):
        """解析成功后记一条解析记录（历史记录页；网盘分享还会放进网盘分区）。soon：见 History.add_parse"""
        if not self.history or not pkey:
            return
        try:
            self.history.add_parse(kind, pkey, title, platform, uploader, url, info, count, size, soon)
        except Exception as e:  # noqa: BLE001
            log.warning('写入解析记录失败: %s', e)
            return
        self._parse_timer.start()

    def _parses_recorded(self):
        self.history.commit()
        self._after_history_change()

    def _rename_record(self, h):
        dlg = TextDialog(self, '重命名', h['title'] or '', placeholder=h.get('orig_title') or '',
                         hint='只改软件里显示的名字，不会改动电脑上的视频文件。留空 = 恢复成视频原标题。')
        if dlg.exec():
            self.history.rename(h['id'], dlg.value)
            self._after_history_change()
            self.notify('已重命名' if dlg.value else '已恢复原标题', 'ok')

    def _move_record(self, h, sid):
        self.history.move([h['id']], sid)
        self._after_history_change()
        name = self.sections.get(sid, {}).get('name') if sid else None
        self.notify(f'已移至「{name}」' if name else '已移出分区', 'ok')

    def _new_section(self, move=None, kind=VIDEO, move_parse=None):
        what = '视频' if kind == VIDEO else '网盘'
        hidden = [s for s in self.sections.values() if s['kind'] == kind and s.get('hidden')]
        dlg = FolderDialog(self, f'新建{what}分区', hidden=hidden, on_restore=self._unhide_section)
        if not dlg.exec():
            return
        sid = self.history.create_section(dlg.name, dlg.icon, kind)
        self.sections[sid] = {'id': sid, 'name': dlg.name, 'icon': dlg.icon, 'platform': None, 'builtin': 0,
                              'count': 0, 'kind': kind}      # 侧边栏是后台刷新的：先记上，马上就能用
        if move:
            self.history.move([move['id']], sid)
        if move_parse:
            self.history.move_parses([move_parse['id']], sid)
            move = move_parse
        self.expanded_sections.add(sid)
        head = self.sec_headers[kind]
        if not head.open:
            head.open = True
            self.settings.extra['sections_open' if kind == VIDEO else 'pan_sections_open'] = True
        self._after_history_change()
        self.notify(f'已新建{what}分区「{dlg.name}」' + ('，已移进去' if move else '，右键记录可以「移至分区」'), 'ok')

    def _section_menu(self, s, pos):
        m = ui.popup_menu(self)
        ic = lambda name: icons.icon(name, c('text2'))   # noqa: E731
        m.addAction(ic('list'), f'查看全部（{s["count"]}）', lambda: self._show_section(s['id']))
        m.addSeparator()
        if s['builtin']:
            m.addAction(ic('edit'), '重命名分区…', lambda: self._edit_section(s))
            m.addAction(ic('eye_off'), '从侧边栏移除', lambda: self._hide_section(s))
            hint = m.addAction(f'{s["name"]} 的视频下载后会自动放进来' if s['kind'] == VIDEO
                               else f'解析过的{s["name"]}分享会自动放进来')
            hint.setEnabled(False)
        else:
            m.addAction(ic('edit'), '编辑分区…', lambda: self._edit_section(s))
            m.addAction(ic('trash'), '删除分区', lambda: self._delete_section(s))
        m.exec(pos)

    def _hide_section(self, s):
        """内置分区不能删（同平台的下载会自动放进去），但可以不在侧边栏显示"""
        self.history.set_section_hidden(s['id'], True)
        self._after_history_change()
        title = '视频分区' if s['kind'] == VIDEO else '网盘分区'
        self.notify(f'已从侧边栏移除「{s["name"]}」，里面的记录还在。想找回：点「{title}」右边的 +，再点「已移除」')

    def _side_header_menu(self, kind, pos):
        """「视频分区 / 网盘分区」标题的右键菜单：新建分区、找回移除的分区"""
        m = ui.popup_menu(self)
        ic = lambda name: icons.icon(name, c('text2'))   # noqa: E731
        title = '视频分区' if kind == VIDEO else '网盘分区'
        m.addAction(ic('folder_plus'), f'新建{title}…', lambda: self._new_section(kind=kind))
        hidden = [s for s in self.sections.values() if s['kind'] == kind and s.get('hidden')]
        if hidden:
            m.addSeparator()
            head = m.addAction('移除过的分区（点一下放回侧边栏）')
            head.setEnabled(False)
            for s in hidden:
                m.addAction(ic(s['icon']), s['name'], lambda s=s: self._unhide_section(s))
        m.exec(pos)

    def _unhide_section(self, s):
        self.history.set_section_hidden(s['id'], False)
        self._after_history_change()
        self.notify(f'「{s["name"]}」已放回侧边栏')

    def _edit_section(self, s):
        dlg = FolderDialog(self, '编辑分区', s['name'], s['icon'], icon_editable=not s['builtin'])
        if dlg.exec():
            self.history.update_section(s['id'], dlg.name, None if s['builtin'] else dlg.icon)
            self._after_history_change()

    def _delete_section(self, s):
        if not ui.confirm(self, f'删除分区「{s["name"]}」？', '里面的记录和文件不会被删除，会回到所属平台的分区。',
                          ok='删除分区', danger=True):
            return
        self.history.delete_section(s['id'])
        if self.hist_section == s['id']:
            self.hist_section = None
        self._after_history_change()
        self.notify(f'已删除分区「{s["name"]}」')

    def _show_section(self, sid):
        """「查看全部」：打开历史记录页，只看这个分区（sid 为 None = 全部解析记录）。
        视频分区里是下载好的视频，网盘分区里是网盘分享的解析记录。"""
        kind = self.sections.get(sid, {}).get('kind') if sid else None
        self.hist_section = sid
        self.hist_mode = 'downloads' if kind == VIDEO else 'parses'
        self.hist_kind = kind if kind == PAN else None
        self._go('history')

    def _show_downloads(self):
        """「查看全部下载好的视频」"""
        self.hist_mode, self.hist_section, self.hist_kind = 'downloads', None, None
        self._go('history')

    # 历史页 ----------------------------------------------------------
    def _build_history_page(self):
        page = clear_widget('page')
        v = QVBoxLayout(page)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(0)
        self.hist_count = label('', 'meta')
        self.hist_clear_btn = button('清空历史', self._clear_history, 'danger', icon='trash', icon_role='err')
        self.hist_view = ui.Segmented([('list', 'list', '列表'), ('grid', 'grid', '大封面')],
                                      'grid' if self.settings.library_view == 'grid' else 'list')
        self.hist_view.changed.connect(self._set_library_view)
        self.hist_view.hide()               # 只有「已下载的视频」能切换（解析记录没有封面）
        self.hist_pick = button('多选', lambda: self._pick_history(not self.hist_picking))
        self.hist_all = button('全选', self._pick_all)
        self.hist_send = button('全部解析', self._send_history, 'primary')
        self.hist_delete = button('全部删除', self._delete_picked, 'danger', icon='trash', icon_role='err')
        self.hist_pick.hide()
        head = self._page_header('历史记录', [self.hist_view, self.hist_pick, self.hist_clear_btn], self.hist_count)
        hv = head.layout()
        self.hist_search = QLineEdit()
        self.hist_search.setObjectName('search')
        self.hist_search.setPlaceholderText('搜索标题、作者或平台')
        self.hist_search.setClearButtonEnabled(True)
        self._search_action = self.hist_search.addAction(icons.icon('search', c('text3'), 18),
                                                         QLineEdit.LeadingPosition)
        self.hist_search.textChanged.connect(self._search_changed)
        self._hist_timer = QTimer(self)
        self._hist_timer.setSingleShot(True)
        self._hist_timer.setInterval(200)
        self._hist_timer.timeout.connect(lambda: self._refresh_history(reset=True))
        hv.addSpacing(8)
        hv.addWidget(self.hist_search)
        # 按分区筛选
        chips = clear_widget()
        self.hist_filters = QHBoxLayout(chips)
        self.hist_filters.setContentsMargins(0, 4, 0, 4)
        self.hist_filters.setSpacing(6)
        fsa = scroll_area(chips, bar='overlay')      # 只横着滚：右边不用留竖滚动条的位置
        fsa.setVerticalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        fsa.setHorizontalScrollBarPolicy(Qt.ScrollBarAsNeeded)
        fsa.setFixedHeight(48)
        hv.addSpacing(4)
        hv.addWidget(fsa)
        self.hist_actions = clear_widget()
        actions = QHBoxLayout(self.hist_actions)
        actions.setContentsMargins(0, 0, 0, 2)
        actions.setSpacing(8)
        actions.addWidget(self.hist_all)
        actions.addStretch(1)
        actions.addWidget(self.hist_delete)
        actions.addWidget(self.hist_send)
        self.hist_actions.hide()
        hv.addWidget(self.hist_actions)
        v.addWidget(centered(head, COLUMN, (24, 0, 24, 0)))
        col = clear_widget()
        self.hist_list = QVBoxLayout(col)
        self.hist_list.setContentsMargins(0, 0, 0, 24)
        self.hist_list.setSpacing(0)
        self.hist_list.addStretch(1)
        lane = ui.SCROLL_LANE           # 和上面的标题、搜索框左右对齐
        self.hist_scroll = scroll_area(centered(col, COLUMN, (24 - lane, 0, 24 - lane, 0)), bar='fluent_center')
        self.hist_bounded_view = None
        if bounded_history_enabled(MAC):
            self.hist_bounded_view = HistoryListView()
            self.hist_bounded_view.setObjectName('HistoryList')
            self.hist_bounded_view.setAccessibleName('历史记录')
            self.hist_bounded_view.setUniformItemSizes(True)
            self.hist_bounded_view.setSelectionMode(QListView.SelectionMode.ExtendedSelection)
            self.hist_bounded_view.setEditTriggers(QListView.EditTrigger.NoEditTriggers)
            self.hist_bounded_view.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
            self.hist_bounded_view.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
            self.hist_bounded_model = HistoryModel(self.hist_bounded_view)
            self.hist_bounded_model.watch_cloud(self)
            self.hist_bounded_view.setModel(self.hist_bounded_model)
            self.hist_bounded_view.set_history_window(self)
            self.hist_bounded_view.customContextMenuRequested.connect(self._bounded_history_menu)
            self.hist_bounded_view.clicked.connect(self._bounded_history_clicked)
            self.hist_bounded_view.doubleClicked.connect(self._bounded_history_activated)
            self.hist_bounded_view.selectionModel().selectionChanged.connect(self._bounded_picked)
            self.hist_bounded_view.verticalScrollBar().valueChanged.connect(self._bounded_history_scrolled)
            self.hist_scroll.hide()
            v.addWidget(self.hist_bounded_view, 1)
        v.addWidget(self.hist_scroll, 1)
        if MAC:
            # Qt maps Ctrl to Command on macOS. Limit reveal to the focused History list and its rows.
            target = self.hist_bounded_view if self.hist_bounded_view is not None else self.hist_scroll
            reveal = QShortcut(QKeySequence('Ctrl+R'), target)
            reveal.setContext(Qt.ShortcutContext.WidgetWithChildrenShortcut)
            reveal.activated.connect(self._reveal_history_download)
        return page

    # ------------------------------------------------------------ 下载历史
    def _wait_for_history(self, video):
        return self.history and (video.platform == 'Pixiv' or core.is_gallery(video.info))

    def _history_of(self, video):
        if not self.history or not video:
            return []
        try:
            recs = self.history.lookup(video.info, video.options)
            if core.is_gallery(video.info) and video.info.get('extractor_key') != 'Pixiv':
                self._check_gallery(video, recs)
            return recs
        except Exception as fallback:  # noqa: BLE001
            logging.getLogger(__name__).info('读取下载历史失败：%s', type(fallback).__name__)
            return []

    def _check_gallery(self, video, recs):
        """图文的静图和带实况两档共用下载目录、历史标签，逐页核实后才知道能否跳过。"""
        from .core.gallery import save_parts
        tags = {o.tag: save_parts(o.format) for o in video.options if o.kind == 'gallery'}
        rows = [r for r in recs if r['exists'] and r['quality'] in tags]
        if not rows:
            return
        images = video.info['vd_gallery']
        total = len(images)
        live = {i for i, img in enumerate(images, 1) if (img.get('live') or {}).get('url')}
        metas = self.history.details(r['id'] for r in rows)
        for r in rows:
            meta = metas.get(r['id'], {})
            present = {(f['kind'], f['index']) for k in ('gallery_previous', 'outputs') for f in meta.get(k, ())
                       if (stamp := signature(f['path'])) and stamp[2] and stamp == renumbered(f['stamp'], stamp)}
            images, videos, motion = tags[r['quality']]
            if motion or not images:
                # 只要视频时不要求静图。动态照片缺片段的页仍按静图保存。
                expected = ({('image', i) for i in range(1, total + 1) if images or (motion and i not in live)}
                            | {('motion', i) for i in live if motion} | {('live', i) for i in live if videos})
                found = len(expected & present)
                r['exists'] = bool(expected) and found == len(expected)
                r['missing_live'] = not r['exists']
                if found and not r['exists']:
                    r['partial'] = f"{r['quality']} · {found}/{len(expected)} 个文件"
                continue
            pics = sum(('image', i) in present for i in range(1, total + 1))
            clips = sum(('live', i) in present for i in live)
            r['exists'] = pics == total
            r['missing_live'] = clips < len(live)
            if pics or clips:
                if pics < total:
                    r['partial'] = f"{r['quality']} · {pics}/{total} 张"
                elif r['missing_live']:
                    r['partial'] = f"{r['quality']} · 实况 {clips}/{len(live)}"

    def _update_badge(self, row):
        """「已下载」标记：下载记录和文件还在不在放到后台线程去查（下载目录在慢盘上时不卡界面），查完再显示。"""
        if row.video is None or not self.history:
            return
        video, token = row.video, row.token
        request = row._badge_request = object()

        def ready(recs):
            # 补页后会再查一次；慢盘上，补页前的结果可能反而最后到。
            if self.rows.get(token) is row and row.video is video and row._badge_request is request:
                self._show_badge(token, recs)
        self._bg(lambda: self._history_of(video), ready, '查询下载记录')

    def _show_badge(self, token, recs):
        row = self.rows.get(token)
        if row is None:
            return
        row.hist = recs
        if row.auto_download and row.state == 'ok' and self._wait_for_history(row.video) and row.combo is not None:
            self._autodownload_ready(row)
        badge = row.badge
        if badge is None or not shiboken6.isValid(badge):
            return
        recs = [h for h in recs if h['exists'] or h.get('partial')]
        if not recs:
            badge.hide()
            return
        qualities = list(dict.fromkeys((h.get('partial') or h['quality']).replace('] [', ' · ') for h in recs))
        badge.setText('已下载 ' + '、'.join(qualities[:2]) + (f' 等 {len(qualities)} 个' if len(qualities) > 2 else ''))
        badge.setToolTip('\n'.join(
            f'{datetime.datetime.fromtimestamp(h["ts"]).strftime("%Y-%m-%d %H:%M")}  {h["filepath"]}' for h in recs))
        badge.show()

    def _history_scope(self):
        return self.hist_mode, self.hist_kind, self.hist_section, self.hist_search.text().strip()

    def _search_changed(self):
        self._hist_gen += 1
        self._pick_history(False)
        self._hist_timer.start()

    def _pick_history(self, active):
        # 虚拟列表的行不是控件，没有控件的行时才用它
        view = None if self.hist_rows else getattr(self, 'hist_bounded_view', None)
        ready = self.hist_scope == self._history_scope() and bool(self.hist_rows or view and self.hist_bounded_model.rows)
        was_picking = self.hist_picking
        self.hist_picking = active and ready
        self.hist_pick.setVisible(ready)
        self.hist_pick.setEnabled(not self.hist_submitting)
        self.hist_clear_btn.setEnabled(not self.hist_submitting)
        self.hist_pick.setText('取消多选' if self.hist_picking else '多选')
        self.hist_clear_btn.setVisible(ready and not self.hist_picking and self.hist_section is None
                                       and not self.hist_search.text().strip())
        if not self.hist_picking:
            self.hist_selected.clear()
        if view is not None:
            if self.hist_picking or self.hist_scope != self._history_scope():
                view.invalidate_actions()
            view.setSelectionMode(QListView.SelectionMode.MultiSelection if self.hist_picking
                                  else QListView.SelectionMode.SingleSelection)
            if was_picking != self.hist_picking:
                view.clearSelection()
                view.viewport().update()
        for row in self.hist_rows:
            row.pick.setVisible(self.hist_picking)
            row.pick.setChecked(row.rec['id'] in self.hist_selected)
            if self.hist_picking:
                (row.ops if hasattr(row, 'ops') else row.more).hide()
        self.hist_actions.setVisible(self.hist_picking)
        self._pick_count()

    def _pick_row(self, row_id, checked):
        if self.hist_picking and row_id in self.hist_targets:
            if checked:
                self.hist_selected.add(row_id)
            else:
                self.hist_selected.discard(row_id)
            self._pick_count()

    def _pick_all(self):
        if not self.hist_picking or self.hist_scope != self._history_scope():
            return
        self.hist_selected = set() if len(self.hist_selected) == len(self.hist_targets) else set(self.hist_targets)
        for row in self.hist_rows:
            row.pick.setChecked(row.rec['id'] in self.hist_selected)
        if not self.hist_rows and getattr(self, 'hist_bounded_view', None) is not None:
            self._reselect_history(self.hist_selected)
        self._pick_count()

    def _bounded_picked(self, *_):
        """Records on pages not loaded yet keep their pick; the loaded rows follow the list's own selection."""
        if self.hist_picking and not self.hist_rows:
            loaded = {row['id'] for row in self.hist_bounded_model.rows}
            chosen = {i.data(Qt.ItemDataRole.UserRole)['id'] for i in self.hist_bounded_view.selectionModel().selectedRows()}
            self.hist_selected = self.hist_selected - loaded | chosen
        self._pick_count()

    def _pick_count(self):
        n, total = len(self.hist_selected), len(self.hist_targets)
        self.hist_all.setText('取消全选' if n and n == total else f'全选（{total}）')
        self.hist_send.setText(f'解析（{n}）' if n else '全部解析')
        self.hist_delete.setText(f'删除（{n}）' if n else '全部删除')
        self.hist_actions.setEnabled(self.hist_picking and not self.hist_submitting and bool(total))

    def _delete_picked(self):
        self._confirm_history_delete(picking=True)

    def _confirm_history_delete(self, picking):
        """顶部清空和多选共用同一份删除范围，确认时新到的记录不在其中。"""
        scope = self.hist_scope
        if (not self.history or self.page != 'history' or self.hist_submitting or self.hist_picking != picking
                or scope != self._history_scope()):
            return
        mode, kind, section, search = scope
        if not picking and (section is not None or search):
            return
        selected = picking and bool(self.hist_selected)
        ids = list(self.hist_selected if selected else self.hist_targets)
        if not ids:
            return
        group = '已下载的视频' if mode == 'downloads' else {VIDEO: '视频', PAN: '网盘'}.get(kind, '全部')
        name = self.sections.get(section, {}).get('name') or group
        which = '下载记录' if mode == 'downloads' else '解析记录'
        where = f'「{name}」' + (f'中搜索「{search}」的结果' if search else '')
        title = '删除' if selected else '删除全部'
        kept = '已下载的文件' if mode == 'downloads' else '已下载的文件和有效缓存'
        if not ui.confirm(self, f'{title} {len(ids)} 条{which}？',
                          f'只删除{where}中的这些记录，{kept}会保留。删除后无法恢复记录。',
                          ok='删除', danger=True):
            return
        if self.page != 'history' or scope != self._history_scope() or self.hist_picking != picking:
            return
        self.hist_submitting = True
        self._pick_history(False)
        h = self.history

        def remove():
            try:
                return len(h.delete_selected(*scope, ids))
            except Exception:
                log.exception('批量删除历史记录失败')
                return None

        def done(removed):
            self.hist_submitting = False
            self._after_history_change()
            if removed is None:
                self.notify('删除失败，请稍后重试', 'error')
            else:
                self.notify(f'已删除 {removed} 条{which}，已下载的文件会保留')

        self._bg(remove, done, '删除历史记录')

    def _send_history(self):
        if self.hist_submitting or not self.hist_picking or self.hist_scope != self._history_scope():
            return
        # 改名、移动、删除以后列表可能还没重画：再查一次，不在这个范围里的不发。
        live = dict(self.history.targets(*self.hist_scope))
        picked = [live[i].strip() for i in self.hist_targets if i in live and (not self.hist_selected or i in self.hist_selected)]
        if not picked:
            self._refresh_history()
            return
        urls = list(dict.fromkeys(u for u in picked if u))
        if not urls:
            self.notify('这些记录里没有可以解析的链接', 'warning')
            return
        self.hist_submitting = True
        self._pick_history(False)

        def finished(res):
            self.hist_submitting = False
            self.hist_pick.setEnabled(True)
            self.hist_clear_btn.setEnabled(True)
            if res and res.total and not res.added:
                self._show_results()
            self._notify_submitted(res, len(picked), len(urls))

        self._submit_text('\n'.join(urls), finished, preserve=True)

    def _refresh_history(self, reset=False):
        """历史记录页：解析记录（全部 / 视频 / 网盘 / 某个网盘分区），或者下载好的视频（全部 / 某个视频分区）。
        数据库和「文件还在不在」在后台线程里查，查完再画出来。"""
        if self.page == 'history':
            self._nav_push()             # 在历史记录页里换了分区 / 类别：也能后退回去
        if self.hist_scope != self._history_scope():
            self._pick_history(False)
        if reset:
            self._hist_limit = 150
        if not self.history:
            self.hist_count.setText('历史记录不可用')
            return
        self._hist_gen += 1
        gen = self._hist_gen
        search = self.hist_search.text().strip()
        section, mode, kind_sel, limit = self.hist_section, self.hist_mode, self.hist_kind, self._hist_limit
        grid = mode == 'downloads' and self.settings.library_view == 'grid'
        bounded = getattr(self, 'hist_bounded_view', None) is not None and not grid
        cloud = self.hist_bounded_model.begin_query(mode == 'downloads') if bounded else None
        page_size = 150 if bounded else limit
        h = self.history
        # A refresh of the same list, also by a click on its own filter, reads all of it again, down to the paging
        # cursor. Reading only the first page would lose the place and the picks, or miss records that moved into
        # the older pages.
        until = (self._hist_bounded_cursor if bounded and self.hist_bounded_model.rows and
                 self.hist_scope == self._history_scope() else None)

        def work():
            secs = {s['id']: s for s in h.sections()}
            sec_id = section if section in secs else None
            sec = secs.get(sec_id)
            kind = VIDEO if mode == 'downloads' else None if sec else kind_sel
            read = h.recent if mode == 'downloads' else h.parses
            recs, size = [], page_size
            if until and sec_id == section:
                recs = read(search, limit=-1, kind=kind, section=sec_id, until=until)
                size = len(recs)
                recs += read(search, limit=1, kind=kind, section=sec_id, cursor=until)
            if size < page_size or not recs:
                size = page_size
                recs = read(search, limit=size + 1, kind=kind, section=sec_id)
            if mode == 'downloads':
                total = h.count(sec_id, VIDEO)
                if not bounded:
                    for r in recs[:page_size]:
                        r['exists'] = bool(r['filepath']) and os.path.exists(r['filepath'])
                metas = h.details([r['id'] for r in recs[:page_size]]) if grid else {}
            else:
                total = h.parse_count(kind, sec_id)
            counts = {None: h.parse_count(), VIDEO: h.parse_count(kind=VIDEO), PAN: h.parse_count(kind=PAN),
                      'downloads': h.count(kind=VIDEO)}
            visible = recs[:size]
            if bounded:
                prepare_rows(cloud, visible, mode == 'downloads', secs)
            cursor = (visible[-1]['ts'], visible[-1]['id']) if visible else None
            # 页面只建前几百个控件。其余记录只读编号和链接，用于跨页全选。
            targets = (dict(h.targets(mode, kind_sel, sec_id, search)) if len(recs) > size else
                       {r['id']: r['url'] or '' for r in recs})
            return {'secs': secs, 'recs': recs, 'total': total, 'targets': targets, 'counts': counts, 'search': search, 'limit': limit,
                    'page_size': size, 'cursor': cursor, 'has_more': len(recs) > size,
                    'metas': metas if grid else None}

        def done(m):
            if gen == self._hist_gen:          # 又换了筛选 / 搜索词：这次的结果已经过时
                self._apply_history(m)
        self._bg(work, done, '读取历史记录')

    def _clear_history_list(self):
        lay = self.hist_list
        if MAC:
            focused = self.window().focusWidget()
            if isinstance(focused, HistoryRow) and self.hist_scroll.isAncestorOf(focused):
                self.hist_scroll.setFocus()
        while lay.count() > 1:
            w = lay.takeAt(0).widget()
            if w is not None:
                w.hide()
                w.setParent(None)
                w.deleteLater()

    def _history_empty(self, search, downloads):
        if search:
            t, sub = '没有找到记录', '换个关键词试试'
        elif downloads:
            t, sub = '还没有下载好的视频', '视频下载完成后会记录在这里，方便再次打开'
        else:
            t, sub = '还没有解析记录', '解析过的视频和网盘分享会记录在这里，点一下就能再解析'
        self.hist_list.insertWidget(0, self._empty_state(t, sub))

    def _show_bounded_history(self, show):
        """大封面和空状态放在原来的滚动区里，其余用虚拟列表。"""
        self.hist_bounded_view.setVisible(show)
        self.hist_scroll.setVisible(not show)

    def _apply_history(self, m):
        self.hist_targets = m['targets']
        had_selection = bool(self.hist_selected)
        self.hist_selected.intersection_update(self.hist_targets)
        if getattr(self, 'hist_bounded_view', None) is not None:
            if m.get('metas') is None:
                self._apply_bounded_history(m, had_selection)
                return
            # 大封面：丢掉列表里的行，切回列表时重新读
            self.hist_bounded_model.set_rows([])
            self.hist_bounded_view.setCurrentIndex(self.hist_bounded_model.index(-1, 0))
            self._hist_bounded_has_more = False
            self._show_bounded_history(False)
        self.hist_rows = []
        lay = self.hist_list
        self._clear_history_list()
        self.sections = m['secs']
        if self.hist_section not in self.sections:
            self.hist_section = None
        self._build_hist_filters(m['counts'])
        search, limit = m['search'], m['limit']
        sec = self.sections.get(self.hist_section) if self.hist_section else None
        downloads = self.hist_mode == 'downloads'
        recs, total = m['recs'], m['total']
        if downloads:
            head = f'「{sec["name"]}」分区 {total} 个下载好的视频' if sec else f'下载好的视频 {total} 个'
        else:
            kind = None if sec else self.hist_kind
            what = {VIDEO: '视频', PAN: '网盘分享'}.get(kind, '')
            head = (f'「{sec["name"]}」分区 {total} 个网盘分享，点一下就解析' if sec else
                    f'共 {total} 条{what}解析记录，点一下就解析')
        more = len(recs) > limit
        recs = recs[:limit]
        self.hist_count.setText(head + (f'；找到 {len(recs)}{"+" if more else ""} 条' if search else ''))
        self.hist_clear_btn.setText('清空下载记录' if downloads else '清空历史')
        self.hist_view.setVisible(downloads)
        i = 0
        if m['metas'] is not None and recs:
            grid = self._video_grid(recs, m['metas'])
            self.hist_rows.extend(grid.cards)
            lay.insertWidget(0, grid)
            i, recs_left = 1, []
        else:
            recs_left = recs
        for h in recs_left:
            if i:
                lay.insertWidget(i, HLine(margin=12))
                i += 1
            row = HistoryRow(self, h) if downloads else ParseRow(self, h)
            if downloads and MAC:
                row.setFocusPolicy(Qt.ClickFocus)
            self.hist_rows.append(row)
            lay.insertWidget(i, row)
            i += 1
        for row in self.hist_rows:
            row.pick.clicked.connect(lambda checked, rid=row.rec['id']: self._pick_row(rid, checked))
        scope = self._history_scope()
        # 刷新时若最后一条勾选记录已被移走，退出多选，避免「删除」悄悄变成「全部删除」。
        keep = self.hist_picking and self.hist_scope == scope and (not had_selection or bool(self.hist_selected))
        self.hist_scope = scope
        self._pick_history(keep)
        if more:
            b = button('显示更多', self._more_history, 'ghost')
            lay.insertWidget(i, b, 0, Qt.AlignHCenter)
            i += 1
        if not recs:
            self._history_empty(search, downloads)

    def _apply_bounded_history(self, m, had_selection):
        self.hist_rows = []
        self.sections = m['secs']
        if self.hist_section not in self.sections:
            self.hist_section = None
        self._build_hist_filters(m['counts'])
        search, limit = m['search'], m['limit']
        sec = self.sections.get(self.hist_section) if self.hist_section else None
        downloads = self.hist_mode == 'downloads'
        page_size = m.get('page_size', limit)
        recs, total = m['recs'][:page_size], m['total']
        if downloads:
            head = f'「{sec["name"]}」分区 {total} 个下载好的视频' if sec else f'下载好的视频 {total} 个'
        else:
            kind = None if sec else self.hist_kind
            what = {VIDEO: '视频', PAN: '网盘分享'}.get(kind, '')
            head = (f'「{sec["name"]}」分区 {total} 个网盘分享，点一下就解析' if sec else
                    f'共 {total} 条{what}解析记录，点一下就解析')
        self.hist_count.setText(head + (f'；找到 {len(recs)}+ 条' if search and m.get('has_more') else
                                        f'；找到 {len(recs)} 条' if search else ''))
        self.hist_clear_btn.setText('清空下载记录' if downloads else '清空历史')
        self.hist_view.setVisible(downloads)
        self._clear_history_list()
        if not recs:
            self._history_empty(search, downloads)
        self._show_bounded_history(bool(recs))
        if self.hist_scope and self.hist_scope[0] != self.hist_mode:
            self.hist_bounded_view.clearSelection()
            self.hist_bounded_view.setCurrentIndex(self.hist_bounded_model.index(-1, 0))
        current = self._bounded_current()
        selected_ids = set(self.hist_selected)
        # A place belongs to one list: another section, search or kind of record starts at its top.
        anchor = self._bounded_anchor() if self.hist_scope == self._history_scope() else []
        loaded_ids = {row.get('id') for row in recs}
        self.hist_bounded_model.remove_ids(
            row.get('id') for row in self.hist_bounded_model.rows
            if row.get('id') not in loaded_ids)
        self.hist_bounded_model.set_rows(recs)
        self._hist_bounded_cursor = m.get('cursor')
        self._hist_bounded_has_more = bool(m.get('has_more'))
        self.hist_bounded_model.end_query()
        if not getattr(self, '_hist_delegate_downloads', None) == downloads:
            self.hist_bounded_view.hide_actions()
            old = self.hist_bounded_view.itemDelegate()
            self.hist_bounded_view.setItemDelegate(HistoryDelegate(downloads, self.hist_bounded_view))
            if isinstance(old, HistoryDelegate):
                old.deleteLater()           # setItemDelegate does not free the one it replaces
            self._hist_delegate_downloads = downloads
        self._restore_bounded_current(current)
        self._restore_bounded_anchor(anchor)
        if self.hist_picking:
            self._reselect_history(selected_ids)
        self.hist_scope = self._history_scope()
        self._pick_history(self.hist_picking and (not had_selection or bool(self.hist_selected)))

    def _bounded_current(self):
        """The current record's ID, and whether its row is selected."""
        view = self.hist_bounded_view
        index = view.currentIndex()
        return (index.data(Qt.ItemDataRole.UserRole) or {}).get('id'), view.selectionModel().isSelected(index)

    def _restore_bounded_current(self, current):
        """Undo Qt's choice of a neighbour when the current row was taken out, for good or to be put back elsewhere.

        A record that is gone leaves no current row, so that ⌘R cannot act on another one.
        """
        view, (row_id, selected) = self.hist_bounded_view, current
        if self._bounded_current() != current:
            row = next((i for i, item in enumerate(self.hist_bounded_model.rows)
                        if row_id is not None and item.get('id') == row_id), -1)
            view.setCurrentIndex(self.hist_bounded_model.index(row, 0))
            if not self.hist_picking and (row < 0 or not selected):
                view.clearSelection()

    def _reselect_history(self, ids):
        """Pick exactly ids and show it on the loaded rows, after rows were moved, added or removed."""
        picked = QItemSelection()
        for i, row in enumerate(self.hist_bounded_model.rows):
            if row.get('id') in ids:
                picked.select(self.hist_bounded_model.index(i, 0), self.hist_bounded_model.index(i, 0))
        self.hist_bounded_view.selectionModel().select(picked, QItemSelectionModel.SelectionFlag.ClearAndSelect)
        self.hist_selected = set(ids)           # with 全选, also records on pages not loaded yet

    def _bounded_history_scrolled(self, value):
        bar = self.hist_bounded_view.verticalScrollBar()
        if bar.maximum() - value < 3 * self.hist_bounded_view.sizeHintForRow(0):
            self._load_more_bounded_history()

    def _bounded_anchor(self):
        """The visible rows' places in the sort order and their pixel offsets; none while the list is at its top."""
        view, places = self.hist_bounded_view, []
        if view.verticalScrollBar().value() == 0:
            return places
        height = view.viewport().height()
        index = view.indexAt(QPoint(view.viewport().width() // 2, 0))
        while index.isValid() and (top := view.visualRect(index).top()) < height:
            places.append((self._sort_key(index.data(Qt.ItemDataRole.UserRole)), top))
            index = index.siblingAtRow(index.row() + 1)
        return places

    @staticmethod
    def _sort_key(row):
        return -row['ts'], -row['id']           # the list runs from the newest record to the oldest

    def _restore_bounded_anchor(self, places):
        view = self.hist_bounded_view
        bar = view.verticalScrollBar()
        keys = [self._sort_key(row) for row in self.hist_bounded_model.rows]
        if not places or not keys:
            # Stay at the top: a new record must not hide above it, nor the current row pull the list down.
            view.scrollToTop()
            return
        # The place is a point in the sort order, not a record: records can be deleted, moved away or parsed again
        # (a new time, so a new place). Line up the first row still in its place, else the next older one.
        found = [(bisect.bisect_left(keys, key), key, offset) for key, offset in places]
        row, _key, offset = next((f for f in found if f[0] < len(keys) and keys[f[0]] == f[1]), found[0])
        index = self.hist_bounded_model.index(min(row, len(keys) - 1), 0)
        view.scrollTo(index, QListView.ScrollHint.PositionAtTop)
        bar.setValue(bar.value() + view.visualRect(index).top() - offset)

    def _load_more_bounded_history(self):
        if (not self._hist_bounded_has_more or self._hist_bounded_loading or
                self._hist_bounded_cursor is None or not self.history or self.hist_scope != self._history_scope()):
            return
        gen, cursor = self._hist_gen, self._hist_bounded_cursor
        search = self.hist_search.text().strip()
        section, mode, kind_sel = self.hist_section, self.hist_mode, self.hist_kind
        loaded_ids = frozenset(row.get('id') for row in self.hist_bounded_model.rows)
        # Refresh the previous page as it becomes retained. Older pages are
        # rechecked on return to the viewport, keeping probes bounded per load.
        previous = {row['id'] for row in self.hist_bounded_model.rows[-150:]}
        cloud = self.hist_bounded_model.begin_query(mode == 'downloads')
        sections = {key: dict(sec) for key, sec in self.sections.items()}
        h = self.history

        def work():
            # _bg skips done() on exceptions. Return a failed read to the UI
            # so the next scroll can retry the same cursor.
            try:
                sec_id = section
                kind = VIDEO if mode == 'downloads' else None if sec_id else kind_sel
                read = h.recent if mode == 'downloads' else h.parses
                # The loaded part again, whole: records may have been added or moved in anywhere above the cursor.
                loaded = read(search, limit=-1, kind=kind, section=sec_id, until=cursor)
                recs = read(search, limit=151, kind=kind, section=sec_id, cursor=cursor)
                visible = recs[:150]
                fresh = [row for i, row in enumerate(loaded)
                         if i < 150 or row['id'] in previous or row['id'] not in loaded_ids]
                prepare_rows(cloud, fresh + visible, mode == 'downloads', sections)
                return (loaded, visible, (visible[-1]['ts'], visible[-1]['id']) if visible else cursor,
                        len(recs) > 150, {row['id'] for row in fresh})
            except Exception as exc:  # noqa: BLE001
                log.warning('读取下一页历史记录失败: %s', exc)
                return None

        def done(result):
            self._hist_bounded_loading = False
            if (gen != self._hist_gen or self._history_scope() != (mode, kind_sel, section, search) or
                    cursor != self._hist_bounded_cursor):
                # A refresh started or landed meanwhile, so this page may leave a gap.
                # At the bottom no further scroll would ask again, so ask now.
                self._bounded_history_scrolled(self.hist_bounded_view.verticalScrollBar().value())
                return
            if result is None:
                self.hist_bounded_model.end_query()
                return
            loaded, recs, cursor_next, more, fresh = result
            anchor, current = self._bounded_anchor(), self._bounded_current()
            picked = set(self.hist_selected)
            present = {row['id'] for row in loaded}
            self.hist_bounded_model.remove_ids(row.get('id') for row in self.hist_bounded_model.rows
                                               if row.get('id') not in present)
            shown = {row['id']: row for row in self.hist_bounded_model.rows}
            self.hist_bounded_model.set_rows(row if row['id'] in fresh else shown[row['id']] for row in loaded
                                             if row['id'] in fresh or row['id'] in shown)
            self.hist_bounded_model.append_rows(recs)
            self.hist_bounded_model.end_query()
            self._hist_bounded_cursor, self._hist_bounded_has_more = cursor_next, more
            self._restore_bounded_current(current)
            self._restore_bounded_anchor(anchor)
            for gone in loaded_ids - present:
                self.hist_targets.pop(gone, None)
            self.hist_targets.update((row['id'], row['url'] or '') for row in loaded + recs)
            if self.hist_picking:
                had = bool(picked)
                self._reselect_history(picked & self.hist_targets.keys())
                if had and not self.hist_selected:
                    self._pick_history(False)       # 「删除」不能悄悄变成「全部删除」
            self._pick_count()

        self._hist_bounded_loading = True
        try:
            self._bg(work, done, '读取下一页历史记录')
        except Exception:
            self._hist_bounded_loading = False
            self.hist_bounded_model.end_query()
            raise

    def _remove_bounded_history_id(self, row_id, mode=None):
        if getattr(self, 'hist_bounded_view', None) is None or (mode and (not self.hist_scope or self.hist_scope[0] != mode)):
            return
        anchor, current = self._bounded_anchor(), self._bounded_current()
        self.hist_bounded_model.remove_ids([row_id])
        self._restore_bounded_current(current)
        self._restore_bounded_anchor(anchor)

    def _bounded_history_menu(self, pos):
        index = self.hist_bounded_view.indexAt(pos)
        row = self.hist_bounded_view.action_row(index)
        if row:
            self.hist_bounded_view.setCurrentIndex(index)
            target = self.hist_bounded_view.viewport().mapToGlobal(pos)
            (self._item_menu if self.hist_mode == 'downloads' else self._parse_menu)(row, target)

    def _reveal_history_download(self):
        if self.hist_mode != 'downloads':
            return
        path = None
        if self.hist_bounded_view is not None:
            view = self.hist_bounded_view
            index = view.currentIndex()
            if view.selectionModel().isSelected(index):
                row = view.action_row(index) or {}
                path = row.get('filepath')
        else:
            focused = QApplication.focusWidget()
            while focused is not None and focused is not self.hist_scroll:
                if isinstance(focused, HistoryRow):
                    path = focused.h.get('filepath')
                    break
                focused = focused.parentWidget()
        if path and os.path.exists(path):
            self.reveal(path)

    def _reveal_bounded_download(self):
        """Compatibility alias for callers that used the bounded-only shortcut."""
        self._reveal_history_download()

    def _bounded_history_clicked(self, index):
        if self.hist_mode == 'parses' and not self.hist_picking:
            row = self.hist_bounded_view.pressed_row(index)
            if row:
                self._reparse_record(row)

    def _bounded_history_activated(self, index):
        row = self.hist_bounded_view.pressed_row(index)
        if not row or self.hist_mode != 'downloads':
            return
        if row.get('filepath') and os.path.exists(row['filepath']):
            self._open_recent(row)

    def _set_library_view(self, view):
        if view != self.settings.library_view:
            self.settings.library_view = view
            self.setting_changed('library_view')
            self._refresh_history()

    def _video_grid(self, recs, metas):
        """「已下载的视频」的大封面样式"""
        from . import library_ui
        if self.library_covers is None:
            self.library_covers = library_ui.LibraryCovers(self.thumbs, self)
        cards = []
        for h in recs:
            bits = [h['platform'], (h['quality'] or '').replace('] [', ' · '), core.fmt_size(h['size']) if h['size'] else '', fmt_ago(h['ts'])]
            if self.cloud_uploaded(h['filepath']):
                bits.append('已传到云盘')
            cards.append(library_ui.VideoCard(self, self.library_covers, h, metas.get(h['id']), bits))
        return library_ui.VideoGrid(self.library_covers, cards)

    def _build_hist_filters(self, counts):
        """历史记录页顶部的筛选：全部 / 视频 / 网盘 是解析记录，「已下载的视频」是下载好的视频；
        选了网盘或已下载的视频后，再列出对应的分区。counts：各类记录的条数（后台查好的）。"""
        self._clear_layout(self.hist_filters)
        sec = self.sections.get(self.hist_section)
        downloads = self.hist_mode == 'downloads'
        kind = None if downloads else (sec['kind'] if sec else self.hist_kind)
        chips = [(f'全部 {counts[None]}', 'list', not downloads and kind is None, lambda: self._filter_kind(None)),
                 (f'视频 {counts[VIDEO]}', 'film', not downloads and kind == VIDEO, lambda: self._filter_kind(VIDEO)),
                 (f'网盘 {counts[PAN]}', 'folder', not downloads and kind == PAN and sec is None,
                  lambda: self._filter_kind(PAN)),
                 (f'已下载的视频 {counts["downloads"]}', 'download', downloads and sec is None,
                  self._show_downloads_here)]
        group = VIDEO if downloads else (PAN if kind == PAN else None)
        if group:
            chips.append(None)           # 分隔
            chips += [(f'{s["name"]} {s["count"]}', s['icon'], s['id'] == self.hist_section,
                       lambda sid=s['id']: self._filter_history(sid))
                      for s in self.sections.values() if s['kind'] == group]
        for item in chips:
            if item is None:
                bar = QFrame()
                bar.setFixedSize(1, 20)
                col = c('border_strong')
                bar.setStyleSheet(f'background: rgba({col.red()}, {col.green()}, {col.blue()}, {col.alpha()});')
                self.hist_filters.addSpacing(4)
                self.hist_filters.addWidget(bar, 0, Qt.AlignVCenter)
                self.hist_filters.addSpacing(4)
                continue
            text, icon, on, slot = item
            chip = Chip(text, icon, checkable=True, height=32)
            chip.setChecked(on)
            chip.clicked.connect(lambda _=False, f=slot: f())
            self.hist_filters.addWidget(chip)
        self.hist_filters.addStretch(1)

    def _filter_kind(self, kind):
        self.hist_mode, self.hist_kind, self.hist_section = 'parses', kind, None
        self._refresh_history(reset=True)

    def _show_downloads_here(self):
        self.hist_mode, self.hist_kind, self.hist_section = 'downloads', None, None
        self._refresh_history(reset=True)

    def _filter_history(self, sid):
        kind = self.sections.get(sid, {}).get('kind') if sid else None
        self.hist_section = sid
        self.hist_mode = 'downloads' if kind == VIDEO else 'parses'
        if kind == PAN:
            self.hist_kind = PAN
        self._refresh_history(reset=True)

    def _more_history(self):
        self._hist_limit += 300
        self._refresh_history()

    def _reparse_url(self, url, renew=False):
        """再解析一条记录的链接；已经在解析列表里的，直接跳到那张卡片。renew：点的是「重新解析」，不用以前留着的结果"""
        if not url:
            return

        def submitted(res):
            if res and res.added:
                self._notify_submitted(res)
            elif res and res.total:
                self._show_results()
                share = self._pan_last_hit          # 网盘、Telegram 的分享：点标题只跳过去看，点「重新解析」才重新打开
                card = share or next((r.card for r in self.rows.values() if r.url == url), None)
                if card is not None and shiboken6.isValid(card):
                    QTimer.singleShot(50, lambda: shiboken6.isValid(card) and self.res_scroll.ensureWidgetVisible(card, 0, 40))
                self.notify('正在重新解析' if renew and (share is None or share.state == 'opening') else '已经在解析列表里了')

        self._submit_text(url, submitted, renew=renew)

    def _delete_history(self, row_id):
        self.history.delete(row_id)
        self._remove_bounded_history_id(row_id, 'downloads')
        self._after_history_change()

    def _clear_history(self):
        self._confirm_history_delete(picking=False)

    def _after_history_change(self):
        if self.page == 'history':
            self._refresh_history()
        self._refresh_sidebar()
        for r in self.rows.values():
            self._update_badge(r)
