"""Saved logins stay out of the user's cookies.txt, and the Mac account name stays out of logs."""
import http.cookiejar
import os
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import config, core, logsafe, secure_store
from app.core import redaction

assert_runtime_isolated()


def cookie(name, value, domain):
    return http.cookiejar.Cookie(0, name, value, None, False, domain, True, True, '/', True, True,
                                 1999999999, False, None, None, {})


class CookieFileTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        before = tempfile.tempdir
        tempfile.tempdir = temp.name            # a temporary copy made by yt-dlp would land here
        self.addCleanup(setattr, tempfile, 'tempdir', before)
        self.path = self.folder / 'cookies.txt'
        self.text = '# Netscape HTTP Cookie File\n' + ''.join(
            f'.site{n}.test\tTRUE\t/\tFALSE\t1999999999\tname\t{"v" * 200}\n' for n in range(200))
        self.path.write_text(self.text)
        os.makedirs(core.COOKIE_DIR, exist_ok=True)
        # Other modules install the Mac adapters for good, and the isolated keychain has no key for saved logins.
        self.enterContext(patch.object(secure_store, '_backend', (lambda data: data[::-1],) * 2))
        store = os.path.join(core.COOKIE_DIR, 'site_example.test.bin')
        secure_store.save_cookies(store, [cookie('login', 'saved-secret', '.example.test')])
        self.addCleanup(os.remove, store)
        self.settings = config.Settings()
        self.settings.cookie_mode, self.settings.cookie_file = 'file', str(self.path)

    def session(self, **more):
        return core.new_ydl({**core.base_options(self.settings, core._Logger()), **more},
                            [cookie('page', 'page-secret', '.page.test')])

    def check_untouched(self):
        self.assertEqual(self.path.read_text(), self.text)
        self.assertEqual([p.name for p in self.folder.rglob('*')], ['cookies.txt'])

    def test_file_and_saved_logins_are_used_but_nothing_is_written(self):
        with self.session() as ydl:
            self.assertIn('name=', ydl.cookiejar.get_cookie_header('https://site7.test/'))
            self.assertIn('saved-secret', ydl.cookiejar.get_cookie_header('https://example.test/'))
            self.assertIn('page-secret', ydl.cookiejar.get_cookie_header('https://page.test/'))
        self.check_untouched()

    def test_nothing_is_written_after_an_error_or_with_a_reparse_stop(self):
        with self.assertRaises(ZeroDivisionError), self.session(vd_reparse_stop=lambda: False) as ydl:
            len(ydl.cookiejar)
            1 / 0
        self.check_untouched()

    def test_sessions_at_the_same_time_read_the_whole_file(self):
        failed = []

        def use():
            try:
                for _ in range(5):
                    with self.session() as ydl:
                        self.assertEqual(len(ydl.cookiejar), 202)
            except Exception as error:  # noqa: BLE001 - reported below
                failed.append(error)
        threads = [threading.Thread(target=use) for _ in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(failed, [])
        self.check_untouched()


class AccountNameTest(unittest.TestCase):
    def test_the_mac_account_name_is_masked_wherever_the_path_stands(self):
        for text in ("[Errno 13] '/Users/{}/Movies/a.mp4'", '/Users/{}', 'file:///Users/{}/a.mp4', '保存到/Users/{}/a',
                     "/System/Volumes/Data/Users/{}/a", "/Volumes/Anna's SSD/Users/{}/a", 'move /Volumes/USB to /Users/{}/a',
                     'path=/Users/{}/a /Users/{}/b'):
            for name in ('someone', 'some.one', 'Shared.one'):
                path = text.replace('{}', name)
                self.assertEqual(redaction.redact(path), text.replace('{}', '***'))
                # The Mac log adapter, when installed, shortens the masked home to ~. The name is gone either way.
                self.assertNotIn(name, logsafe.redact(path))

    def test_other_paths_stay_as_they_are(self):
        for text in ('/Users/Shared/a.mp4', '/Volumes/Disk/Movies/a.mp4', 'https://a.test/users/someone'):
            self.assertEqual(logsafe.redact(text), text)
        self.assertEqual(logsafe.redact('C:/Users/someone/a.mp4'), '%USERPROFILE%/a.mp4')


if __name__ == '__main__':
    unittest.main()
