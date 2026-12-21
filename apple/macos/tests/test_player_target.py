import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT))
from apple.macos.player_target import PlayTarget, candidate, resolve


class PlayerTargetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def file(self, name, data=b'x'):
        path = self.root / name
        path.write_bytes(data)
        return str(path)

    def test_kept_original_wins_and_valid_xml_is_attached(self):
        video = self.file('多.点 视频.mp4')
        burned = self.file('多.点 视频.burned.mp4')
        xml = self.file('danmaku.xml', b'<i/>')
        snap = {'filepath': video, 'burned_path': burned, 'danmaku_xml': xml}
        self.assertEqual(candidate(snap), (video, False))
        self.assertEqual(resolve(snap), PlayTarget(video, xml, False))

    def test_only_burned_video_never_attaches_same_named_xml(self):
        video = self.file('clip.mp4')
        xml = self.file('clip.xml')
        snap = SimpleNamespace(filepath=video, burned_path=video, danmaku_xml=xml)
        self.assertEqual(candidate(snap), (video, True))
        self.assertEqual(resolve(snap), PlayTarget(video, None, True))

    def test_failed_burn_falls_back_to_original(self):
        video = self.file('clip.mp4')
        target = resolve({'filepath': video, 'burned_path': str(self.root / 'missing-burn.mp4')})
        self.assertEqual(target, PlayTarget(video, None, False))

    def test_deleted_original_falls_back_to_retained_burned_video(self):
        burned = self.file('clip.burned.mp4')
        missing = str(self.root / 'clip.mp4')
        self.assertEqual(resolve({'filepath': missing, 'burned_path': burned}), PlayTarget(burned, None, True))

    def test_old_history_without_new_fields(self):
        video = self.file('old.mp4')
        self.assertEqual(resolve({'filepath': video}), PlayTarget(video, None, False))

    def test_missing_and_empty_paths(self):
        self.assertIsNone(resolve({'filepath': ''}))
        self.assertIsNone(resolve({'filepath': str(self.root / 'gone.mp4')}))

    def test_non_video_is_rejected(self):
        path = self.file('notes.txt')
        self.assertIsNone(resolve({'filepath': path}))

    def test_fragment_in_filename_is_not_treated_as_url_fragment(self):
        path = self.file('clip#part.mp4')
        self.assertEqual(resolve({'filepath': path}), PlayTarget(path, None, False))

    def test_xml_is_optional_and_bad_or_unreadable_sidecars_are_ignored(self):
        video = self.file('clip.mp4')
        self.assertEqual(resolve({'filepath': video}), PlayTarget(video, None, False))
        directory = self.root / 'bad.xml'
        directory.mkdir()
        self.assertEqual(resolve({'filepath': video, 'danmaku_xml': str(directory)}), PlayTarget(video, None, False))

    def test_symlink_video_and_xml_are_rejected(self):
        actual = self.file('real.mp4')
        alias = self.root / 'alias.mp4'
        alias.symlink_to(actual)
        xml = self.file('real.xml')
        xml_alias = self.root / 'alias.xml'
        xml_alias.symlink_to(xml)
        self.assertIsNone(resolve({'filepath': str(alias)}))
        self.assertEqual(resolve({'filepath': actual, 'danmaku_xml': str(xml_alias)}), PlayTarget(actual, None, False))

    def test_permission_denied_video_is_rejected(self):
        video = self.file('private.mp4')
        os.chmod(video, 0)
        self.addCleanup(os.chmod, video, 0o600)
        self.assertIsNone(resolve({'filepath': video}))


if __name__ == '__main__':
    unittest.main()
