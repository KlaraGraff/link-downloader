"""Exercise legacy staging and a fresh startup against disposable stores."""
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

ROOT = Path(install_test_isolation())
from app import config

assert_runtime_isolated()


class LegacyImportTest(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory(dir=ROOT))
        self.data = Path(tmp) / 'VideoDownloader'
        self.pending = self.data / 'import_pending'
        self.src = Path(tmp) / 'legacy'
        self.enterContext(patch.object(config, 'PENDING', str(self.pending)))
        for folder, marker in [(self.src, 'legacy'), (self.data, 'current')]:
            folder.mkdir()
            (folder / 'config.json').write_text(json.dumps(dict(download_dir=marker)))
            (folder / 'tasks.json').write_text(json.dumps([dict(title=marker)]))
            db = sqlite3.connect(folder / 'history.db')
            with db:
                db.execute('CREATE TABLE history(marker TEXT)')
                db.execute('INSERT INTO history VALUES(?)', (marker,))
            db.close()
        (self.src / 'avatar').write_text('test')

    def restart(self, code='import app.config'):
        subprocess.run([sys.executable, '-c', code], check=True, timeout=15,
                       env=dict(os.environ, APPDATA=str(self.data.parent)))

    def check_store(self, marker):
        self.assertEqual(json.loads((self.data / 'config.json').read_text())['download_dir'], marker)
        self.assertEqual(json.loads((self.data / 'tasks.json').read_text())[0]['title'], marker)
        db = sqlite3.connect(self.data / 'history.db')
        try:
            self.assertEqual(db.execute('SELECT marker FROM history').fetchone()[0], marker)
        finally:
            db.close()

    def stage(self):
        return config.import_legacy(self.src, dest=config.PENDING)

    def fail_copy(self, item):
        copy = shutil.copy2

        def injected(src, dst):
            if Path(src).name == item:
                raise OSError('copy failed')
            return copy(src, dst)

        with patch.object(shutil, 'copy2', injected), self.assertRaisesRegex(OSError, 'copy failed'):
            self.stage()
        self.restart()
        self.check_store('current')
        self.assertFalse(self.pending.exists())

    def test_second_copy_failure(self):
        self.fail_copy('history.db')

    def test_late_failure(self):
        self.fail_copy('avatar')

    def test_cleanup_failure_cannot_replay_import(self):
        self.stage()
        self.restart("""
from unittest.mock import patch
with patch('os.remove', side_effect=PermissionError), patch('shutil.rmtree', side_effect=PermissionError):
    import app.config
""")
        self.check_store('legacy')
        settings = self.data / 'config.json'
        settings.write_text(json.dumps(dict(download_dir='newer')))
        self.restart()
        self.assertEqual(json.loads(settings.read_text())['download_dir'], 'newer')
        self.assertFalse(self.pending.exists())

    def test_failed_claim_leaves_live_store_untouched(self):
        self.stage()
        self.restart("""
from unittest.mock import patch
with patch('os.rename', side_effect=PermissionError):
    import app.config
""")
        self.check_store('current')
        self.assertTrue(self.pending.is_dir())

    def test_interrupted_apply_kept_for_manual_recovery(self):
        self.stage()
        self.restart("""
from unittest.mock import patch
with patch('shutil.copy2', side_effect=OSError):
    import app.config
""")
        self.restart()
        self.check_store('current')
        self.assertEqual(len(list(self.data.glob('import_consumed-*/config.json'))), 1)

    def test_unmarked_is_quarantined(self):
        shutil.copytree(self.src, self.pending)
        self.restart()
        self.check_store('current')
        self.assertFalse(self.pending.exists())
        self.assertEqual(len(list(self.data.glob('import_quarantine-*/config.json'))), 1)

    def test_incomplete_generation(self):
        self.stage()
        (self.pending / 'tasks.json').unlink()
        self.restart()
        self.check_store('current')

    def test_truncated_nested_file(self):
        (self.src / 'cookies').mkdir()
        (self.src / 'cookies' / 'example').write_text('test')
        self.stage()
        (self.pending / 'cookies' / 'example').write_text('')
        self.restart()
        self.check_store('current')

    def test_invalid_json(self):
        (self.src / 'tasks.json').write_text('{')
        with self.assertRaises(OSError):
            self.stage()
        self.assertFalse(self.pending.exists())

    def test_short_copy(self):
        copy = shutil.copy2

        def truncate(src, dst):
            copy(src, dst)
            if Path(src).name == 'avatar':
                Path(dst).write_bytes(b'')

        with patch.object(shutil, 'copy2', truncate), self.assertRaises(OSError):
            self.stage()
        self.assertFalse(self.pending.exists())

    def test_failed_retry_keeps_previous_complete_import(self):
        self.stage()
        (self.src / 'tasks.json').write_text('{')
        with self.assertRaises(OSError):
            self.stage()
        self.restart()
        self.check_store('legacy')

    def test_restage_does_not_merge(self):
        self.stage()
        (self.src / 'avatar').unlink()
        self.stage()
        self.restart()
        self.check_store('legacy')
        self.assertFalse((self.data / 'avatar').exists())
        self.assertFalse(self.pending.exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'Mac instance lock')
    def test_secondary_launch_does_not_apply(self):
        import fcntl
        self.stage()
        with (self.data / 'instance.lock').open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.restart('from apple.macos.main_mac import main; main()')
            self.check_store('current')
        self.restart()
        self.check_store('legacy')
