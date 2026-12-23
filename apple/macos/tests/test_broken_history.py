"""A damaged history database is set aside, never deleted, and a new one is started."""
import os
import sqlite3
import tempfile
import unittest
from unittest.mock import Mock, patch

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

    def test_damage_that_breaks_the_error_message(self):
        history, _ = self.open()
        history.conn.close()
        with open(self.path, 'rb') as f:
            raw = f.read()
        raw = raw.replace(b'tabledownloadsdownloads', b'table\xff\xfewnloadsdownloads', 1).replace(
            b'CREATE TABLE downloads', b'CREATE \xff\xfeBLE downloads', 1)
        with open(self.path, 'wb') as f:
            f.write(raw)
        with self.assertRaises(UnicodeDecodeError):
            History(self.path)
        self.check_started_again(raw)

    def damaged_with_log(self):
        """A damaged database whose latest records are only in its -wal. Returns the bytes of both."""
        source = os.path.join(self.folder, 'source.db')
        history = History(source)
        history.conn.execute('PRAGMA journal_mode=wal')
        self.add(history, '只在日志里')
        raw = {}
        for tail in ('', '-wal'):
            with open(source + tail, 'rb') as f:
                raw[tail] = f.read()
        history.conn.close()
        os.remove(source)
        raw[''] = b'\xff' * 100 + raw[''][100:]
        for tail, data in raw.items():
            with open(self.path + tail, 'wb') as f:
                f.write(data)
        return raw

    def check_kept(self, raw):
        """Every original is still there, unchanged, under some kept name."""
        for tail, data in raw.items():
            kept = []
            for name in os.listdir(self.folder):
                if '.broken-' in name and name.endswith(tail or name[-8:]):
                    with open(os.path.join(self.folder, name), 'rb') as f:
                        kept.append(f.read())
            self.assertIn(data, kept, tail)

    def test_unsaved_log_is_kept_unchanged(self):
        raw = self.damaged_with_log()
        history, kept = self.open()
        self.assertTrue(kept)
        self.assertEqual(history.recent(), [])
        self.check_kept(raw)

    def test_stop_between_renames(self):
        rename = os.rename
        for done in range(4):       # the log, its index, the database, the new database
            with self.subTest(done=done):
                raw, calls = self.damaged_with_log(), []

                def stop(a, b):
                    if len(calls) == done:
                        raise OSError('stopped')
                    calls.append(a)
                    rename(a, b)
                with patch('app.history.os.rename', stop), self.assertRaises(OSError):
                    History.open(self.path)
                history, kept = self.open()
                self.assertTrue(os.path.exists(kept))       # the next start still tells the user
                self.assertEqual(history.recent(), [])
                self.check_kept(raw)
                self.assertFalse([n for n in os.listdir(self.folder) if '.new-' in n])
                history.conn.close()
                os.remove(self.path)

    def test_no_room_for_a_new_database(self):
        raw = self.damaged_with_log()
        create = sqlite3.OperationalError('database or disk is full')
        create.sqlite_errorcode = sqlite3.SQLITE_FULL
        with patch.object(History, '_create', side_effect=create), self.assertRaises(sqlite3.OperationalError):
            History.open(self.path)
        for tail, data in raw.items():
            with open(self.path + tail, 'rb') as f:
                self.assertEqual(f.read(), data)
        self.assertTrue(self.open()[1])
        self.check_kept(raw)

    def test_new_numbers_never_meet_old_ones(self):
        """Cloud backup marks and upload groups are kept by record and batch number outside the database."""
        def numbers(history):
            self.add(history)
            return [history.recent()[0]['id'], history.add_batch('quark', 's', 't', 'u', '/x', ['a']),
                    history.create_section('分区')]
        history, _ = self.open()
        old = numbers(history)
        history.conn.close()
        with open(self.path, 'wb') as f:
            f.write(b'garbage' * 1000)
        history, _ = self.open()
        new = numbers(history)
        for a, b in zip(old, new):
            self.assertGreater(b, a + (1 << 40) - 1000)
        history.conn.close()
        self.assertGreater(min(numbers(self.open()[0])), max(old))      # also after a restart

    def test_numbers_without_a_history_differ_each_time(self):
        from app.pan_ui import PanMixin
        ids = []
        for _ in range(2):
            win = Mock(history=None, pan_batches={}, _pan_receipts={}, pan=Mock(tasks={}))
            win.cloud_wanted.return_value = False
            for receipt in 'ab':
                ids.append(PanMixin.pan_new_batch(win, None, 'quark', {}, '', 't', '/x', [{'id': receipt, 'batchId': receipt}]).id)
        self.assertEqual(len(set(ids)), 4)
        self.assertLess(max(ids), -(1 << 40))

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
