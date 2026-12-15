#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI
import UIKit
import PDFKit

// MARK: - Invoices list (admin)

struct InvoicesView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case open, draft, sent, paid, void, all
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    @State private var filter: Filter = .open
    /// Filter to one client (from the cached client list).
    @State private var companyId: String?
    @State private var invoices: [Invoice]?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var search = ""

    private var filtered: [Invoice] {
        let list = invoices ?? []
        let q = search.trimmed
        guard !q.isEmpty else { return list }
        return list.filter {
            ($0.billToName ?? "").localizedCaseInsensitiveContains(q) || $0.number.map(String.init)?.contains(q) == true
        }
    }

    var body: some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Picker("Status", selection: $filter) {
                        ForEach(Filter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    ClientFilterChip(companyId: $companyId)
                }
                .background(Brand.background)
            }
            .background(Brand.background)
            .navigationTitle("Invoices")
            // Large titles vanish on the navy bar after the list updates; the inline title is reliable.
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .searchable(text: $search, prompt: "Number or bill to")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClientFilterMenu(companyId: $companyId)
                }
            }
            .task(id: "\(filter.rawValue)|\(companyId ?? "")") { await load() }
            .refreshable { await load() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await load(quiet: true) } }
            }
            // Coming back from an invoice marked sent, paid or void: show the new status right away.
            .onAppear {
                if invoices != nil { Task { await load(quiet: true) } }
            }
            .errorAlert($errorMessage)
    }

    @ViewBuilder
    private var content: some View {
        if let invoices {
            let today = Fmt.today
            List {
                ForEach(filtered) { invoice in
                    NavigationLink(value: InvoiceRoute(id: invoice.id)) {
                        InvoiceRow(invoice: invoice, today: today)
                    }
                    .brandRow()
                }
            }
            .listStyle(.insetGrouped)
            .brandListBackground()
            .overlay {
                if invoices.isEmpty {
                    EmptyStateView(title: "No \(filter == .all ? "" : filter.title.lowercased() + " ")invoices",
                                   systemImage: "doc.text")
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        } else if let loadError {
            ErrorStateView(message: loadError) { Task { await load() } }
        } else {
            LoadingStateView(text: "Loading invoices…")
        }
    }

    private func load(quiet: Bool = false) async {
        do {
            let status = filter == .all ? nil : filter.rawValue
            if let companyId {
                // Invoices linked to the client, plus older ones not linked to any client whose
                // Bill To name matches the client's name.
                async let linkedRequest = session.api.invoices(status: status, companyId: companyId)
                async let everyRequest = session.api.invoices(status: status)
                let linked = try await linkedRequest
                let every = try await everyRequest
                let name = session.clients.client(id: companyId)?.name?.trimmed.lowercased()
                let byName = every.filter { invoice in
                    guard invoice.companyId == nil, let name, !name.isEmpty else { return false }
                    return invoice.billToName?.trimmed.lowercased() == name
                }
                let linkedIds = Set(linked.map(\.id))
                invoices = (linked + byName.filter { !linkedIds.contains($0.id) })
                    .sorted { ($0.number ?? 0) > ($1.number ?? 0) }
            } else {
                invoices = try await session.api.invoices(status: status)
            }
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if invoices == nil { loadError = message } else if !quiet { errorMessage = message }
        }
    }
}

struct InvoiceRow: View {
    let invoice: Invoice
    let today: String

    var body: some View {
        let pastDue = invoice.isPastDue(today: today)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(invoice.numberText)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(pastDue ? Brand.danger : Brand.ink)
                Spacer()
                Text(Fmt.money(invoice.total))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(pastDue ? Brand.danger : .primary)
                InvoiceStatusPill(invoice: invoice, today: today)
            }
            Text(invoice.billToName ?? "—")
                .font(.body)
                .lineLimit(1)
            HStack {
                if let date = Fmt.longDay(invoice.invoiceDate) {
                    Text(date)
                }
                if let due = Fmt.longDay(invoice.dueDate), invoice.statusKind == .sent {
                    Text("Due \(due)")
                        .foregroundStyle(pastDue ? Brand.danger : Brand.secondaryText)
                }
                if invoice.needsPrice == true {
                    Text("Needs price").foregroundStyle(Brand.danger)
                }
            }
            .font(.caption)
            .foregroundStyle(Brand.secondaryText)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Invoice detail (admin)

struct InvoiceDetailView: View {
    let invoiceId: String

    @Environment(AppSession.self) private var session

    @State private var invoice: Invoice?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var working = false

    @State private var showSent = false
    @State private var sentTo = ""
    @State private var showPaid = false
    @State private var confirmVoid = false
    @State private var confirmDraft = false

    var body: some View {
        Group {
            if let invoice {
                content(invoice)
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading invoice…")
            }
        }
        .background(Brand.background)
        .navigationTitle(invoice.map { "Invoice \($0.numberText)" } ?? "Invoice")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .task(id: invoiceId) { await load() }
        .errorAlert($errorMessage)
        .alert("Mark sent", isPresented: $showSent) {
            TextField("Sent to (email or name)", text: $sentTo)
                .textInputAutocapitalization(.never)
            Button("Mark sent") {
                Task { await update(["status": "sent", "sent_to": sentTo.trimmed]) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Who was it sent to?")
        }
        .sheet(isPresented: $showPaid) {
            if let invoice {
                MarkPaidView(total: invoice.total ?? 0) { amount, date in
                    showPaid = false
                    Task {
                        await update(["status": "paid", "paid_amount": amount,
                                      "paid_at": ISO8601DateFormatter().string(from: date)])
                    }
                }
            }
        }
        .confirmationDialog("Void this invoice?", isPresented: $confirmVoid, titleVisibility: .visible) {
            Button("Void invoice", role: .destructive) { Task { await update(["status": "void"]) } }
        } message: {
            Text("The number is kept and never reused.")
        }
        .confirmationDialog("Move back to draft?", isPresented: $confirmDraft, titleVisibility: .visible) {
            Button("Back to draft") { Task { await update(["status": "draft"]) } }
        } message: {
            Text("This clears the sent and paid details.")
        }
    }

    @ViewBuilder
    private func content(_ inv: Invoice) -> some View {
        let today = Fmt.today
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(inv.numberText)
                            .font(.title2.weight(.bold).monospacedDigit())
                        Spacer()
                        InvoiceStatusPill(invoice: inv, today: today)
                    }
                    Text(Fmt.money(inv.total))
                        .font(.title.weight(.bold).monospacedDigit())
                        .foregroundStyle(inv.isPastDue(today: today) ? Brand.danger : Brand.ink)
                    if inv.needsPrice == true {
                        Text("Needs a price: set the delivery's final price and the draft updates.")
                            .font(.footnote)
                            .foregroundStyle(Brand.danger)
                    }
                }
                .padding(.vertical, 4)
            }
            .brandRow()

            Section {
                NavigationLink {
                    InvoicePDFView(invoiceId: inv.id, number: inv.number)
                } label: {
                    Label("View PDF", systemImage: "doc.richtext")
                        .font(.headline)
                }
            }
            .brandRow()

            Section("Bill to") {
                Text(inv.billToName ?? "—").font(.headline)
                DetailRow(title: "Attention", value: inv.billToAttn)
                if let address = inv.billToAddress?.nilIfBlank {
                    Text(address).foregroundStyle(Brand.secondaryText)
                }
                DetailRow(title: "Email", value: inv.billToEmail)
            }
            .brandRow()

            Section("Dates") {
                DetailRow(title: "Invoice date", value: Fmt.longDay(inv.invoiceDate))
                if let start = inv.periodStart, let end = inv.periodEnd, start != end {
                    DetailRow(title: "Period", value: "\(Fmt.longDay(start) ?? start) – \(Fmt.longDay(end) ?? end)")
                }
                DetailRow(title: "Due", value: Fmt.longDay(inv.dueDate))
                DetailRow(title: "Sent", value: Fmt.dateTime(inv.sentAt))
                DetailRow(title: "Sent to", value: inv.sentTo)
                DetailRow(title: "Paid", value: Fmt.dateTime(inv.paidAt))
                DetailRow(title: "Paid amount", value: inv.paidAmount.map { Fmt.money($0) })
                DetailRow(title: "Voided", value: Fmt.dateTime(inv.voidedAt))
            }
            .brandRow()

            Section("Lines") {
                let lines = inv.lines ?? []
                if lines.isEmpty {
                    Text("No lines.").foregroundStyle(Brand.secondaryText)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let date = Fmt.longDay(line.date) {
                                Text(date)
                                    .font(.caption)
                                    .foregroundStyle(Brand.secondaryText)
                            }
                            Text(line.description ?? "")
                                .font(.subheadline)
                            let extras = [
                                line.miles.map { Fmt.miles($0) },
                                line.extra.map { "\(inv.extraColLabel ?? "Extra"): \($0)" },
                            ].compactMap { $0 }
                            if !extras.isEmpty {
                                Text(extras.joined(separator: " • "))
                                    .font(.caption)
                                    .foregroundStyle(Brand.secondaryText)
                            }
                        }
                        Spacer()
                        Text(Fmt.money(line.amount))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle((line.amount ?? 0) < 0 ? Brand.limeText : .primary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .brandRow()

            Section("Totals") {
                LabeledContent("Subtotal", value: Fmt.money(inv.subtotal))
                if let credits = inv.credits, credits != 0 {
                    LabeledContent("Credits", value: Fmt.money(credits))
                }
                LabeledContent {
                    Text(Fmt.money(inv.total)).font(.headline)
                } label: {
                    Text("Total").font(.headline)
                }
            }
            .brandRow()

            if let notes = inv.notes?.nilIfBlank {
                Section("Notes") { Text(notes) }
                    .brandRow()
            }

            actions(inv)
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .refreshable { await load() }
    }

    @ViewBuilder
    private func actions(_ inv: Invoice) -> some View {
        let status = inv.statusKind
        Section {
            if status == .draft {
                Button("Mark sent") {
                    sentTo = inv.billToEmail ?? ""
                    showSent = true
                }
                .buttonStyle(PrimaryButtonStyle())
            }
            if status == .draft || status == .sent {
                Button("Mark paid") { showPaid = true }
                    .buttonStyle(LimeButtonStyle())
            }
            if status == .sent || status == .paid || status == .void {
                Button("Back to draft") { confirmDraft = true }
                    .buttonStyle(PrimaryButtonStyle(fill: Brand.steel, text: .white))
            }
            if status != .void {
                Button("Void", role: .destructive) { confirmVoid = true }
                    .buttonStyle(PrimaryButtonStyle(fill: Brand.danger, text: .white))
            }
        } footer: {
            Text("Create and edit invoices in the invoice app.")
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
        .listRowSeparator(.hidden)
        .disabled(working)
    }

    private func load() async {
        do {
            invoice = try await session.api.invoice(id: invoiceId)
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if invoice == nil { loadError = message } else { errorMessage = message }
        }
    }

    private func update(_ body: JSONBody) async {
        working = true
        defer { working = false }
        do {
            invoice = try await session.api.updateInvoice(id: invoiceId, body)
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

struct MarkPaidView: View {
    let total: Double
    let onSave: (Double, Date) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var amountText = ""
    @State private var date = Date()

    private var amount: Double? {
        Double(amountText.trimmed.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: ""))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Amount")
                        Spacer()
                        TextField("Amount", text: $amountText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    DatePicker("Paid on", selection: $date, in: ...Date(), displayedComponents: .date)
                }
                .brandRow()
            }
            .brandListBackground()
            .navigationTitle("Mark paid")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let amount { onSave(amount, date) }
                    }
                    .disabled(amount == nil)
                }
            }
            .onAppear {
                amountText = total.formatted(.number.precision(.fractionLength(2)).grouping(.never))
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - PDF

struct InvoicePDFView: View {
    let invoiceId: String
    let number: Int?

    @Environment(AppSession.self) private var session
    @State private var fileURL: URL?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let fileURL {
                PDFKitView(url: fileURL)
                    .ignoresSafeArea(edges: .bottom)
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Downloading PDF…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Invoice \(number.map { "#\($0)" } ?? "")")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            if let fileURL {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: fileURL) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .task { if fileURL == nil { await load() } }
    }

    private func load() async {
        loadError = nil
        do {
            fileURL = try await session.api.invoicePDF(id: invoiceId, number: number)
        } catch {
            if let message = userMessage(for: error) { loadError = message }
        }
    }
}

struct PDFKitView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .secondarySystemBackground
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}
#endif
