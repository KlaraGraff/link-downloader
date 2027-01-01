import CoreKit
import Observation
import UIKit

/// Outlives the history page: a delete goes on after the user leaves it.
@Observable
@MainActor
final class HistoryRemovalState {
    var isRunning = false
    /// What deletes could not do, oldest first. Each is kept until the user taps a button of its alert.
    private(set) var problems: [HistoryRemovalOutcome] = []
    /// Another alert has to wait while this is true.
    private(set) var isAlertOnScreen = false

    @ObservationIgnored private var presenting: Task<Void, Never>?
    @ObservationIgnored private let topController: @MainActor () -> UIViewController?

    init(topController: @escaping @MainActor () -> UIViewController? = HistoryRemovalState.topControllerOnScreen) {
        self.topController = topController
    }

    /// Any page, sheet or player can be open by now, and SwiftUI drops an alert that meets one of them.
    /// So this goes on top of whatever is open, waits for another alert, and comes back if iOS closes it.
    @discardableResult
    func report(_ outcome: HistoryRemovalOutcome) -> Task<Void, Never> {
        problems.append(outcome)
        if let presenting { return presenting }
        let task = Task {
            var alert: UIAlertController?
            while let outcome = problems.first {
                if alert?.presentingViewController == nil {
                    isAlertOnScreen = false
                    if let top = topController(), !(top is UIAlertController), !top.isBeingPresented, !top.isBeingDismissed {
                        let new = makeAlert(for: outcome)
                        new.overrideUserInterfaceStyle = top.traitCollection.userInterfaceStyle
                        alert = new
                        isAlertOnScreen = true
                        top.present(new, animated: true)
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            presenting = nil
        }
        presenting = task
        return task
    }

    /// UIKit calls this after the alert has gone.
    func confirm() {
        if !problems.isEmpty { problems.removeFirst() }
        isAlertOnScreen = false
    }

    private func makeAlert(for outcome: HistoryRemovalOutcome) -> UIAlertController {
        let alert = UIAlertController(
            title: outcome.stopped == nil ? "没有全部删除" : "没有删除",
            message: HistoryDeleteSheet.result(outcome).message,
            preferredStyle: .alert
        )
        if outcome.stopped == .noPhotoAccess {
            alert.addAction(UIAlertAction(title: "打开设置", style: .default) { [weak self] _ in
                self?.confirm()
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            })
        }
        alert.addAction(UIAlertAction(title: "好", style: .cancel) { [weak self] _ in self?.confirm() })
        return alert
    }

    private static func topControllerOnScreen() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}
