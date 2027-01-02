import Foundation

/// For work that iOS stops when the app leaves the screen, such as video encoding. It waits until the app is back and
/// starts over. The waiting task can still be paused or cancelled.
public struct ForegroundRetry: Sendable {
    private let isInBackground: @Sendable () async -> Bool
    private let pollInterval: Duration
    private static let maxAttempts = 5

    public init(pollInterval: Duration = .milliseconds(500), isInBackground: @escaping @Sendable () async -> Bool) {
        self.pollInterval = pollInterval
        self.isInBackground = isInBackground
    }

    /// Starts again after an error that iOS names an interruption, and after any error while the app is in the
    /// background: the encoder does not always name the cause.
    public func run<T: Sendable>(
        isInterruption: @Sendable (Error) -> Bool,
        _ work: @Sendable () async throws -> T
    ) async throws -> T {
        for attempt in 1... {
            do {
                return try await work()
            } catch {
                try Task.checkCancellation()
                let isAway = await isInBackground()
                guard !(error is CancellationError), isAway || isInterruption(error), attempt < Self.maxAttempts else { throw error }
                while await isInBackground() { try await Task.sleep(for: pollInterval) }
            }
        }
        throw CancellationError()
    }
}
