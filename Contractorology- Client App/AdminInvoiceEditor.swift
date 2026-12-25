#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (InvoiceEditor.swift): the weekly day rate invoice editor. Days and
// adjustments are written to the portal as plain invoice lines in the invoice app's exact format, with the
// rates from the portal's `day_rate`. Edits save on their own through the Outbox.

import os
import SwiftUI
import UIKit

/// Debug builds only: os_signpost intervals (subsystem = bundle id, category "InvoiceEditor") around the
/// editor's save, mileage load and invoice store lookups, for Instruments' os_signpost / Points of Interest.
/// Each duration is also written to the log at debug level. Release builds run the work with nothing added.
enum EditorTrace {
    #if DEBUG
    private static let subsystem = Bundle.main.bundleIdentifier ?? "Contractorology"
    private static let signposter = OSSignposter(subsystem: subsystem, category: "InvoiceEditor")
    private static let logger = Logger(subsystem: subsystem, category: "InvoiceEditor")

    struct Interval {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState
        fileprivate let start: ContinuousClock.Instant
    }

    static func begin(_ name: StaticString) -> Interval {
        Interval(name: name, state: signposter.beginInterval(name), start: .now)
    }

    static func end(_ interval: Interval) {
        signposter.endInterval(interval.name, interval.state)
        let elapsed = interval.start.duration(to: .now)
        logger.debug("\(String(describing: interval.name), privacy: .public) took \(String(describing: elapsed), privacy: .public)")
    }

    static func measure<T>(_ name: StaticString, _ work: () throws -> T) rethrows -> T {
        let interval = begin(name)
        defer { end(interval) }
        return try work()
    }

    /// A single point in time (for example each time the editor's body runs).
    static func event(_ name: StaticString) {
        signposter.emitEvent(name)
        logger.debug("\(String(describing: name), privacy: .public)")
    }
    #else
    @inline(__always) static func event(_ name: StaticString) {}
    struct Interval {}
    @inline(__always) static func begin(_ name: StaticString) -> Interval { Interval() }
    @inline(__always) static func end(_ interval: Interval) {}
    @inline(__always) static func measure<T>(_ name: StaticString, _ work: () throws -> T) rethrows -> T { try work() }
    #endif
}

/// Loads the invoice (from the saved list, or the portal) and opens the editor.
struct InvoiceEditorView: View {
    private let invoiceId: String?
    private let newDraft: InvoiceDraft?

    @State private var loaded: InvoiceDraft?
    @State private var loadError: String?

    init(invoiceId: String) {
        self.invoiceId = invoiceId
        newDraft = nil
    }

    init(draft: InvoiceDraft) {
        invoiceId = nil
        newDraft = draft
    }

    var body: some View {
        Group {
            if let loaded {
                InvoiceEditorForm(initial: loaded)
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading invoice…")
            }
        }
        .background(Brand.background)
        .task { if loaded == nil { await load() } }
    }

    private func load() async {
        let settings = FinanceSettingsStore.shared
        // Day lines are matched against the portal's day rate, so get it once before the first open.
        if settings.serverApp == nil { await settings.refresh() }
        if let newDraft {
            loaded = newDraft
            return
        }
        guard let invoiceId else { return }
        if let invoice = InvoiceStore.shared.invoice(id: invoiceId) {
            loaded = InvoiceDraft(invoice: invoice, rate: settings.dayRate)
            return
        }
        do {
            let invoice = try await APIClient.shared.invoice(id: invoiceId)
            InvoiceStore.shared.serverSaved(invoice, clientRef: nil)
            loaded = InvoiceDraft(invoice: InvoiceStore.shared.invoice(id: invoiceId) ?? invoice, rate: settings.dayRate)
            loadError = nil
        } catch {
            loadError = userMessage(for: error)
        }
    }
}

/// The mileage loaded for the invoice's days, kept on the phone so it shows offline.
private struct MileageCacheEntry: Codable {
    var fetchedAt: Date
    var summary: MileageSummary
}

private enum MileageLoadStatus {
    case idle, loading, loaded, failed
}

struct InvoiceEditorForm: View {
    @Environment(AppSession.self) private var session

    @State private var draft: InvoiceDraft
    /// The copy last handed to the outbox (nil until a new invoice is first saved).
    @State private var baseline: InvoiceDraft?
    @State private var showClientPicker = false
    @State private var skipWeekends = true
    @State private var showPreview = false
    @State private var confirmingVoid = false
    @State private var showDuplicatedNotice = false
    @State private var saveTask: Task<Void, Never>?
    /// Marks delivery invoices sent online (it can charge the card) and shows the card result.
    @State private var sendFlow = InvoiceFlow()
    /// The portal's mileage log for the service days, used to fill in each day's miles.
    @State private var mileage: MileageSummary?
    @State private var mileageStatus: MileageLoadStatus = .idle
    @State private var mileageFetchedAt: Date?
    @State private var showPayLinkCopied = false
    /// Reloads the invoice once a switched-on pay link reaches the portal (a newer switch cancels it).
    @State private var payLinkTask: Task<Void, Never>?
    /// The date for "Add this day".
    @State private var singleDay = Calendar.current.startOfDay(for: .now)
    @State private var confirmingLeaveUnsaved = false
    @Environment(\.dismiss) private var dismiss

