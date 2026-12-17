import SwiftUI

#if targetEnvironment(macCatalyst) && !ADMIN
#error("Only the admin build (the Contractorology Admin scheme) runs on the Mac.")
#endif

@main
struct MyApp: App {
    #if ADMIN
    /// Admin build: background launches (work day GPS), the push token and notification taps.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
    /// Customer build: the push token and pickup and delivery notification taps.
    @UIApplicationDelegateAdaptor(CustomerAppDelegate.self) private var appDelegate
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
                #if targetEnvironment(macCatalyst)
                .background(MacWindowMinimumSize())
                #endif
        }
        #if targetEnvironment(macCatalyst)
        .commands { AdminMacCommands() }
        #endif
    }
}
