import SwiftUI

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

            Section {
                Toggle("Require Face ID", isOn: $requireFaceID)
            } footer: {
                Text("Locks the app when you open it and after 5 minutes away. Your passcode works too.")
            }
            .brandRow()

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

    private static var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    private func fillFromUser() {
        name = user?.name ?? ""
        phone = user?.phone ?? ""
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
