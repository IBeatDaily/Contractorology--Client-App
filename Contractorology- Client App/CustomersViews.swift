import SwiftUI

// MARK: - Customers list (admin)

struct CustomersView: View {
    @Environment(AppSession.self) private var session

    @State private var companies: [Company]?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var search = ""
    @State private var showAdd = false

    private var filtered: [Company] {
        let list = companies ?? []
        let q = search.trimmed
        guard !q.isEmpty else { return list }
        return list.filter {
            ($0.name ?? "").localizedCaseInsensitiveContains(q) || ($0.address ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        Group {
            if let companies {
                List {
                    Section {
                        NavigationLink {
                            AdminInvitesView()
                        } label: {
                            Label("Invites", systemImage: "envelope.open")
                        }
                    }
                    .brandRow()

                    Section {
                        ForEach(filtered) { company in
                            NavigationLink(value: CompanyRoute(company: company)) {
                                CompanyRow(company: company)
                            }
                        }
                    } header: {
                        Text("\(companies.count) customers")
                    }
                    .brandRow()
                }
                .listStyle(.insetGrouped)
                .brandListBackground()
                .overlay {
                    if companies.isEmpty {
                        EmptyStateView(title: "No customers yet", systemImage: "building.2",
                                       message: "Send an invite, or add a customer with no login.")
                    } else if filtered.isEmpty {
                        ContentUnavailableView.search(text: search)
                    }
                }
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading customers…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Customers")
        .brandNavigationBar()
        .searchable(text: $search, prompt: "Search customers")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showAdd = true
                } label: {
                    Label("Add customer", systemImage: "plus")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .errorAlert($errorMessage)
        .sheet(isPresented: $showAdd) {
            AddCustomerView {
                showAdd = false
                Task { await load() }
            }
        }
    }

    private func load() async {
        do {
            companies = try await session.api.adminCompanies()
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if companies == nil { loadError = message } else { errorMessage = message }
        }
    }
}

struct CompanyRow: View {
    let company: Company

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(company.name ?? "Customer")
                    .font(.headline)
                Spacer()
                Text(company.billingLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(company.isDayRate ? Brand.steel : Brand.steel.opacity(0.2)))
                    .foregroundStyle(company.isDayRate ? .white : .primary)
            }
            HStack(spacing: 12) {
                Label("\(company.activeCount ?? 0) active", systemImage: "shippingbox")
                    .foregroundStyle((company.activeCount ?? 0) > 0 ? Brand.limeText : Brand.secondaryText)
                Label("\(company.deliveryCount ?? 0) total", systemImage: "tray.full")
                Label("\(company.userCount ?? 0)", systemImage: "person")
                    .accessibilityLabel("\(company.userCount ?? 0) people")
            }
            .font(.caption)
            .foregroundStyle(Brand.secondaryText)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Customer detail (admin)

struct CustomerDetailView: View {
    let company: Company

    @Environment(AppSession.self) private var session

    @State private var current: Company?
    @State private var name = ""
    @State private var phone = ""
    @State private var address = ""
    @State private var billing = "per_delivery"
    @State private var billingEmail = ""
    @State private var billingAttn = ""
    @State private var termsDays = 10
    @State private var saving = false
    @State private var savedNotice = false

    @State private var deliveries: [Delivery]?
    @State private var users: [CompanyUser]?
    @State private var sectionError: String?
    @State private var errorMessage: String?
    @State private var share: ShareItem?
    @State private var removeCandidate: CompanyUser?
    @State private var showNewDelivery = false

    var body: some View {
        List {
            Section("Customer") {
                TextField("Name", text: $name)
                TextField("Phone", text: $phone)
                    .keyboardType(.phonePad)
                TextField("Address", text: $address, axis: .vertical)
            }
            .brandRow()

            Section("Billing") {
                Picker("Billing", selection: $billing) {
                    Text("Per delivery").tag("per_delivery")
                    Text("Day rate").tag("day_rate")
                }
                TextField("Billing email", text: $billingEmail)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Billing attention", text: $billingAttn)
                Stepper("Terms: \(termsDays) days", value: $termsDays, in: 0...120)
                Button {
                    Task { await save() }
                } label: {
                    HStack {
                        Text("Save customer")
                        if saving { Spacer(); ProgressView() }
                    }
                }
                .disabled(name.trimmed.isEmpty || saving)
            }
            .brandRow()

            Section {
                if let deliveries {
                    if deliveries.isEmpty {
                        Text("No deliveries yet.").foregroundStyle(Brand.secondaryText)
                    }
                    ForEach(deliveries) { delivery in
                        NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                            DeliveryRow(delivery: delivery)
                        }
                    }
                } else if sectionError == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
                Button {
                    showNewDelivery = true
                } label: {
                    Label("New delivery for this customer", systemImage: "plus")
                }
            } header: {
                Text("Deliveries")
            }
            .brandRow()

            Section {
                if let users {
                    if users.isEmpty {
                        Text("No portal logins. Send an invite from Customers › Invites.")
                            .foregroundStyle(Brand.secondaryText)
                    }
                    ForEach(users) { user in
                        PersonRow(user: user)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if user.isActive {
                                    Button("Remove", role: .destructive) { removeCandidate = user }
                                    Button("Reset link") { Task { await resetLink(user) } }
                                        .tint(Brand.steel)
                                } else if !user.isDeleted {
                                    Button("Restore") { Task { await restore(user) } }
                                        .tint(Brand.limeDark)
                                }
                            }
                            .contextMenu {
                                if user.isActive {
                                    Button("Send reset link") { Task { await resetLink(user) } }
                                    Button("Remove", role: .destructive) { removeCandidate = user }
                                } else if !user.isDeleted {
                                    Button("Restore") { Task { await restore(user) } }
                                }
                            }
                    }
                } else if sectionError == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } header: {
                Text("People")
            } footer: {
                Text("Swipe left on someone to send a reset link, remove, or restore them. People who deleted their own account can't be restored.")
            }
            .brandRow()

            if let sectionError {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(sectionError).foregroundStyle(Brand.danger)
                        Button("Try again") { Task { await loadRelated() } }
                    }
                }
                .brandRow()
            }
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle(current?.name ?? company.name ?? "Customer")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .task {
            if current == nil { fill(company) }
            await loadRelated()
        }
        .refreshable { await loadRelated() }
        .errorAlert($errorMessage)
        .shareSheet($share)
        .alert("Saved", isPresented: $savedNotice) {
            Button("OK", role: .cancel) {}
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
            Text("They won't be able to log in. You can restore them later.")
        }
        .sheet(isPresented: $showNewDelivery, onDismiss: { Task { await loadRelated() } }) {
            NavigationStack {
                DeliveryFormView(mode: .adminCreate, presetCompanyId: company.id)
                    .appDestinations(isAdmin: true)
            }
        }
    }

    private func fill(_ c: Company) {
        current = c
        name = c.name ?? ""
        phone = c.phone ?? ""
        address = c.address ?? ""
        billing = c.billing ?? "per_delivery"
        billingEmail = c.billingEmail ?? ""
        billingAttn = c.billingAttn ?? ""
        termsDays = c.termsDays ?? 10
    }

    private func loadRelated() async {
        do {
            deliveries = try await session.api.deliveries(status: "all", companyId: company.id, limit: 50)
            users = try await session.api.adminCompanyUsers(companyId: company.id)
            sectionError = nil
        } catch {
            if let message = userMessage(for: error) { sectionError = message }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let updated = try await session.api.updateAdminCompany(id: company.id, [
                "name": name.trimmed,
                "phone": phone.trimmed,
                "address": address.trimmed,
                "billing": billing,
                "billing_email": billingEmail.trimmed,
                "billing_attn": billingAttn.trimmed,
                "terms_days": termsDays,
            ])
            fill(updated)
            savedNotice = true
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func resetLink(_ user: CompanyUser) async {
        do {
            let link = try await session.api.adminResetLink(userId: user.id)
            share = ShareItem("Here's a link to set your Contractorology password (good for \(link.hours ?? 24) hours): \(link.link)")
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func remove(_ user: CompanyUser) async {
        do {
            try await session.api.adminRemoveUser(id: user.id)
            users = try await session.api.adminCompanyUsers(companyId: company.id)
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func restore(_ user: CompanyUser) async {
        do {
            try await session.api.adminRestoreUser(id: user.id)
            users = try await session.api.adminCompanyUsers(companyId: company.id)
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

// MARK: - Add customer (no login)

struct AddCustomerView: View {
    let onCreated: () -> Void

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var address = ""
    @State private var phone = ""
    @State private var billingEmail = ""
    @State private var billingAttn = ""
    @State private var billing = "per_delivery"
    @State private var termsDays = 10
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Customer name (required)", text: $name)
                    TextField("Address", text: $address, axis: .vertical)
                    TextField("Phone", text: $phone)
                        .keyboardType(.phonePad)
                } footer: {
                    Text("For single delivery customers with no portal login. You enter their deliveries yourself.")
                }
                .brandRow()

                Section("Billing") {
                    TextField("Billing email", text: $billingEmail)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Billing attention", text: $billingAttn)
                    Picker("Billing", selection: $billing) {
                        Text("Per delivery").tag("per_delivery")
                        Text("Day rate").tag("day_rate")
                    }
                    Stepper("Terms: \(termsDays) days", value: $termsDays, in: 0...120)
                }
                .brandRow()

                Section {
                    Button {
                        Task { await create() }
                    } label: {
                        HStack {
                            if saving { ProgressView().tint(Brand.navy) }
                            Text("Add customer")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(name.trimmed.isEmpty || saving)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            .brandListBackground()
            .navigationTitle("Add customer")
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

    private func create() async {
        saving = true
        defer { saving = false }
        do {
            _ = try await session.api.createAdminCompany([
                "name": name.trimmed,
                "address": address.trimmed,
                "phone": phone.trimmed,
                "billing_email": billingEmail.trimmed,
                "billing_attn": billingAttn.trimmed,
                "billing": billing,
                "terms_days": termsDays,
            ])
            onCreated()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

// MARK: - Invites (admin)

struct AdminInvitesView: View {
    @Environment(AppSession.self) private var session

    @State private var invites: [Invite]?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var share: ShareItem?
    @State private var showCreate = false
    @State private var note = ""
    @State private var creating = false

    var body: some View {
        Group {
            if let invites {
                List {
                    ForEach(invites) { invite in
                        InviteRow(invite: invite)
                            .swipeActions {
                                if invite.usedAt == nil {
                                    Button("Delete", role: .destructive) { Task { await delete(invite) } }
                                    if let link = invite.link {
                                        Button("Share") { share = ShareItem(TeamView.inviteMessage(link)) }
                                            .tint(Brand.steel)
                                    }
                                }
                            }
                            .brandRow()
                    }
                }
                .listStyle(.insetGrouped)
                .brandListBackground()
                .overlay {
                    if invites.isEmpty {
                        EmptyStateView(title: "No invites", systemImage: "envelope.open",
                                       message: "Tap + to invite a new customer company.")
                    }
                }
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading invites…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Invites")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    note = ""
                    showCreate = true
                } label: {
                    if creating { ProgressView() } else { Label("New invite", systemImage: "plus") }
                }
                .disabled(creating)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .errorAlert($errorMessage)
        .shareSheet($share)
        .alert("New customer invite", isPresented: $showCreate) {
            TextField("Note (for example: Mark at Winsupply)", text: $note)
            Button("Create and share") { Task { await create() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The invite lets a new company create its account owner login.")
        }
    }

    private func load() async {
        do {
            invites = try await session.api.adminInvites()
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if invites == nil { loadError = message } else { errorMessage = message }
        }
    }

    private func create() async {
        creating = true
        defer { creating = false }
        do {
            let invite = try await session.api.createAdminInvite(note: note.trimmed)
            share = ShareItem(TeamView.inviteMessage(invite.link))
            await load()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func delete(_ invite: Invite) async {
        do {
            try await session.api.deleteAdminInvite(code: invite.code)
            invites?.removeAll { $0.code == invite.code }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
