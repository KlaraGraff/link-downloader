"""An imported history gets new numbers, so cloud backup marks of the replaced one never match its records and batches."""
import os
import tempfile
import unittest
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, history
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
        for module, name, value in ((config, 'DATA', self.data), (history, 'DB_PATH', self.path),
                                    (config, 'IMPORTED', self.path + '.imported'), (history, 'IMPORTED', self.path + '.imported')):
            self.enterContext(patch.object(module, name, value))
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
        with patch('app.history.os.remove', side_effect=OSError), self.assertRaises(OSError):
            History.open(self.path)
        self.check(self.open())

    def test_nothing_changes_without_an_import(self):
        self.assertLess(self.open().recent()[0]['id'], 100)


if __name__ == '__main__':
    unittest.main()
