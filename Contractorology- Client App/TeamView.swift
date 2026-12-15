import SwiftUI

/// Team tab for the customer's account owner: company info, people and invites.
struct TeamView: View {
    @Environment(AppSession.self) private var session

    @State private var company: Company?
    @State private var users: [CompanyUser] = []
    @State private var invites: [Invite] = []
    @State private var loadError: String?
    @State private var loaded = false
    @State private var errorMessage: String?
    @State private var share: ShareItem?
    @State private var pendingShare: ShareItem?

    @State private var name = ""
    @State private var phone = ""
    @State private var address = AddressValue()
    @State private var savingCompany = false
    @State private var savedNotice = false

    @State private var showInvite = false
    @State private var removeCandidate: CompanyUser?

    private var companyChanged: Bool {
        name.trimmed != (company?.name ?? "") || phone.trimmed != (company?.phone ?? "")
            || address.text.trimmed != (company?.address ?? "")
    }

    var body: some View {
        Group {
            if loaded {
                list
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading your team…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Team")
        .brandNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showInvite = true
                } label: {
                    Label("Invite someone", systemImage: "person.badge.plus")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .errorAlert($errorMessage)
        .shareSheet($share)
        .sheet(isPresented: $showInvite, onDismiss: {
            // Open the share sheet once the invite sheet is gone.
            if let pendingShare {
                share = pendingShare
                self.pendingShare = nil
            }
        }) {
            InviteSomeoneView { created in
                pendingShare = ShareItem(Self.inviteMessage(created.link))
                showInvite = false
                Task { await load() }
            }
        }
        .confirmationDialog(
            "Remove \(removeCandidate?.name ?? "this person")?",
            isPresented: Binding(get: { removeCandidate != nil }, set: { if !$0 { removeCandidate = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let user = removeCandidate { Task { await remove(user) } }
            }
        } message: {
            Text("They won't be able to log in anymore.")
        }
        .alert("Saved", isPresented: $savedNotice) {
            Button("OK", role: .cancel) {}
        }
    }

    static func inviteMessage(_ link: String) -> String {
        "Here's your invite to book Contractorology deliveries. Download the Contractorology app or open this link: \(link)"
    }

    private var list: some View {
        List {
            Section("Company") {
                TextField("Company name", text: $name)
                TextField("Phone", text: $phone)
                    .keyboardType(.phonePad)
                AddressField(title: "Address", value: $address)
                Button {
                    Task { await saveCompany() }
                } label: {
                    HStack {
                        Text("Save company info")
                        if savingCompany { Spacer(); ProgressView() }
                    }
                }
                .disabled(!companyChanged || name.trimmed.isEmpty || savingCompany)
            }
            .brandRow()

            Section {
                if users.isEmpty {
                    Text("No one yet.").foregroundStyle(Brand.secondaryText)
                }
                ForEach(users) { user in
                    PersonRow(user: user, isYou: user.id == session.user?.id)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if user.id != session.user?.id && user.isActive {
                                Button("Remove", role: .destructive) { removeCandidate = user }
                                Button("Reset link") { Task { await resetLink(user) } }
                                    .tint(Brand.steel)
                            }
                        }
                        .contextMenu {
                            if user.id != session.user?.id && user.isActive {
                                Button("Send reset link") { Task { await resetLink(user) } }
                                Button("Remove", role: .destructive) { removeCandidate = user }
                            }
                        }
                }
            } header: {
                Text("People")
            } footer: {
                Text("Swipe left on someone to send a password reset link or remove them.")
            }
            .brandRow()

            Section {
                if invites.isEmpty {
                    Text("No open invites.").foregroundStyle(Brand.secondaryText)
                }
                ForEach(invites) { invite in
                    InviteRow(invite: invite)
                        .swipeActions {
                            Button("Delete", role: .destructive) { Task { await deleteInvite(invite) } }
                            if let link = invite.link {
                                Button("Share") { share = ShareItem(Self.inviteMessage(link)) }
                                    .tint(Brand.steel)
                            }
                        }
                }
                Button {
                    showInvite = true
                } label: {
                    Label("Invite someone", systemImage: "person.badge.plus")
                }
            } header: {
                Text("Open invites")
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
    }

    private func load() async {
        do {
            async let companyRequest = session.api.company()
            async let invitesRequest = session.api.companyInvites()
            let response = try await companyRequest
            let openInvites = try await invitesRequest
            // Keep company info the owner is in the middle of editing (a reload after inviting, for example).
            let keepEdits = loaded && companyChanged
            company = response.company
            users = response.users ?? []
            invites = openInvites
            if !keepEdits {
                name = company?.name ?? ""
                phone = company?.phone ?? ""
                address = AddressValue(text: company?.address ?? "")
            }
            loaded = true
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if loaded { errorMessage = message } else { loadError = message }
        }
    }

    private func saveCompany() async {
        savingCompany = true
        defer { savingCompany = false }
        do {
            company = try await session.api.updateCompany([
                "name": name.trimmed, "phone": phone.trimmed, "address": address.text.trimmed,
            ])
            savedNotice = true
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func resetLink(_ user: CompanyUser) async {
        do {
            let link = try await session.api.companyResetLink(userId: user.id)
            share = ShareItem("Here's a link to set your Contractorology password (good for \(link.hours ?? 24) hours): \(link.link)")
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func remove(_ user: CompanyUser) async {
        do {
            try await session.api.removeCompanyUser(id: user.id)
            await load()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func deleteInvite(_ invite: Invite) async {
        do {
            try await session.api.deleteCompanyInvite(code: invite.code)
            invites.removeAll { $0.code == invite.code }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

struct PersonRow: View {
    let user: CompanyUser
    var isYou = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(user.name ?? "—")
                    .font(.headline)
                if isYou {
                    Text("You")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Brand.lime))
                        .foregroundStyle(Brand.navy)
                }
                if user.isDeleted {
                    Text("Deleted")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Brand.danger)
                } else if !user.isActive {
                    Text("Removed")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Brand.danger)
                }
                Spacer()
                Text(user.roleLabel)
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
            if let email = user.email, !user.isDeleted {
                Text(email)
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            Text("Last login: \(Fmt.dateTime(user.lastLoginAt) ?? "never")")
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct InviteRow: View {
    let invite: Invite

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(invite.code)
                    .font(.headline.monospaced())
                Spacer()
                if let usedBy = invite.usedByName {
                    Text("Used by \(usedBy)")
                        .font(.caption)
                        .foregroundStyle(Brand.limeText)
                } else if invite.usedAt != nil {
                    Text("Used")
                        .font(.caption)
                        .foregroundStyle(Brand.limeText)
                } else if let role = invite.role {
                    Text(role == "customer_admin" ? "Account owner" : "Staff")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            if let company = invite.companyName {
                Text(company).font(.subheadline)
            }
            if let note = invite.note?.nilIfBlank {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            if let expires = Fmt.date(invite.expiresAt), invite.usedAt == nil {
                Text("Expires \(expires)")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Make a company invite with an optional note and a role.
struct InviteSomeoneView: View {
    let onCreated: (InviteCreated) -> Void

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var role = "customer"
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Note (for example: Mark, warehouse)", text: $note)
                    Picker("Role", selection: $role) {
                        Text("Staff").tag("customer")
                        Text("Account owner").tag("customer_admin")
                    }
                } footer: {
                    Text("Staff can book and track deliveries. Account owners can also manage the team.")
                }
                .brandRow()

                Section {
                    Button {
                        Task { await create() }
                    } label: {
                        HStack {
                            if saving { ProgressView().tint(Brand.navy) }
                            Text("Create invite")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(saving)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            .brandListBackground()
            .navigationTitle("Invite someone")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
        }
        .presentationDetents([.medium, .large])
    }

    private func create() async {
        saving = true
        defer { saving = false }
        do {
            let invite = try await session.api.createCompanyInvite(note: note.trimmed, role: role)
            onCreated(invite)
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
