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
from app import config, legacy_data

assert_runtime_isolated()


class LegacyImportTest(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory(dir=ROOT))
        self.data = Path(tmp) / 'VideoDownloader'
        self.pending = self.data / 'import_pending'
        self.src = Path(tmp) / 'legacy'
        self.enterContext(patch.object(config, 'PENDING', str(self.pending)))
        self.enterContext(patch.object(config, 'DATA', str(self.data)))
        for folder, marker in [(self.src, 'legacy'), (self.data, 'current')]:
            folder.mkdir()
            (folder / 'config.json').write_text(json.dumps(dict(download_dir=marker)))
            (folder / 'tasks.json').write_text(json.dumps([dict(title=marker, video={}, option={})]))
            db = sqlite3.connect(folder / 'history.db')
            with db:
                db.execute('CREATE TABLE downloads(id, vkey, title, platform, uploader, url, quality, filepath, size, ts)')
                db.execute('INSERT INTO downloads(title) VALUES(?)', (marker,))
            db.close()
        (self.src / 'avatar').mkdir()
        (self.src / 'avatar' / 'me.png').write_text('test')

    def restart(self, code='from app.legacy_data import prepare_data; prepare_data()'):
        subprocess.run([sys.executable, '-c', code], check=True, timeout=15,
                       env=dict(os.environ, APPDATA=str(self.data.parent)))

    def check_store(self, marker):
        self.assertEqual(json.loads((self.data / 'config.json').read_text())['download_dir'], marker)
        self.assertEqual(json.loads((self.data / 'tasks.json').read_text())[0]['title'], marker)
        db = sqlite3.connect(self.data / 'history.db')
        try:
            self.assertEqual(db.execute('SELECT title FROM downloads').fetchone()[0], marker)
        finally:
            db.close()

    def stage(self):
        return legacy_data.stage_import(self.src)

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
        self.fail_copy('me.png')

    def test_cleanup_failure_cannot_replay_import(self):
        self.stage()
        self.restart("""
from unittest.mock import patch
with patch('os.remove', side_effect=PermissionError), patch('shutil.rmtree', side_effect=PermissionError):
    from app.legacy_data import prepare_data; prepare_data()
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
    from app.legacy_data import prepare_data; prepare_data()
""")
        self.check_store('current')
        self.assertTrue(self.pending.is_dir())

    def test_interrupted_apply_is_tried_again(self):
        self.stage()
        self.restart("""
from unittest.mock import patch
with patch('shutil.copy2', side_effect=OSError):
    from app.legacy_data import prepare_data; prepare_data()
""")
        self.check_store('current')
        self.restart()
        self.check_store('legacy')

    def test_importing_the_module_changes_nothing(self):
        self.stage()
        self.restart('import app.config, app.legacy_data')
        self.check_store('current')
        self.assertTrue(self.pending.is_dir())

    def test_mac_start_applies_it_before_the_window_opens(self):
        self.stage()
        self.restart("""
import sys, types
from unittest import mock
from apple.macos import bootstrap, main_mac
from app import config
seen = []
def run(instance, startup_notice=None):
    import json, os
    seen.append((json.load(open(os.path.join(config.DATA, 'config.json')))['download_dir'], startup_notice))
lock = types.ModuleType('lock')
lock.MacSingleInstance = lambda: mock.Mock(primary=True)
gui = types.ModuleType('gui')
gui.run = run
with (mock.patch.dict(sys.modules, {'apple.macos.adapters.single_instance': lock, 'app.gui': gui}),
      mock.patch.object(bootstrap, 'install_gui_adapters')):
    sys.argv = ['main_mac.py']
    main_mac.main()
assert seen == [('legacy', None)], seen
""")

    def test_invalid_json(self):
        (self.src / 'tasks.json').write_text('{')
        with self.assertRaises(OSError):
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
        shutil.rmtree(self.src / 'avatar')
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
