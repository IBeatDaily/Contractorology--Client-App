#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI
import UIKit

// MARK: - Store

/// Admin only: new invite requests (GET /admin/invite-requests). Shared so the Customers tab
/// badge and the Customers list show the same count.
@Observable
final class InviteRequestStore {
    private(set) var requests: [InviteRequest] = []
    private(set) var loadError: String?

    @ObservationIgnored private let api: APIClient

    init(api: APIClient) {
        self.api = api
    }

    func refresh() async {
        do {
            requests = try await api.inviteRequests()
            loadError = nil
        } catch {
            if let message = userMessage(for: error) { loadError = message }
        }
    }

    /// Takes a handled (approved or dismissed) request off the list.
    func remove(id: String) {
        requests.removeAll { $0.id == id }
    }

    func clear() {
        requests = []
        loadError = nil
    }
}

// MARK: - Row

/// One request on the Customers tab, with Approve and Dismiss.
struct InviteRequestRow: View {
    let request: InviteRequest
    let onApprove: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.name?.nilIfBlank ?? "No name")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Brand.ink)
                Spacer(minLength: 8)
                if let when = Fmt.dateTime(request.createdAt) {
                    Text(when)
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            if let company = request.company?.nilIfBlank {
                Label(company, systemImage: "building.2")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            if let email = request.email?.nilIfBlank, let url = URL(string: "mailto:\(email)") {
                Link(destination: url) {
                    Label(email, systemImage: "envelope")
                }
                .font(.subheadline)
            }
            if let phone = request.phone?.nilIfBlank, let url = Contact.phoneURL(phone) {
                Link(destination: url) {
                    Label(phone, systemImage: "phone")
                }
                .font(.subheadline)
            }
            if let message = request.message?.nilIfBlank {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Brand.ink)
                    .padding(.top, 2)
            }
            if request.alreadyHasLogin {
                Label("This email already has a portal login", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Brand.danger)
            }
            HStack(spacing: 12) {
                Button(action: onApprove) {
                    Text("Approve")
                }
                .buttonStyle(LimeButtonStyle(compact: true))
                Button("Dismiss", role: .destructive, action: onDismiss)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            .padding(.top, 4)
        }
        // Several buttons and links in one row: each must tap on its own.
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }
}

// MARK: - Approve sheet

/// Approve a request: add them to a new client (from the request) or an existing one, then email the invite.
struct ApproveInviteRequestSheet: View {
    let request: InviteRequest

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    /// nil = make a new client from the request.
    @State private var existing: Company?
    @State private var working = false
    @State private var errorMessage: String?
    @State private var duplicates: DuplicateMatches?
    @State private var result: InviteApproval?
    @State private var copied = false
    @State private var confirmDismiss = false

    private var newClientName: String {
        request.company?.nilIfBlank ?? request.name?.nilIfBlank ?? "from this request"
    }

    var body: some View {
        NavigationStack {
            Group {
                if let result {
                    resultView(result)
                } else {
                    form
                }
            }
            .background(Brand.background)
            .navigationTitle(result == nil ? "Approve request" : "Approved")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "Cancel" : "Done") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
            .sheet(item: $duplicates) { found in
                DuplicateClientsSheet(matches: found.matches, addAnywayTitle: "Make a new client anyway") { match in
                    duplicates = nil
                    existing = match
                    Task { await approve(companyId: match.id) }
                } onAddAnyway: {
                    duplicates = nil
                    Task { await approve(companyId: nil, allowDuplicate: true) }
                }
            }
        }
        .interactiveDismissDisabled(working)
    }

    private var form: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.name?.nilIfBlank ?? "No name")
                        .font(.body.weight(.semibold))
                    if let email = request.email?.nilIfBlank {
                        Text(email)
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                }
                if request.alreadyHasLogin {
                    Label("This email already has a portal login", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Brand.danger)
                }
            }
            .brandRow()

            Section {
                Button {
                    existing = nil
                } label: {
                    HStack {
                        Text("New client: \(newClientName)")
                            .foregroundStyle(Brand.ink)
                        Spacer()
                        if existing == nil {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Brand.limeText)
                                .accessibilityLabel("Selected")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                ClientPickerField(selection: $existing, title: "Existing client")
            } header: {
                Text("Add to")
            } footer: {
                Text(existing == nil
                     ? "Makes a new client from the request and invites them as its owner."
                     : "They join \(existing?.name ?? "that client") and see its deliveries and invoices.")
            }
            .brandRow()

            Section {
                Button {
                    Task { await approve(companyId: existing?.id) }
                } label: {
                    HStack {
                        if working { ProgressView().tint(Brand.navy) }
                        Text("Approve and email invite")
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(working)

                Button("Dismiss request", role: .destructive) { confirmDismiss = true }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .disabled(working)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
        .brandListBackground()
        .confirmationDialog(
            "Dismiss the request from \(request.name?.nilIfBlank ?? "this person")?",
            isPresented: $confirmDismiss,
            titleVisibility: .visible
        ) {
            Button("Dismiss request", role: .destructive) { Task { await dismissRequest() } }
        } message: {
            Text("Nothing is sent to them.")
        }
    }

    private func dismissRequest() async {
        working = true
        defer { working = false }
        do {
            try await session.api.dismissInviteRequest(id: request.id)
            session.inviteRequests.remove(id: request.id)
            dismiss()
        } catch let error as APIError where error.isOffline {
            errorMessage = "You need signal to dismiss a request."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    @ViewBuilder
    private func resultView(_ result: InviteApproval) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: result.wasEmailed ? "envelope.badge.fill" : "link.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(Brand.lime)
                    .padding(.top, 32)
                    .accessibilityHidden(true)

                if result.wasEmailed {
                    Text("Invite emailed to \(request.email ?? "them")")
                        .font(.title3.weight(.bold))
                        .multilineTextAlignment(.center)
                } else {
                    Text("The invite wasn't emailed")
                        .font(.title3.weight(.bold))
                    Text("Copy or share the link to text it to them.")
                        .foregroundStyle(Brand.secondaryText)
                        .multilineTextAlignment(.center)
                    if let link = result.link {
                        Text(link)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .padding()
                            .frame(maxWidth: .infinity)
                            .background(Brand.card, in: RoundedRectangle(cornerRadius: 12))
                        VStack(spacing: 12) {
                            Button {
                                UIPasteboard.general.string = link
                                copied = true
                            } label: {
                                Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            ShareLink(item: TeamView.inviteMessage(link)) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(LimeButtonStyle())
                        }
                    }
                }

                if let name = result.company?.name {
                    Text("Client: \(name)")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(Brand.background)
    }

    private func approve(companyId: String?, allowDuplicate: Bool = false) async {
        working = true
        defer { working = false }
        do {
            let approval = try await session.api.approveInviteRequest(
                id: request.id, companyId: companyId, allowDuplicate: allowDuplicate)
            if let company = approval.company { session.clients.upsert(company) }
            session.inviteRequests.remove(id: request.id)
            result = approval
        } catch APIError.duplicate(_, let matches) {
            duplicates = DuplicateMatches(matches: matches)
        } catch let error as APIError where error.isOffline {
            errorMessage = "You need signal to approve a request."
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
#endif
