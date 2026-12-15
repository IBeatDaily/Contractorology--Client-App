import SwiftUI

/// Picks the splash, login, customer or admin side based on the session.
struct RootView: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        ZStack {
            switch session.phase {
            case .launching:
                SplashView()
                    .transition(.opacity)
            case .offline(let message):
                OfflineView(message: message)
                    .transition(.opacity)
            case .loggedOut:
                LoginView()
                    .transition(.opacity)
            case .loggedIn(let user):
                Group {
                    #if ADMIN
                    if user.roleKind == .admin {
                        AdminTabView()
                    } else {
                        CustomerTabView(user: user)
                    }
                    #else
                    // The customer build never routes an admin login here (AppSession turns it away).
                    CustomerTabView(user: user)
                    #endif
                }
                .id(user.id)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: session.phase)
        .task { await session.start() }
    }
}

/// Matches the launch screen (navy with the launch logo) so the hand-off is seamless.
struct SplashView: View {
    var body: some View {
        ZStack {
            Color("LaunchBackground").ignoresSafeArea()
            Image("LaunchLogo")
                .accessibilityLabel("Contractorology")
            VStack {
                Spacer()
                ProgressView()
                    .tint(.white)
                    .padding(.bottom, 48)
            }
        }
    }
}

/// Shown when the saved token couldn't be checked because the server can't be reached.
struct OfflineView: View {
    @Environment(AppSession.self) private var session
    let message: String

    var body: some View {
        ZStack {
            Brand.navy.ignoresSafeArea()
            VStack(spacing: 24) {
                Image("LaunchLogo")
                    .accessibilityHidden(true)
                Text(message)
                    .font(.body)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Button("Try again") {
                    Task { await session.start() }
                }
                .buttonStyle(LimeButtonStyle())
                Button("Log out") {
                    session.signOutLocally()
                }
                .foregroundStyle(Brand.steel)
            }
            .padding(32)
        }
    }
}

#Preview {
    SplashView()
}
