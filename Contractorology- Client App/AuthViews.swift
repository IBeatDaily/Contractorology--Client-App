import SwiftUI
import UIKit

// MARK: - Login

struct LoginView: View {
    @Environment(AppSession.self) private var session

    @State private var email = ""
    @State private var password = ""
    /// Two step login: set after the server answers 401 with `needs_code: true`.
    @State private var needsCode = false
    /// An authenticator code (6 digits) or a backup code (10 letters and numbers), so it isn't
    /// limited to digits or to a length.
    @State private var code = ""
    /// The code field starts with the number pad; this switches it to a letter keyboard for backup codes.
    @State private var usingBackupCode = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    /// Admin device approval: the server's text after a 403 with `needs_approval: true`.
    @State private var approvalMessage: String?
    /// The email and password that got the approval answer, so Try again resends exactly that login.
    @State private var pendingApproval: (email: String, password: String)?
    @State private var showForgot = false
    @State private var showInvite = false
    @State private var showRequestAccess = false
    /// Bumped after a login attempt that ended with a notice, so the screen scrolls to it and VoiceOver reads it.
    @State private var noticeRevealTick = 0
    @FocusState private var focus: Field?
    /// VoiceOver focus for the notice at the top (for example the customer app turning away the admin login).
    @AccessibilityFocusState private var noticeFocused: Bool

    private enum Field { case email, password, code }

    private static let noticeID = "loginNotice"

    private var trimmedCode: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty && !isWorking
            && (!needsCode || !trimmedCode.isEmpty)
    }

    var body: some View {
        ZStack {
            Brand.navy.ignoresSafeArea()
            ScrollViewReader { scroller in
                ScrollView {
                    VStack(spacing: 28) {
                        Image("LaunchLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 260)
                            .padding(.top, 48)
                            .accessibilityLabel("Contractorology. Build, Haul, Deliver.")

                        if let notice = session.signedOutNotice {
                            Text(notice)
                                .font(.subheadline)
                                .foregroundStyle(Brand.navy)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(12)
                                .frame(maxWidth: .infinity)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Brand.lime))
                                .id(Self.noticeID)
                                .accessibilityFocused($noticeFocused)
                                .accessibilityIdentifier("loginNotice")
                        }

                        VStack(spacing: 14) {
                            BrandTextField(title: "Email", text: $email)
                                .textContentType(.username)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focus, equals: .email)
                                .submitLabel(.next)
                                .onSubmit { focus = .password }

                            BrandTextField(title: "Password", text: $password, secure: true)
                                .textContentType(.password)
                                .focused($focus, equals: .password)
                                .submitLabel(needsCode ? .next : .go)
                                .onSubmit {
                                    if needsCode { focus = .code } else { Task { await logIn() } }
                                }

                            if needsCode {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Login code")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    BrandTextField(title: "6 digit code", text: $code)
                                        .accessibilityLabel("Login code")
                                        .keyboardType(usingBackupCode ? .asciiCapable : .numberPad)
                                        .textContentType(.oneTimeCode)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .focused($focus, equals: .code)
                                        .submitLabel(.go)
                                        .onSubmit { Task { await logIn() } }
                                    Text("Open your authenticator app and type the 6 digit code for Contractorology Portal. Lost your phone? Type a backup code instead.")
                                        .font(.footnote)
                                        .foregroundStyle(Brand.steel)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button(usingBackupCode ? "Use the 6 digit code" : "Use a backup code") {
                                        usingBackupCode.toggle()
                                        // The keyboard type only changes when the field gets focus again.
                                        focus = nil
                                        Task { @MainActor in focus = .code }
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Brand.lime)
                                }
                            }

                            if let approvalMessage {
                                VStack(alignment: .leading, spacing: 12) {
                                    Label(approvalMessage, systemImage: "lock.iphone")
                                        .font(.subheadline)
                                        .foregroundStyle(.white)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button {
                                        Task { await retryApproval() }
                                    } label: {
                                        HStack {
                                            if isWorking { ProgressView().tint(Brand.navy) }
                                            Text("Try again")
                                        }
                                    }
                                    .buttonStyle(LimeButtonStyle())
                                    .disabled(isWorking)
                                }
                                .padding(14)
                                .background(RoundedRectangle(cornerRadius: 12).strokeBorder(Brand.lime, lineWidth: 1.5))
                            }

                            Button {
                                Task { await logIn() }
                            } label: {
                                HStack {
                                    if isWorking { ProgressView().tint(Brand.navy) }
                                    Text("Log in")
                                }
                            }
                            .buttonStyle(LimeButtonStyle())
                            .disabled(!canSubmit)
                            .padding(.top, 4)

                            Button("Forgot password?") { showForgot = true }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.top, 4)
                        }

                        VStack(spacing: 6) {
                            Text("New customer?")
                                .font(.footnote)
                                .foregroundStyle(Brand.steel)
                            Button("Have an invite?") { showInvite = true }
                                .font(.headline)
                                .foregroundStyle(Brand.lime)
                            HStack(spacing: 4) {
                                Text("No invite yet?")
                                    .foregroundStyle(Brand.steel)
                                Button("Request access") { showRequestAccess = true }
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Brand.lime)
                            }
                            .font(.footnote)
                            .padding(.top, 6)
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 32)
                    }
                    .padding(.horizontal, 24)
                    .frame(maxWidth: 480)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    // Already set when this screen opens (a saved login that was turned away, or a sign-out).
                    if session.signedOutNotice != nil { revealNotice(scroller) }
                }
                .onChange(of: noticeRevealTick) { _, _ in revealNotice(scroller) }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: email) {
            // A different account: its login code is a different question.
            if needsCode {
                needsCode = false
                code = ""
                usingBackupCode = false
            }
            approvalMessage = nil
            pendingApproval = nil
        }
        .errorAlert($errorMessage)
        .sheet(isPresented: $showForgot) {
            ForgotPasswordView(email: email)
        }
        .sheet(isPresented: $showInvite) {
            InviteSignupView()
        }
        .sheet(isPresented: $showRequestAccess) {
            // The request form uses a Cloudflare human check that only works in a browser.
            SafariView(url: Contact.requestAccessURL)
                .ignoresSafeArea()
        }
    }

    private func logIn() async {
        guard canSubmit else { return }
        isWorking = true
        defer { isWorking = false }
        clearAdminNotice()
        let sentEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let response = try await session.api.login(
                email: sentEmail,
                password: password,
                code: needsCode ? trimmedCode : nil
            )
            session.didAuthenticate(response)
            noticeAfterLogin()
        } catch APIError.needsApproval(let message) {
            showApproval(message, email: sentEmail, password: password)
        } catch APIError.needsCode(let message) {
            if needsCode {
                // The code was wrong or used up: show the server's text and let them try again.
                errorMessage = message
                code = ""
            } else {
                // Email and password were right; ask for the login code.
                needsCode = true
            }
            focus = .code
        } catch {
            // 401 without needs_code (wrong email or password), 429 (too many tries) and everything
            // else show the server's text as is. Nothing is retried automatically.
            errorMessage = userMessage(for: error)
        }
    }

    /// The password (and code) were right but this device isn't approved for the admin account yet.
    /// The code isn't needed again, so the code field goes away.
    private func showApproval(_ message: String, email: String, password: String) {
        approvalMessage = message
        pendingApproval = (email, password)
        needsCode = false
        code = ""
        usingBackupCode = false
        focus = nil
    }

    /// Try again: the same email and password, without the code, after Brandon taps Approve.
    private func retryApproval() async {
        guard let pendingApproval, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        clearAdminNotice()
        do {
            let response = try await session.api.login(email: pendingApproval.email, password: pendingApproval.password)
            approvalMessage = nil
            self.pendingApproval = nil
            session.didAuthenticate(response)
            noticeAfterLogin()
        } catch APIError.needsApproval(let message) {
            // Still waiting for approval: show the server's latest text.
            approvalMessage = message
        } catch APIError.needsCode {
            // The server wants the code again after all: go back to the code field.
            approvalMessage = nil
            self.pendingApproval = nil
            needsCode = true
            focus = .code
        } catch {
            // 429 with needs_approval (too many new device requests), a changed password and
            // everything else: show the server's text.
            errorMessage = userMessage(for: error)
        }
    }
}

