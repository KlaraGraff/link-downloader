"""A damaged history database is set aside, never deleted, and a new one is started."""
import os
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app.history import History

assert_runtime_isolated()


class BrokenHistoryTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = temp.name
        self.path = os.path.join(temp.name, 'history.db')

    def open(self):
        history, kept = History.open(self.path)
        self.addCleanup(history.conn.close)
        return history, kept

    def add(self, history, title='视频'):
        history.add_record(title, title, '网页', '', 'u', 'HD', '/x', 1)

    def check_started_again(self, raw):
        history, kept = self.open()
        with open(kept, 'rb') as f:
            self.assertEqual(f.read(), raw)
        self.add(history)
        history.conn.close()
        history, kept = self.open()
        self.assertEqual(([r['title'] for r in history.recent()], kept), (['视频'], ''))

    def test_not_a_database(self):
        raw = b'garbage' * 1000
        with open(self.path, 'wb') as f:
            f.write(raw)
        self.check_started_again(raw)

    def test_damaged_page(self):
        history, _ = self.open()
        self.add(history)
        history.conn.close()
        with open(self.path, 'r+b') as f:       # the schema page behind an intact header
            f.seek(100)
            f.write(b'\xff' * 3900)
        with open(self.path, 'rb') as f:
            raw = f.read()
        self.check_started_again(raw)

    def test_leftover_journal_moves_along(self):
        for name in ('', '-wal', '-shm'):
            with open(self.path + name, 'wb') as f:
                f.write(b'garbage' * 1000)
        _, kept = self.open()
        self.assertTrue(os.path.exists(kept))
        for tail in ('-wal', '-shm'):
            self.assertFalse(os.path.exists(self.path + tail))

    def test_good_and_new_databases_stay(self):
        history, kept = self.open()
        self.assertEqual(kept, '')
        self.add(history)
        self.assertEqual(self.open()[1], '')
        self.assertEqual(os.listdir(self.folder), ['history.db'])

    def test_locked_or_unreadable_is_not_damage(self):
        history, _ = self.open()
        self.add(history)
        history.conn.close()
        with open(self.path, 'rb') as f:
            raw = f.read()
        for code in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_IOERR, sqlite3.SQLITE_CANTOPEN, sqlite3.SQLITE_FULL):
            error = sqlite3.OperationalError('no')
            error.sqlite_errorcode = code
            with patch.object(History, '_migrate', side_effect=error), self.assertRaises(sqlite3.OperationalError):
                History.open(self.path)
        with open(self.path, 'rb') as f:
            self.assertEqual(f.read(), raw)
        self.assertEqual(os.listdir(self.folder), ['history.db'])


if __name__ == '__main__':
    unittest.main()
