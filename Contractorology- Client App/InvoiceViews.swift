#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// The Invoices tab, merged with the invoice app's list and dashboard: Outstanding and Collected, the
// setup fee balance, the All / Drafts / Unpaid / Paid filter, the client filter, search, status badges and
// the row actions. Invoices come from the portal (InvoiceStore); every change goes through the Outbox.

import PDFKit
import SwiftUI
import UIKit

private enum InvoiceFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case drafts = "Drafts"
    case unpaid = "Unpaid"
    case paid = "Paid"

    var id: String { rawValue }
}

/// Groups invoices by client for the filter: the portal client when linked, otherwise the Bill To name.
private struct InvoiceClientOption: Identifiable, Hashable {
    let key: String
    let name: String
    var id: String { key }

    static func key(for invoice: Invoice) -> String {
        if let id = invoice.companyId { return "id:\(id)" }
        return "name:" + (invoice.billToName ?? "").trimmed.lowercased()
    }
}

/// Sorts invoices into status groups and adds up the dashboard totals in one pass.
private struct InvoiceGroups {
    var drafts: [Invoice] = []
    var sent: [Invoice] = []
    var paid: [Invoice] = []
    var unpaidTotal = 0.0
    var paidTotal = 0.0
    var overdueCount = 0
    var overdueTotal = 0.0
    /// Waiting for a number from the portal.
    var pendingCount = 0

    init(_ invoices: [Invoice]) {
        for invoice in invoices {
            if invoice.isNumberPending { pendingCount += 1 }
            let total = invoice.total ?? 0
            switch invoice.statusKind {
            case .draft:
                drafts.append(invoice)
            case .sent:
                sent.append(invoice)
                unpaidTotal += total
                if invoice.isOverdue {
                    overdueCount += 1
                    overdueTotal += total
                }
            case .paid:
                paid.append(invoice)
                paidTotal += invoice.paidAmount ?? total
            case .void, .unknown:
                // Kept for the record (shown under All) but never counted as money.
                break
            }
        }
    }
}

// MARK: - Invoices list (admin)

