import SwiftUI
import UIKit

/// Who is logged in, and which side of the app to show.
@Observable
final class AppSession {
    enum Phase: Equatable {
        /// Checking the saved token on launch.
        case launching
        case loggedOut
        case loggedIn(User)
        /// Couldn't reach the server to check the saved token.
        case offline(String)
    }

    /// The app's one session. Shared so the admin build's app delegate can install the 401 handler during
    /// a background launch, before any screen exists.
    static let shared = AppSession()

    private(set) var phase: Phase = .launching
    /// Shown once on the login screen after being signed out by a 401.
    var signedOutNotice: String?

    let api = APIClient.shared
    #if ADMIN
    /// Admin only: the cached shared client list used by every customer picker.
    let clients = ClientStore(api: APIClient.shared)
    /// Admin only: new invite requests (Customers tab section and badge).
    let inviteRequests = InviteRequestStore(api: APIClient.shared)
    #else
    /// Shown on the login screen when the admin account logs in to the customer app.
    static let adminNotAllowedNotice = "This app is for Contractorology customers. Brandon uses the admin build."
    #endif

    /// Shown on the login screen after a 401 on a saved login: it went unused too long (30 days for the
    /// admin account, 90 for customers) or was ended from another device.
    static let sessionEndedNotice = "You were logged out because this login wasn't used for a while, or it was ended from another device. Please log in again."

