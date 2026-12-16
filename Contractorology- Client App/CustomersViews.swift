#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI

// MARK: - Customers list (admin)

/// The shared client list: same search and sort as the picker, Add new client at the top,
/// and a Show archived switch with Restore buttons.
struct CustomersView: View {
    @Environment(AppSession.self) private var session

    @State private var search = ""
    /// The search field is active (Find, ⌘F, on the Mac).
    @State private var isSearching = false
    @State private var showArchived = false
    @State private var loadingArchived = false
    @State private var archivedError: String?
    @State private var restoring: Set<String> = []
    @State private var errorMessage: String?
    @State private var form: ClientFormView.Mode?
    /// A client just added (or picked from the duplicate sheet): opens its detail.
    @State private var opened: Company?
    @State private var approving: InviteRequest?
    @State private var dismissCandidate: InviteRequest?

    private var store: ClientStore { session.clients }
    private var requestStore: InviteRequestStore { session.inviteRequests }

    /// Archived clients the cache knows about, matching the search, A to Z.
    private var archivedResults: [Company] {
        let q = search.trimmed
        return store.clients
            .filter(\.isArchived)
            .filter { c in
                q.isEmpty || [c.name, c.billingAttn, c.billingEmail, c.phone]
                    .contains { ($0 ?? "").localizedCaseInsensitiveContains(q) }
            }
            .sorted { ($0.name ?? "").localizedStandardCompare($1.name ?? "") == .orderedAscending }
    }

    var body: some View {
        // Always a list, so invite requests show even while the client list is loading or failed.
        list(all: store.activeClients)
        .background(Brand.background)
        .navigationTitle("Customers")
        // Large titles vanish on the navy bar after the list updates; the inline title is reliable.
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .searchable(text: $search, isPresented: $isSearching, prompt: "Name, contact, email or phone")
        .macCommands(new: { form = .add(prefillName: "") },
                     refresh: {
                         Task {
                             async let requests: Void = requestStore.refresh()
                             await store.refresh()
                             if showArchived { await loadArchived() }
                             await requests
                         }
                     },
                     find: $isSearching)
        .task {
            async let requests: Void = requestStore.refresh()
            await store.refresh()
            await requests
        }
        .task(id: showArchived) {
            if showArchived { await loadArchived() }
        }
        .refreshable {
            async let requests: Void = requestStore.refresh()
            await store.refresh()
            if showArchived { await loadArchived() }
            await requests
        }
        .errorAlert($errorMessage)
        .sheet(item: $approving) { request in
            ApproveInviteRequestSheet(request: request)
        }
        // A tapped invite request notification: open its approve sheet.
        .task(id: AdminNoticeRouter.shared.openInviteRequestID) {
            let router = AdminNoticeRouter.shared
            guard let id = router.openInviteRequestID else { return }
            router.openInviteRequestID = nil
            if let request = requestStore.requests.first(where: { $0.id == id }) {
                approving = request
            }
        }
        // The note from a tapped notification goes away on its own.
        .task(id: AdminNoticeRouter.shared.customersNotice) {
            guard AdminNoticeRouter.shared.customersNotice != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            withAnimation { AdminNoticeRouter.shared.customersNotice = nil }
        }
        .confirmationDialog(
            "Dismiss the request from \(dismissCandidate?.name ?? "this person")?",
            isPresented: Binding(get: { dismissCandidate != nil }, set: { if !$0 { dismissCandidate = nil } }),
            titleVisibility: .visible
        ) {
            Button("Dismiss request", role: .destructive) {
                if let request = dismissCandidate { Task { await dismissRequest(request) } }
            }
        } message: {
            Text("Nothing is sent to them.")
        }
        .sheet(item: $form) { mode in
            ClientFormView(mode: mode) { saved in
                form = nil
                opened = saved
            }
        }
        .navigationDestination(item: $opened) { company in
            CustomerDetailView(company: company)
        }
    }

