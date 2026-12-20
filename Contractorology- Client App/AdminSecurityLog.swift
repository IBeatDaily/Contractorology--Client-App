#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI

/// More > Security log: logins, failed and blocked tries, password and device changes
/// (GET /admin/security-log). Newest first, with search, an Only problems filter and Show older.
struct SecurityLogView: View {
    @Environment(AppSession.self) private var session

    /// What the list is filtered by. Changing it reloads from the newest entry.
    private struct Filter: Equatable {
        var search: String
        var problemsOnly: Bool
    }

    @State private var search = ""
    @State private var problemsOnly = false
    @State private var entries: [SecurityLogEntry] = []
    @State private var failedLast24h: Int?
    @State private var hasMore = false
    @State private var loaded = false
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var loadingOlder = false

    private var filter: Filter {
        Filter(search: search.trimmed, problemsOnly: problemsOnly)
    }

    var body: some View {
        Group {
            if loaded {
                list
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await reload(filter) } }
            } else {
                LoadingStateView(text: "Loading security log…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Security log")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .searchable(text: $search, prompt: "Email, IP, place or detail")
        .task(id: filter) {
            // Wait for typing to pause before searching; a newer filter cancels this one.
            if loaded {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
            await reload(filter)
        }
        .refreshable { await reload(filter) }
        .errorAlert($errorMessage)
    }

    private var list: some View {
        List {
            Section {
                HStack {
                    Label("Failed tries in the last 24 hours", systemImage: "exclamationmark.shield")
                        .foregroundStyle((failedLast24h ?? 0) > 0 ? Brand.danger : Brand.ink)
                    Spacer()
                    Text(failedLast24h.map(String.init) ?? "—")
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle((failedLast24h ?? 0) > 0 ? Brand.danger : Brand.ink)
                }
                .accessibilityElement(children: .combine)
                Toggle("Only problems", isOn: $problemsOnly)
                    .accessibilityIdentifier("securityLogProblemsToggle")
            } footer: {
                Text("Only problems shows failed and blocked tries.")
            }
            .brandRow()

            Section {
                if entries.isEmpty {
                    Text(filter.search.isEmpty && !filter.problemsOnly ? "Nothing in the log yet." : "Nothing matches.")
                        .foregroundStyle(Brand.secondaryText)
                        .listRowBackground(Brand.card)
                }
                ForEach(entries) { entry in
                    SecurityLogRow(entry: entry)
                        .listRowBackground(entry.isProblem ? Brand.danger.opacity(0.14) : Brand.card)
                }
                if hasMore {
                    Button {
                        Task { await loadOlder() }
                    } label: {
                        HStack {
                            Text("Show older")
                            if loadingOlder { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(loadingOlder)
                    .listRowBackground(Brand.card)
                    .accessibilityIdentifier("securityLogShowOlder")
                }
            }
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
    }

    /// Loads the newest page for `filter`, replacing what's shown.
    private func reload(_ filter: Filter) async {
        do {
            let page = try await session.api.securityLog(
                search: filter.search.nilIfBlank, problemsOnly: filter.problemsOnly, before: nil)
            // The filter changed while this was loading: its own load will show.
            guard filter == self.filter else { return }
            entries = page.entries ?? []
            failedLast24h = page.failedLast24h
            hasMore = page.more?.value ?? false
            loaded = true
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if loaded { errorMessage = message } else { loadError = message }
        }
    }

    /// Show older: the next page after the last entry shown (`before=<last id>`).
    private func loadOlder() async {
        guard let last = entries.last, !loadingOlder else { return }
        let filter = self.filter
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let page = try await session.api.securityLog(
                search: filter.search.nilIfBlank, problemsOnly: filter.problemsOnly, before: last.id)
            guard filter == self.filter else { return }
            let known = Set(entries.map(\.id))
            entries.append(contentsOf: (page.entries ?? []).filter { !known.contains($0.id) })
            if let count = page.failedLast24h { failedLast24h = count }
            hasMore = page.more?.value ?? false
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

/// One log entry: time, what happened, the detail, who, and where from.
private struct SecurityLogRow: View {
    let entry: SecurityLogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if entry.isProblem {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Brand.danger)
                        .accessibilityHidden(true)
                }
                Text(SecurityLogLabels.label(for: entry.action))
                    .font(.headline)
                    .foregroundStyle(entry.isProblem ? Brand.danger : Brand.ink)
                Spacer(minLength: 8)
                Text(Fmt.dateTime(entry.createdAt) ?? entry.createdAt ?? "")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
            if let detail = entry.detail?.nilIfBlank {
                Text(detail)
                    .font(.subheadline)
            }
            let who = [entry.email?.nilIfBlank, entry.companyName?.nilIfBlank].compactMap { $0 }
            if !who.isEmpty {
                Text(who.joined(separator: " • "))
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            let from = [entry.place?.nilIfBlank, entry.ip?.nilIfBlank, entry.device?.nilIfBlank].compactMap { $0 }
            if !from.isEmpty {
                Text(from.joined(separator: " • "))
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Friendly names for the log's actions. Anything new shows as its own words ("some_action" → "Some action").
enum SecurityLogLabels {
    static func label(for action: String?) -> String {
        guard let action, !action.isEmpty else { return "Unknown" }
        if let known = labels[action] { return known }
        let words = action.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private static let labels: [String: String] = [
        "login": "Logged in",
        "login_failed": "Login failed",
        "login_blocked": "Login blocked",
        "logout": "Logged out",
        "logout_others": "Logged out other devices",
        "password_changed": "Password changed",
        "password_change_failed": "Password change failed",
        "password_reset": "Password reset",
        "password_reset_failed": "Password reset failed",
        "reset_requested": "Password reset requested",
        "reset_link_made": "Reset link made",
        "account_deleted": "Account deleted",
        "two_step_on": "Two step login turned on",
        "two_step_off": "Two step login turned off",
        "backup_codes_new": "New backup codes made",
        "signup": "Signed up",
        "invite_made": "Invite made",
        "user_removed": "Person removed",
        "user_restored": "Person restored",
        "device_approval_sent": "Device approval requested",
        "device_approved": "Device approved",
        "device_denied": "Device denied",
        "device_removed": "Approved device removed",
        "card_charged": "Card charged",
        "backup_downloaded": "Backup downloaded",
        "export_downloaded": "Export downloaded",
    ]
}
#endif
