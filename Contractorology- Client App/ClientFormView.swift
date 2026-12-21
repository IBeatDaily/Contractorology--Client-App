#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI

// MARK: - Add or edit a client

/// Adds a client (POST /admin/companies) or edits one (PATCH /admin/companies/{id}).
///
/// `onSaved` gets the saved client. When adding, it can also get an existing client the admin picked
/// from the "already have this client" sheet. The cache is updated before `onSaved` is called.
struct ClientFormView: View {
    enum Mode: Identifiable {
        /// A new client, with the name prefilled from the picker's search text.
        case add(prefillName: String)
        case edit(Company)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let company): company.id
            }
        }
    }

    let mode: Mode
    let onSaved: (Company) -> Void

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var contact = ""
    @State private var phone = ""
    @State private var email = ""
    @State private var address = AddressValue()
    @State private var billing = "per_delivery"
    @State private var termsDays = 10
    /// New per delivery clients start on.
    @State private var payOnline = true
    @State private var filled = false

    @State private var saving = false
    @State private var errorMessage: String?
    @State private var offlineNotice: String?
    @State private var duplicates: DuplicateMatches?
    @State private var confirmArchive = false

    private var isAdd: Bool {
        if case .add = mode { return true }
        return false
    }

    private var editing: Company? {
        if case .edit(let company) = mode { return company }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let offlineNotice {
                    Section {
                        Label(offlineNotice, systemImage: "wifi.slash")
                            .foregroundStyle(Brand.danger)
                    }
                    .brandRow()
                }

                Section {
                    TextField("Company or customer name (required)", text: $name)
                        .textContentType(.organizationName)
                    TextField("Contact person", text: $contact)
                        .textContentType(.name)
                    TextField("Phone", text: $phone)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                    TextField("Email for invoices", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    AddressField(title: "Address", value: $address)
                }
                .brandRow()

                Section("Billing") {
                    Picker("Billing", selection: billingSelection) {
                        Text("Per delivery").tag("per_delivery")
                        Text("Day rate").tag("day_rate")
                    }
                    .pickerStyle(.segmented)
                    Stepper("Payment terms: \(termsDays) days", value: $termsDays, in: 0...120)
                    Toggle("Show pay link on their invoices", isOn: $payOnline)
                }
                .brandRow()

                Section {
                    Button {
                        Task { await save() }
                    } label: {
                        HStack {
                            if saving { ProgressView().tint(Brand.navy) }
                            Text(isAdd ? "Add client" : "Save changes")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(name.trimmed.isEmpty || saving)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                if let editing, !editing.isArchived {
                    Section {
                        Button("Archive client", role: .destructive) { confirmArchive = true }
                            .disabled(saving)
                    } footer: {
                        Text("They'll be hidden from your pickers. Nothing is deleted.")
                    }
                    .brandRow()
                }
            }
            .brandListBackground()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(isAdd ? "New client" : "Edit client")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                // Also in the bar, so it's reachable while the keyboard covers the big button.
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button(isAdd ? "Add" : "Save") { Task { await save() } }
                            .disabled(name.trimmed.isEmpty)
                    }
                }
            }
            .errorAlert($errorMessage)
            .confirmationDialog("Archive this client?", isPresented: $confirmArchive, titleVisibility: .visible) {
                Button("Archive client", role: .destructive) { Task { await archive() } }
            } message: {
                Text("They'll be hidden from your pickers. Nothing is deleted.")
            }
            .sheet(item: $duplicates) { found in
                DuplicateClientsSheet(matches: found.matches) { match in
                    duplicates = nil
                    session.clients.upsert(match)
                    onSaved(match)
                } onAddAnyway: {
                    duplicates = nil
                    Task { await save(allowDuplicate: true) }
                }
            }
        }
        .onAppear(perform: fill)
    }

    private func fill() {
        guard !filled else { return }
        filled = true
        switch mode {
        case .add(let prefillName):
            name = prefillName
        case .edit(let c):
            name = c.name ?? ""
            contact = c.billingAttn ?? ""
            phone = c.phone ?? ""
            email = c.billingEmail ?? ""
            address = AddressValue(text: c.address ?? "")
            billing = c.billing ?? "per_delivery"
            termsDays = c.termsDays ?? 10
            payOnline = c.isPayOnline
        }
    }

    /// Switching to day rate turns the pay link off (it can be turned back on). Done here rather than in
    /// onChange so filling in a saved day rate client never touches its setting.
    private var billingSelection: Binding<String> {
        Binding {
            billing
        } set: { newValue in
            if newValue == "day_rate", billing != "day_rate" { payOnline = false }
            billing = newValue
        }
    }

    private func requestBody(allowDuplicate: Bool) -> JSONBody {
        var body: JSONBody = [
            "name": name.trimmed,
            "billing_attn": contact.trimmed,
            "phone": phone.trimmed,
            "billing_email": email.trimmed,
            "address": address.text.trimmed,
            "billing": billing,
            "terms_days": termsDays,
        ]
        // Only when it changed (or for a new client), so saving other fields never resets it.
        if editing.map({ $0.isPayOnline != payOnline }) ?? true { body["pay_online"] = payOnline }
        if allowDuplicate { body["allow_duplicate"] = true }
        return body
    }

    private func save(allowDuplicate: Bool = false) async {
        guard !name.trimmed.isEmpty else { return }
        saving = true
        defer { saving = false }
        offlineNotice = nil
        do {
            let saved: Company
            if let editing {
                saved = try await session.clients.update(id: editing.id, requestBody(allowDuplicate: false))
            } else {
                saved = try await session.clients.create(requestBody(allowDuplicate: allowDuplicate))
            }
            onSaved(saved)
        } catch APIError.duplicate(_, let matches) {
            duplicates = DuplicateMatches(matches: matches)
        } catch let error as APIError where error.isOffline {
            // Never add clients offline: it would skip the server's duplicate check. Keep what was typed.
            offlineNotice = isAdd ? "You need signal to add a new client" : "You need signal to save changes"
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func archive() async {
        guard let editing else { return }
        saving = true
        defer { saving = false }
        offlineNotice = nil
        do {
            let saved = try await session.clients.update(id: editing.id, ["archived": true])
            onSaved(saved)
        } catch let error as APIError where error.isOffline {
            offlineNotice = "You need signal to archive a client"
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

// MARK: - "Already have this client" sheet

struct DuplicateMatches: Identifiable {
    let id = UUID()
    let matches: [Company]
}

/// Shown when POST /admin/companies answers 409 duplicate: pick an existing client or add anyway.
struct DuplicateClientsSheet: View {
    let matches: [Company]
    var addAnywayTitle = "Add anyway"
    let onUse: (Company) -> Void
    let onAddAnyway: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Looks like you already have this client")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Brand.ink)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 0, trailing: 4))
                }

                ForEach(matches) { match in
                    Section {
                        ClientRow(company: match)
                        Button("Use this client") { onUse(match) }
                            .font(.headline)
                            .foregroundStyle(Brand.limeText)
                    }
                    .brandRow()
                }

                Section {
                    Button(addAnywayTitle, action: onAddAnyway)
                } footer: {
                    Text("Adds a separate client.")
                }
                .brandRow()
            }
            .listStyle(.insetGrouped)
            .brandListBackground()
            .navigationTitle("Already a client?")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif
