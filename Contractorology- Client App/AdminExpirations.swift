#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Expirations: licenses, insurance, registrations and anything else with an end date
// (`/admin/expirations`, see "Today, expirations and PO search" in API.md). The server sends the
// reminders. Adding, changing and deleting need a connection (nothing is queued in the Outbox).

import Observation
import SwiftUI

// MARK: - Models

/// One expiration. `state` is `ok`, `soon` or `expired`; `when_text` is "Expires in 30 days" and the like.
nonisolated struct Expiration: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String?
    /// `YYYY-MM-DD`
    var expiresOn: String?
    var remindDays: Int?
    var notes: String?
    var daysLeft: Int?
    var state: String?
    var whenText: String?
    var createdAt: String?
    var updatedAt: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The id may come as text or a number.
        if let text = try? c.decode(String.self, forKey: .id) {
            id = text
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        expiresOn = try? c.decodeIfPresent(String.self, forKey: .expiresOn)
        remindDays = try? c.decodeIfPresent(Int.self, forKey: .remindDays)
        notes = try? c.decodeIfPresent(String.self, forKey: .notes)
        daysLeft = try? c.decodeIfPresent(Int.self, forKey: .daysLeft)
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        whenText = try? c.decodeIfPresent(String.self, forKey: .whenText)
        createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    var displayName: String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled" : trimmed
    }
    var isExpired: Bool { state == "expired" }
    var isSoon: Bool { state == "soon" }
}

/// `GET /admin/expirations`: soonest first, plus suggested names.
nonisolated struct ExpirationList: Decodable, Sendable {
    var expirations: [Expiration]?
    var ideas: [String]?
}

nonisolated struct ExpirationEnvelope: Decodable, Sendable {
    let expiration: Expiration
}

extension APIClient {
    func expirations() async throws -> ExpirationList {
        try await send("GET", "/admin/expirations")
    }

    func createExpiration(_ body: JSONBody) async throws -> Expiration {
        try await send("POST", "/admin/expirations", body: body, as: ExpirationEnvelope.self).expiration
    }

    func updateExpiration(id: String, _ body: JSONBody) async throws -> Expiration {
        try await send("PATCH", "/admin/expirations/\(Self.pathID(id))", body: body, as: ExpirationEnvelope.self).expiration
    }

    func deleteExpiration(id: String) async throws {
        _ = try await data("DELETE", "/admin/expirations/\(Self.pathID(id))")
    }

    private static func pathID(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
    }
}

// MARK: - Store

/// The expirations list and suggested names, shared by the Expirations screen and the editor.
@Observable
final class ExpirationStore {
    static let shared = ExpirationStore()

    /// Shown whenever there's no connection: expirations are never saved for later.
    static let offlineText = "Expirations need a connection. Try again when you have signal."

    private(set) var expirations: [Expiration] = []
    /// Suggested names ("Commercial insurance", …).
    private(set) var ideas: [String] = []
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var loadError: String?

    private let api: APIClient

    init(api: APIClient = .shared) {
        self.api = api
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await api.expirations()
            expirations = list.expirations ?? []
            ideas = list.ideas ?? []
            hasLoaded = true
            loadError = nil
        } catch {
            guard let message = Self.message(for: error) else { return }
            loadError = message
        }
    }

    /// Adds (`existing` nil) or changes one. Returns an error message, or nil once saved.
    func save(_ body: JSONBody, existing: Expiration?) async -> String? {
        guard Connectivity.shared.isOnline else { return Self.offlineText }
        do {
            let saved: Expiration
            if let existing {
                saved = try await api.updateExpiration(id: existing.id, body)
            } else {
                saved = try await api.createExpiration(body)
            }
            expirations.removeAll { $0.id == saved.id }
            expirations.append(saved)
            expirations.sort { ($0.expiresOn ?? "9999") < ($1.expiresOn ?? "9999") }
            return nil
        } catch {
            return Self.message(for: error) ?? "That didn't save. Try again."
        }
    }

    /// Returns an error message, or nil once deleted.
    func delete(_ expiration: Expiration) async -> String? {
        guard Connectivity.shared.isOnline else { return Self.offlineText }
        do {
            try await api.deleteExpiration(id: expiration.id)
            expirations.removeAll { $0.id == expiration.id }
            return nil
        } catch let error as APIError where error.status == 404 {
            // Already gone.
            expirations.removeAll { $0.id == expiration.id }
            return nil
        } catch {
            return Self.message(for: error) ?? "That didn't delete. Try again."
        }
    }

    /// Logout.
    func clear() {
        expirations = []
        ideas = []
        hasLoaded = false
        loadError = nil
    }

    /// The offline text for a connection problem, else the server's message.
    static func message(for error: Error) -> String? {
        if (error as? APIError)?.isOffline == true { return offlineText }
        return userMessage(for: error)
    }
}

