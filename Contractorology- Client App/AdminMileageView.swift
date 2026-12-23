#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Mileage/MileageView.swift), with more on each day: both
// odometer readings, odometer and GPS miles, the confirmed miles, the customer, and whether it's confirmed.

import SwiftUI

/// More → Mileage: this year's and this month's totals, and every logged day from `GET /mileage`.
/// Tap a day to edit it, swipe to delete, + to add a day by hand. Days from the work day that were never
/// confirmed show an orange "Needs confirming" tag that opens Confirm miles.
struct MileageView: View {
    @Environment(AppSession.self) private var session

    @State private var log: MileageSummary?
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var editing: TripEditorSheet.Mode?
    @State private var confirming: MileageTrip?
    @State private var tripToDelete: MileageTrip?
    @State private var exporting = false
    @State private var share: ShareItem?
    @State private var confirmingImport = false
    @State private var importing = false
    /// "Added 3 days, 351 miles" or "Nothing new to add", with what was skipped.
    @State private var importResult: (title: String, message: String)?

    private var trips: [MileageTrip] {
        (log?.trips ?? []).sorted {
            ($0.date, $0.startedAt ?? "") > ($1.date, $1.startedAt ?? "")
        }
    }

    private var monthMiles: Double {
        let month = String(Fmt.pacificYMD(.now).prefix(7))
        return log?.byMonth?[month] ?? 0
    }

    private var needsConfirmingCount: Int {
        trips.filter { $0.needsConfirming && !isConfirmQueued($0) }.count
    }