extension LoginView {
    /// A new login attempt replaces the "admin build" notice from the last one. (Other notices, such as
    /// "You've been signed out", stay until a login works, as before.)
    fileprivate func clearAdminNotice() {
        #if !ADMIN
        if session.signedOutNotice == AppSession.adminNotAllowedNotice {
            session.signedOutNotice = nil
        }
        #endif
    }

    /// The login worked but the session turned it away (the admin account in the customer app): show why.
    fileprivate func noticeAfterLogin() {
        guard session.signedOutNotice != nil else { return }
        noticeRevealTick += 1
    }

    /// Puts the notice on screen: closes the keyboard, scrolls to the top, and moves VoiceOver to it
    /// (with an announcement too, for when VoiceOver focus can't move).
    fileprivate func revealNotice(_ scroller: ScrollViewProxy) {
        guard let notice = session.signedOutNotice else { return }
        focus = nil
        Task { @MainActor in
            // Let the keyboard start closing and the notice lay out before scrolling and focusing.
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation { scroller.scrollTo(Self.noticeID, anchor: .top) }
            noticeFocused = true
            AccessibilityNotification.Announcement(notice).post()
        }
    }
}

/// White rounded text field used on the navy login screens.
struct BrandTextField: View {
    let title: String
    @Binding var text: String
    var secure = false

    var body: some View {
        Group {
            if secure {
                SecureField("", text: $text, prompt: Text(title).foregroundStyle(Brand.steel))
            } else {
                TextField("", text: $text, prompt: Text(title).foregroundStyle(Brand.steel))
            }
        }
        .font(.body)
        .foregroundStyle(Brand.navy)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white))
        .environment(\.colorScheme, .light)
        .accessibilityLabel(title)
    }
}

