#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// A customer's People and their invite links not used yet (GET /admin/companies/{id}/users), and opening
// the right screen when a "team" or "invite_request" push is tapped.

import SwiftUI
import UIKit

/// Where a tapped team or invite request notification sends the Customers screens.
@Observable
final class AdminNoticeRouter {
    static let shared = AdminNoticeRouter()

    /// A short note at the top of the Customers list (a customer or request that couldn't be opened).
    var customersNotice: String?
    /// The invite request whose approve sheet the Customers list should open.
    var openInviteRequestID: String?

    func clear() {
        customersNotice = nil
        openInviteRequestID = nil
    }
}

// MARK: - People rows

/// One person on a customer's screen: name, email, phone, Owner or Staff, Removed, joined (and who
/// invited them), and last login.
struct AdminPersonRow: View {
    let user: CompanyUser

    private var roleText: String {
        switch UserRole(rawValue: user.role ?? "") ?? .unknown {
        case .customerAdmin: "Owner"
        case .customer: "Staff"
        case .admin: "Admin"
        case .unknown: user.role?.nilIfBlank ?? "—"
        }
    }

    private var joinedText: String? {
        guard let joined = Fmt.date(user.createdAt) else { return nil }
        if let by = user.invitedByName?.nilIfBlank { return "Joined \(joined), invited by \(by)" }
        return "Joined \(joined)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(user.name?.nilIfBlank ?? "—")
                    .font(.headline)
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
                Text(roleText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.secondaryText)
            }
            if !user.isDeleted {
                if let email = user.email?.nilIfBlank {
                    Text(email)
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
                if let phone = user.phone?.nilIfBlank {
                    Text(phone)
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            if let joinedText {
                Text(joinedText)
                    .font(.caption)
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

/// One invite link not used yet: the note, Owner or Staff, who made it and when it expires.
struct CompanyPendingInviteRow: View {
    let invite: CompanyPendingInvite

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(invite.note?.nilIfBlank ?? "Invite \(invite.code)")
                    .font(.headline)
                Spacer()
                Text(invite.role == UserRole.customerAdmin.rawValue ? "Owner" : "Staff")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.secondaryText)
            }
            if let by = invite.createdByName?.nilIfBlank {
                Text("Made by \(by)")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            Text(Fmt.dateTime(invite.expiresAt).map { "Expires \($0)" } ?? "No expiry date")
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Reset link

/// POST /admin/users/{id}/reset-link result: the link, with Copy and Share.
struct ResetLinkSheet: View {
    let name: String
    let link: ResetLink

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var message: String {
        "Here's a link to set your Contractorology password (good for \(link.hours ?? 24) hours): \(link.link)"
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("A one time link for \(name) to set a new password. It works for \(link.hours ?? 24) hours.")
                    .foregroundStyle(Brand.secondaryText)
                Text(link.link)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Brand.card, in: RoundedRectangle(cornerRadius: 12))
                Button {
                    UIPasteboard.general.string = link.link
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(PrimaryButtonStyle())
                ShareLink(item: message) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(LimeButtonStyle())
                Spacer(minLength: 0)
            }
            .padding(20)
            .background(Brand.background)
            .navigationTitle("Reset link")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// A reset link ready to show.
struct ResetLinkItem: Identifiable {
    let id = UUID()
    let name: String
    let link: ResetLink
}
#endif
