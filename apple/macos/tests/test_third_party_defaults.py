"""The Kuaishou live-clip helper sends the work's link to a third party. On Apple devices it starts switched off."""
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation

install_test_isolation()
from app import ks_service

assert_runtime_isolated()


class ThirdPartyDefaultsTest(unittest.TestCase):
    def default(self, platform):
        code = ("import sys\nsys.platform = sys.argv[1]\nfrom app import ks_service as k\n"
                "print(k.AUTO_DEFAULT)")
        with tempfile.TemporaryDirectory() as data:
            got = subprocess.run([sys.executable, '-c', code, platform], check=True, capture_output=True, text=True, timeout=30,
                                 env=dict(os.environ, APPDATA=data))
        return got.stdout.strip()

    def test_off_on_apple_on_elsewhere(self):
        self.assertEqual([self.default(p) for p in ('darwin', 'ios', 'win32')], ['False', 'False', 'True'])

    def test_someone_without_saved_choice_stays_off(self):
        """Also an update from a version that did not have the feature."""
        with tempfile.TemporaryDirectory() as data, mock.patch.object(ks_service, 'AUTO_DEFAULT', False):
            self.assertIs(ks_service.load(data)[1], False)


if __name__ == '__main__':
    unittest.main()