    init(initial: InvoiceDraft) {
        _draft = State(initialValue: initial)
        _baseline = State(initialValue: initial.isNew ? nil : initial)
    }

    private var store: InvoiceStore { .shared }
    private var rate: DayRate { FinanceSettingsStore.shared.dayRate }

    private var currentClient: Company? { session.clients.client(id: draft.companyId) }

    /// Payment terms of the invoice's client, or the standard 10 days.
    private var terms: Int { currentClient?.termsDays ?? InvoiceDefaults.termsDays }

    private func dueDate(after date: Date, days: Int) -> Date {
        PortalDay.addingDays(days, to: date)
    }

    private func isSameDay(_ a: Date, _ b: Date) -> Bool {
        Calendar.current.isDate(a, inSameDayAs: b)
    }

    // MARK: Miles from the mileage log

    /// Whose trips fill in the miles (weekly invoices only): the invoice's client when it has one (day rate
    /// clients only), otherwise trips whose customer name is the Bill To name.
    private var dayMilesMatch: DayMilesMatch? {
        guard draft.isWeekly, !draft.usesFixedLines else { return nil }
        if draft.companyId != nil {
            guard let client = currentClient, client.isDayRate else { return nil }
            return .company(client.id)
        }
        let typed = draft.billToName.trimmingCharacters(in: .whitespacesAndNewlines)
        // With no name the invoice is billed to the default client, so match that name.
        return .billToName(typed.isEmpty ? InvoiceDefaults.clientName : typed)
    }

    /// First and last service day, `YYYY-MM-DD`, for GET /mileage.
    private var mileageRange: (from: String, to: String)? {
        let dates = draft.sortedDays.filter { $0.kind == .service }.map(\.date)
        guard let first = dates.first, let last = dates.last else { return nil }
        return (PortalDay.string(first), PortalDay.string(last))
    }

    /// Reruns the mileage load when the client, any service day's date or the status change.
    private var mileageTaskID: String {
        let days = draft.sortedDays.filter { $0.kind == .service }.map { PortalDay.string($0.date) }
        return ([dayMilesMatch?.key ?? "", draft.status.rawValue] + days).joined(separator: "|")
    }

    private var loggedMiles: [String: LoggedDayMiles] {
        guard let match = dayMilesMatch, let mileage else { return [:] }
        return mileage.loggedMilesByDay(match)
    }

    private var odometerTrips: [String: [MileageTrip]] {
        guard let match = dayMilesMatch, let mileage else { return [:] }
        return mileage.odometerTripsByDay(match)
    }

    private var hasToday: Bool { hasDay(.now) }

    private func hasDay(_ date: Date) -> Bool {
        let day = Calendar.current.startOfDay(for: date)
        return draft.days.contains { Calendar.current.startOfDay(for: $0.date) == day }
    }

    /// The portal refuses an invoice with no lines, so one with editable lines is never saved while it has
    /// none (see `saveNow`).
    private var hasNoLines: Bool {
        !draft.usesFixedLines && draft.lines(rate).isEmpty
    }

    /// An invoice already handed to the outbox that now has no lines: its edits aren't being saved, and the
    /// portal keeps its last copy until a day or adjustment is added.
    private var isUnsavedWithoutLines: Bool {
        baseline != nil && hasNoLines
    }

    // MARK: Body

