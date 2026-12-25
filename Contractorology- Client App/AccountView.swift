import SwiftUI
#if ADMIN
import CoreImage.CIFilterBuiltins
import UIKit
#endif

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

            #if !ADMIN
            PaymentCardSection()
            #endif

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
                TwoStepLoginSection()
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

#if !ADMIN
// MARK: - Payment card

/// The company's payment card (`GET /company/card`). Shown only while cards are taken and the company has
/// one on file or books with a card. Add or Replace opens the portal's card page (`POST /company/card`) in
/// Safari; the row reloads when it closes. Hidden if it can't be loaded.
struct PaymentCardSection: View {
    @Environment(AppSession.self) private var session

    @State private var card: CompanyCard?
    @State private var cardPage: CardPageLink?
    @State private var opening = false
    @State private var errorMessage: String?

    private struct CardPageLink: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        Group {
            if let card, card.showsRow {
                Section {
                    HStack(spacing: 12) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Payment card")
                                Text(card.hasCard ? (card.cardLabel?.nilIfBlank ?? "Card on file") : "No card on file")
                                    .font(.subheadline)
                                    .foregroundStyle(Brand.secondaryText)
                            }
                        } icon: {
                            Image(systemName: "creditcard")
                        }
                        Spacer(minLength: 8)
                        Button {
                            Task { await openCardPage() }
                        } label: {
                            if opening {
                                ProgressView()
                            } else {
                                Text(card.hasCard ? "Replace card" : "Add card")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(opening)
                        .accessibilityIdentifier("paymentCardButton")
                    }
                    .accessibilityElement(children: .contain)
                } footer: {
                    Text("The card is typed into Square's secure form on the portal, never into this app.")
                }
                .brandRow()
            }
        }
        .task { await load() }
        .sheet(item: $cardPage, onDismiss: { Task { await load() } }) { page in
            SafariView(url: page.url)
                .ignoresSafeArea()
        }
        .errorAlert($errorMessage)
    }

    private func load() async {
        // Not shown when it can't be loaded (for example a login that can't manage the card).
        card = try? await session.api.companyCard()
    }

    private func openCardPage() async {
        opening = true
        defer { opening = false }
        do {
            cardPage = CardPageLink(url: try await session.api.companyCardPage())
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
#endif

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

// MARK: - Two step login (admin build only)

/// Two step login for the admin account (GET /me/two-step): turn it on with an authenticator app, make new
/// backup codes, or turn it off. Every call needs a connection. Passwords, keys and codes live only in the
/// screens' state while they're open: never saved, logged or put in the outbox.
struct TwoStepLoginSection: View {
    @Environment(AppSession.self) private var session

    @State private var status: TwoStepStatus?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var sheet: TwoStepSheet.Mode?
    @State private var confirmingTurnOff = false

    var body: some View {
        Section {
            if let status {
                if status.isOn {
                    onRows(status)
                } else {
                    LabeledContent("Two step login", value: "Off")
                    Button("Turn on two step login") { sheet = .turnOn }
                        .accessibilityIdentifier("turnOnTwoStepButton")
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
                    Text("Loading two step login…")
                        .foregroundStyle(Brand.secondaryText)
                }
            }
        } header: {
            Text("Two step login")
        } footer: {
            Text(status?.isOn == true
                 ? "Logging in to the admin account needs your password and a code from your authenticator app, or a backup code."
                 : "Adds a code from an authenticator app to every admin login. Devices that are already logged in stay logged in.")
        }
        .brandRow()
        .task { await load() }
        .sheet(item: $sheet, onDismiss: { Task { await load() } }) { mode in
            TwoStepSheet(mode: mode)
        }
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private func onRows(_ status: TwoStepStatus) -> some View {
        let left = status.backupCodesLeft ?? 0
        LabeledContent("Two step login", value: "On")
        LabeledContent("Backup codes left", value: "\(left)")
        if left <= 2 {
            Label(left == 0
                  ? "No backup codes left. Make new ones so you can still log in without your authenticator app."
                  : "Only \(left) backup code\(left == 1 ? "" : "s") left. Make new ones so you can still log in without your authenticator app.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.orange)
        }
        Button("Make new backup codes") { sheet = .newBackupCodes }
            .accessibilityIdentifier("newBackupCodesButton")
        Button("Turn off two step login", role: .destructive) { confirmingTurnOff = true }
            .foregroundStyle(Brand.danger)
            .accessibilityIdentifier("turnOffTwoStepButton")
            // Attached to the button so the dialog points at it where it shows as a popover.
            .confirmationDialog("Turn off two step login?", isPresented: $confirmingTurnOff, titleVisibility: .visible) {
                Button("Turn Off", role: .destructive) { sheet = .turnOff }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Logging in to the admin account will need only your password. Your backup codes stop working.")
            }
    }

    private func load() async {
        do {
            status = try await session.api.twoStepStatus()
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if status == nil { loadError = message } else { errorMessage = message }
        }
    }
}

/// Turning two step login on, making new backup codes, or turning it off. New backup codes take over the
/// sheet, which can't be closed until "I saved these" is tapped.
struct TwoStepSheet: View {
    enum Mode: String, Identifiable {
        case turnOn, newBackupCodes, turnOff
        var id: String { rawValue }
    }

    let mode: Mode

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var password = ""
    @State private var code = ""
    @State private var setup: TwoStepSetup?
    @State private var qrImage: UIImage?
    @State private var backupCodes: [String]?
    @State private var working = false
    @State private var errorMessage: String?
    @State private var keyCopied = false

    private var title: String {
        switch mode {
        case .turnOn: "Two Step Login"
        case .newBackupCodes: "New Backup Codes"
        case .turnOff: "Turn Off Two Step Login"
        }
    }

    /// The 6 digit code while setting up; afterwards a backup code (10 letters and numbers) works too.
    private var codeIsReady: Bool {
        let typed = code.filter { !$0.isWhitespace }
        return mode == .turnOn ? typed.count == 6 && typed.allSatisfy(\.isNumber) : typed.count >= 6
    }

    var body: some View {
        NavigationStack {
            Group {
                if let backupCodes {
                    BackupCodesView(codes: backupCodes) { close() }
                } else {
                    form
                }
            }
            .background(Brand.background)
            .navigationTitle(backupCodes == nil ? title : "Backup Codes")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                if backupCodes == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { close() }
                            .disabled(working)
                    }
                }
            }
            .errorAlert($errorMessage)
        }
        // Backup codes are shown only once: the sheet stays until "I saved these".
        .interactiveDismissDisabled(backupCodes != nil || working)
    }

    @ViewBuilder
    private var form: some View {
        Form {
            switch mode {
            case .turnOn:
                if let setup {
                    authenticatorSections(setup)
                } else {
                    passwordSection(footer: "Enter your password to start. Nothing changes until you enter a code from your authenticator app.",
                                    button: "Continue") { await start() }
                }
            case .newBackupCodes:
                passwordAndCodeSection(footer: "Your old backup codes stop working once the new ones are made.",
                                       button: "Make New Codes", role: nil) { await makeNewCodes() }
            case .turnOff:
                passwordAndCodeSection(footer: "Use the newest code from your authenticator app, or one of your backup codes.",
                                       button: "Turn Off Two Step Login", role: .destructive) { await turnOff() }
            }
        }
        .brandListBackground()
        .disabled(working)
    }

    // MARK: Steps

    private func passwordSection(footer: String, button: String, action: @escaping () async -> Void) -> some View {
        Section {
            SecureField("Current password", text: $password)
                .textContentType(.password)
                .accessibilityIdentifier("twoStepPasswordField")
            actionButton(button, role: nil, enabled: !password.isEmpty, action: action)
        } footer: {
            Text(footer)
        }
        .brandRow()
    }

    private func passwordAndCodeSection(footer: String, button: String, role: ButtonRole?,
                                        action: @escaping () async -> Void) -> some View {
        Section {
            SecureField("Current password", text: $password)
                .textContentType(.password)
                .accessibilityIdentifier("twoStepPasswordField")
            codeField(prompt: "Code or backup code")
            actionButton(button, role: role, enabled: !password.isEmpty && codeIsReady, action: action)
        } footer: {
            Text(footer)
        }
        .brandRow()
    }

    @ViewBuilder
    private func authenticatorSections(_ setup: TwoStepSetup) -> some View {
        Section {
            if let link = setup.otpauthUrl.flatMap(URL.init(string:)) {
                Button {
                    openURL(link) { opened in
                        if !opened {
                            errorMessage = "No authenticator app on this iPhone could open the link. Scan the QR code or type the key instead."
                        }
                    }
                } label: {
                    Label("Add to my authenticator app", systemImage: "key.viewfinder")
                }
                .accessibilityIdentifier("addToAuthenticatorButton")
            }
            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: .infinity)
                    .privacySensitive()
                    .accessibilityLabel("QR code for your authenticator app")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Or type this key")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
                HStack {
                    Text(setup.keySpaced?.nilIfBlank ?? setup.key)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .privacySensitive()
                    Spacer(minLength: 8)
                    Button(keyCopied ? "Copied" : "Copy", systemImage: keyCopied ? "checkmark" : "doc.on.doc") {
                        Self.copySecret(setup.key)
                        keyCopied = true
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.bordered)
                    .tint(Brand.tint)
                    .controlSize(.small)
                    .accessibilityIdentifier("copyTwoStepKeyButton")
                }
            }
        } header: {
            Text("1. Add Contractorology to your authenticator app")
        } footer: {
            Text("The QR code can be scanned from another device.")
        }
        .brandRow()

        Section {
            codeField(prompt: "6 digit code")
            actionButton("Turn On", role: nil, enabled: codeIsReady) { await confirm() }
        } header: {
            Text("2. Enter the code it shows")
        } footer: {
            Text("After this, you'll get backup codes for when you don't have your authenticator app.")
        }
        .brandRow()
    }

    private func codeField(prompt: String) -> some View {
        TextField(prompt, text: $code)
            .textContentType(.oneTimeCode)
            .keyboardType(mode == .turnOn ? .numberPad : .asciiCapable)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.body.monospaced())
            .accessibilityIdentifier("twoStepCodeField")
    }

    private func actionButton(_ title: String, role: ButtonRole?, enabled: Bool,
                              action: @escaping () async -> Void) -> some View {
        Button(role: role) {
            Task { await action() }
        } label: {
            HStack {
                Text(title)
                if working { Spacer(); ProgressView() }
            }
        }
        .disabled(!enabled || working)
        .accessibilityIdentifier("twoStepActionButton")
    }

    // MARK: Calls (online only)

    private func start() async {
        await run {
            let result = try await session.api.startTwoStep(currentPassword: password)
            password = ""
            setup = result
            qrImage = result.otpauthUrl.flatMap(Self.qrCode)
        }
    }

    private func confirm() async {
        await run {
            let codes = try await session.api.confirmTwoStep(code: code.filter { !$0.isWhitespace })
            await showCodes(codes)
        }
    }

    private func makeNewCodes() async {
        await run {
            let codes = try await session.api.newBackupCodes(currentPassword: password, code: code)
            await showCodes(codes)
        }
    }

    private func turnOff() async {
        await run {
            try await session.api.disableTwoStep(currentPassword: password, code: code)
            close()
        }
    }

    private func run(_ work: () async throws -> Void) async {
        working = true
        defer { working = false }
        do {
            try await work()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    /// Forgets everything typed, then swaps the form for the codes. The fields are emptied a moment before
    /// they go away: removing a filled password field next to a code field makes iOS offer to save the
    /// password (with the code as the user name), and that prompt covers the codes.
    private func showCodes(_ codes: [String]) async {
        password = ""
        code = ""
        setup = nil
        qrImage = nil
        try? await Task.sleep(for: .milliseconds(100))
        backupCodes = codes
    }

    private func close() {
        password = ""
        code = ""
        setup = nil
        qrImage = nil
        backupCodes = nil
        dismiss()
    }

    // MARK: Helpers

    /// Copies a key or the backup codes to this iPhone only (not other devices through Universal Clipboard),
    /// and clears them from the clipboard after 10 minutes.
    static func copySecret(_ text: String) {
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [
            .localOnly: true,
            .expirationDate: Date.now.addingTimeInterval(10 * 60),
        ])
    }

    /// A QR code for the authenticator link, made on the device with Core Image.
    nonisolated static func qrCode(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// The backup codes, shown once. Copy and Share, and "I saved these" to close.
private struct BackupCodesView: View {
    let codes: [String]
    let onDone: () -> Void

    @State private var copied = false

    private var allCodes: String { codes.joined(separator: "\n") }

    var body: some View {
        List {
            Section {
                Label("Save these somewhere safe, like your password manager. Each one works once, and they won't be shown again.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            .brandRow()

            Section {
                ForEach(Array(codes.enumerated()), id: \.offset) { _, code in
                    Text(code)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .privacySensitive()
                }
            } header: {
                Text("\(codes.count) backup codes")
            } footer: {
                Text("Use one in place of an authenticator code when you log in.")
            }
            .brandRow()

            Section {
                Button(copied ? "Copied" : "Copy all", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    TwoStepSheet.copySecret(allCodes)
                    copied = true
                }
                .accessibilityIdentifier("copyBackupCodesButton")
                ShareLink(item: allCodes) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("shareBackupCodesButton")
            }
            .brandRow()

            Section {
                Button("I saved these", action: onDone)
                    .buttonStyle(LimeButtonStyle())
                    .accessibilityIdentifier("savedBackupCodesButton")
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
    }
}
#endif
