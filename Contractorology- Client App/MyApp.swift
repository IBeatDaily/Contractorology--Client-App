import SwiftUI

@main
struct MyApp: App {
    @State private var session = AppSession()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .tint(Brand.tint)
        }
    }
}
