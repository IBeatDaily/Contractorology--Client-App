import SwiftUI
import UIKit
import LocalAuthentication

/// Require Face ID: locks the app on launch and after more than 5 minutes in the background, and covers
/// the app whenever it isn't in front so the app switcher never shows a delivery.
///
/// The cover is drawn in its own window above the app (one per scene), so it also hides open sheets,
/// alerts and the map. Nothing underneath is paused: the app keeps running and the Live map keeps
/// refreshing behind the lock, ready the moment it unlocks.
@Observable
final class AppLock {
    static let shared = AppLock()

    /// UserDefaults key for the Require Face ID setting (on by default).
    static let settingKey = "requireFaceID"
    /// How long the app may stay in the background before it locks again.
    private static let relockAfter: TimeInterval = 5 * 60

    /// True while the lock screen is up and Face ID (or the passcode) is needed.
    private(set) var isLocked = false
    private(set) var isAuthenticating = false
    /// Text shown under the Unlock button after a failed try.
    private(set) var message: String?

    /// Set after the user cancels the prompt so it doesn't pop right back up. Cleared when the app goes
    /// to the background; the Unlock button always works.
    @ObservationIgnored private var suppressAutoPrompt = false
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var covers: [ObjectIdentifier: UIWindow] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// The lock only applies when the setting is on and someone is logged in.
    private var isActive: Bool {
        let enabled = UserDefaults.standard.object(forKey: Self.settingKey) as? Bool ?? true
        return enabled && APIClient.shared.token != nil && Self.isAvailable
    }

    /// The app switcher cover applies whenever someone is logged in, whether or not Require Face ID is on.
    /// Only the Face ID prompt depends on that setting.
    private var hidesInAppSwitcher: Bool {
        APIClient.shared.token != nil
    }

    /// On the Mac the lock needs Touch ID or a Mac login password; without either it's off and its
    /// setting is hidden. Always true on iPhone (a phone with no passcode is handled in `unlock()`).
    static var isAvailable: Bool {
        #if targetEnvironment(macCatalyst)
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        #else
        true
        #endif
    }

