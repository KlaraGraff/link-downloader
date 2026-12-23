"""An imported history gets new numbers, so cloud backup marks of the replaced one never match its records and batches."""
import os
import sqlite3
import tempfile
import unittest
from unittest.mock import DEFAULT, patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config
from app.history import History

assert_runtime_isolated()


class ImportNumbersTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.data, self.old = (os.path.join(temp.name, n) for n in ('data', 'old'))
        os.mkdir(self.data)
        os.mkdir(self.old)
        self.path = os.path.join(self.data, 'history.db')
        self.enterContext(patch.object(config, 'DATA', self.data))
        self.fill(self.path, '现在的')
        self.fill(os.path.join(self.old, 'history.db'), '旧版的')

    def fill(self, path, title):
        db = History(path)
        section = db.create_section('分区')
        record = db.add_record(title, title, '网页', '', 'u', 'HD', '/x', 1)
        db.move([record], section)
        db.add_parse('video', title, title, '网页', '', 'u', '', 1, 1)
        db.update_batch(db.add_batch('quark', 's', title, 'u', '/x', ['t']), record_id=record)
        db.conn.close()

    def open(self):
        db, kept = History.open(self.path)
        self.addCleanup(db.conn.close)
        self.assertEqual(kept, '')
        return db

    def check(self, db):
        record, parse, batch = db.recent()[0], db.parses()[0], db.batches(('active', 'done'))[0]
        self.assertEqual((record['title'], parse['title'], batch['title']), ('旧版的',) * 3)
        self.assertEqual(batch['record_id'], record['id'])
        self.assertEqual(record['section_id'], next(s['id'] for s in db.sections() if s['name'] == '分区'))
        new = db.add_batch('quark', 's', 'new', 'u', '/x', ['n'])
        self.assertGreater(min(record['id'], parse['id'], batch['id'], new), 1 << 40)
        self.assertGreater(new, batch['id'])
        return record['id']

    def test_import_gets_new_numbers_once(self):
        config.import_legacy(self.old, dest=self.data)
        first = self.check(self.open())
        self.assertEqual(self.open().recent()[0]['id'], first)
        self.assertEqual(os.listdir(self.data), ['history.db'])

    def test_stop_before_the_new_numbers_are_saved(self):
        config.import_legacy(self.old, dest=self.data)
        db = History(self.path)
        self.addCleanup(db.conn.close)
        db.conn.set_authorizer(lambda action, arg, *_: sqlite3.SQLITE_DENY if arg == 'sqlite_sequence' else sqlite3.SQLITE_OK)
        with self.assertRaises(sqlite3.DatabaseError):
            db._renumber()
        db.conn.close()
        self.check(self.open())

    def test_a_failed_import_leaves_the_current_history_alone(self):
        for call in ('shutil.copy2', 'os.replace', 'sqlite3.connect'):
            with self.subTest(call=call), patch(call, side_effect=OSError('full')), self.assertRaises(OSError):
                config.import_legacy(self.old, dest=self.data)
            self.assertEqual(os.listdir(self.data), ['history.db'])
            record = self.open().recent()[0]
            self.assertEqual((record['title'], record['id']), ('现在的', 1))

    def test_the_copy_is_marked_before_it_takes_the_place(self):
        replace, seen = os.replace, []

        def look(src, dest):
            with open(src, 'rb') as f:
                seen.append(int.from_bytes(f.read(72)[68:], 'big'))     # application_id in the SQLite header
            replace(src, dest)
        with patch('os.replace', look):
            config.import_legacy(self.old, dest=self.data)
        self.assertEqual(seen, [config.IMPORTED])

    def test_files_of_a_stopped_import_are_not_mixed_in(self):
        for ext in ('', '-wal', '-shm', '-journal'):
            with open(self.path + '.importing' + ext, 'wb') as f:
                f.write(b'garbage' * 1000)
        with patch('sqlite3.connect', wraps=sqlite3.connect) as connect:
            connect.side_effect = lambda path, *a, **k: (self.assertEqual(
                [n for n in os.listdir(self.data) if n.startswith('history.db.importing')], ['history.db.importing']), DEFAULT)[1]
            config.import_legacy(self.old, dest=self.data)
        self.check(self.open())
        self.assertEqual(os.listdir(self.data), ['history.db'])

    def test_unreadable_damage_does_not_stop_the_app(self):
        path = os.path.join(self.old, 'history.db')
        with open(path, 'rb') as f:
            raw = f.read()
        with open(path, 'wb') as f:             # a broken name in the table list, which SQLite quotes in its message
            f.write(raw.replace(b'tabledownloadsdownloads', b'table\xff\xfewnloadsdownloads', 1).replace(b'CREATE TABLE downloads', b'CREATE \xff\xfeBLE downloads', 1))
        with self.assertRaises(OSError):
            config.import_legacy(self.old, dest=self.data)
        self.assertEqual(self.open().recent()[0]['title'], '现在的')

    def test_a_read_only_copy_becomes_writable(self):
        os.chmod(os.path.join(self.old, 'history.db'), 0o400)
        config.import_legacy(self.old, dest=self.data)
        self.assertTrue(os.stat(self.path).st_mode & 0o200)
        self.check(self.open())

    def test_records_in_the_old_log_are_imported(self):
        db = History(os.path.join(self.old, 'history.db'))
        self.addCleanup(db.conn.close)
        db.conn.execute('PRAGMA journal_mode=wal')
        db.add_record('log', '只在日志里', '网页', '', 'u', 'HD', '/x', 1)
        self.assertTrue(os.path.getsize(os.path.join(self.old, 'history.db-wal')))
        config.import_legacy(self.old, dest=self.data)
        self.assertEqual(sorted(r['title'] for r in self.open().recent()), ['只在日志里', '旧版的'])
        self.assertEqual(os.listdir(self.data), ['history.db'])

    def test_a_damaged_import_is_set_aside_once(self):
        with open(os.path.join(self.old, 'history.db'), 'wb') as f:
            f.write(b'garbage' * 1000)
        config.import_legacy(self.old, dest=self.data)
        db, kept = History.open(self.path)
        self.addCleanup(db.conn.close)
        self.assertTrue(kept)
        batch = db.add_batch('quark', 's', 'new', 'u', '/x', ['n'])
        self.assertEqual(self.open().batches(('active',))[0]['id'], batch)

    def test_nothing_changes_without_an_import(self):
        self.assertLess(self.open().recent()[0]['id'], 100)


if __name__ == '__main__':
    unittest.main()
