import CoreKit
import Foundation
import MediaKit
import Observation
import PanKit
import os

/// Dependency container holding protocol-typed services so SwiftUI views stay decoupled for Previews (PLAN.md §4).
@Observable
@MainActor
final class AppEnvironment {
    private static let logger = Logger(subsystem: "io.github.klaragraff.linkdownloader", category: "Bootstrap")

    let core: CoreServices
    let panEngine: any PanEngine
    let media: MediaServices

    var themeMode: AppThemeMode = .system
    var oledDark: Bool = false
    var nickname: String = ""

    var isEngineReady: Bool = true
    var activeTaskCount: Int = 0
    var recentDownloads: [HistoryItem] = []
    var sections: [LibrarySection] = []
    var runtimeDiagnostics: RuntimeDiagnostics?

    private var didBootstrap = false

    init(
        core: CoreServices = .emptyPreview,
        panEngine: any PanEngine = FakePanEngine(),
        media: MediaServices = .preview
    ) {
        self.core = core
        self.panEngine = panEngine
        self.media = media
    }

    /// Runs off the main thread after the first frame is presented (PLAN.md §6).
    func bootstrapInBackgroundIfNeeded() {
        guard !didBootstrap else { return }
        didBootstrap = true

        let coreServices = core
        let pan = panEngine
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                let diag = await coreServices.pythonRuntime.diagnostics()
                let tasks = await coreServices.downloadQueue.tasks()
                let panTasks = (try? await pan.listTasks()) ?? []
                let recent = await coreServices.library.recentDownloads(limit: 12)
                let secs = await coreServices.library.sections()
                let active = tasks.filter(\.status.isActive).count + panTasks.filter(\.isActive).count
                return (diag, active, recent, secs)
            }.value

            guard let self else { return }
            self.runtimeDiagnostics = result.0
            self.activeTaskCount = result.1
            self.recentDownloads = result.2
            self.sections = result.3
            self.isEngineReady = true
            Self.logger.debug("Background bootstrap completed")
        }
    }

    static var preview: AppEnvironment {
        AppEnvironment(core: .populatedPreview, panEngine: FakePanEngine(), media: .preview)
    }
}
