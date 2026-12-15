import SwiftUI

@main
struct LinkDownloaderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var router = AppRouter(
        userDefaults: .standard,
        restorePersistedDestination: true
    )
    @State private var environment = AppEnvironment.sharedLive

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(router)
                .environment(environment)
                .syncProxyLifecycle(environment: environment)
                .onOpenURL { url in
                    router.handleIncomingURL(url)
                }
                .onAppear {
                    appDelegate.backgroundTransfer = environment.core.backgroundTransfer
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .background:
                        environment.handleDidEnterBackground()
                    case .active:
                        environment.handleDidBecomeActive()
                    case .inactive:
                        break
                    @unknown default:
                        break
                    }
                }
        }
    }
}
