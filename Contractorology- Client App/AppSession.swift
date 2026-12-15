import SwiftUI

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

    private(set) var phase: Phase = .launching
    /// Shown once on the login screen after being signed out by a 401.
    var signedOutNotice: String?

    let api = APIClient.shared
    /// Admin only: the cached shared client list used by every customer picker.
    let clients = ClientStore(api: APIClient.shared)
    /// Admin only: new invite requests (Customers tab section and badge).
    let inviteRequests = InviteRequestStore(api: APIClient.shared)

    init() {
        api.onUnauthorized = { [weak self] in
            guard let self else { return }
            if case .loggedIn = self.phase {
                self.signedOutNotice = "You've been signed out. Please log in again."
            }
            self.phase = .loggedOut
            self.clearLocalData()
        }
    }

    var user: User? {
        if case .loggedIn(let user) = phase { return user }
        return nil
    }

    /// On launch: if a token exists, check it with GET /me and route by role.
    func start() async {
        #if DEBUG
        if DemoMode.isOn {
            phase = DemoMode.screen == "login" ? .loggedOut : .loggedIn(DemoMode.user)
            return
        }
        #endif
        guard api.token != nil else {
            phase = .loggedOut
            return
        }
        phase = .launching
        do {
            let user = try await api.me()
            phase = .loggedIn(user)
        } catch let error as APIError where error.status == 401 {
            phase = .loggedOut
        } catch {
            phase = api.token == nil ? .loggedOut : .offline(userMessage(for: error) ?? "Can't reach Contractorology right now.")
        }
    }

    func didAuthenticate(_ response: AuthResponse) {
        api.setToken(response.token)
        signedOutNotice = nil
        phase = .loggedIn(response.user)
    }

    func updateUser(_ user: User) {
        phase = .loggedIn(user)
    }

    /// POST /auth/logout, then forget the token either way.
    func logout() async {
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
        clients.clear()
        inviteRequests.clear()
        ImageLoader.shared.clear()
        APIClient.clearDownloads()
        RememberedPickup.clear()
    }
}
