import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

/// Abstraction for local user notifications so queue and background transfer remain cleanly testable.
public protocol NotificationDelivering: Sendable {
    func requestAuthorizationIfNeeded() async
    func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async
    func notifyDownloadFailed(taskID: String, title: String, error: String) async
    func notifyBackgroundPaused(pausedCount: Int) async
    func notifyBackgroundReadyToMerge(taskID: String, title: String) async
    func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async
    func cancelMeteredNotification() async
}

public extension NotificationDelivering {
    func notifyBackgroundReadyToMerge(taskID: String, title: String) async {}
}

/// No-op notifier for previews and unit tests.
public struct NoopNotifier: NotificationDelivering {
    public init() {}
    public func requestAuthorizationIfNeeded() async {}
    public func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async {}
    public func notifyDownloadFailed(taskID: String, title: String, error: String) async {}
    public func notifyBackgroundPaused(pausedCount: Int) async {}
    public func notifyBackgroundReadyToMerge(taskID: String, title: String) async {}
    public func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async {}
    public func cancelMeteredNotification() async {}
}

/// Native `UNUserNotificationCenter` notification dispatcher (PLAN.md §7 / §8).
public actor LocalNotifier: NotificationDelivering {
    private static let meteredNotificationID = "io.github.klaragraff.linkdownloader.metered"
    private static let backgroundPausedNotificationID = "io.github.klaragraff.linkdownloader.bg_paused"

    private let isEnabled: Bool
    private var requestedAuthorization = false

    public init(isEnabled: Bool = true) {
        self.isEnabled = isEnabled
    }

    public func requestAuthorizationIfNeeded() async {
        guard isEnabled, !requestedAuthorization else { return }
        requestedAuthorization = true
        #if canImport(UserNotifications)
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        #endif
    }

    public func notifyDownloadCompleted(taskID: String, title: String, tag: String, savedWhere: String) async {
        let heading = tag.isEmpty ? "下载完成" : "下载完成 · \(tag)"
        let body = savedWhere.isEmpty ? title : "\(title)（已保存到\(savedWhere)）"
        await deliver(
            identifier: "io.github.klaragraff.linkdownloader.done.\(taskID)",
            title: heading,
            body: body
        )
    }

    public func notifyDownloadFailed(taskID: String, title: String, error: String) async {
        await deliver(
            identifier: "io.github.klaragraff.linkdownloader.failed.\(taskID)",
            title: "下载失败",
            body: "\(title)：\(error)"
        )
    }

    public func notifyBackgroundPaused(pausedCount: Int) async {
        let countText = pausedCount > 1 ? "\(pausedCount) 个任务已暂停，" : "下载已暂停，"
        await deliver(
            identifier: Self.backgroundPausedNotificationID,
            title: "回到 App 继续下载",
            body: "\(countText)已下载的数据已保留，打开应用后可断点续传。"
        )
    }

    public func notifyBackgroundReadyToMerge(taskID: String, title: String) async {
        await deliver(
            identifier: "io.github.klaragraff.linkdownloader.ready_merge.\(taskID)",
            title: "下载完成，打开 App 即可合并保存",
            body: title
        )
    }

    public func notifyMeteredPaused(pausedCount: Int, remainingBytes: Int64) async {
        var parts: [String] = []
        if pausedCount > 0 {
            parts.append("\(pausedCount) 个下载已暂停")
        }
        if remainingBytes > 0 {
            let formatted = ByteCountFormatter.string(fromByteCount: remainingBytes, countStyle: .file)
            parts.append("还剩约 \(formatted)")
        }
        parts.append("连上 Wi-Fi 后自动继续")
        await deliver(
            identifier: Self.meteredNotificationID,
            title: "正在用移动数据，下载已暂停",
            body: parts.joined(separator: " · ")
        )
    }

    public func cancelMeteredNotification() async {
        guard isEnabled else { return }
        #if canImport(UserNotifications)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.meteredNotificationID])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.meteredNotificationID])
        #endif
    }

    private func deliver(identifier: String, title: String, body: String) async {
        guard isEnabled else { return }
        #if canImport(UserNotifications)
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await center.add(request)
        #endif
    }
}
