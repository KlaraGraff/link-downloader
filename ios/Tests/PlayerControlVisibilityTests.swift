import AVFoundation
import XCTest
@testable import LinkDownloader

final class PlayerControlVisibilityTests: XCTestCase {
    func testStartsVisibleThenPlayingCanHideAndTapToggles() throws {
        var state = PlayerControlVisibility()
        XCTAssertTrue(state.visible)
        XCTAssertNil(state.ticket)
        state.playbackChanged(.playing)
        state.expire(try XCTUnwrap(state.ticket))
        XCTAssertFalse(state.visible)
        XCTAssertNil(state.ticket)
        state.toggle()
        XCTAssertTrue(state.visible)
        XCTAssertNotNil(state.ticket)
        state.toggle()
        XCTAssertFalse(state.visible)
        XCTAssertNil(state.ticket)
    }

    func testPauseAndBufferingCancelAndReveal() throws {
        for status in [AVPlayer.TimeControlStatus.paused, .waitingToPlayAtSpecifiedRate] {
            var state = PlayerControlVisibility()
            state.playbackChanged(.playing)
            let id = try XCTUnwrap(state.ticket)
            state.playbackChanged(status)
            state.expire(id)
            state.toggle()
            XCTAssertTrue(state.visible)
            XCTAssertNil(state.ticket)
            state.playbackChanged(.playing)
            state.expire(try XCTUnwrap(state.ticket))
            state.playbackChanged(status)
            XCTAssertTrue(state.visible)
        }
    }

    func testInteractionHoldsSurvivePlaybackAndOtherHolds() throws {
        for hold in [PlayerControlVisibility.Hold.scrub, .menu, .settings, .routePicker, .voiceOver] {
            var state = PlayerControlVisibility()
            state.playbackChanged(.playing)
            let id = try XCTUnwrap(state.ticket)
            state.hold(hold, active: true)
            state.expire(id)
            state.playbackChanged(.paused)
            state.playbackChanged(.playing)
            let other: PlayerControlVisibility.Hold = hold == .menu ? .voiceOver : .menu
            state.hold(other, active: true)
            state.hold(other, active: false)
            state.toggle()
            XCTAssertTrue(state.visible)
            XCTAssertNil(state.ticket)
            state.hold(hold, active: false)
            state.expire(id)
            XCTAssertTrue(state.visible)
            state.expire(try XCTUnwrap(state.ticket))
            XCTAssertFalse(state.visible)
        }
    }

    func testRotationAndButtonCancelOldTimerWithoutChangingPlayback() throws {
        var state = PlayerControlVisibility()
        state.playbackChanged(.playing)
        let first = try XCTUnwrap(state.ticket)
        state.reveal()
        let second = try XCTUnwrap(state.ticket)
        state.rotated()
        state.expire(first)
        state.expire(second)
        XCTAssertTrue(state.visible)
        XCTAssertEqual(state.status, .playing)
        state.expire(try XCTUnwrap(state.ticket))
        state.rotated()
        XCTAssertFalse(state.visible)
        XCTAssertNil(state.ticket)
    }

    func testMenuWithoutCommentsOrExtrasOffersOnlySpeed() {
        XCTAssertEqual(PlayerMenuContent(danmakuAvailable: false, subtitleChoices: 0, audioTracks: 1, pictureInPicture: false).groups,
                       [[.speed]])
    }

    func testMenuWithCommentsKeepsToggleAndSettingsTogetherFirst() {
        // Availability, not the on/off preference, decides: settings stay reachable when comments are off.
        XCTAssertEqual(PlayerMenuContent(danmakuAvailable: true, subtitleChoices: 0, audioTracks: 0, pictureInPicture: false).groups,
                       [[.showDanmaku, .danmakuSettings], [.speed]])
    }

    func testMenuOffersSubtitlesAndAudioOnlyWhenThereIsAChoice() {
        XCTAssertEqual(PlayerMenuContent(danmakuAvailable: false, subtitleChoices: 2, audioTracks: 0, pictureInPicture: false).groups,
                       [[.speed, .subtitles]])
        XCTAssertEqual(PlayerMenuContent(danmakuAvailable: false, subtitleChoices: 0, audioTracks: 2, pictureInPicture: false).groups,
                       [[.speed, .audio]])
    }

    func testMenuOffersPictureInPictureOnlyWhenPossible() {
        XCTAssertEqual(PlayerMenuContent(danmakuAvailable: false, subtitleChoices: 0, audioTracks: 0,
                                         pictureInPicture: true).groups,
                       [[.speed, .pictureInPicture]])
    }

    func testPictureInPictureAudioUsesThePlaybackCategory() throws {
        let session = AVAudioSession.sharedInstance()
        let (category, mode) = (session.category, session.mode)
        defer { try? session.setCategory(category, mode: mode) }
        PlayerPictureInPicture.configureAudio()
        XCTAssertEqual(session.category, .playback)
        XCTAssertEqual(session.mode, .moviePlayback)
    }

    func testTwoQuickSkipsAddUpWhileTheFirstSeekIsStillRunning() throws {
        var pending = PendingSeek()
        let first = try XCTUnwrap(pending.skip(by: 10, from: 5, duration: 100))
        // currentTime() has not moved yet.
        let second = try XCTUnwrap(pending.skip(by: 10, from: 5, duration: 100))
        XCTAssertEqual(first.seconds, 15)
        XCTAssertEqual(second.seconds, 25)
        pending.finish(first.id) // interrupted seek reports late
        XCTAssertEqual(pending.target, 25)
        pending.finish(second.id)
        XCTAssertNil(pending.target)
    }

    func testSkipClampsAtStartAndEnd() throws {
        var pending = PendingSeek()
        XCTAssertEqual(try XCTUnwrap(pending.skip(by: -10, from: 4, duration: 100)).seconds, 0)
        XCTAssertEqual(try XCTUnwrap(pending.skip(by: 10, from: 4, duration: 100)).seconds, 10)
        _ = pending.begin(95)
        XCTAssertEqual(try XCTUnwrap(pending.skip(by: 10, from: 4, duration: 100)).seconds, 100)
        XCTAssertNil(pending.skip(by: 10, from: 4, duration: .nan))
    }
}