// MARK: - List

/// Every expiration, soonest first. Tap to change, swipe to delete, + to add.
struct ExpirationsView: View {
    @Environment(TodayModel.self) private var today

    @State private var editing: ExpirationEditor.Mode?
    @State private var toDelete: Expiration?
    @State private var errorMessage: String?

    private var store: ExpirationStore { .shared }
    private var isOnline: Bool { Connectivity.shared.isOnline }

    var body: some View {
        List {
            if !isOnline {
                OfflineExpirationsNote()
                    .brandRow()
            }
            ForEach(store.expirations) { expiration in
                Button {
                    editing = .edit(expiration)
                } label: {
                    ExpirationRow(expiration: expiration, showsChevron: true)
                }
                .brandRow()
                .swipeActions {
                    Button("Delete", role: .destructive) { askDelete(expiration) }
                }
                .contextMenu {
                    Button("Edit", systemImage: "pencil") { editing = .edit(expiration) }
                    Button("Delete", systemImage: "trash", role: .destructive) { askDelete(expiration) }
                }
                .accessibilityIdentifier("expirationRow")
            }
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .overlay { emptyState }
        .navigationTitle("Expirations")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editing = .add
                } label: {
                    Label("Add expiration", systemImage: "plus")
                }
                .disabled(!isOnline)
                .accessibilityIdentifier("addExpirationButton")
            }
        }
        .macCommands(new: { if isOnline { editing = .add } }, refresh: { Task { await store.load() } })
        .refreshable { await store.load() }
        .task { await store.load() }
        .sheet(item: $editing) { mode in
            ExpirationEditor(mode: mode) { today.refreshSoon() }
        }
        .confirmationDialog(
            "Delete \(toDelete?.displayName ?? "this expiration")?",
            isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
            titleVisibility: .visible,
            presenting: toDelete
        ) { expiration in
            Button("Delete", role: .destructive) {
                Task {
                    if let error = await store.delete(expiration) {
                        errorMessage = error
                    } else {
                        today.refreshSoon()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its reminders stop too.")
        }
        .errorAlert($errorMessage)
    }

    private func askDelete(_ expiration: Expiration) {
        if isOnline {
            toDelete = expiration
        } else {
            errorMessage = ExpirationStore.offlineText
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.expirations.isEmpty {
            if let error = store.loadError {
                ErrorStateView(message: error) { Task { await store.load() } }
            } else if !store.hasLoaded {
                LoadingStateView(text: "Loading expirations…")
            } else {
                EmptyStateView(
                    title: "No expirations yet",
                    systemImage: "calendar.badge.clock",
                    message: "Add licenses, insurance and registrations to get reminders before they run out."
                )
            }
        }
    }
}

/// "Expirations need a connection…"
struct OfflineExpirationsNote: View {
    var body: some View {
        Label(ExpirationStore.offlineText, systemImage: "wifi.slash")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Brand.secondaryText)
            .accessibilityIdentifier("expirationsOfflineNote")
    }
}

/// Name, when it runs out (red when expired, orange when soon, always with an icon), and the date.
struct ExpirationRow: View {
    let expiration: Expiration
    var showsChevron = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(expiration.displayName)
                    .font(.headline)
                    .foregroundStyle(Brand.ink)
                    .lineLimit(2)
                if let when = expiration.whenText?.nilIfBlank {
                    Label(when, systemImage: symbol)
                        .font(.subheadline.weight(expiration.isExpired || expiration.isSoon ? .semibold : .regular))
                        .foregroundStyle(color)
                }
                if let date = Fmt.longDay(expiration.expiresOn) {
                    Text(expiration.isExpired ? "Expired \(date)" : "Expires \(date)")
                        .font(.footnote)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        if expiration.isExpired { return "xmark.octagon.fill" }
        if expiration.isSoon { return "exclamationmark.triangle.fill" }
        return "calendar"
    }

    private var color: Color {
        if expiration.isExpired { return Brand.danger }
        if expiration.isSoon { return Color(hex: 0xC26A00) }
        return Brand.secondaryText
    }
}

// MARK: - Add and edit

/// Add or change one expiration: name (with suggested names), date, how many days ahead to remind, notes.
/// Editing also has Delete. Needs a connection; without one it says so and Save stays off.
struct ExpirationEditor: View {
    enum Mode: Identifiable {
        case add
        case edit(Expiration)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let expiration): expiration.id
            }
        }

        var existing: Expiration? {
            if case .edit(let expiration) = self { return expiration }
            return nil
        }
    }

    let mode: Mode
    /// After a save or delete (refreshes Today).
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var date: Date
    /// A new expiration has no date until one is picked (an existing one keeps its own).
    @State private var datePicked: Bool
    /// The calendar for picking a new expiration's date is open.
    @State private var showsCalendar = false
    @State private var remindDays: Int
    @State private var notes: String
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var confirmDelete = false

    private var store: ExpirationStore { .shared }
    private var isOnline: Bool { Connectivity.shared.isOnline }

    /// Quick choices for the reminder, plus the saved value if it's something else.
    private static let remindChoices = [1, 3, 7, 14, 30, 45, 60, 90, 120, 180]

    init(mode: Mode, onChanged: @escaping () -> Void) {
        self.mode = mode
        self.onChanged = onChanged
        let existing = mode.existing
        _name = State(initialValue: existing?.name ?? "")
        _date = State(initialValue: Fmt.parseYMD(existing?.expiresOn) ?? Calendar.current.startOfDay(for: .now))
        _datePicked = State(initialValue: existing != nil)
        _remindDays = State(initialValue: min(max(existing?.remindDays ?? 30, 1), 180))
        _notes = State(initialValue: existing?.notes ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if !isOnline {
                    Section {
                        OfflineExpirationsNote()
                    }
                }

                Section {
                    TextField("Name, like Commercial insurance", text: $name)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("expirationNameField")
                    if !suggestions.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(suggestions, id: \.self) { idea in
                                    Button {
                                        name = idea
                                    } label: {
                                        Text(idea)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Brand.ink)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 36)
                                            .background(Color(.tertiarySystemFill), in: Capsule())
                                    }
                                    // Plain so each chip only fills in its own name, never the whole row's.
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    Text("Name")
                } footer: {
                    if !suggestions.isEmpty { Text("Tap a suggestion to use it.") }
                }

                Section {
                    if mode.existing != nil {
                        DatePicker("Expires on", selection: $date, displayedComponents: .date)
                    } else {
                        newDateRows
                    }
                    Picker("Remind me", selection: $remindDays) {
                        ForEach(remindOptions, id: \.self) { days in
                            Text(days == 1 ? "1 day before" : "\(days) days before").tag(days)
                        }
                    }
                } footer: {
                    Text("Reminders also go out 14, 7 and 1 days before, on the day, and weekly for four weeks after, by notification and email.")
                }

                Section("Notes") {
                    TextField("Policy number, who to call…", text: $notes, axis: .vertical)
                        .lineLimit(2...6)
                }

                if mode.existing != nil {
                    Section {
                        Button("Delete Expiration", role: .destructive) {
                            if isOnline { confirmDelete = true } else { errorMessage = ExpirationStore.offlineText }
                        }
                        .disabled(isWorking)
                    }
                }
            }
            .navigationTitle(mode.existing == nil ? "New expiration" : "Edit expiration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(name.trimmed.isEmpty || !datePicked || !isOnline)
                            .accessibilityIdentifier("saveExpirationButton")
                    }
                }
            }
            .interactiveDismissDisabled(isWorking)
            .task {
                if store.ideas.isEmpty, isOnline { await store.load() }
            }
            .confirmationDialog("Delete \(mode.existing?.displayName ?? "this expiration")?",
                                isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { Task { await delete() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Its reminders stop too.")
            }
            .errorAlert($errorMessage)
        }
    }

    /// Adding: "Pick the date it expires" until a date is picked. Tapping a day in the calendar, or
    /// "Use this date" (for the day already shown), picks it.
    @ViewBuilder
    private var newDateRows: some View {
        Button {
            withAnimation { showsCalendar.toggle() }
        } label: {
            LabeledContent {
                Text(datePicked ? date.formatted(date: .abbreviated, time: .omitted) : "Pick the date it expires")
                    .foregroundStyle(datePicked ? Brand.ink : Brand.secondaryText)
            } label: {
                Text("Expires on")
                    .foregroundStyle(Brand.ink)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("expirationDateButton")
        if showsCalendar {
            DatePicker("Expires on", selection: Binding(
                get: { date },
                set: { newDate in
                    date = newDate
                    datePicked = true
                }
            ), displayedComponents: .date)
            .datePickerStyle(.graphical)
            Button("Use \(date.formatted(date: .abbreviated, time: .omitted))") {
                datePicked = true
                withAnimation { showsCalendar = false }
            }
            .accessibilityIdentifier("useExpirationDateButton")
        }
    }

    /// Suggested names not already used by another expiration.
    private var suggestions: [String] {
        let used = Set(store.expirations.filter { $0.id != mode.existing?.id }.compactMap { $0.name?.lowercased() })
        return store.ideas.filter { !used.contains($0.lowercased()) && $0 != name }
    }

    private var remindOptions: [Int] {
        Self.remindChoices.contains(remindDays) ? Self.remindChoices : (Self.remindChoices + [remindDays]).sorted()
    }

    /// Adding sends everything; editing sends only what changed (a new date starts the warnings over).
    private var requestBody: JSONBody {
        let trimmedName = name.trimmed
        let trimmedNotes = notes.trimmed
        let ymd = Fmt.ymd(date)
        guard let existing = mode.existing else {
            var body: JSONBody = ["name": trimmedName, "expires_on": ymd, "remind_days": remindDays]
            if !trimmedNotes.isEmpty { body["notes"] = trimmedNotes }
            return body
        }
        var body: JSONBody = [:]
        if trimmedName != (existing.name ?? "") { body["name"] = trimmedName }
        if ymd != String((existing.expiresOn ?? "").prefix(10)) { body["expires_on"] = ymd }
        if remindDays != existing.remindDays { body["remind_days"] = remindDays }
        if trimmedNotes != (existing.notes ?? "").trimmed {
            body["notes"] = trimmedNotes.isEmpty ? NSNull() : trimmedNotes
        }
        return body
    }

    private func save() async {
        let body = requestBody
        if mode.existing != nil, body.isEmpty {
            dismiss()
            return
        }
        isWorking = true
        defer { isWorking = false }
        if let error = await store.save(body, existing: mode.existing) {
            errorMessage = error
            return
        }
        onChanged()
        dismiss()
    }

    private func delete() async {
        guard let existing = mode.existing else { return }
        isWorking = true
        defer { isWorking = false }
        if let error = await store.delete(existing) {
            errorMessage = error
            return
        }
        onChanged()
        dismiss()
    }
}
#endif