    private func list(all: [Company]) -> some View {
        let results = store.matching(search)
        return List {
            if let notice = AdminNoticeRouter.shared.customersNotice {
                Section {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Brand.danger)
                        .onTapGesture { AdminNoticeRouter.shared.customersNotice = nil }
                }
                .brandRow()
            }

            if !requestStore.requests.isEmpty {
                Section {
                    ForEach(requestStore.requests) { request in
                        InviteRequestRow(request: request) {
                            approving = request
                        } onDismiss: {
                            dismissCandidate = request
                        }
                    }
                } header: {
                    Text("Invite requests")
                }
                .brandRow()
            }

            Section {
                NavigationLink {
                    AdminInvitesView()
                } label: {
                    Label("Invites", systemImage: "envelope.open")
                }
                Toggle(isOn: $showArchived) {
                    Label("Show archived", systemImage: "archivebox")
                }
            }
            .brandRow()

            if all.isEmpty && !store.hasLoaded {
                Section {
                    if let error = store.refreshError, !store.isRefreshing {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error).foregroundStyle(Brand.danger)
                            Button("Try again") { Task { await store.refresh() } }
                        }
                    } else {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading customers…").foregroundStyle(Brand.secondaryText)
                        }
                    }
                }
                .brandRow()
            } else if all.isEmpty {
                Section {
                    NoClientsView { form = .add(prefillName: search.trimmed) }
                }
                .brandRow()
            } else {
                Section {
                    AddNewClientRow { form = .add(prefillName: search.trimmed) }
                }

                Section {
                    ForEach(results) { company in
                        NavigationLink(value: CompanyRoute(company: company)) {
                            ClientRow(company: company, showsActivity: true)
                        }
                    }
                    if results.isEmpty {
                        Text("No clients match “\(search.trimmed)”.")
                            .foregroundStyle(Brand.secondaryText)
                    }
                } header: {
                    Text(all.count == 1 ? "1 client" : "\(all.count) clients")
                } footer: {
                    if let error = store.refreshError {
                        Text("Showing your saved list. \(error)")
                    }
                }
                .brandRow()
            }

            if showArchived {
                archivedSection
            }
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
    }

    private var archivedSection: some View {
        Section {
            let archived = archivedResults
            if loadingArchived && archived.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else if let archivedError, archived.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(archivedError).foregroundStyle(Brand.danger)
                    Button("Try again") { Task { await loadArchived() } }
                }
            } else if archived.isEmpty {
                Text("No archived clients.")
                    .foregroundStyle(Brand.secondaryText)
            }
            ForEach(archived) { company in
                HStack(spacing: 12) {
                    ClientRow(company: company)
                    Button {
                        Task { await restore(company) }
                    } label: {
                        if restoring.contains(company.id) {
                            ProgressView()
                        } else {
                            Text("Restore")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Brand.lime)
                    .foregroundStyle(Brand.navy)
                    .disabled(restoring.contains(company.id))
                }
            }
        } header: {
            Text("Archived")
        } footer: {
            Text("Archived clients are hidden from your pickers. Restore puts them back.")
        }
        .brandRow()
    }

    private func loadArchived() async {
        loadingArchived = true
        defer { loadingArchived = false }
        do {
            _ = try await store.loadArchived()
            archivedError = nil
        } catch {
            if let message = userMessage(for: error) { archivedError = message }
        }
    }

    private func dismissRequest(_ request: InviteRequest) async {
        do {
            try await session.api.dismissInviteRequest(id: request.id)
            requestStore.remove(id: request.id)
        } catch let error as APIError where error.isOffline {
            errorMessage = "You need signal to dismiss a request."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func restore(_ company: Company) async {
        restoring.insert(company.id)
        defer { restoring.remove(company.id) }
        do {
            _ = try await store.update(id: company.id, ["archived": false])
        } catch let error as APIError where error.isOffline {
            errorMessage = "You need signal to restore a client."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

// MARK: - Customer detail (admin)

struct CustomerDetailView: View {
    let company: Company
    /// Opened from a tapped team notification: scroll to People once loaded.
    var scrollToPeople = false

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var current: Company?
    @State private var confirmArchive = false
    @State private var archiving = false
    @State private var inviting = false
    @State private var name = ""
    @State private var phone = ""
    @State private var address = AddressValue()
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
    /// Invite links for this customer not used yet.
    @State private var invites: [CompanyPendingInvite]?
    @State private var cancelCandidate: CompanyPendingInvite?
    @State private var resetLinkItem: ResetLinkItem?
    @State private var didScrollToPeople = false

    var body: some View {
        ScrollViewReader { proxy in
            content
                .task(id: users == nil) {
                    // Opened from a team notification: show People once the list has loaded.
                    guard scrollToPeople, !didScrollToPeople, let users else { return }
                    didScrollToPeople = true
                    try? await Task.sleep(for: .milliseconds(300))
                    withAnimation {
                        proxy.scrollTo(hasNoLogins ? "people-empty" : (users.first?.id ?? "people-empty"), anchor: .top)
                    }
                }
        }
    }

    private var content: some View {
        List {
            Section("Customer") {
                TextField("Name", text: $name)
                TextField("Phone", text: $phone)
                    .keyboardType(.phonePad)
                AddressField(title: "Address", value: $address)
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
                if hasNoLogins {
                    Text("No portal logins yet.")
                        .foregroundStyle(Brand.secondaryText)
                        .id("people-empty")
                    Button {
                        Task { await invite() }
                    } label: {
                        HStack {
                            Label("Invite to the portal", systemImage: "envelope.badge")
                            if inviting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(inviting)
                }
                if let users {
                    ForEach(users) { user in
                        AdminPersonRow(user: user)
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

            if let invites, !invites.isEmpty {
                Section {
                    ForEach(invites) { invite in
                        CompanyPendingInviteRow(invite: invite)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("Cancel", role: .destructive) { cancelCandidate = invite }
                                if let link = invite.link {
                                    Button("Share") { share = ShareItem(TeamView.inviteMessage(link)) }
                                        .tint(Brand.limeDark)
                                    Button("Copy link") { UIPasteboard.general.string = link }
                                        .tint(Brand.steel)
                                }
                            }
                            .contextMenu {
                                if let link = invite.link {
                                    Button("Copy link", systemImage: "doc.on.doc") { UIPasteboard.general.string = link }
                                    Button("Share", systemImage: "square.and.arrow.up") {
                                        share = ShareItem(TeamView.inviteMessage(link))
                                    }
                                }
                                Button("Cancel invite", systemImage: "xmark.circle", role: .destructive) {
                                    cancelCandidate = invite
                                }
                            }
                    }
                } header: {
                    Text("Invites not used yet")
                } footer: {
                    Text("Swipe left on an invite to copy or share its link, or cancel it.")
                }
                .brandRow()
            }

            if let sectionError {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(sectionError).foregroundStyle(Brand.danger)
                        Button("Try again") { Task { await loadRelated() } }
                    }
                }
                .brandRow()
            }

            Section {
                if current?.isArchived == true {
                    Button {
                        Task { await setArchived(false) }
                    } label: {
                        HStack {
                            Text("Restore client")
                            if archiving { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(archiving)
                } else {
                    Button(role: .destructive) {
                        confirmArchive = true
                    } label: {
                        HStack {
                            Text("Archive client")
                            if archiving { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(archiving)
                }
            } footer: {
                Text(current?.isArchived == true
                     ? "This client is archived and hidden from your pickers."
                     : "They'll be hidden from your pickers. Nothing is deleted.")
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle(current?.name ?? company.name ?? "Customer")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .task {
            if current == nil { fill(session.clients.client(id: company.id) ?? company) }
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
        .confirmationDialog("Archive this client?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive client", role: .destructive) { Task { await setArchived(true) } }
        } message: {
            Text("They'll be hidden from your pickers. Nothing is deleted.")
        }
        .confirmationDialog(
            "Cancel this invite?",
            isPresented: Binding(get: { cancelCandidate != nil }, set: { if !$0 { cancelCandidate = nil } }),
            titleVisibility: .visible,
            presenting: cancelCandidate
        ) { invite in
            Button("Cancel invite", role: .destructive) { Task { await cancelInvite(invite) } }
            Button("Keep it", role: .cancel) {}
        } message: { invite in
            Text("The link for \(invite.note?.nilIfBlank ?? "this invite") will stop working.")
        }
        .sheet(item: $resetLinkItem) { item in
            ResetLinkSheet(name: item.name, link: item.link)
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
        address = AddressValue(text: c.address ?? "")
        billing = c.billing ?? "per_delivery"
        billingEmail = c.billingEmail ?? ""
        billingAttn = c.billingAttn ?? ""
        termsDays = c.termsDays ?? 10
    }

    private func loadRelated() async {
        do {
            async let deliveriesRequest = session.api.deliveries(status: "all", companyId: company.id, limit: 50)
            async let peopleRequest = session.api.adminCompanyPeople(companyId: company.id)
            deliveries = try await deliveriesRequest
            let people = try await peopleRequest
            users = people.users ?? []
            invites = people.invites ?? []
            sectionError = nil
        } catch {
            if let message = userMessage(for: error) { sectionError = message }
        }
    }

    /// No portal logins: nobody active in the loaded people list (removed or deleted people don't count),
    /// or `user_count` if the list couldn't load.
    private var hasNoLogins: Bool {
        if let users { return !users.contains(where: \.isActive) }
        return sectionError == nil ? false : (current?.userCount ?? 0) == 0
    }

    /// POST /admin/invites for this client (so the person joins it rather than making a new company),
    /// then share the link.
    private func invite() async {
        inviting = true
        defer { inviting = false }
        do {
            let note = (current?.name ?? company.name ?? "").trimmed
            let created = try await session.api.createAdminInvite(note: note, companyId: company.id)
            share = ShareItem(TeamView.inviteMessage(created.link))
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func setArchived(_ archived: Bool) async {
        archiving = true
        defer { archiving = false }
        do {
            let updated = try await session.clients.update(id: company.id, ["archived": archived])
            current = updated
            if archived { dismiss() }
        } catch let error as APIError where error.isOffline {
            errorMessage = archived ? "You need signal to archive a client." : "You need signal to restore a client."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let updated = try await session.clients.update(id: company.id, [
                "name": name.trimmed,
                "phone": phone.trimmed,
                "address": address.text.trimmed,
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
            resetLinkItem = ResetLinkItem(name: user.name?.nilIfBlank ?? "them", link: link)
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func reloadPeople() async throws {
        let people = try await session.api.adminCompanyPeople(companyId: company.id)
        users = people.users ?? []
        invites = people.invites ?? []
    }

    private func cancelInvite(_ invite: CompanyPendingInvite) async {
        do {
            try await session.api.deleteAdminInvite(code: invite.code)
            invites?.removeAll { $0.code == invite.code }
        } catch let error as APIError where error.isOffline {
            errorMessage = "You need signal to cancel an invite."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func remove(_ user: CompanyUser) async {
        do {
            try await session.api.adminRemoveUser(id: user.id)
            try await reloadPeople()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func restore(_ user: CompanyUser) async {
        do {
            try await session.api.adminRestoreUser(id: user.id)
            try await reloadPeople()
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
#endif
