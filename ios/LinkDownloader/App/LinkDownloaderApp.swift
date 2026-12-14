import SwiftUI

@main
struct LinkDownloaderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @State private var router = AppRouter()
    @State private var environment = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(router)
                .environment(environment)
                .onOpenURL { url in
                    router.handleIncomingURL(url)
                }
        }
    }
}
