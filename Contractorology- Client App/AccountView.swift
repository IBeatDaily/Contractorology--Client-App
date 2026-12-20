import SwiftUI

/// Screens pushed from the Account tab.
enum AccountRoute: Hashable {
    /// The owner's Team screen (company details, people, invites).
    case team
}

/// Account screen for everyone: profile, password, privacy policy, log out, delete account.
struct AccountView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.openURL) private var openURL

    @State private var name = ""
    @State private var phone = ""
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var savingProfile = false
    @State private var savingPassword = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var confirmDelete = false
    @State private var showDeleteByEmail = false
    @State private var deleting = false
    @State private var confirmLogout = false
    @State private var filled = false
    /// Pickup and delivery alerts (customer logins only), mirrors `user.delivery_alerts`.
    @State private var deliveryAlerts = true
    @State private var savingAlerts = false
    /// Require Face ID, on by default. See `AppLock`.
    @AppStorage(AppLock.settingKey) private var requireFaceID = true

    private var user: User? { session.user }
    private var isAdmin: Bool { user?.roleKind == .admin }

    private var profileChanged: Bool {
        name.trimmed != (user?.name ?? "") || phone.trimmed != (user?.phone ?? "")
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(user?.name ?? "Your account")
                        .font(.title3.weight(.bold))
                    if let email = user?.email {
                        Text(email)
                            .foregroundStyle(Brand.secondaryText)
                    }
                    if let company = user?.companyName {
                        Text(company)
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                }
                .padding(.vertical, 4)
            }
            .brandRow()

            if user?.roleKind == .customerAdmin {
                // Owners only: Team lives here so owners have five tabs (Invoices has its own).
                Section {
                    NavigationLink(value: AccountRoute.team) {
                        Label("Team", systemImage: "person.3")
                    }
                    .accessibilityIdentifier("accountTeamRow")
                } footer: {
                    Text("Your company details, people and invites.")
                }
                .brandRow()
            }

            Section("Profile") {
                TextField("Name", text: $name)
                    .textContentType(.name)
                TextField("Phone", text: $phone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                Button {
                    Task { await saveProfile() }
                } label: {
                    HStack {
                        Text("Save changes")
                        if savingProfile { Spacer(); ProgressView() }
                    }
                }
                .disabled(!profileChanged || name.trimmed.isEmpty || savingProfile)
            }
            .brandRow()

            Section {
                SecureField("Current password", text: $currentPassword)
                    .textContentType(.password)
                SecureField("New password", text: $newPassword)
                    .textContentType(.newPassword)
                Button {
                    Task { await changePassword() }
                } label: {
                    HStack {
                        Text("Change password")
                        if savingPassword { Spacer(); ProgressView() }
                    }
                }
                .disabled(currentPassword.isEmpty || newPassword.count < 8 || savingPassword)
            } header: {
                Text("Change password")
            } footer: {
                Text("At least 8 characters. Other devices will be logged out.")
            }
            .brandRow()

            if !isAdmin {
                deliveryAlertsSection
            }

            #if ADMIN
            // The admin's Require Face ID toggle is under More (same setting).
            if !isAdmin {
                faceIDSection
            }
            #else
            faceIDSection
            #endif

            #if ADMIN
            if isAdmin {
                ApprovedDevicesSection()
            }
            #endif

            LoginSessionsSection()

            Section("Help") {
                Link(destination: Contact.callURL) {
                    Label("Call Brandon \(Contact.brandonPhoneDisplay)", systemImage: "phone")
                }
                Link(destination: Contact.textURL) {
                    Label("Text Brandon", systemImage: "message")
                }
                Link(destination: Contact.privacyURL) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
            }
            .brandRow()

            Section {
                Button("Log out") { confirmLogout = true }
                    .foregroundStyle(Brand.danger)
            }
            .brandRow()

            if !isAdmin {
                Section {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        HStack {
                            Text("Delete account")
                            if deleting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(deleting)
                } footer: {
                    Text("Removes your login and personal details. Deliveries and invoices stay with your company as business records. To join again later, you'll need a new invite.")
                }
                .brandRow()
            }

            Section {
                Text("Contractorology \(Self.appVersion)")
                    .font(.footnote)
                    .foregroundStyle(Brand.secondaryText)
                    .frame(maxWidth: .infinity)
            }
            .listRowBackground(Color.clear)
        }
        .brandListBackground()
        .navigationTitle("Account")
        .brandNavigationBar()
        .navigationDestination(for: AccountRoute.self) { route in
            switch route {
            case .team: TeamView()
            }
        }
        .onAppear {
            // Only the first time: switching tabs and back must not wipe an unsaved edit.
            guard !filled else { return }
            filled = true
            fillFromUser()
        }
        .errorAlert($errorMessage)
        .alert("Done", isPresented: Binding(get: { infoMessage != nil }, set: { if !$0 { infoMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(infoMessage ?? "")
        }
        .confirmationDialog("Log out of Contractorology?", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("Log out", role: .destructive) {
                Task { await session.logout() }
            }
        }
        .alert("Delete your account?", isPresented: $confirmDelete) {
            Button("Delete account", role: .destructive) {
                Task { await deleteAccount() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes your Contractorology login and erases your name, email and phone. You'll be logged out on every device. It can't be undone.")
        }
        .alert("Delete your account", isPresented: $showDeleteByEmail) {
            Button("Email Brandon") { openURL(Contact.deleteMailURL) }
            Button("OK", role: .cancel) {}
        } message: {
            Text("To delete your account, email \(Contact.deleteEmail) and it will be removed within 2 business days.")
        }
    }

    private var deliveryAlertsSection: some View {
        Section {
            Toggle(isOn: Binding(get: { deliveryAlerts }, set: { on in Task { await saveDeliveryAlerts(on) } })) {
                HStack {
                    Text("Pickup and delivery alerts")
                    if savingAlerts { Spacer(); ProgressView() }
                }
            }
            .disabled(savingAlerts)
        } footer: {
            Text("A notification and email when your company's deliveries are picked up and delivered.")
        }
        .brandRow()
    }

    private var faceIDSection: some View {
        Section {
            Toggle("Require Face ID", isOn: $requireFaceID)
        } footer: {
            Text("Locks the app when you open it and after 5 minutes away. Your passcode works too.")
        }
        .brandRow()
    }

    private static var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    private func fillFromUser() {
        name = user?.name ?? ""
        phone = user?.phone ?? ""
        deliveryAlerts = user?.deliveryAlerts?.value ?? true
    }

    /// `PATCH /me` `{ "delivery_alerts": ... }`. The switch flips right away and goes back if saving fails.
    private func saveDeliveryAlerts(_ on: Bool) async {
        let previous = deliveryAlerts
        deliveryAlerts = on
        savingAlerts = true
        defer { savingAlerts = false }
        do {
            let updated = try await session.api.updateDeliveryAlerts(on)
            session.updateUser(updated)
            deliveryAlerts = updated.deliveryAlerts?.value ?? on
        } catch {
            deliveryAlerts = previous
            errorMessage = userMessage(for: error)
            return
        }
        #if !ADMIN
        // Turning alerts on after "Not now": show the iOS prompt so the pushes can actually arrive.
        if on { await PushManager.shared.requestPermission() }
        #endif
    }

    private func saveProfile() async {
        savingProfile = true
        defer { savingProfile = false }
        do {
            let updated = try await session.api.updateMe(name: name.trimmed, phone: phone.trimmed)
            session.updateUser(updated)
            fillFromUser()
            infoMessage = "Your profile was saved."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func changePassword() async {
        savingPassword = true
        defer { savingPassword = false }
        do {
            try await session.api.changePassword(current: currentPassword, new: newPassword)
            currentPassword = ""
            newPassword = ""
            infoMessage = "Your password was changed. Other devices were logged out."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func deleteAccount() async {
        deleting = true
        defer { deleting = false }
        do {
            try await session.api.deleteAccount()
            session.signOutLocally()
        } catch let error as APIError where error.status == 404 || error.status == 405 {
            // The server doesn't support deleting accounts yet: ask by email instead.
            showDeleteByEmail = true
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

// MARK: - Where you're logged in

/// Every place this account is logged in (GET /me/sessions), with this device marked, and a button
/// that logs out all the others (POST /me/logout-others).
struct LoginSessionsSection: View {
    @Environment(AppSession.self) private var session

    @State private var sessions: [LoginSession]?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var confirmLogoutOthers = false
    @State private var loggingOut = false
    @State private var resultMessage: String?

    var body: some View {
        Section {
            if let sessions {
                if sessions.isEmpty {
                    Text("No logins found.")
                        .foregroundStyle(Brand.secondaryText)
                }
                ForEach(Array(sessions.enumerated()), id: \.offset) { _, login in
                    row(login)
                }
            } else if let loadError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(loadError)
                        .foregroundStyle(Brand.secondaryText)
                    Button("Try again") { Task { await load() } }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading…")
                        .foregroundStyle(Brand.secondaryText)
                }
            }
        } header: {
            Text("Where you're logged in")
        }
        .brandRow()
        .task { await load() }

        Section {
            Button(role: .destructive) {
                confirmLogoutOthers = true
            } label: {
                HStack {
                    Text("Log out all other devices")
                    if loggingOut { Spacer(); ProgressView() }
                }
            }
            .disabled(loggingOut)
        } footer: {
            Text("Ends every other login on your account. You stay logged in here.")
        }
        .brandRow()
        .confirmationDialog("Log out all other devices?", isPresented: $confirmLogoutOthers, titleVisibility: .visible) {
            Button("Log out other devices", role: .destructive) {
                Task { await logoutOthers() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every other phone, tablet and browser logged in to your account will need to log in again. This device stays logged in.")
        }
        .alert("Other devices", isPresented: Binding(get: { resultMessage != nil }, set: { if !$0 { resultMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(resultMessage ?? "")
        }
        .errorAlert($errorMessage)
    }

    private func row(_ login: LoginSession) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(login.device?.nilIfBlank ?? "Unknown device")
                    .font(.headline)
                Text(Fmt.dateTime(login.lastUsedAt).map { "Last used \($0)" } ?? "Last used: not known")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            Spacer(minLength: 8)
            if login.isThisOne {
                Text("This device")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .foregroundStyle(Brand.navy)
                    .background(Capsule().fill(Brand.lime))
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        do {
            let list = try await session.api.loginSessions()
            // This device first, then the most recently used.
            sessions = list.sorted { a, b in
                if a.isThisOne != b.isThisOne { return a.isThisOne }
                return (a.lastUsedAt ?? "") > (b.lastUsedAt ?? "")
            }
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if sessions == nil { loadError = message } else { errorMessage = message }
        }
    }

    private func logoutOthers() async {
        loggingOut = true
        defer { loggingOut = false }
        do {
            let count = try await session.api.logoutOtherDevices()
            resultMessage = switch count {
            case 0: "No other devices were logged in."
            case 1: "1 other device was logged out."
            default: "\(count) other devices were logged out."
            }
            await load()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

#if ADMIN
// MARK: - Approved devices (admin build only)

/// The devices approved to log in to the admin account (GET /me/trusted-devices). Swipe to remove one,
/// which logs it out; its next login needs a new approval.
struct ApprovedDevicesSection: View {
    @Environment(AppSession.self) private var session

    @State private var devices: [TrustedDevice]?
    @State private var approvalOn = true
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var pendingRemoval: TrustedDevice?
    @State private var removing = false

    var body: some View {
        Section {
            // Logins on new devices waiting for an answer.
            WaitingDeviceApprovalRows()
            if let devices {
                if devices.isEmpty {
                    Text("No approved devices yet.")
                        .foregroundStyle(Brand.secondaryText)
                }
                ForEach(devices) { device in
                    row(device)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Remove") { pendingRemoval = device }
                                .tint(Brand.danger)
                        }
                }
            } else if let loadError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(loadError)
                        .foregroundStyle(Brand.secondaryText)
                    Button("Try again") { Task { await load() } }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading devices…")
                        .foregroundStyle(Brand.secondaryText)
                }
            }
        } header: {
            Text("Approved devices")
        } footer: {
            Text(approvalOn
                 ? "Only these devices can log in to the admin account. Swipe left on one to remove it."
                 : "Device approval is turned off for the admin account.")
        }
        .brandRow()
        .disabled(removing)
        .task {
            async let waiting: Void = DeviceApprovalCenter.shared.load()
            await load()
            await waiting
        }
        .confirmationDialog(
            "Remove \(pendingRemoval?.name?.nilIfBlank ?? "this device")?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { device in
            Button("Remove", role: .destructive) {
                Task { await remove(device) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text(device.isThisDevice
                 ? "This logs this iPhone out of the admin account now. Logging in again will need a new approval."
                 : "This logs that device out of the admin account. Its next login will need a new approval.")
        }
        .errorAlert($errorMessage)
    }

    private func row(_ device: TrustedDevice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name?.nilIfBlank ?? "Unnamed device")
                    .font(.headline)
                Text(Fmt.dateTime(device.lastSeenAt).map { "Last used \($0)" } ?? "Not used yet")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            Spacer(minLength: 8)
            if device.isThisDevice {
                Text("This iPhone")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .foregroundStyle(Brand.navy)
                    .background(Capsule().fill(Brand.lime))
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        do {
            let response = try await session.api.trustedDevices()
            devices = response.devices ?? []
            approvalOn = response.approvalOn?.value ?? true
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if devices == nil { loadError = message } else { errorMessage = message }
        }
    }

    private func remove(_ device: TrustedDevice) async {
        removing = true
        defer { removing = false }
        do {
            try await session.api.removeTrustedDevice(id: device.id)
            if device.isThisDevice {
                // The server just logged this phone out: forget the login here too.
                session.signOutLocally()
                return
            }
            devices?.removeAll { $0.id == device.id }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
#endif
