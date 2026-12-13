import SwiftUI

@main
struct MyApp: App {
    @State private var session = AppSession()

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
