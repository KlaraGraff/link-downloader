@preconcurrency import AVFoundation
import Foundation
import os

/// Register every input before an abort can mark any input finished. Finish on
/// the same serial queue as append, even if AVFoundation never calls back.
struct WriterTrack: Sendable {
    typealias Hook = @Sendable () -> Void
    let queue: DispatchQueue
    let request: @Sendable (@escaping Hook) -> Void
    let ready: @Sendable () -> Bool
    let appendNext: @Sendable () throws -> Bool
    let finish: @Sendable (Bool) -> Void

    private final class State: @unchecked Sendable {
        let error = OSAllocatedUnfairLock(initialState: Error?.none)
        let registered = DispatchGroup()
        let finished = DispatchGroup()
        var hooks: [Hook] = [] // immutable after registration

        func fail(_ failure: Error) {
            let first = error.withLock { value in
                guard value == nil else { return false }
                value = failure
                return true
            }
            if first {
                registered.notify(queue: .global(qos: .utility)) {
                    for hook in self.hooks { hook() }
                }
            }
        }
    }

    private func register(_ state: State) -> Hook {
        final class Flag: @unchecked Sendable { var finished = false }
        let flag = Flag()
        let group = state.finished
        let error = state.error
        group.enter()
        let complete: Hook = {
            guard !flag.finished else { return }
            flag.finished = true
            finish(error.withLock { $0 != nil })
            group.leave()
        }
        state.hooks.append { queue.async(execute: complete) }
        return {
            request { [weak state] in
                guard let state else { return }
                while !flag.finished && ready() && error.withLock({ $0 == nil }) {
                    do {
                        guard try appendNext() else { complete(); return }
                    } catch {
                        state.fail(error)
                        return
                    }
                }
            }
        }
    }

    static func run(_ tracks: [WriterTrack], writer: AVAssetWriter? = nil) async throws {
        let state = State()
        state.registered.enter()
        let starts = tracks.map { $0.register(state) }
        for start in starts { start() }
        state.registered.leave()
        // A writer can also fail asynchronously while every input is backpressured.
        let monitor = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        monitor.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        monitor.setEventHandler {
            if let writer, writer.status == .failed || writer.status == .cancelled {
                state.fail(MediaKitError.writerFailed(writer.error?.localizedDescription ?? "写入中断"))
            }
        }
        monitor.resume()
        defer { monitor.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.finished.notify(queue: .global(qos: .utility)) { continuation.resume() }
            }
        } onCancel: {
            state.fail(MediaKitError.cancelled)
        }
        if let failure = state.error.withLock({ $0 }) { throw failure }
    }
}
