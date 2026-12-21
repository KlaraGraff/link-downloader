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
        for hold in [PlayerControlVisibility.Hold.scrub, .menu, .routePicker, .voiceOver] {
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
}
