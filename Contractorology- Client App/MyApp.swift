import SwiftUI

@main
struct MyApp: App {
    #if ADMIN
    /// Admin build: background launches (work day GPS), the push token and notification taps.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @State private var session = AppSession.shared

    init() {
        // Start before any scene connects so the very first frame is covered when locked.
        AppLock.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .tint(Brand.tint)
        }
    }
}
