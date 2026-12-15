import Foundation

/// Lock-protected, non-main-thread progress store supporting the unified `video:<id>` / `pan:<id>`
/// key space and <= 4 Hz dirty-snapshot consumption (PLAN.md §6 / §15.2).
public final class LiveProgressStore: ProgressStore, @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [String: TaskProgress] = [:]
    private var dirtyIDs: Set<String> = []

    public init() {}

    // MARK: - Unified Key Space Helpers

    public static func videoKey(for rawTaskID: String) -> String {
        rawTaskID.hasPrefix("video:") ? rawTaskID : "video:\(rawTaskID)"
    }

    public static func panKey(for rawTaskID: String) -> String {
        rawTaskID.hasPrefix("pan:") ? rawTaskID : "pan:\(rawTaskID)"
    }

    // MARK: - Fast Synchronous API (for Python/Go/URLSession background callbacks)

    public func updateSync(_ progress: TaskProgress) {
        lock.lock()
        latest[progress.taskID] = progress
        dirtyIDs.insert(progress.taskID)
        lock.unlock()
    }

    public func updateBatchSync(_ items: [TaskProgress]) {
        guard !items.isEmpty else { return }
        lock.lock()
        for item in items {
            latest[item.taskID] = item
            dirtyIDs.insert(item.taskID)
        }
        lock.unlock()
    }

    public func snapshotSync() -> [String: TaskProgress] {
        lock.lock()
        let copy = latest
        lock.unlock()
        return copy
    }

    public func consumeDirtySnapshotSync() -> [String: TaskProgress] {
        lock.lock()
        guard !dirtyIDs.isEmpty else {
            lock.unlock()
            return [:]
        }
        var delta: [String: TaskProgress] = [:]
        delta.reserveCapacity(dirtyIDs.count)
        for id in dirtyIDs {
            if let value = latest[id] {
                delta[id] = value
            }
        }
        dirtyIDs.removeAll(keepingCapacity: true)
        lock.unlock()
        return delta
    }

    public func removeSync(taskID: String) {
        lock.lock()
        latest.removeValue(forKey: taskID)
        dirtyIDs.remove(taskID)
        // Also clear prefixed aliases if a raw ID was passed.
        let videoAlias = Self.videoKey(for: taskID)
        if videoAlias != taskID {
            latest.removeValue(forKey: videoAlias)
            dirtyIDs.remove(videoAlias)
        }
        let panAlias = Self.panKey(for: taskID)
        if panAlias != taskID {
            latest.removeValue(forKey: panAlias)
            dirtyIDs.remove(panAlias)
        }
        lock.unlock()
    }

    // MARK: - ProgressStore Protocol

    public func update(_ progress: TaskProgress) async {
        updateSync(progress)
    }

    public func updateBatch(_ items: [TaskProgress]) async {
        updateBatchSync(items)
    }

    public func snapshot() async -> [String: TaskProgress] {
        snapshotSync()
    }

    public func consumeDirtySnapshot() async -> [String: TaskProgress] {
        consumeDirtySnapshotSync()
    }

    public func remove(taskID: String) async {
        removeSync(taskID: taskID)
    }
}