// MARK: - Forgot password

struct ForgotPasswordView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State var email: String
    @State private var isWorking = false
    @State private var resultMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if let resultMessage {
                    Section {
                        Label(resultMessage, systemImage: "envelope.badge")
                    }
                    .brandRow()
                } else {
                    Section {
                        TextField("Email", text: $email)
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text("We'll email you a link to choose a new password.")
                    }
                    .brandRow()

                    Section {
                        Button {
                            Task { await send() }
                        } label: {
                            HStack {
                                if isWorking { ProgressView() }
                                Text("Send reset link")
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }
            .brandListBackground()
            .navigationTitle("Forgot password")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(resultMessage == nil ? "Cancel" : "Done") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
        }
    }

    private func send() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let response = try await session.api.forgotPassword(email: email.trimmingCharacters(in: .whitespacesAndNewlines))
            resultMessage = response.message ?? "If that email has an account, a reset link is on its way."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

// MARK: - Invite signup

/// Pulls the invite code out of either a bare code or a full invite link.
func extractInviteCode(from text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let range = trimmed.range(of: "code=", options: .caseInsensitive) {
        let code = trimmed[range.upperBound...].prefix { $0.isLetter || $0.isNumber }
        return code.isEmpty ? nil : String(code).uppercased()
    }
    let code = trimmed.filter { $0.isLetter || $0.isNumber }
    guard (4...20).contains(code.count), !trimmed.contains("/") else { return nil }
    return code.uppercased()
}

struct InviteSignupView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var codeText = ""
    @State private var invite: InviteCheck?
    @State private var inviteCode = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    @State private var companyName = ""
    @State private var companyPhone = ""
    @State private var companyAddress = AddressValue()
    @State private var name = ""
    @State private var phone = ""
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                if let invite {
                    signupSections(invite)
                } else {
                    codeSections
                }
            }
            .brandListBackground()
            .navigationTitle(invite == nil ? "Have an invite?" : "Create your login")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
        }
    }

    @ViewBuilder
    private var codeSections: some View {
        Section {
            TextField("Invite code or link", text: $codeText, axis: .vertical)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("Paste") {
                if let text = UIPasteboard.general.string { codeText = text }
            }
        } footer: {
            Text("Paste the 8 character code or the whole invite link you were sent.")
        }
        .brandRow()

        Section {
            Button {
                Task { await checkCode() }
            } label: {
                HStack {
                    if isWorking { ProgressView() }
                    Text("Continue")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(extractInviteCode(from: codeText) == nil || isWorking)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    @ViewBuilder
    private func signupSections(_ invite: InviteCheck) -> some View {
        if invite.isNewCompany {
            Section("Your company") {
                TextField("Company name", text: $companyName)
                    .textContentType(.organizationName)
                TextField("Company phone", text: $companyPhone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                AddressField(title: "Company address", value: $companyAddress)
            }
            .brandRow()
        } else {
            Section {
                Label("Joining \(invite.companyName ?? "your company")", systemImage: "building.2")
                    .font(.headline)
            }
            .brandRow()
        }

        Section {
            TextField("Your name", text: $name)
                .textContentType(.name)
            TextField("Your phone", text: $phone)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
            TextField("Email", text: $email)
                .keyboardType(.emailAddress)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Password (at least 8 characters)", text: $password)
                .textContentType(.newPassword)
        } header: {
            Text("You")
        } footer: {
            if !password.isEmpty && password.count < 8 {
                Text("Passwords need at least 8 characters.")
                    .foregroundStyle(Brand.danger)
            }
        }
        .brandRow()

        Section {
            Button {
                Task { await signUp() }
            } label: {
                HStack {
                    if isWorking { ProgressView() }
                    Text("Create login")
                }
            }
            .buttonStyle(LimeButtonStyle())
            .disabled(!canSignUp(invite) || isWorking)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    private func canSignUp(_ invite: InviteCheck) -> Bool {
        let base = !name.trimmed.isEmpty && !email.trimmed.isEmpty && password.count >= 8
        return invite.isNewCompany ? base && !companyName.trimmed.isEmpty : base
    }

    private func checkCode() async {
        guard let code = extractInviteCode(from: codeText) else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            invite = try await session.api.checkInvite(code: code)
            inviteCode = code
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func signUp() async {
        guard let invite else { return }
        isWorking = true
        defer { isWorking = false }
        var body: JSONBody = [
            "invite_code": inviteCode,
            "name": name.trimmed,
            "phone": phone.trimmed,
            "email": email.trimmed,
            "password": password,
        ]
        if invite.isNewCompany {
            body["company_name"] = companyName.trimmed
            body["company_phone"] = companyPhone.trimmed
            body["company_address"] = companyAddress.text.trimmed
        }
        do {
            let response = try await session.api.signup(body)
            session.didAuthenticate(response)
            dismiss()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// nil when the string is empty after trimming.
    var nilIfBlank: String? {
        let t = trimmed
        return t.isEmpty ? nil : t
    }
}
