import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT))
from apple.macos.player_target import PlayTarget, candidate, resolve


def task(path, **fields):
    return {'status': 'done', 'option': {'kind': 'video'}, 'filepath': path, **fields}


def history(path, **fields):
    return {'kind': 'video', 'count': 0, 'filepath': path, **fields}


class PlayerTargetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def file(self, name, data=b'x'):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return str(path)

    def assert_video_opens(self, snapshot, expected, *paths):
        with mock.patch.object(os, 'open', wraps=os.open) as opened:
            self.assertEqual(resolve(snapshot), expected)
        self.assertEqual([call.args[0] for call in opened.call_args_list], list(paths))

    def test_kept_original_wins_and_valid_xml_is_attached(self):
        video = self.file('多.点 视频.mp4')
        burned = self.file('多.点 视频 [弹幕版].mp4')
        xml = self.file('弹幕数据/多.点 视频.xml', b'<i/>')
        snap = task(video, burned_path=burned, danmaku_xml=xml, outputs=[burned], extras=['burned'])
        self.assertEqual(candidate(snap), (video, False))
        self.assertEqual(resolve(snap), PlayTarget(video, xml, False))

    def test_history_and_tasks_without_xml_field_derive_exact_name(self):
        stem = '中文#A.v2 [1080p] [片段 1m23s-2m05s] (2)'
        video = self.file(stem + '.MP4')
        xml = self.file('弹幕数据/' + stem + '.xml', b'<i/>')
        for snap in (history(video), task(video), task(video, danmaku_xml='')):
            self.assertEqual(resolve(snap), PlayTarget(video, xml, False))

    def test_conflicting_supplied_path_skips_all_xml_access(self):
        video = self.file('clip.mp4')
        self.file('弹幕数据/clip.xml')
        for supplied in (self.file('other.xml'), self.file('弹幕数据/clip.txt'), '弹幕数据/clip.xml'):
            self.assert_video_opens(task(video, danmaku_xml=supplied), PlayTarget(video, None, False), video)

    def test_no_fuzzy_match_or_ass_fallback(self):
        video = self.file('clip (2).mp4')
        self.file('弹幕数据/clip.xml')
        self.file('弹幕数据/clip (2).ass')
        self.file('clip (2).xml')
        self.assertEqual(resolve(history(video)), PlayTarget(video, None, False))

    def test_burned_identity_including_hardlink_skips_xml(self):
        video = self.file('clip.mp4')
        xml = self.file('弹幕数据/clip.xml')
        alias = str(self.root / 'retained.mp4')
        os.link(video, alias)
        for recorded in (video, alias):
            snap = SimpleNamespace(**task(video, burned_path=recorded, danmaku_xml=xml))
            self.assertEqual(candidate(snap), (video, recorded == video))
            self.assert_video_opens(snap, PlayTarget(video, None, True), video)

    def test_burn_marker_on_either_side_of_copy_number_skips_xml(self):
        for stem in ('clip [弹幕版] (2)', 'clip (2) [弹幕版]'):
            video = self.file(stem + '.mp4')
            xml = self.file('弹幕数据/' + stem + '.xml')
            self.assert_video_opens(task(video, danmaku_xml=xml), PlayTarget(video, None, True), video)

    def test_old_history_quality_skips_xml(self):
        video = self.file('old.mp4')
        self.file('弹幕数据/old.xml')
        snap = {'kind': 'video', 'filepath': video, 'quality': '1080p 弹幕版'}
        self.assert_video_opens(snap, PlayTarget(video, None, True), video)

    def test_parent_marker_and_display_title_do_not_imply_burn(self):
        video = self.file('[弹幕版]/clip.mp4')
        xml = self.file('[弹幕版]/弹幕数据/clip.xml')
        snap = history(video, title='[弹幕版]', quality='弹幕版 1080p')
        self.assertEqual(resolve(snap), PlayTarget(video, xml, False))

    def test_failed_burn_keeps_original(self):
        video = self.file('clip.mp4')
        snap = task(video, burned_path=str(self.root / 'missing-burn.mp4'))
        self.assertEqual(resolve(snap), PlayTarget(video, None, False))

    def test_deleted_original_allows_only_task_fallback_and_skips_xml(self):
        burned = self.file('burned.mp4')
        self.file('弹幕数据/burned.xml')
        original = self.file('clip.mp4')
        os.unlink(original)
        self.assert_video_opens(task(original, burned_path=burned), PlayTarget(burned, None, True), original, burned)
        self.assertIsNone(resolve(history(original, burned_path=burned)))
        self.assertIsNone(resolve(task(original)))

    def test_denied_directory_or_linked_original_never_switches_to_burn(self):
        burned = self.file('burned.mp4')
        denied = self.file('private.mp4')
        os.chmod(denied, 0)
        self.addCleanup(os.chmod, denied, 0o600)
        directory = self.root / 'directory.mp4'
        directory.mkdir()
        alias = self.root / 'alias.mp4'
        alias.symlink_to(burned)
        dangling = self.root / 'dangling.mp4'
        dangling.symlink_to(self.root / 'deleted.mp4')
        for path in (denied, str(directory), str(alias), str(dangling)):
            self.assert_video_opens(task(path, burned_path=burned), None, path)

    def test_fallback_requires_a_readable_video(self):
        missing = str(self.root / 'deleted.mp4')
        denied = self.file('private.mp4')
        os.chmod(denied, 0)
        self.addCleanup(os.chmod, denied, 0o600)
        for path in (denied, self.file('notes.txt'), self.file('clip.temp.mp4'), 'relative.mp4'):
            self.assertIsNone(resolve(task(missing, burned_path=path)))

    def test_candidate_accepts_completed_video_snapshots_without_io(self):
        with mock.patch.object(os, 'open', side_effect=AssertionError), \
                mock.patch.object(os, 'stat', side_effect=AssertionError), \
                mock.patch.object(os, 'lstat', side_effect=AssertionError):
            for ext in ('mp4', 'mkv', 'ts', 'webm'):
                path = str(self.root / ('clip.' + ext))
                option = SimpleNamespace(kind='video')
                for snap in (task(path), task(path, status='exists', option=option), history(path)):
                    self.assertEqual(candidate(snap), (path, False))

    def test_invalid_metadata_and_known_missing_are_rejected(self):
        path = self.file('clip.mp4')
        cases = [
            {'filepath': path}, task(path, status='running'), task(path, status='failed'),
            task(path, option=None), task(path, option={'kind': 'audio'}), task(path, option={'kind': 'gallery'}),
            task(path, option={'kind': 'video', 'convert': 'gif'}), history(path, count=2),
            history(path, kind='pan'), history(path, kind='audio'), history(path, kind='cloud'),
            task(path, missing=True), history(path, missing=True), history(path, exists=False), task(path, exists=False),
        ]
        for snap in cases:
            with self.subTest(snapshot=snap):
                self.assertIsNone(candidate(snap))
                self.assert_video_opens(snap, None)

    def test_empty_relative_remote_temporary_and_non_video_paths_are_rejected(self):
        paths = ['', None, 'clip.mp4', 'https://example.invalid/a.mp4', 'file:///clip.mp4', '/bad\0.mp4']
        paths.extend(self.file('clip.' + ext) for ext in ('txt', 'gif', 'mp3', 'temp.mp4', 'part.mp4', 'mp4.part'))
        for path in paths:
            for snap in (task(path), history(path)):
                with self.subTest(snapshot=snap):
                    self.assertIsNone(candidate(snap))
                    self.assert_video_opens(snap, None)

    def test_absent_empty_denied_directory_and_linked_xml_are_ignored(self):
        video = self.file('clip.mp4')
        target = PlayTarget(video, None, False)
        self.assertEqual(resolve(history(video)), target)
        xml = Path(self.file('弹幕数据/clip.xml', b''))
        self.assertEqual(resolve(history(video)), target)
        xml.write_bytes(b'<i/>')
        xml.chmod(0)
        self.assertEqual(resolve(history(video)), target)
        xml.unlink()
        xml.mkdir()
        self.assertEqual(resolve(history(video)), target)
        xml.rmdir()
        xml.symlink_to(self.file('elsewhere.xml'))
        self.assertEqual(resolve(history(video)), target)

    def test_symlinked_sidecar_directory_cannot_escape(self):
        video = self.file('downloads/clip.mp4')
        self.file('outside/clip.xml')
        folder = self.root / 'downloads' / '弹幕数据'
        folder.symlink_to(self.root / 'outside', target_is_directory=True)
        self.assertEqual(resolve(history(video)), PlayTarget(video, None, False))


if __name__ == '__main__':
    unittest.main()
