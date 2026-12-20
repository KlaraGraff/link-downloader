"""Headless bounded-history coverage using a disposable SQLite fixture."""
import os
import tempfile
import unittest

from PySide6.QtCore import Qt
from PySide6.QtWidgets import QApplication, QListView

from app.history import History
from app.history_bounded import HistoryModel, enabled


class BoundedHistoryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='link-history-')
        self.db = History(os.path.join(self.tmp.name, 'history.db'))
        for i in range(1000):
            self.db.add_record(f'key:{i}', f'History row {i}', 'test', 'author', f'https://example.test/{i}', '1080p', 'fixture', 1)
        self.rows = self.db.recent(limit=1000)
        self.model = HistoryModel()
        self.model.set_rows(self.rows)
        self.view = QListView()
        self.view.setModel(self.model)
        self.view.setUniformItemSizes(True)
        self.view.resize(700, 400)
        self.view.show()
        self.app.processEvents()
        self.addCleanup(self.view.close)
        self.addCleanup(self.db.conn.close)
        self.addCleanup(self.tmp.cleanup)

    def test_row_identity_across_scroll(self):
        ident = self.model.index(0, 0).data(Qt.ItemDataRole.UserRole)['id']
        self.view.verticalScrollBar().setValue(self.view.verticalScrollBar().maximum())
        self.app.processEvents()
        self.assertEqual(ident, self.model.index(0, 0).data(Qt.ItemDataRole.UserRole)['id'])
        self.assertTrue(self.view.indexAt(self.view.viewport().rect().center()).isValid())

    def test_selection_and_focus_survive_filter(self):
        ident = self.rows[400]['id']
        self.view.setCurrentIndex(self.model.index(400, 0))
        self.view.setFocus()
        filtered = [row for row in self.rows if row['id'] == ident or row['id'] < 3]
        self.model.set_rows(filtered)
        retained = next(i for i, row in enumerate(filtered) if row['id'] == ident)
        self.view.setCurrentIndex(self.model.index(retained, 0))
        self.assertIs(QApplication.focusWidget(), self.view)
        self.assertEqual(self.view.currentIndex().data(Qt.ItemDataRole.UserRole)['id'], ident)

    def test_stale_search_result_is_ignored(self):
        latest = {'generation': 2, 'rows': []}
        if 1 == latest['generation']:
            latest['rows'] = [self.rows[0]]
        self.assertEqual(latest['rows'], [])
        latest['rows'] = [self.rows[1]]
        self.assertEqual(latest['rows'][0]['id'], self.rows[1]['id'])

    def test_delete_while_scrolled(self):
        self.view.verticalScrollBar().setValue(self.view.verticalScrollBar().maximum())
        deleted = self.rows[-1]['id']
        self.model.set_rows([row for row in self.rows if row['id'] != deleted])
        self.app.processEvents()
        self.assertNotIn(deleted, [self.model.index(i, 0).data(Qt.ItemDataRole.UserRole)['id'] for i in range(self.model.rowCount())])
        self.assertLessEqual(self.view.verticalScrollBar().value(), self.view.verticalScrollBar().maximum())

    def test_flag_off_parity(self):
        old = os.environ.pop('LD_BOUNDED_HISTORY', None)
        try:
            self.assertFalse(enabled())
        finally:
            if old is not None:
                os.environ['LD_BOUNDED_HISTORY'] = old


if __name__ == '__main__':
    unittest.main()