struct InvoicesView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    @State private var filter: InvoiceFilter = .all
    /// Nil shows every client.
    @State private var clientFilter: String?
    @State private var search = ""
    @State private var showingSetupEditor = false
    @State private var toVoid: Invoice?
    @State private var toDelete: Invoice?
    /// The last deleted draft, kept briefly so the delete can be undone.
    @State private var recentlyDeleted: InvoiceStore.DeletedDraft?
    /// A new or duplicated invoice to open in the editor.
    @State private var openDraft: InvoiceDraft?
    /// The search field is active (Find, ⌘F, on the Mac).
    @State private var isSearching = false
    @State private var errorMessage: String?
    /// Marks delivery invoices sent online (it can charge the card) and shows the card result.
    @State private var sendFlow = InvoiceFlow()

    private var store: InvoiceStore { .shared }
    private var settings: FinanceSettingsStore { .shared }

    var body: some View {
        let invoices = store.invoices
        let groups = InvoiceGroups(invoices)
        let options = clientOptions(invoices)
        // The client filter narrows the status counts and the list; the dashboard shows everything.
        let clientInvoices = clientFilter.map { key in invoices.filter { InvoiceClientOption.key(for: $0) == key } } ?? invoices
        let clientGroups = clientFilter == nil ? groups : InvoiceGroups(clientInvoices)
        let shown = filtered(clientInvoices, clientGroups)
        let reminders = OverdueReminders.items(for: groups.sent)
        let setupApplied = store.setupDiscountsOnInvoices + settings.setupFeeAdjustment
        let setupFee = settings.dayRate.setupFee

        List {
            Section {
                FinancialDashboardCard(
                    unpaidTotal: groups.unpaidTotal,
                    overdueCount: groups.overdueCount,
                    overdueTotal: groups.overdueTotal,
                    paidTotal: groups.paidTotal,
                    setupFee: setupFee,
                    setupApplied: setupApplied,
                    onEditSetup: { showingSetupEditor = true }
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 10, trailing: 14))
                .listRowBackground(Color.clear)
            }

            Section {
                InvoiceSyncStatus(pendingCount: groups.pendingCount)
            }
            .brandRow()

            Section {
                Picker("Filter", selection: $filter) {
                    Text("All (\(clientInvoices.count))").tag(InvoiceFilter.all)
                    Text("Drafts (\(clientGroups.drafts.count))").tag(InvoiceFilter.drafts)
                    Text("Unpaid (\(clientGroups.sent.count))").tag(InvoiceFilter.unpaid)
                    Text("Paid (\(clientGroups.paid.count))").tag(InvoiceFilter.paid)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)

                if options.count > 1 || clientFilter != nil {
                    Picker("Client", selection: $clientFilter) {
                        Text("All clients").tag(String?.none)
                        ForEach(options) { option in
                            Text(option.name).tag(Optional(option.key))
                        }
                    }
                    .pickerStyle(.menu)
                    .brandRow()
                }
            }

            Section(sectionTitle) {
                if shown.isEmpty {
                    if !store.hasLoaded && store.isRefreshing {
                        LoadingStateView(text: "Loading invoices…")
                    } else {
                        ContentUnavailableView(
                            search.isEmpty
                                ? (filter == .all ? "No invoices yet" : "No \(filter.rawValue.lowercased()) invoices")
                                : "No matching invoices",
                            systemImage: "doc.text",
                            description: Text(search.isEmpty ? "Tap + to create your next invoice." : "Try another search term.")
                        )
                    }
                } else {
                    ForEach(shown) { invoice in
                        row(invoice)
                    }
                }
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle("Invoices")
        // Large titles vanish on the navy bar after the list updates; the inline title is reliable.
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .searchable(text: $search, isPresented: $isSearching, prompt: "Search invoice #, client, reference, notes")
        .macCommands(new: { openDraft = .new() },
                     refresh: { Task { await refresh(full: true) } },
                     find: $isSearching)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New invoice", systemImage: "plus") { openDraft = .new() }
                    .accessibilityIdentifier("newInvoiceButton")
            }
        }
        .navigationDestination(item: $openDraft) { draft in
            InvoiceEditorView(draft: draft)
        }
        .refreshable { await refresh(full: true) }
        .task { await refresh(full: false) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh(full: false) } }
        }
        // A client filter that no longer has invoices goes back to all clients.
        .onChange(of: options.map(\.key)) { _, keys in
            if let clientFilter, !keys.contains(clientFilter) { self.clientFilter = nil }
        }
        // Keep overdue reminders in step with sent invoices and their due dates.
        .task(id: reminders) { await OverdueReminders.reschedule(reminders) }
        // The undo banner goes away after a few seconds.
        .task(id: recentlyDeleted?.id) {
            guard recentlyDeleted != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { recentlyDeleted = nil }
        }
        .overlay(alignment: .bottom) {
            if let deleted = recentlyDeleted {
                UndoBanner(text: "Draft invoice deleted") {
                    store.restore(deleted)
                    recentlyDeleted = nil
                }
            }
        }
        .animation(.default, value: recentlyDeleted == nil)
        .sheet(isPresented: $showingSetupEditor) {
            SetupFeeBalanceEditor(setupFee: setupFee, currentRemaining: max(0, setupFee - setupApplied)) { remaining in
                // The adjustment that makes the balance match what's really still owed.
                let adjustment = InvoiceDraft.cents(setupFee - store.setupDiscountsOnInvoices - remaining)
                settings.updateApp(["setup_fee_adjustment": adjustment])
                showingSetupEditor = false
            }
        }
        .confirmationDialog(
            "Delete this invoice?",
            isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
            titleVisibility: .visible,
            presenting: toDelete
        ) { invoice in
            Button("Delete", role: .destructive) {
                if let deleted = store.deleteDraft(invoice) {
                    recentlyDeleted = deleted
                } else {
                    errorMessage = "This draft is being saved to the portal right now. Once it has a number, void it instead."
                }
                toDelete = nil
            }
        }
        .confirmationDialog(
            "Void this invoice?",
            isPresented: Binding(get: { toVoid != nil }, set: { if !$0 { toVoid = nil } }),
            titleVisibility: .visible,
            presenting: toVoid
        ) { invoice in
            Button("Void Invoice \(invoice.numberText)", role: .destructive) {
                store.setStatus(.void, on: invoice, rate: settings.dayRate)
                toVoid = nil
            }
        } message: { _ in
            Text("A voided invoice keeps its number so it's never reused, and it no longer counts as income.")
        }
        .modifier(InvoiceFlowModifier(flow: sendFlow))
        .errorAlert($errorMessage)
    }

    /// Mark as Sent and Reopen as Sent. Delivery invoices go online, since sending can charge the card
    /// (confirmed first); others through the outbox as before.
    private func markSent(_ invoice: Invoice, reopening: Bool = false) {
        if InvoiceFlow.sendsOnline(invoice) {
            sendFlow.markSentAsking(invoice, reopening: reopening)
        } else {
            store.setStatus(.sent, on: invoice, rate: settings.dayRate)
        }
    }

    private var sectionTitle: String {
        switch filter {
        case .all: "All Invoices"
        case .drafts: "Draft Invoices"
        case .unpaid: "Unpaid / Sent Invoices"
        case .paid: "Paid Invoices"
        }
    }

    private func refresh(full: Bool) async {
        async let invoices: Void = store.refresh(full: full)
        async let rates: Void = settings.refresh()
        _ = await (invoices, rates)
    }

    private func filtered(_ invoices: [Invoice], _ groups: InvoiceGroups) -> [Invoice] {
        let base: [Invoice] = switch filter {
        case .all: invoices
        case .drafts: groups.drafts
        case .unpaid: groups.sent
        case .paid: groups.paid
        }
        let query = search.trimmed
        guard !query.isEmpty else { return base }
        return base.filter { invoice in
            invoice.number.map(String.init)?.contains(query) == true
                || (invoice.notes ?? "").localizedCaseInsensitiveContains(query)
                || (invoice.billToName ?? "").localizedCaseInsensitiveContains(query)
                || clientName(invoice).localizedCaseInsensitiveContains(query)
                || invoice.referencesText.localizedCaseInsensitiveContains(query)
        }
    }

    private func clientName(_ invoice: Invoice) -> String {
        session.clients.client(id: invoice.companyId)?.name?.nilIfBlank ?? invoice.billToName?.nilIfBlank ?? "No client"
    }

    /// Every client that has an invoice, by name.
    private func clientOptions(_ invoices: [Invoice]) -> [InvoiceClientOption] {
        var seen: [String: String] = [:]
        for invoice in invoices {
            let key = InvoiceClientOption.key(for: invoice)
            if seen[key] == nil { seen[key] = clientName(invoice) }
        }
        return seen.map { InvoiceClientOption(key: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Rows and their actions

    @ViewBuilder
    private func row(_ invoice: Invoice) -> some View {
        let isWeekly = (invoice.kind ?? "weekly") != "delivery"
        NavigationLink(value: InvoiceRoute(id: invoice.id)) {
            InvoiceRow(invoice: invoice, clientName: clientName(invoice),
                       isWaiting: !store.pendingItems(for: invoice).isEmpty)
        }
        .contextMenu {
            if isWeekly {
                Button("Duplicate for Next Week", systemImage: "doc.on.doc") { duplicate(invoice) }
            }
            switch invoice.statusKind {
            case .draft:
                Button("Mark as Sent", systemImage: "paperplane") { markSent(invoice) }
            case .sent:
                Button("Mark as Paid", systemImage: "checkmark.circle") { store.setStatus(.paid, on: invoice, rate: settings.dayRate) }
                Button("Reopen as Draft", systemImage: "pencil") { store.setStatus(.draft, on: invoice, rate: settings.dayRate) }
            case .paid:
                Button("Reopen as Sent", systemImage: "arrow.uturn.backward") { markSent(invoice, reopening: true) }
            default:
                EmptyView()
            }
            if invoice.statusKind == .draft || invoice.statusKind == .sent {
                // Through the outbox like the preview's switch: shows right away and works offline.
                Button(invoice.isPayOnline ? "Turn Off Pay Link" : "Turn On Pay Link",
                       systemImage: invoice.isPayOnline ? "link.badge.minus" : "link.badge.plus") {
                    store.updateFields(["pay_online": !invoice.isPayOnline], on: invoice)
                }
                if let payURL = invoice.payUrl?.nilIfBlank {
                    Button("Copy Pay Link", systemImage: "link") {
                        UIPasteboard.general.string = payURL
                    }
                }
            }
            Divider()
            removeButton(invoice)
        }
        .swipeActions(edge: .leading) {
            if isWeekly {
                Button("Duplicate", systemImage: "doc.on.doc") { duplicate(invoice) }
                    .tint(.blue)
            }
        }
        .swipeActions(edge: .trailing) {
            removeButton(invoice)
        }
    }

    /// Delete for drafts the portal never numbered; Void once an invoice has a number.
    @ViewBuilder
    private func removeButton(_ invoice: Invoice) -> some View {
        if store.canDelete(invoice) {
            Button("Delete", systemImage: "trash", role: .destructive) { toDelete = invoice }
        } else if invoice.statusKind != .void && !invoice.isNumberPending {
            Button("Void", systemImage: "xmark.circle", role: .destructive) { toVoid = invoice }
        }
    }

    /// Copies the invoice as a new draft one week later, saves it and opens it.
    private func duplicate(_ invoice: Invoice) {
        let rate = settings.dayRate
        let copy = InvoiceDraft(invoice: invoice, rate: rate).duplicatedForNextWeek()
        let clientEmail = session.clients.client(id: copy.companyId)?.billingEmail
        if !copy.days.isEmpty || !copy.adjustments.isEmpty || copy.usesFixedLines {
            store.save(copy, baseline: nil, rate: rate, clientEmail: clientEmail)
        }
        openDraft = copy
    }
}

// MARK: - Dashboard

private struct FinancialDashboardCard: View {
    let unpaidTotal: Double
    let overdueCount: Int
    let overdueTotal: Double
    let paidTotal: Double
    let setupFee: Double
    let setupApplied: Double
    let onEditSetup: () -> Void

    @State private var cardWidth: CGFloat = 400
    /// Narrower than this, the two tiles stack instead of sharing a row.
    private static let sideBySideMinWidth: CGFloat = 290

    private var setupRemaining: Double { max(0, setupFee - setupApplied) }

    var body: some View {
        let tileLayout = cardWidth < Self.sideBySideMinWidth
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        VStack(spacing: 12) {
            tileLayout {
                outstandingTile
                collectedTile
            }
            setupFeeCard
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cardWidth = $0 }
    }

    /// Headings and dollar amounts stay on one line: full size when they fit, otherwise shrunk.
    private func singleLine(_ text: Text) -> some View {
        ViewThatFits(in: .horizontal) {
            text.lineLimit(1)
            text.lineLimit(1).minimumScaleFactor(0.7)
        }
    }

    private var outstandingTile: some View {
        VStack(alignment: .leading, spacing: 4) {
            singleLine(Text("OUTSTANDING"))
                .font(.caption2.weight(.bold))
                .tracking(1)
                .foregroundStyle(Brand.secondaryText)
            singleLine(Text(Fmt.money(unpaidTotal)))
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(unpaidTotal > 0 ? Brand.ink : Brand.secondaryText)
            if overdueCount > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text("\(overdueCount) overdue (\(Fmt.money(overdueTotal)))")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Brand.danger)
            } else {
                Text("All up to date")
                    .font(.caption2)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    private var collectedTile: some View {
        VStack(alignment: .leading, spacing: 4) {
            singleLine(Text("COLLECTED"))
                .font(.caption2.weight(.bold))
                .tracking(1)
                .foregroundStyle(Brand.secondaryText)
            singleLine(Text(Fmt.money(paidTotal)))
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(Brand.limeText)
            Text("Paid invoices")
                .font(.caption2)
                .foregroundStyle(Brand.secondaryText)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    private var setupFeeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    singleLine(Text("SETUP FEE BALANCE"))
                        .font(.caption2.weight(.bold))
                        .tracking(1)
                        .foregroundStyle(Brand.secondaryText)
                    singleLine(Text("\(Fmt.money(setupRemaining)) remaining"))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Brand.ink)
                }
                Spacer(minLength: 8)
                Button("Edit", systemImage: "pencil", action: onEditSetup)
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(Brand.tint)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("Edit setup fee balance")
            }
            ProgressView(value: setupFee > 0 ? min(max(setupApplied, 0) / setupFee, 1) : 0)
                .tint(Brand.limeDark)
            HStack {
                singleLine(Text("\(Fmt.money(setupApplied)) applied"))
                Spacer(minLength: 8)
                singleLine(Text("of \(Fmt.money(setupFee))"))
            }
            .font(.caption2)
            .foregroundStyle(Brand.secondaryText)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Enter the balance still owed; the difference from the invoices is saved as the portal's
/// `setup_fee_adjustment`.
private struct SetupFeeBalanceEditor: View {
    let setupFee: Double
    let onSave: (Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var remaining: Double

    init(setupFee: Double, currentRemaining: Double, onSave: @escaping (Double) -> Void) {
        self.setupFee = setupFee
        self.onSave = onSave
        _remaining = State(initialValue: currentRemaining)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Setup fee") {
                    TextField("Remaining balance", value: $remaining, format: .currency(code: "USD"))
                        .keyboardType(.decimalPad)
                    Text("Enter the correct amount still owed. This lets you account for payments or corrections that aren’t listed on an invoice.")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }
                .brandRow()
            }
            .brandListBackground()
            .navigationTitle("Edit Balance")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(remaining) }
                        .disabled(remaining < 0 || remaining > setupFee)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// "Synced 2 min ago", or what went wrong, at the top of the invoice list.
private struct InvoiceSyncStatus: View {
    let pendingCount: Int

    private var store: InvoiceStore { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if store.isRefreshing {
                Label("Syncing with the portal…", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(Brand.secondaryText)
            } else if let error = store.lastError {
                Label(error, systemImage: Connectivity.shared.isOnline ? "exclamationmark.icloud" : "icloud.slash")
                    .foregroundStyle(Connectivity.shared.isOnline ? Brand.danger : Brand.secondaryText)
            } else if let last = store.lastSyncedAt {
                // Re-render now and then so "2 min ago" stays current.
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Label("Synced \(last.formatted(.relative(presentation: .named)))", systemImage: "checkmark.icloud")
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            if pendingCount > 0 {
                Text("\(pendingCount) \(pendingCount == 1 ? "invoice is" : "invoices are") waiting for a number from the portal.")
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .font(.caption)
    }
}

// MARK: - Row

struct InvoiceRow: View {
    let invoice: Invoice
    let clientName: String
    /// Changes for it are still in the outbox.
    var isWaiting = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let number = invoice.number {
                        Text("Invoice #\(String(number))")
                            .font(.headline)
                            .strikethrough(invoice.statusKind == .void)
                    } else {
                        Text("Number pending")
                            .font(.headline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                    if (invoice.statusKind == .draft || invoice.statusKind == .sent) && invoice.isPayOnline {
                        Image(systemName: "link")
                            .font(.caption)
                            .foregroundStyle(Brand.secondaryText)
                            .accessibilityLabel("Pay link on")
                    }
                    if invoice.isOverdue {
                        Circle()
                            .fill(Brand.danger)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("Overdue")
                    }
                    if invoice.needsPrice == true {
                        InvoiceBadge(text: "Needs price", color: .orange)
                    }
                    if isWaiting {
                        Image(systemName: "icloud.and.arrow.up")
                            .font(.caption)
                            .foregroundStyle(Brand.secondaryText)
                            .accessibilityLabel("Waiting to upload")
                    }
                }

                Text(clientName)
                    .font(.subheadline)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(Fmt.longDay(invoice.invoiceDate) ?? "")
                    if invoice.serviceDayCount > 0 {
                        Text("•")
                        Text("\(invoice.serviceDayCount) \(invoice.serviceDayCount == 1 ? "day" : "days")")
                    }
                    if invoice.totalMiles > 0 {
                        Text("•")
                        Text("\(invoice.totalMiles) mi")
                    }
                }
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 5) {
                Text(Fmt.money(invoice.total))
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(invoice.statusKind == .void ? Brand.secondaryText : Brand.ink)
                statusBadge
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch invoice.statusKind {
        case .void:
            InvoiceBadge(text: "Void", systemImage: "xmark.circle", color: Brand.secondaryText)
        case .paid:
            InvoiceBadge(text: "Paid", systemImage: "checkmark", color: .green)
        case .sent where invoice.isOverdue:
            InvoiceBadge(text: "Overdue \(invoice.overdueDays)d", systemImage: "clock.badge.exclamationmark", color: Brand.danger)
        case .sent:
            InvoiceBadge(text: invoice.daysUntilDue <= 0 ? "Due today" : "Due in \(invoice.daysUntilDue)d", color: .blue)
        default:
            InvoiceBadge(text: "Draft", color: .orange)
        }
    }
}

struct InvoiceBadge: View {
    let text: String
    var systemImage: String?
    let color: Color

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
    }
}

/// "Draft invoice deleted    Undo" along the bottom of the screen.
struct UndoBanner: View {
    let text: String
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(text)
                .font(.subheadline)
            Spacer()
            Button("Undo", action: onUndo)
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("undoButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: 420)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Invoice screen (from a row or a delivery)

/// Opens the invoice editor for an invoice on the portal (or one still waiting in the outbox).
struct InvoiceDetailView: View {
    let invoiceId: String

    var body: some View {
        InvoiceEditorView(invoiceId: invoiceId)
    }
}

// `PDFKitView` lives in CustomerInvoicesView.swift (shared with the customer app).
#endif