    var body: some View {
        let _ = EditorTrace.event("Editor body")
        let locked = draft.isLocked
        let unsaved = isUnsavedWithoutLines
        // Looked up once per render; the pay link switch and Copy button read this copy.
        let portalCopy = storeInvoice
        VStack(spacing: 0) {
            Form {
                if unsaved {
                    Section {
                        Label("Not saved. Add at least one day or adjustment.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Brand.danger)
                            .accessibilityIdentifier("invoiceNotSavedNotice")
                    }
                    .brandRow()
                }

                invoiceSection(locked: locked, unsaved: unsaved, portalCopy: portalCopy)

                billToSection
                    .disabled(locked)

                if let lines = draft.fixedLines {
                    fixedLinesSection(lines)
                } else {
                    serviceDaySections(locked: locked)
                }

                Section("Notes on the invoice (optional)") {
                    TextField("Notes", text: $draft.notes, axis: .vertical)
                }
                .brandRow()
                .disabled(locked)

                Section {
                    LabeledContent("Total due") {
                        Text(Fmt.money(draft.total(rate))).bold()
                    }
                }
                .brandRow()

                if !draft.isNumberPending && draft.status != .void {
                    Section {
                        Button("Void Invoice", role: .destructive) { confirmingVoid = true }
                            // Voiding saves the invoice, which can't be done while it has no lines.
                            .disabled(unsaved)
                    } footer: {
                        Text("Invoices with a number are voided instead of deleted, so the number is never reused.")
                    }
                    .brandRow()
                }
            }
            .brandListBackground()
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await loadMileage() }
            .task(id: mileageTaskID) {
                // Typing the Bill To name changes which trips match: wait for a pause before reloading.
                if mileage != nil, case .billToName = dayMilesMatch {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                }
                await loadMileage()
            }

            summaryBar(unsaved: unsaved)
        }
        .navigationTitle(draft.number.map { "Invoice #\(String($0))" } ?? "New Invoice")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .navigationBarBackButtonHidden(unsaved)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !draft.usesFixedLines {
                    Menu {
                        Button("Duplicate for Next Week", systemImage: "doc.on.doc") { duplicateThisInvoice() }
                    } label: {
                        Label("Actions", systemImage: "ellipsis.circle")
                    }
                }
                Button("Preview and PDF", systemImage: "doc.richtext") { openPreview() }
                    .disabled(unsaved)
            }
            // Leaving now keeps the portal's last copy, so ask first. The system back button (and its swipe)
            // is swapped for this one only while that's the case.
            if unsaved {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back", systemImage: "chevron.backward") { confirmingLeaveUnsaved = true }
                        .labelStyle(.titleAndIcon)
                        .accessibilityIdentifier("invoiceUnsavedBackButton")
                        // Attached here so it points at the Back button. Tapping outside keeps editing.
                        .confirmationDialog("Leave without saving?", isPresented: $confirmingLeaveUnsaved, titleVisibility: .visible) {
                            Button("Leave Without Saving", role: .destructive) { dismiss() }
                            Button("Keep Editing", role: .cancel) {}
                        } message: {
                            Text("This invoice has no days or adjustments, so your latest changes can't be saved. The portal keeps its last saved copy.")
                        }
                }
            }
            // Number pads have no return key, so give them a way to close.
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
        }
        // Due dates set from the client's terms move with the invoice date.
        .onChange(of: draft.invoiceDate) { oldDate, newDate in
            if isSameDay(draft.dueDate, dueDate(after: oldDate, days: terms)) {
                draft.dueDate = dueDate(after: newDate, days: terms)
            }
        }
        // Edits save on their own a moment after the last change, and when leaving the screen.
        .onChange(of: draft) { scheduleSave() }
        .onChange(of: store.serverInvoices.first { $0.clientRef == draft.clientRef }?.number) { adoptServerID() }
        .onAppear {
            adoptServerID()
            sendFlow.onSaved = { saved in adoptStatus(from: saved) }
        }
        .modifier(InvoiceFlowModifier(flow: sendFlow))
        .onDisappear {
            saveTask?.cancel()
            saveNow()
            payLinkTask?.cancel()
        }
        .sheet(isPresented: $showClientPicker) {
            ClientPickerSheet(selectedId: draft.companyId) { company in
                applyClient(company)
                showClientPicker = false
            }
        }
        .sheet(isPresented: $showPreview) {
            InvoicePreviewSheet(clientRef: draft.clientRef, invoiceID: draft.serverID)
        }
        .confirmationDialog("Void this invoice?", isPresented: $confirmingVoid, titleVisibility: .visible) {
            Button("Void Invoice \(draft.number.map { "#\($0)" } ?? "")", role: .destructive) {
                draft.status = .void
                saveNow()
            }
        } message: {
            Text("A voided invoice keeps its number so it's never reused, and it no longer counts as income.")
        }
        .alert("Pay link copied", isPresented: $showPayLinkCopied) {
            Button("OK") {}
        }
        .alert("Invoice duplicated", isPresented: $showDuplicatedNotice) {
            Button("OK") {}
        } message: {
            Text("A draft for next week was created. It gets its number from the portal; you'll find it at the top of the invoice list.")
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func invoiceSection(locked: Bool, unsaved: Bool, portalCopy: Invoice?) -> some View {
        Section("Invoice") {
            if draft.status == .void {
                Label("This invoice is void. It keeps its number and doesn't count as income.", systemImage: "xmark.circle")
                    .foregroundStyle(Brand.secondaryText)
            } else {
                Picker("Status", selection: statusBinding) {
                    Text("Draft").tag(InvoiceStatus.draft)
                    Text("Sent").tag(InvoiceStatus.sent)
                    Text("Paid").tag(InvoiceStatus.paid)
                }
                .pickerStyle(.segmented)
                // Marking sent or paid saves the invoice, which can't be done while it has no lines.
                .disabled(unsaved)
                if locked {
                    Text("This invoice is \(draft.status.label.lowercased()), so its days and amounts are locked.")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                    Button("Reopen as draft") { statusBinding.wrappedValue = .draft }
                }
            }
            // The portal hands out every number; it can't be typed here.
            LabeledContent("Invoice number") {
                Text(draft.number.map { String($0) } ?? "Number pending")
                    .foregroundStyle(draft.isNumberPending ? Brand.secondaryText : Brand.ink)
            }
            if draft.isNumberPending {
                Text("The portal gives this invoice its number once it has at least one line and the app is online. It can be shared after that.")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
            DatePicker("Invoice date", selection: $draft.invoiceDate, displayedComponents: .date)
                .disabled(locked)
            DatePicker("Due date", selection: $draft.dueDate, displayedComponents: .date)
                .disabled(locked)
            if !locked && !isSameDay(draft.dueDate, dueDate(after: draft.invoiceDate, days: terms)) {
                Button("Reset to \(terms) days after invoice date") {
                    draft.dueDate = dueDate(after: draft.invoiceDate, days: terms)
                }
            }
            // Not disabled when locked: the pay link can still be switched on a sent invoice.
            if let shown = portalCopy, draft.status == .draft || draft.status == .sent {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Show pay link", isOn: payLinkBinding(shown))
                        .accessibilityIdentifier("payLinkToggle")
                    Text("Lets the customer pay this invoice online by card.")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }
                if shown.isPayOnline, let payURL = shown.payUrl?.nilIfBlank {
                    Button("Copy pay link", systemImage: "link") {
                        UIPasteboard.general.string = payURL
                        showPayLinkCopied = true
                    }
                    .accessibilityIdentifier("copyPayLinkButton")
                }
            }
        }
        .brandRow()
    }

    // MARK: Pay link

    /// The store's copy of this invoice (with queued changes laid on top), once the portal has it. The pay
    /// link is read and written here, never on the draft, so autosaving the draft can't overwrite it.
    /// Invoices still waiting for their number are left out: autosave replaces their queued create.
    private var storeInvoice: Invoice? {
        EditorTrace.measure("Editor storeInvoice") {
            store.portalInvoice(clientRef: draft.clientRef, id: draft.serverID)
        }
    }

    /// "Show pay link": saves waiting draft edits first, then queues the change through the outbox (works
    /// offline). The store shows the new value right away; switching on refreshes once it's sent.
    /// Reads the copy looked up for this render (SwiftUI reads a binding many times per update).
    private func payLinkBinding(_ shown: Invoice) -> Binding<Bool> {
        Binding(get: { shown.isPayOnline }, set: { newValue in
            guard newValue != shown.isPayOnline else { return }
            saveTask?.cancel()
            saveNow()
            // Looked up again: saving may have just queued an edit for this invoice.
            guard let target = storeInvoice else { return }
            store.updateFields(["pay_online": newValue], on: target)
            payLinkTask?.cancel()
            if newValue {
                payLinkTask = Task { await refreshAfterPayLinkSent(target) }
            }
        })
    }

    /// Waits for this invoice's queued changes to reach the portal, then loads it again so `pay_url`
    /// fills in. Offline it keeps waiting until the outbox sends. It stops when a change is refused, when
    /// a newer switch replaces it, or when the editor closes.
    private func refreshAfterPayLinkSent(_ target: Invoice) async {
        Outbox.shared.resume()
        while !Task.isCancelled {
            // Matched by id and client_ref straight from the outbox, without rebuilding the invoice list.
            let waiting = store.pendingItems(for: target)
            if waiting.isEmpty { break }
            if waiting.contains(where: \.isBlocked) { return }
            try? await Task.sleep(for: .seconds(1))
        }
        guard !Task.isCancelled,
              let fresh = try? await APIClient.shared.invoice(id: target.id),
              !Task.isCancelled,
              store.pendingItems(for: target).isEmpty else { return }
        store.serverSaved(fresh, clientRef: target.clientRef)
    }

    private var statusBinding: Binding<InvoiceStatus> {
        Binding(get: { draft.status }, set: { status in
            // A delivery invoice is marked sent online, never through the outbox: it can charge the card
            // (confirmed first), and the card result is shown.
            if status == .sent, draft.status != .sent, let serverID = draft.serverID,
               let invoice = store.invoice(id: serverID), InvoiceFlow.sendsOnline(invoice) {
                saveTask?.cancel()
                saveNow()
                sendFlow.markSentAsking(invoice, reopening: draft.status == .paid)
                return
            }
            draft.status = status
            if status == .paid {
                if draft.paidAt == nil { draft.paidAt = APIClient.isoString(from: .now) }
            } else {
                draft.paidAt = nil
                draft.paidAmount = nil
            }
            if status != .sent { draft.sentTo = nil }
        })
    }

    /// The Customer picker, then the Bill To fields, which can still be changed for this invoice.
    private var billToSection: some View {
        Section {
            Button {
                showClientPicker = true
            } label: {
                LabeledContent("Customer") {
                    HStack(spacing: 6) {
                        Text(currentClient?.name ?? (draft.companyId == nil ? "No client" : draft.billToName.nilIfBlank ?? "Client"))
                            .foregroundStyle(draft.companyId == nil ? Brand.secondaryText : Brand.ink)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Brand.secondaryText)
                    }
                }
                .foregroundStyle(Brand.ink)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("invoiceCustomerButton")
            TextField("Name", text: $draft.billToName, prompt: Text(InvoiceDefaults.clientName))
            TextField("Attn", text: $draft.billToAttn, prompt: Text(InvoiceDefaults.stripAttention(InvoiceDefaults.clientAttention)))
            // Street and city on two lines, as printed under the name on the invoice.
            AddressField(title: "Address", value: Binding(
                get: { AddressValue(text: draft.billToAddress) },
                set: { value in
                    draft.billToAddress = value.pickedText != nil ? AddressLines(value.text).twoLines : value.text
                }
            ))
            TextField("Email", text: $draft.billToEmail)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Bill To")
        } footer: {
            if draft.billToName.trimmed.isEmpty && draft.companyId == nil {
                Text("With no name, the invoice is billed to \(InvoiceDefaults.clientName)")
            }
        }
        .brandRow()
    }

    /// Fills the Bill To from the picked client.
    private func applyClient(_ client: Company) {
        // The due date follows the client's terms unless it was changed by hand.
        let followsTerms = isSameDay(draft.dueDate, dueDate(after: draft.invoiceDate, days: terms))
        draft.companyId = client.id
        draft.billToName = client.name ?? ""
        draft.billToAttn = client.billingAttn?.trimmed ?? ""
        // Clients keep their address on one line; the Bill To prints it on two.
        draft.billToAddress = client.address?.nilIfBlank.map { AddressLines($0).twoLines } ?? ""
        draft.billToEmail = client.billingEmail?.trimmed ?? ""
        if draft.isNew || followsTerms {
            draft.dueDate = dueDate(after: draft.invoiceDate, days: client.termsDays ?? InvoiceDefaults.termsDays)
        }
        // Day rate clients are billed weekly; per delivery clients get a manual invoice.
        if draft.isNew && !draft.usesFixedLines {
            draft.kind = client.isDayRate ? "weekly" : "manual"
        }
    }

    /// Lines of a delivery invoice (or one made on the portal). They're changed there.
    @ViewBuilder
    private func fixedLinesSection(_ lines: [InvoiceLine]) -> some View {
        Section {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.description ?? "")
                        let details = [
                            Fmt.day(line.date).flatMap { line.date == nil ? nil : $0 },
                            line.miles.map { "\($0.formatted(.number.precision(.fractionLength(0...1)))) mi" },
                            line.extra,
                        ].compactMap { $0 }
                        if !details.isEmpty {
                            Text(details.joined(separator: " • "))
                                .font(.caption)
                                .foregroundStyle(Brand.secondaryText)
                        }
                    }
                    Spacer()
                    Text(Fmt.money(line.amount))
                        .bold()
                        .foregroundStyle((line.amount ?? 0) < 0 ? Brand.danger : Brand.ink)
                }
                .accessibilityElement(children: .combine)
            }
            if draft.needsPrice {
                Label("This delivery had no miles or price, so the total is $0. Set the final price on the delivery and its draft invoice updates.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Lines")
        } footer: {
            Text(draft.kind == "delivery"
                 ? "This delivery invoice is made from the delivery; change its price on the delivery."
                 : "This invoice was made on the portal; change its lines there.")
        }
        .brandRow()
    }

    @ViewBuilder
    private func serviceDaySections(locked: Bool) -> some View {
        Section("Add service days") {
            HStack(spacing: 10) {
                Button("This Work Week (Mon–Fri)") { addWorkWeek(offsetWeeks: 0) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Button("Last Work Week") { addWorkWeek(offsetWeeks: -1) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("lastWorkWeekButton")
            }
            .tint(Brand.tint)

            Button("Add today, \(Self.dayText(.now))") { addToday() }
                .disabled(hasToday)

            DatePicker("Day", selection: $singleDay, displayedComponents: .date)
            Button("Add this day") { addSingleDay() }
                .disabled(hasDay(singleDay))
                .accessibilityIdentifier("addSingleDayButton")

            DatePicker("From", selection: fromBinding, displayedComponents: .date)
            DatePicker("To", selection: toBinding, displayedComponents: .date)
            Toggle("Work days only (skip weekends)", isOn: $skipWeekends)

            Button("Add date range") { addDays() }
        }
        .brandRow()
        .disabled(locked)

        Section {
            if draft.days.isEmpty {
                Text("No days yet.").foregroundStyle(Brand.secondaryText)
            }
        } header: {
            Text("Service days (\(draft.days.count))")
        } footer: {
            if dayMilesMatch != nil && !locked && !draft.days.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Miles fill in from confirmed trips in the mileage log. Miles you type are kept.")
                    mileageStatusLine
                }
            }
        }
        .brandRow()

        // Each day gets its own section so every control sits in its own row; when several controls share
        // one Form row, a tap anywhere in the row can trigger the wrong one.
        let logged = loggedMiles
        let odometers = odometerTrips
        ForEach(draft.sortedDays) { day in
            let key = PortalDay.string(day.date)
            Section {
                InvoiceDayRows(
                    day: dayBinding(day.id, fallback: day),
                    rate: rate,
                    logged: logged[key],
                    odometerTrips: odometers[key] ?? [],
                    onDelete: { draft.days.removeAll { $0.id == day.id } }
                )
            }
            .brandRow()
            .disabled(locked)
        }

        Section("Adjustments") {
            ForEach($draft.adjustments) { $adjustment in
                AdjustmentRow(adjustment: $adjustment) {
                    draft.adjustments.removeAll { $0.id == adjustment.id }
                }
            }
            Button("Add adjustment") { addAdjustment() }
            Text("For a credit, enter a negative number. A day you cancelled is credited by its day type, so it doesn't need an adjustment.")
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
        }
        .brandRow()
        .disabled(locked)
    }

    /// "As of Dec 12, 3:42 PM", "Updating…" or "Couldn't update mileage".
    private var mileageStatusLine: some View {
        HStack(spacing: 6) {
            if mileageStatus == .loading {
                ProgressView().controlSize(.small)
                Text("Updating…")
            } else if mileageStatus == .failed {
                Text("Couldn't update mileage")
            }
            if let mileageFetchedAt {
                Text("As of \(mileageFetchedAt, format: .dateTime.month(.abbreviated).day().hour().minute())")
            }
        }
        .font(.caption)
        .foregroundStyle(Brand.secondaryText)
    }

    /// Pinned bottom summary bar.
    private func summaryBar(unsaved: Bool) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TOTAL DUE")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Brand.secondaryText)
                    Text(Fmt.money(draft.total(rate)))
                        .font(.title3.weight(.bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                // The total gets room first on narrow iPhones; the day/mile summary gives way.
                .layoutPriority(1)

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(draft.serviceDayCount) \(draft.serviceDayCount == 1 ? "day" : "days")")
                        .font(.caption.weight(.semibold))
                    if draft.totalMiles > 0 {
                        Text("\(draft.totalMiles) mi (\(draft.totalExtraMiles(rate)) over \(rate.includedMiles))")
                            .font(.caption2)
                            .foregroundStyle(Brand.secondaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .padding(.trailing, 6)
                .opacity(draft.usesFixedLines ? 0 : 1)

                Button {
                    openPreview()
                } label: {
                    Label("Preview & PDF", systemImage: "doc.richtext")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize()
                }
                .buttonStyle(.borderedProminent)
                // Greyed out (not hidden) while there's nothing to preview.
                .tint(unsaved ? Brand.secondaryText.opacity(0.25) : Brand.primaryFill)
                .foregroundStyle(unsaved ? Brand.secondaryText : Brand.primaryText)
                .disabled(unsaved)
                .accessibilityIdentifier("previewInvoiceButton")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    // MARK: Days

    private func dayBinding(_ id: UUID, fallback: WeeklyDay) -> Binding<WeeklyDay> {
        Binding(
            get: { draft.days.first { $0.id == id } ?? fallback },
            set: { newValue in
                if let index = draft.days.firstIndex(where: { $0.id == id }) { draft.days[index] = newValue }
            }
        )
    }

    private var from: Date { draft.servicePeriod?.lowerBound ?? Calendar.current.startOfDay(for: .now) }
    private var to: Date { draft.servicePeriod?.upperBound ?? Calendar.current.startOfDay(for: .now) }

    /// From/To are saved on the invoice. Changing one also saves the other so the pair stays put instead
    /// of following the service days.
    private var fromBinding: Binding<Date> {
        Binding(get: { from }, set: { newFrom in
            draft.periodEnd = to
            draft.periodStart = Calendar.current.startOfDay(for: newFrom)
        })
    }

    private var toBinding: Binding<Date> {
        Binding(get: { to }, set: { newTo in
            draft.periodStart = from
            draft.periodEnd = Calendar.current.startOfDay(for: newTo)
        })
    }

    private func addToday() {
        guard !hasToday else { return }
        draft.days.append(WeeklyDay(date: Calendar.current.startOfDay(for: .now)))
    }

    /// Adds just the picked date (weekends and future dates too), keeping every day already there. A saved
    /// From/To that doesn't include it is widened just enough to.
    private func addSingleDay() {
        let day = Calendar.current.startOfDay(for: singleDay)
        guard !hasDay(day) else { return }
        draft.days.append(WeeklyDay(date: day))
        if let start = draft.periodStart, day < start { draft.periodStart = day }
        if let end = draft.periodEnd, day > end { draft.periodEnd = day }
    }

    private func addWorkWeek(offsetWeeks: Int) {
        let cal = Calendar.current
        let baseDate = cal.date(byAdding: .weekOfYear, value: offsetWeeks, to: .now) ?? .now
        guard let weekInterval = cal.dateInterval(of: .weekOfYear, for: baseDate) else { return }
        // Find Monday of the week.
        var monday = weekInterval.start
        while cal.component(.weekday, from: monday) != 2 {
            monday = cal.date(byAdding: .day, value: 1, to: monday) ?? monday
        }
        let existing = Set(draft.days.map { cal.startOfDay(for: $0.date) })
        for offset in 0..<5 {
            guard let target = cal.date(byAdding: .day, value: offset, to: monday) else { continue }
            let day = cal.startOfDay(for: target)
            if !existing.contains(day) { draft.days.append(WeeklyDay(date: day)) }
        }
    }

    private func addDays() {
        let cal = Calendar.current
        var day = cal.startOfDay(for: from)
        let end = cal.startOfDay(for: max(from, to))
        let existing = Set(draft.days.map { cal.startOfDay(for: $0.date) })
        var count = 0
        while day <= end && count < 62 {
            if (!skipWeekends || !cal.isDateInWeekend(day)) && !existing.contains(day) {
                draft.days.append(WeeklyDay(date: day))
            }
            day = cal.date(byAdding: .day, value: 1, to: day) ?? end.addingTimeInterval(86_400)
            count += 1
        }
    }

    private func addAdjustment() {
        draft.adjustments.append(WeeklyAdjustment(title: ""))
    }

    // MARK: Mileage

    /// Loads the mileage for the service days and fills in miles on a draft. Nothing is changed unless the
    /// portal answered, so offline the last numbers stay as they are.
    private func loadMileage() async {
        guard let match = dayMilesMatch, let range = mileageRange else { return }
        let trace = EditorTrace.begin("Editor loadMileage")
        defer { EditorTrace.end(trace) }
        let cacheName = "mileage-\(range.from)_\(range.to)"
        if let cached = OfflineCache.finance(MileageCacheEntry.self, name: cacheName) {
            mileage = cached.summary
            mileageFetchedAt = cached.fetchedAt
        }
        mileageStatus = .loading
        do {
            let query = [URLQueryItem(name: "from", value: range.from), URLQueryItem(name: "to", value: range.to)]
            let fresh: MileageSummary = try await APIClient.shared.send(.get, "/mileage", query: query)
            guard !Task.isCancelled else { return }
            let entry = MileageCacheEntry(fetchedAt: .now, summary: fresh)
            OfflineCache.saveFinance(entry, name: cacheName)
            mileage = fresh
            mileageFetchedAt = entry.fetchedAt
            mileageStatus = .loaded
            // Re-checked after the wait: never change miles on a sent or paid invoice.
            guard draft.status == .draft, dayMilesMatch == match else { return }
            let byDay = fresh.loggedMilesByDay(match)
            for index in draft.days.indices {
                let key = PortalDay.string(draft.days[index].date)
                guard key >= range.from, key <= range.to else { continue }
                draft.days[index].applyLoggedMiles(byDay[key] ?? .none)
            }
        } catch {
            if !Task.isCancelled { mileageStatus = .failed }
        }
    }

    // MARK: Saving

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    /// Hands the changes to the outbox. The portal refuses an invoice with no lines, so while a new or
    /// existing invoice has none nothing is queued and the baseline stays put; the next save after a line is
    /// added sends everything changed since the last one.
    private func saveNow() {
        let trace = EditorTrace.begin("Editor saveNow")
        defer { EditorTrace.end(trace) }
        adoptServerID()
        guard draft != baseline else { return }
        if hasNoLines { return }
        store.save(draft, baseline: baseline, rate: rate, clientEmail: currentClient?.billingEmail)
        baseline = draft
    }

    /// The status the portal answered with after marking sent online (paid when the card went through),
    /// kept in the baseline too so the next save doesn't send it again.
    private func adoptStatus(from saved: Invoice) {
        guard saved.id == draft.serverID, saved.statusKind != .unknown else { return }
        draft.status = saved.statusKind
        draft.sentTo = saved.sentTo
        draft.paidAt = saved.paidAt
        draft.paidAmount = saved.paidAmount
        baseline?.status = saved.statusKind
        baseline?.sentTo = saved.sentTo
        baseline?.paidAt = saved.paidAt
        baseline?.paidAmount = saved.paidAmount
    }

    /// Once the portal has saved a new invoice, edits go to it by id and the number shows.
    private func adoptServerID() {
        guard let saved = store.serverInvoices.first(where: { $0.clientRef == draft.clientRef }) else { return }
        guard draft.serverID != saved.id || draft.number != saved.number else { return }
        draft.serverID = saved.id
        draft.number = saved.number
        baseline?.serverID = saved.id
        baseline?.number = saved.number
    }

    private func openPreview() {
        saveTask?.cancel()
        saveNow()
        showPreview = true
    }

    private func duplicateThisInvoice() {
        saveNow()
        let copy = draft.duplicatedForNextWeek()
        if !copy.lines(rate).isEmpty {
            store.save(copy, baseline: nil, rate: rate, clientEmail: currentClient?.billingEmail)
        }
        showDuplicatedNotice = true
    }

    /// "Mon Dec 14"
    static func dayText(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

// MARK: - One service day

private struct InvoiceDayRows: View {
    @Binding var day: WeeklyDay
    let rate: DayRate
    /// What the mileage log says for this day, when the invoice's miles come from it.
    let logged: LoggedDayMiles?
    /// The client's trips that day with both odometer readings.
    let odometerTrips: [MileageTrip]
    let onDelete: () -> Void

    /// Blank when there are no miles. Typing marks the miles as entered by hand.
    private var milesBinding: Binding<Int?> {
        Binding(get: { day.miles == 0 ? nil : day.miles }, set: { day.setMilesByHand($0 ?? 0) })
    }

    var body: some View {
        Group {
            HStack {
                DatePicker("Date", selection: $day.date, displayedComponents: .date)
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete day")
            }
            Picker("Type", selection: $day.kind) {
                ForEach(DayKind.allCases) { kind in
                    Text(kind.pickerLabel).tag(kind)
                }
            }
            if day.kind == .service {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Total miles that day", value: milesBinding, format: .number)
                            .keyboardType(.numberPad)
                        if day.milesFromLog {
                            Text("From mileage log")
                                .font(.caption)
                                .foregroundStyle(Brand.secondaryText)
                        } else if day.miles == 0 && logged == .unconfirmed {
                            Text("Miles not confirmed yet")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        // Typed miles are never changed on their own; offer the log's number instead.
                        if case .confirmed(let loggedMiles) = logged, loggedMiles > 0, loggedMiles != day.miles {
                            HStack(spacing: 8) {
                                Text("Mileage log says \(loggedMiles) mi")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Button("Use") { day.useLoggedMiles(loggedMiles) }
                                    .buttonStyle(.borderless)
                                    .font(.caption.weight(.semibold))
                                    .accessibilityLabel("Use \(loggedMiles) miles from the mileage log")
                                    .accessibilityIdentifier("useLoggedMilesButton")
                            }
                        }
                        ForEach(odometerTrips) { trip in
                            Text("Odometer \(Self.reading(trip.startOdometer)) → \(Self.reading(trip.endOdometer))")
                                .font(.caption)
                                .foregroundStyle(Brand.secondaryText)
                        }
                    }
                    Button("\(rate.includedMiles) mi") { day.setMilesByHand(rate.includedMiles) }
                        .buttonStyle(.bordered)
                        .tint(Brand.tint)
                        .controlSize(.small)
                }
            }
            TextField("Order or delivery references", text: $day.reference)
            HStack {
                if day.extraMiles(rate) > 0 {
                    Text("\(day.extraMiles(rate)) miles over \(rate.includedMiles)")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }
                Spacer()
                Text(Fmt.money(day.amount(rate))).bold()
            }
        }
    }

    /// "365,161.5"
    private static func reading(_ value: Double?) -> String {
        (value ?? 0).formatted(.number.precision(.fractionLength(0...1)))
    }
}

private struct AdjustmentRow: View {
    @Binding var adjustment: WeeklyAdjustment
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Description", text: $adjustment.title)
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete adjustment")
            }
            HStack {
                TextField("Amount", value: $adjustment.amount, format: .number)
                    .keyboardType(.numbersAndPunctuation)
                Spacer()
                Text(Fmt.money(adjustment.amount)).bold()
            }
        }
        .padding(.vertical, 4)
    }
}
#endif