    init() {
        api.onUnauthorized = { [weak self] in
            guard let self else { return }
            // Only sent when a saved token was used, so someone was logged in. That includes the launch
            // check (GET /me while `.launching`), which is where an unused login usually ends.
            if self.phase != .loggedOut {
                self.signedOutNotice = Self.sessionEndedNotice
            }
            self.phase = .loggedOut
            self.clearLocalData()
        }
        // Before the first unlock after a restart the Keychain can't be read, so the saved login is
        // unknown (not missing). Check it again as soon as it can be read. Coming back to the app checks
        // too, in case the unlock notification was missed (it does nothing when the Keychain was readable).
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.protectedDataBecameAvailable() }
            }
        }
    }

    /// The launch check in progress, so overlapping calls (the two notifications, or the root view) share
    /// one run instead of checking the login twice at once.
    @ObservationIgnored private var startTask: Task<Void, Never>?

    /// Reads the saved login that couldn't be read while the phone was locked, then checks it.
    private func protectedDataBecameAvailable() {
        guard api.tokenLocked, api.reloadTokenIfLocked(), phase == .launching else { return }
        Task { await start() }
    }

    var user: User? {
        if case .loggedIn(let user) = phase { return user }
        return nil
    }

    /// On launch: if a token exists, check it with GET /me and route by role. A call made while a check is
    /// already running waits for that one.
    func start() async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { await performStart() }
        startTask = task
        await task.value
        startTask = nil
    }

    private func performStart() async {
        #if DEBUG
        if DemoMode.isOn {
            phase = DemoMode.screen == "login" ? .loggedOut : .loggedIn(DemoMode.user)
            return
        }
        #endif
        if api.tokenLocked && !api.reloadTokenIfLocked() {
            // Not logged out: the Keychain can't be read until the phone is unlocked. Stay on the splash
            // screen; `protectedDataBecameAvailable` runs this again then.
            phase = .launching
            return
        }
        guard api.token != nil else {
            phase = .loggedOut
            return
        }
        phase = .launching
        do {
            let user = try await api.me()
            #if !ADMIN
            if user.roleKind == .admin {
                // A saved admin login (for example from the admin build, which shares this Keychain):
                // end that session on the server and forget it.
                let token = api.token
                signOutLocally()
                if let token { await api.logout(token: token) }
                signedOutNotice = Self.adminNotAllowedNotice
                return
            }
            #endif
            phase = .loggedIn(user)
            #if ADMIN
            didLogIn(user)
            #else
            didLogInCustomer()
            #endif
        } catch let error as APIError where error.status == 401 {
            phase = .loggedOut
        } catch {
            #if ADMIN
            // Like the driver app: with no signal (or the server briefly down), open with the last admin
            // login so the work day and the outbox keep going. A later 401 still signs out.
            if api.token != nil, Self.isTemporary(error), let cached = Self.cachedAdmin {
                phase = .loggedIn(cached)
                didLogIn(cached)
                return
            }
            #endif
            phase = api.token == nil ? .loggedOut : .offline(userMessage(for: error) ?? "Can't reach Contractorology right now.")
        }
    }

    func didAuthenticate(_ response: AuthResponse) {
        #if !ADMIN
        if response.user.roleKind == .admin {
            // The customer app never keeps the admin login: the token is never saved, the session
            // is ended on the server, and the login screen explains why.
            signedOutNotice = Self.adminNotAllowedNotice
            phase = .loggedOut
            let token = response.token
            Task { await api.logout(token: token) }
            return
        }
        #endif
        api.setToken(response.token)
        signedOutNotice = nil
        phase = .loggedIn(response.user)
        #if ADMIN
        didLogIn(response.user)
        #else
        didLogInCustomer()
        #endif
    }

    func updateUser(_ user: User) {
        phase = .loggedIn(user)
        #if ADMIN
        if user.roleKind == .admin { Self.cachedAdmin = user }
        #endif
    }

    /// POST /auth/logout, then forget the token either way.
    func logout() async {
        // Unregister this phone's push token while the login token still works. A notification tapped
        // earlier shouldn't open after someone else logs in here.
        await PushManager.shared.unregister()
        PushManager.shared.pendingTap = nil
        try? await api.logout()
        signOutLocally()
    }

    func signOutLocally() {
        api.setToken(nil)
        clearLocalData()
        phase = .loggedOut
    }

    /// Forgets everything the last login left on the phone, so the next person to log in here
    /// never sees it: cached clients, invite requests, photos, downloaded PDFs and exports, and
    /// the remembered pickup.
    private func clearLocalData() {
        #if ADMIN
        clients.clear()
        inviteRequests.clear()
        #endif
        ImageLoader.shared.clear()
        APIClient.clearDownloads()
        RememberedPickup.clear()
        // Forget the push registration.
        PushManager.shared.didLogOut()
        #if ADMIN
        // Stop GPS. Waiting outbox changes and the work day are kept and
        // carry on after the next login, like the driver app.
        LocationSharing.shared.stop()
        LiveDayManager.shared.pauseForLogout()
        Self.cachedAdmin = nil
        // Invoices, expenses and settings copied from the portal.
        InvoiceStore.shared.clear()
        ExpenseStore.shared.clear()
        FinanceSettingsStore.shared.clear()
        // Also the saved Today screen.
        OfflineCache.clearFinance()
        ExpirationStore.shared.clear()
        DeviceApprovalCenter.shared.clear()
        AdminNoticeRouter.shared.clear()
        #endif
    }

    #if !ADMIN
    /// A customer is logged in: register for pickup and delivery pushes (the first time, after a short
    /// explanation). Runs on every launch too, since push tokens can change.
    private func didLogInCustomer() {
        Task { await PushManager.shared.setUpAfterLogin() }
    }
    #endif

    #if ADMIN
    // MARK: Admin: driver work after login

    /// The admin is logged in: resume waiting uploads and a running work day, and register for push.
    /// Started here, not from a view, so no screen (including the Face ID lock) can start or pause them.
    private func didLogIn(_ user: User) {
        guard user.roleKind == .admin else { return }
        Self.cachedAdmin = user
        Outbox.shared.resume()
        LiveDayManager.shared.resumeAfterLaunch()
        Task { await PushManager.shared.setUpAfterLogin() }
    }

    /// Errors that say nothing about whether the saved login is still good: no connection, a timeout,
    /// too many requests, a 5xx, or a reply the app couldn't read. Same rule the outbox retries on.
    private static func isTemporary(_ error: Error) -> Bool {
        guard let error = error as? APIError else { return false }
        switch error {
        case .network, .decoding:
            return true
        case .server(let status, _):
            return status == 0 || status == 408 || status == 429 || status >= 500
        default:
            return false
        }
    }

    /// The last admin user, so the admin build can open offline. Not secret, so UserDefaults is fine.
    private static var cachedAdmin: User? {
        get {
            guard let data = UserDefaults.standard.data(forKey: "cachedAdminUser") else { return nil }
            return try? JSONDecoder().decode(User.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "cachedAdminUser")
            } else {
                UserDefaults.standard.removeObject(forKey: "cachedAdminUser")
            }
        }
    }
    #endif
}
