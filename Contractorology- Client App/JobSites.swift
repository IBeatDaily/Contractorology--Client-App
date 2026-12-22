// Both apps. Saved job sites (API.md "Saved job sites"): one list per customer, shared by their whole
// team. Pick one for the drop off on New Delivery, save the current drop off, and edit or delete them.
// The admin always names the customer with `company_id`.

import SwiftUI

// MARK: - API

nonisolated struct JobSitesResponse: Decodable, Sendable {
    let sites: [JobSite]?
}

nonisolated struct JobSiteResponse: Decodable, Sendable {
    let site: JobSite?
    let updated: Bool?
}

/// Body for `POST /sites` and `PATCH /sites/{id}`. `company_id` is the admin's choice of customer.
nonisolated struct JobSiteBody: Encodable, Sendable {
    var name: String
    var address: String
    var lat: Double?
    var lng: Double?
    var contact: String
    var phone: String
    var notes: String
    var companyId: String?
}

enum JobSitesAPI {
    static func list(companyID: String?) async throws -> [JobSite] {
        let query = companyID.map { [URLQueryItem(name: "company_id", value: $0)] } ?? []
        let response: JobSitesResponse = try await APIClient.shared.send(.get, "/sites", query: query)
        return (response.sites ?? []).sorted {
            ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
        }
    }

    /// The same name and address again updates the saved one (`updated` is true then).
    static func save(_ body: JobSiteBody) async throws -> (site: JobSite?, updated: Bool) {
        let response: JobSiteResponse = try await APIClient.shared.send(.post, "/sites", body: body)
        return (response.site, response.updated ?? false)
    }

    static func update(id: String, _ body: JobSiteBody) async throws {
        let _: JobSiteResponse = try await APIClient.shared.send(.patch, "/sites/\(id)", body: body)
    }

    static func delete(id: String) async throws {
        _ = try await APIClient.shared.data("DELETE", "/sites/\(id)")
    }
}

// MARK: - List

/// The customer's saved job sites. With `onPick`, tapping one picks it for the drop off. Swipe to edit
/// or delete.
struct JobSitesSheet: View {
    /// Admin: the customer whose sites these are. Nil in the customer app.
    let companyID: String?
    var onPick: ((JobSite) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var sites: [JobSite] = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var search = ""
    @State private var editing: JobSite?
    @State private var toDelete: JobSite?
    @State private var errorMessage: String?

    private var shown: [JobSite] {
        let text = search.trimmed
        guard !text.isEmpty else { return sites }
        return sites.filter {
            [$0.name, $0.address, $0.contact].contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !loaded, let loadError {
                    ErrorStateView(message: loadError) { Task { await load() } }
                } else if !loaded {
                    LoadingStateView(text: "Loading job sites…")
                } else if sites.isEmpty {
                    ContentUnavailableView(
                        "No saved job sites",
                        systemImage: "mappin.slash",
                        description: Text("Fill in a drop off on New Delivery and tap Save this job site.")
                    )
                } else {
                    List {
                        ForEach(shown) { site in
                            Button {
                                if let onPick {
                                    onPick(site)
                                    dismiss()
                                } else {
                                    editing = site
                                }
                            } label: {
                                JobSiteRow(site: site)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    toDelete = site
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    editing = site
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(Brand.steel)
                            }
                            .contextMenu {
                                Button { editing = site } label: { Label("Edit", systemImage: "pencil") }
                                Button(role: .destructive) { toDelete = site } label: { Label("Delete", systemImage: "trash") }
                            }
                        }
                    }
                    .searchable(text: $search, prompt: "Search job sites")
                    .refreshable { await load() }
                }
            }
            .navigationTitle(onPick == nil ? "Job sites" : "Pick a job site")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await load() }
            .sheet(item: $editing) { site in
                JobSiteEditView(site: site, companyID: companyID) {
                    Task { await load() }
                }
            }
            .confirmationDialog(
                "Delete \(toDelete?.name ?? "this job site")?",
                isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                titleVisibility: .visible,
                presenting: toDelete
            ) { site in
                Button("Delete Job Site", role: .destructive) {
                    Task {
                        do {
                            try await JobSitesAPI.delete(id: site.id)
                            sites.removeAll { $0.id == site.id }
                        } catch {
                            errorMessage = userMessage(for: error)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It's removed for everyone on the team.")
            }
            .errorAlert($errorMessage)
        }
    }

    private func load() async {
        do {
            sites = try await JobSitesAPI.list(companyID: companyID)
            loaded = true
            loadError = nil
        } catch {
            if let message = userMessage(for: error) {
                if loaded { errorMessage = message } else { loadError = message }
            }
        }
    }
}

struct JobSiteRow: View {
    let site: JobSite

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(site.name?.nilIfBlank ?? site.address?.nilIfBlank ?? "Job site")
                .font(.headline)
                .foregroundStyle(Brand.ink)
            if let address = site.address?.nilIfBlank, address != site.name {
                Text(address)
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            let who = [site.contact?.nilIfBlank, site.phone?.nilIfBlank].compactMap { $0 }
            if !who.isEmpty {
                Text(who.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - Edit

struct JobSiteEditView: View {
    let site: JobSite
    let companyID: String?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var address: AddressValue
    @State private var contact: String
    @State private var phone: String
    @State private var notes: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(site: JobSite, companyID: String?, onSaved: @escaping () -> Void) {
        self.site = site
        self.companyID = companyID
        self.onSaved = onSaved
        _name = State(initialValue: site.name ?? "")
        _address = State(initialValue: AddressValue(
            text: site.address ?? "", latitude: site.lat, longitude: site.lng,
            pickedText: site.lat != nil ? site.address : nil))
        _contact = State(initialValue: site.contact ?? "")
        _phone = State(initialValue: site.phone ?? "")
        _notes = State(initialValue: site.notes ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    AddressField(title: "Address", value: $address)
                    TextField("Contact", text: $contact)
                        .textContentType(.name)
                    TextField("Phone", text: $phone)
                        .keyboardType(.phonePad)
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
                }
            }
            .navigationTitle("Edit job site")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }
                            .fontWeight(.bold)
                            .disabled(address.text.trimmed.isEmpty)
                    }
                }
            }
            .errorAlert($errorMessage)
        }
    }

    private func save() {
        let body = JobSiteBody(
            name: name.trimmed.nilIfBlank ?? address.text.trimmed, address: address.text.trimmed,
            lat: address.latitude, lng: address.longitude,
            contact: contact.trimmed, phone: phone.trimmed, notes: notes.trimmed, companyId: companyID)
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await JobSitesAPI.update(id: site.id, body)
                onSaved()
                dismiss()
            } catch {
                errorMessage = userMessage(for: error)
            }
        }
    }
}