    #if targetEnvironment(macCatalyst)
    /// "Touch ID" on a Mac that has it, otherwise "Mac Password".
    static var macMethodName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType == .touchID ? "Touch ID" : "Mac Password"
    }
    #endif

    private init() {}

    /// Call once at launch, before any scene connects. A launch counts as locked even when iOS starts
    /// the app in the background; the prompt only appears once a scene actually comes to the front.
    func start() {
        guard observers.isEmpty else { return }
        isLocked = isActive

        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ handler: @escaping (AppLock, UIWindowScene?) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let scene = note.object as? UIWindowScene
                MainActor.assumeIsolated { handler(AppLock.shared, scene) }
            })
        }

        observe(UIApplication.didEnterBackgroundNotification) { lock, _ in
            lock.backgroundedAt = Date()
            lock.suppressAutoPrompt = false
            lock.message = nil
        }
        observe(UIApplication.willEnterForegroundNotification) { lock, _ in
            lock.relockIfNeeded()
        }
        // Not in front yet (or no longer in front): cover it.
        for name in [UIScene.willConnectNotification, UIScene.willEnterForegroundNotification,
                     UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            observe(name) { lock, scene in
                guard let scene else { return }
                lock.relockIfNeeded()
                #if targetEnvironment(macCatalyst)
                // A Mac app rarely goes to the background, so time away starts when it stops being in front.
                if name == UIScene.willDeactivateNotification || name == UIScene.didEnterBackgroundNotification {
                    lock.backgroundedAt = lock.backgroundedAt ?? Date()
                }
                #endif
                lock.updateCover(for: scene, inFront: false)
            }
        }
        // Actually in front: uncover, or prompt if locked.
        observe(UIScene.didActivateNotification) { lock, scene in
            guard let scene else { return }
            lock.relockIfNeeded()
            lock.updateCover(for: scene, inFront: true)
            if lock.isLocked && !lock.suppressAutoPrompt {
                Task { await lock.unlock() }
            }
        }
        observe(UIScene.didDisconnectNotification) { lock, scene in
            guard let scene else { return }
            lock.covers.removeValue(forKey: ObjectIdentifier(scene))?.isHidden = true
        }
    }

    /// Asks for Face ID, falling back to the phone passcode.
    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        guard isActive else {
            // Logged out or the setting was turned off: nothing to protect.
            setUnlocked()
            return
        }
        let context = LAContext()
        var canError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &canError) else {
            if (canError as? LAError)?.code == .passcodeNotSet {
                // No passcode on this device: there's no way to unlock, so don't lock the user out.
                setUnlocked()
            } else {
                #if targetEnvironment(macCatalyst)
                message = "\(Self.macMethodName) isn't available right now. Try again."
                #else
                message = "Face ID isn't available right now. Try again."
                #endif
            }
            return
        }

        isAuthenticating = true
        message = nil
        defer { isAuthenticating = false }
        do {
            try await context.evaluatePolicy(.deviceOwnerAuthentication,
                                             localizedReason: "Unlock Contractorology")
            setUnlocked()
        } catch let error as LAError where error.code == .systemCancel || error.code == .appCancel {
            // The app went to the background mid-prompt; ask again when it's back in front.
        } catch {
            // Cancelled or failed: wait for the Unlock button instead of prompting in a loop.
            suppressAutoPrompt = true
        }
    }

    // MARK: Private

    private func relockIfNeeded() {
        if isLocked && !isActive {
            setUnlocked()
            return
        }
        guard let backgroundedAt else { return }
        if isActive && Date().timeIntervalSince(backgroundedAt) > Self.relockAfter {
            isLocked = true
        }
        // Only clear once the app is in front again, so a background wake never counts as "opened".
        if UIApplication.shared.applicationState != .background {
            self.backgroundedAt = nil
        }
    }

    private func setUnlocked() {
        isLocked = false
        message = nil
        suppressAutoPrompt = false
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            updateCover(for: scene, inFront: scene.activationState == .foregroundActive)
        }
    }

    private func updateCover(for scene: UIWindowScene, inFront: Bool) {
        #if targetEnvironment(macCatalyst)
        // On the Mac the window stays visible behind other apps; it's only covered when locked.
        let covered = isActive && isLocked
        #else
        let covered = (isActive && isLocked) || (hidesInAppSwitcher && !inFront)
        #endif
        let key = ObjectIdentifier(scene)

        guard covered else {
            if let window = covers[key], !window.isHidden {
                let wasKey = window.isKeyWindow
                window.isHidden = true
                // Hand keyboard focus back to the app.
                if wasKey { scene.windows.first { $0 !== window && !$0.isHidden }?.makeKey() }
            }
            return
        }

        let window = covers[key] ?? makeCover(for: scene)
        covers[key] = window
        window.isHidden = false
        // Only take keyboard focus when actually locked, not for the app switcher cover.
        if isLocked && !window.isKeyWindow { window.makeKey() }
    }

    private func makeCover(for scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        let host = UIHostingController(rootView: LockCoverView(lock: self))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        return window
    }
}

/// The lock screen when locked, or just the logo while the app isn't in front.
private struct LockCoverView: View {
    let lock: AppLock

    var body: some View {
        ZStack {
            Color("LaunchBackground").ignoresSafeArea()
            VStack(spacing: 24) {
                Image("LaunchLogo")
                    .accessibilityLabel("Contractorology")
                if lock.isLocked {
                    Button {
                        Task { await lock.unlock() }
                    } label: {
                        HStack {
                            if lock.isAuthenticating { ProgressView().tint(Brand.navy) }
                            #if targetEnvironment(macCatalyst)
                            Label("Unlock", systemImage: AppLock.macMethodName == "Touch ID" ? "touchid" : "lock.open")
                            #else
                            Label("Unlock", systemImage: "faceid")
                            #endif
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(lock.isAuthenticating)
                    .frame(maxWidth: 320)

                    if let message = lock.message {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                    }
                }
            }
            .padding(32)
        }
        .preferredColorScheme(.dark)
    }
}