    var body: some View {
        List {
            if let log {
                Section {
                    HStack(spacing: 12) {
                        TotalTile(title: "This year", miles: log.totalMiles ?? 0)
                        TotalTile(title: "This month", miles: monthMiles)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                }

                Section {
                    if trips.isEmpty {
                        Text("No days logged yet this year.")
                            .foregroundStyle(Brand.secondaryText)
                    }
                    ForEach(trips) { trip in
                        TripRow(
                            trip: trip,
                            customer: customerName(for: trip),
                            confirmQueued: isConfirmQueued(trip),
                            onEdit: { editing = .edit(trip) },
                            onConfirm: { confirming = trip }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete", role: .destructive) {
                                tripToDelete = trip
                            }
                        }
                    }
                } header: {
                    Text("Days")
                } footer: {
                    if needsConfirmingCount > 0 {
                        Text("\(needsConfirmingCount) day\(needsConfirmingCount == 1 ? "" : "s") still need confirming. Tap Needs confirming to pick the miles.")
                    }
                }
                .brandRow()
            }
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .overlay { emptyState }
        .navigationTitle("Mileage")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    confirmingImport = true
                } label: {
                    if importing {
                        ProgressView()
                            .accessibilityLabel("Adding miles from invoices")
                    } else {
                        Label("Add miles from invoices", systemImage: "doc.text.magnifyingglass")
                    }
                }
                .disabled(importing)
                .accessibilityIdentifier("importMileageFromInvoicesButton")
                // Attached to the button so the dialog points at it where it shows as a popover.
                .confirmationDialog("Add miles from invoices?", isPresented: $confirmingImport, titleVisibility: .visible) {
                    Button("Add Miles") { Task { await importFromInvoices() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Adds a day to the mileage log for each service day with miles on your invoices. Days that already have miles in the log are skipped.")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await exportCSV() }
                } label: {
                    if exporting {
                        ProgressView()
                    } else {
                        Label("Export CSV", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(exporting)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editing = .add
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add a day")
            }
        }
        .refreshable { await load() }
        .macCommands(new: { editing = .add }, refresh: { Task { await load() } })
        .task { await load() }
        .onChange(of: Outbox.shared.completionTick) { _, _ in
            // A queued Confirm miles (or a work day upload) reached the server.
            Task { await load() }
        }
        .sheet(item: $editing) { mode in
            TripEditorSheet(mode: mode) {
                Task { await load() }
            }
        }
        .sheet(item: $confirming) { trip in
            ConfirmMilesSheet(trip: trip, title: "\(customerName(for: trip)), \(Fmt.day(trip.date) ?? trip.date)") {
                Task { await load() }
            }
        }
        .confirmationDialog(
            "Delete this day from the mileage log?",
            isPresented: Binding(get: { tripToDelete != nil }, set: { if !$0 { tripToDelete = nil } }),
            titleVisibility: .visible,
            presenting: tripToDelete
        ) { trip in
            Button("Delete Day", role: .destructive) {
                Task { await delete(trip) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { trip in
            Text("\(Fmt.day(trip.date) ?? trip.date), \(Fmt.milesOneDecimal(trip.miles))")
        }
        .alert(importResult?.title ?? "", isPresented: Binding(get: { importResult != nil }, set: { if !$0 { importResult = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importResult?.message ?? "")
        }
        .errorAlert($actionError)
        .shareSheet($share)
    }

    @ViewBuilder
    private var emptyState: some View {
        if log == nil {
            if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading mileage…")
            }
        }
    }

    /// The client the day was for, or "Contractorology (just me)" when it wasn't for a client.
    private func customerName(for trip: MileageTrip) -> String {
        guard let companyID = trip.companyId else { return "Contractorology (just me)" }
        return session.clients.client(id: companyID)?.name?.nilIfBlank ?? trip.purpose?.nilIfBlank ?? "Customer"
    }

    /// A Confirm miles for this day is waiting in the outbox.
    private func isConfirmQueued(_ trip: MileageTrip) -> Bool {
        Outbox.shared.items.contains { item in
            guard case .mileageConfirm(let confirm) = item.action else { return false }
            return confirm.tripID == trip.id || (trip.clientId != nil && confirm.segmentID == trip.clientId)
        }
    }

    private func load() async {
        do {
            log = try await session.api.mileage()
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if log == nil { loadError = message } else { actionError = message }
        }
    }

    private func delete(_ trip: MileageTrip) async {
        do {
            _ = try await session.api.data("DELETE", "/mileage/\(trip.id)")
            await load()
        } catch {
            actionError = userMessage(for: error)
        }
    }

    /// POST /mileage/import-from-invoices (online only), then reloads the log.
    private func importFromInvoices() async {
        importing = true
        defer { importing = false }
        do {
            let result = try await session.api.importMileageFromInvoices()
            importResult = Self.importSummary(result)
            await load()
        } catch {
            actionError = userMessage(for: error)
        }
    }

    static func importSummary(_ result: MileageImportResult) -> (title: String, message: String) {
        let added = result.added ?? 0
        let skipped = result.skippedExisting ?? 0
        let skippedText = skipped > 0
            ? "\(skipped) invoice day\(skipped == 1 ? " was" : "s were") skipped because the log already has miles for that date."
            : ""
        guard added > 0 else {
            return ("Nothing new to add", skippedText.isEmpty ? "Every invoice day with miles is already in the log." : skippedText)
        }
        let miles = (result.miles ?? 0).formatted(.number.precision(.fractionLength(0...1)))
        return ("Added \(added) day\(added == 1 ? "" : "s"), \(miles) miles", skippedText)
    }

    private func exportCSV() async {
        exporting = true
        defer { exporting = false }
        do {
            share = ShareItem(try await session.api.mileageCSV())
        } catch {
            actionError = userMessage(for: error)
        }
    }
}

/// "This year  1,234.5 mi"
private struct TotalTile: View {
    let title: String
    let miles: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Brand.secondaryText)
            Text(Fmt.milesOneDecimal(miles))
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}

/// One day: date, customer, confirmed or not, then the odometer readings and the three mile counts.
private struct TripRow: View {
    let trip: MileageTrip
    let customer: String
    let confirmQueued: Bool
    let onEdit: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Fmt.day(trip.date) ?? trip.date)
                                .font(.headline)
                            Text(customer)
                                .font(.subheadline)
                                .foregroundStyle(Brand.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }

                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow {
                            figure("Start odometer", odometer(trip.startOdometer))
                            figure("End odometer", odometer(trip.endOdometer))
                        }
                        GridRow {
                            figure("Odometer miles", milesText(trip.odometerMiles))
                            figure("GPS miles", milesText(trip.gpsMiles))
                        }
                        GridRow {
                            figure("Confirmed miles", trip.isConfirmed ? milesText(trip.miles) : "—")
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Edit this day")

            statusTag
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusTag: some View {
        if trip.isConfirmed {
            Label("Confirmed", systemImage: "checkmark.seal.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(Color(hex: 0x2E8540))
        } else if confirmQueued {
            Label("Confirmed, waiting to upload", systemImage: "icloud.and.arrow.up")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.secondaryText)
        } else if trip.needsConfirming {
            Button(action: onConfirm) {
                Label("Needs confirming", systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Confirm miles")
            .accessibilityIdentifier("needsConfirmingTag")
        } else {
            Label("Not confirmed", systemImage: "circle")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.secondaryText)
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
    }

    private func odometer(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
    }

    private func milesText(_ value: Double?) -> String {
        value.map { Fmt.milesOneDecimal($0) } ?? "—"
    }
}

// MARK: - Add / edit

/// Edit a logged day (`PATCH /mileage/{id}`) or add one by hand (`POST /mileage`, `source: manual`).
/// Online only.
struct TripEditorSheet: View {
    enum Mode: Identifiable {
        case add
        case edit(MileageTrip)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let trip): trip.id
            }
        }
    }

    let mode: Mode
    let onSaved: () -> Void

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var miles: String
    @State private var startOdometer: String
    @State private var endOdometer: String
    @State private var companyID: String?
    @State private var purpose: String
    @State private var notes: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    /// Made once per sheet so a retried Add never makes two days.
    @State private var clientID = UUID().uuidString.lowercased()

    init(mode: Mode, onSaved: @escaping () -> Void) {
        self.mode = mode
        self.onSaved = onSaved
        switch mode {
        case .add:
            _date = State(initialValue: .now)
            _miles = State(initialValue: "")
            _startOdometer = State(initialValue: "")
            _endOdometer = State(initialValue: "")
            _companyID = State(initialValue: nil)
            _purpose = State(initialValue: "Deliveries")
            _notes = State(initialValue: "")
        case .edit(let trip):
            _date = State(initialValue: Self.date(fromYMD: trip.date) ?? .now)
            _miles = State(initialValue: Fmt.editable(trip.miles))
            _startOdometer = State(initialValue: Fmt.editable(trip.startOdometer))
            _endOdometer = State(initialValue: Fmt.editable(trip.endOdometer))
            _companyID = State(initialValue: trip.companyId)
            _purpose = State(initialValue: trip.purpose ?? "")
            _notes = State(initialValue: trip.notes ?? "")
        }
    }

    private var isAdding: Bool {
        if case .add = mode { return true }
        return false
    }

    /// Active clients, plus the day's own client if it has been archived since.
    private var clientChoices: [Company] {
        var list = session.clients.activeClients
        if let companyID, !list.contains(where: { $0.id == companyID }),
           let current = session.clients.client(id: companyID) {
            list.insert(current, at: 0)
        }
        return list
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Date", selection: $date, in: ...Date.now, displayedComponents: .date)
                    Picker("Customer", selection: $companyID) {
                        Text("Contractorology (just me)").tag(String?.none)
                        ForEach(clientChoices) { client in
                            Text(client.name ?? "Client").tag(Optional(client.id))
                        }
                    }
                    numberField("Miles", text: $miles)
                    if case .edit(let trip) = mode {
                        if let gps = trip.gpsMiles {
                            LabeledContent("GPS miles", value: Fmt.milesOneDecimal(gps))
                        }
                        if let odometerMiles = trip.odometerMiles {
                            LabeledContent("Odometer miles", value: Fmt.milesOneDecimal(odometerMiles))
                        }
                        LabeledContent("Confirmed", value: trip.isConfirmed ? "Yes" : "No")
                    }
                } footer: {
                    Text("With both odometer readings, miles are worked out from them.")
                }

                Section("Odometer") {
                    numberField("Start", text: $startOdometer)
                    numberField("End", text: $endOdometer)
                }

                Section("Purpose") {
                    TextField("Purpose", text: $purpose)
                        .frame(minHeight: 44)
                }

                Section("Notes") {
                    TextField("Optional", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
                }
            }
            .navigationTitle(isAdding ? "Add day" : "Edit day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }
                            .font(.headline)
                    }
                }
            }
            .disabled(isSaving)
            .alert(
                "Couldn't save",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func numberField(_ title: String, text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField("—", text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        }
        .frame(minHeight: 44)
    }

    private func save() {
        // Every number box must be empty or a number.
        let fields = [("Miles", miles), ("Start odometer", startOdometer), ("End odometer", endOdometer)]
        for (name, text) in fields where !text.trimmed.isEmpty && Fmt.number(from: text) == nil {
            errorMessage = "\(name) isn't a number."
            return
        }
        let milesValue = Fmt.number(from: miles)
        let start = Fmt.number(from: startOdometer)
        let end = Fmt.number(from: endOdometer)
        if let start, let end, end < start {
            errorMessage = "The ending odometer is lower than the starting odometer."
            return
        }
        if isAdding && milesValue == nil && (start == nil || end == nil) {
            errorMessage = "Enter the miles, or both odometer readings."
            return
        }

        let ymd = Self.ymd(from: date)
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                switch mode {
                case .add:
                    let body = ManualTripRequest(
                        clientId: clientID, date: ymd, miles: milesValue,
                        startOdometer: start, endOdometer: end,
                        purpose: purpose.nilIfBlank, companyId: companyID, notes: notes.nilIfBlank)
                    let _: MileageTripResponse = try await session.api.send(.post, "/mileage", body: body)
                case .edit(let trip):
                    let body = TripPatch(
                        date: ymd, miles: milesValue, startOdometer: start, endOdometer: end,
                        purpose: purpose.nilIfBlank, companyId: companyID, notes: notes.nilIfBlank)
                    let _: MileageTripResponse = try await session.api.send(.patch, "/mileage/\(trip.id)", body: body)
                }
                onSaved()
                dismiss()
            } catch {
                if case .unauthorized? = error as? APIError { return }
                errorMessage = userMessage(for: error) ?? error.localizedDescription
            }
        }
    }

    /// The picked calendar day as `YYYY-MM-DD` (the picker shows the phone's own calendar day).
    private static func ymd(from date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static func date(fromYMD ymd: String) -> Date? {
        let parts = ymd.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }
}
#endif
