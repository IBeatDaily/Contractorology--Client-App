#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (ExpenseTaxExportView.swift). The spreadsheet is the portal's
// GET /expenses/export.csv; the PDF summary is drawn on the phone from the same expenses and mileage.

import SwiftUI
import UniformTypeIdentifiers

struct ExpenseTaxExportView: View {
    @Environment(\.dismiss) private var dismiss
    let expenses: [Expense]

    @State private var startDate = Calendar.current.date(
        from: Calendar.current.dateComponents([.year], from: Date())
    ) ?? Date()
    @State private var endDate = Date()
    @State private var selectedCategory: ExpenseCategory?
    @State private var isExporting = false
    @State private var exportData = Data()
    @State private var exportType: UTType = .commaSeparatedText
    @State private var exportName = "Expense Tax Summary"
    @State private var exportError: String?
    @State private var isDownloading = false
    @State private var mileageLoader = MileageLoader()
    /// Expense changes still in the outbox after waiting; asks whether to export without them.
    @State private var missingExpenseCount = 0
    @State private var pendingCSVAction: CSVAction?

    private enum CSVAction {
        case share, save
    }

    private var fromDay: String { PortalDay.string(startDate) }
    private var toDay: String { PortalDay.string(endDate) }

    private var matchingExpenses: [Expense] {
        expenses
            .filter { expense in
                guard let day = expense.date?.prefix(10) else { return false }
                return day >= fromDay && day <= toDay
                    && (selectedCategory == nil || expense.categoryKind == selectedCategory)
            }
            .sorted { ($0.date ?? "") < ($1.date ?? "") }
    }

    private var total: Double {
        matchingExpenses.reduce(0) { $0 + ($1.amount ?? 0) }
    }

    /// The portal's mileage for the same dates, priced with the rates from App settings.
    private var mileage: MileageEstimate? {
        mileageLoader.summary.map { MileageEstimate(summary: $0, rates: FinanceSettingsStore.shared.mileageRates) }
    }

    private var hasContent: Bool {
        !matchingExpenses.isEmpty || !(mileage?.lines.isEmpty ?? true)
    }

    /// Everything the PDF summary shows, copied out so it can be drawn later.
    private var pdfSnapshot: TaxSummarySnapshot {
        let expenses = matchingExpenses
        let categories = ExpenseCategory.allCases.compactMap { category -> TaxSummarySnapshot.CategoryRow? in
            let items = expenses.filter { $0.categoryKind == category }
            guard !items.isEmpty else { return nil }
            return .init(name: category.rawValue, count: items.count, amount: items.reduce(0) { $0 + ($1.amount ?? 0) })
        }
        return TaxSummarySnapshot(
            rangeText: "\(startDate.formatted(date: .long, time: .omitted)) – \(endDate.formatted(date: .long, time: .omitted))",
            categoryText: selectedCategory?.rawValue ?? "All Categories",
            categories: categories,
            expenseCount: expenses.count,
            total: expenses.reduce(0) { $0 + ($1.amount ?? 0) },
            mileage: mileage
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Report range") {
                    DatePicker("From", selection: $startDate, displayedComponents: .date)
                    DatePicker("Through", selection: $endDate, in: startDate..., displayedComponents: .date)
                    Picker("Category", selection: $selectedCategory) {
                        Text("All Categories").tag(nil as ExpenseCategory?)
                        ForEach(ExpenseCategory.allCases) { category in
                            Text(category.rawValue).tag(Optional(category))
                        }
                    }
                }

                Section("Summary") {
                    LabeledContent("Expenses included", value: matchingExpenses.count.formatted())
                    LabeledContent("Total", value: Fmt.money(total))
                    Text("Exports a CSV spreadsheet or a PDF summary. You can AirDrop directly to your Mac or save to Files.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Mileage") {
                    mileageRows
                }
            }
            .navigationTitle("Tax Summary")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: "\(fromDay)|\(toDay)") {
                await mileageLoader.load(from: fromDay, to: toDay)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if isDownloading {
                        ProgressView()
                    } else {
                        Menu {
                            Button("Spreadsheet (CSV)", systemImage: "tablecells") {
                                Task { await startCSV(.share) }
                            }
                            // The PDF is drawn only when the share sheet asks for it.
                            ShareLink(
                                item: TaxSummaryPDFShareItem(snapshot: pdfSnapshot),
                                preview: SharePreview(TaxSummaryPDFShareItem.fileName)
                            ) {
                                Label("PDF Summary", systemImage: "doc.richtext")
                            }
                            .disabled(!hasContent)
                        } label: {
                            Label("AirDrop / Share", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Menu {
                        Button("Spreadsheet (CSV)", systemImage: "tablecells") {
                            Task { await startCSV(.save) }
                        }
                        Button("PDF Summary", systemImage: "doc.richtext") { preparePDFExport() }
                            .disabled(!hasContent)
                    } label: {
                        Label("Save File", systemImage: "folder")
                    }
                    .disabled(isDownloading)
                }
            }
            .fileExporter(
                isPresented: $isExporting,
                document: ExpenseExportFile(data: exportData),
                contentType: exportType,
                defaultFilename: exportName
            ) { result in
                if case .failure(let error) = result {
                    exportError = error.localizedDescription
                } else {
                    dismiss()
                }
            }
            .alert("Couldn’t Export Report", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("OK") { exportError = nil }
            } message: {
                Text(exportError ?? "")
            }
            .alert(
                missingExpenseCount == 1
                    ? "1 expense change hasn't reached the portal"
                    : "\(missingExpenseCount) expense changes haven't reached the portal",
                isPresented: Binding(get: { pendingCSVAction != nil }, set: { if !$0 { pendingCSVAction = nil } }),
                presenting: pendingCSVAction
            ) { action in
                Button("Export Anyway") { Task { await runCSV(action) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The spreadsheet comes from the portal, so \(missingExpenseCount == 1 ? "it" : "they") won't be in it. "
                     + "Check the Outbox, or export anyway without \(missingExpenseCount == 1 ? "it" : "them").")
            }
        }
    }

    @ViewBuilder
    private var mileageRows: some View {
        if let mileage {
            LabeledContent("Business miles", value: "\(MileageEstimate.milesText(mileage.totalMiles)) mi")
            LabeledContent("Days logged", value: mileage.days.formatted())
            LabeledContent("Standard mileage estimate", value: Fmt.money(mileage.totalEstimate))
            VStack(alignment: .leading, spacing: 6) {
                Text(MileageEstimate.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                MileageStatusLine(loader: mileageLoader)
            }
        } else if mileageLoader.status == .failed {
            Text("Couldn't update mileage")
                .foregroundStyle(.secondary)
        } else {
            ProgressView()
        }
    }

    // MARK: CSV (from the portal)

    /// Expense changes still in the outbox, which the portal's spreadsheet wouldn't include.
    private static var waitingExpenseItems: [OutboxItem] {
        Outbox.shared.items.filter(\.action.isExpense)
    }

    /// Sends waiting expense changes first and waits up to 20 seconds for them. Returns how many are still
    /// waiting (0 when everything reached the portal). Stops early when none of them can go now.
    private func waitForExpenseUploads() async -> Int {
        Outbox.shared.resume()
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            let waiting = Self.waitingExpenseItems
            // Nothing left, a refused one (it won't go until it's fixed), or no connection: stop waiting.
            if waiting.isEmpty || waiting.contains(where: \.isBlocked) || !Connectivity.shared.isOnline { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return Self.waitingExpenseItems.count
    }

    /// Spreadsheet export: first waits for waiting expenses; if any are left, asks before going on.
    private func startCSV(_ action: CSVAction) async {
        isDownloading = true
        let missing = await waitForExpenseUploads()
        isDownloading = false
        guard missing == 0 else {
            missingExpenseCount = missing
            pendingCSVAction = action
            return
        }
        await runCSV(action)
    }

    private func runCSV(_ action: CSVAction) async {
        switch action {
        case .share: await shareCSV()
        case .save: await prepareCSVExport()
        }
    }

    /// GET /expenses/export.csv for the chosen dates and category. The spreadsheet needs the portal; offline,
    /// the PDF summary still works from the copy on the phone.
    private func downloadCSV() async -> URL? {
        isDownloading = true
        defer { isDownloading = false }
        do {
            return try await APIClient.shared.downloadFile(
                "/expenses/export.csv",
                query: ["from": fromDay, "to": toDay, "category": selectedCategory?.rawValue],
                fallbackName: "Expense Tax Summary.csv"
            )
        } catch {
            exportError = (userMessage(for: error) ?? "The spreadsheet couldn't be downloaded.")
                + " The PDF summary works offline."
            return nil
        }
    }

    private func shareCSV() async {
        guard let url = await downloadCSV() else { return }
        ShareSheet.present(items: [url]) {}
    }

    private func prepareCSVExport() async {
        guard let url = await downloadCSV(), let data = try? Data(contentsOf: url) else { return }
        exportData = data
        exportType = .commaSeparatedText
        exportName = url.deletingPathExtension().lastPathComponent
        isExporting = true
    }

    // MARK: PDF (drawn on the phone)

    private func preparePDFExport() {
        guard let data = renderTaxSummaryPDF(pdfSnapshot) else {
            exportError = "The PDF couldn't be created."
            return
        }
        exportData = data
        exportType = .pdf
        exportName = "Expense Tax Summary"
        isExporting = true
    }
}

/// The PDF is drawn only when the share sheet asks for it.
private struct TaxSummaryPDFShareItem: Transferable {
    static let fileName = "Expense Tax Summary.pdf"
    let snapshot: TaxSummarySnapshot

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { item in
            guard let data = await renderTaxSummaryPDF(item.snapshot) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

private struct ExpenseExportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText, .pdf] }
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - PDF summary

nonisolated struct TaxSummarySnapshot: Sendable {
    struct CategoryRow: Sendable {
        var name: String
        var count: Int
        var amount: Double
    }

    var rangeText: String
    var categoryText: String
    var categories: [CategoryRow]
    var expenseCount: Int
    var total: Double
    var mileage: MileageEstimate?
}

func renderTaxSummaryPDF(_ snap: TaxSummarySnapshot) -> Data? {
    let page = TaxSummaryPaper(snap: snap)
        .frame(width: 612)
        .frame(minHeight: 792, alignment: .top)
        .background(Color.white)
        .environment(\.colorScheme, .light)
    let renderer = ImageRenderer(content: page)
    let data = NSMutableData()
    renderer.render { size, draw in
        var box = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return }
        ctx.beginPDFPage(nil)
        draw(ctx)
        ctx.endPDFPage()
        ctx.closePDF()
    }
    return data.length > 0 ? data as Data : nil
}

/// The printed tax summary: expenses by category, then the mileage section.
private struct TaxSummaryPaper: View {
    let snap: TaxSummarySnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Expense Tax Summary")
                    .font(.system(size: 24, weight: .bold))
                Text(snap.rangeText)
                    .font(.system(size: 12))
                    .foregroundStyle(.gray)
                Text(snap.categoryText)
                    .font(.system(size: 12))
                    .foregroundStyle(.gray)
            }

            VStack(alignment: .leading, spacing: 8) {
                heading("Expenses")
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                    ForEach(snap.categories, id: \.name) { row in
                        GridRow {
                            Text(row.name)
                            Text("\(row.count)")
                                .gridColumnAlignment(.trailing)
                            amount(Fmt.money(row.amount))
                        }
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text("Total").bold()
                        Text("\(snap.expenseCount)").bold()
                        amount(Fmt.money(snap.total)).bold()
                    }
                }
                .font(.system(size: 12))
            }

            if let mileage = snap.mileage {
                VStack(alignment: .leading, spacing: 8) {
                    heading("Mileage")
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                        GridRow {
                            Text("Business miles")
                            amount("\(MileageEstimate.milesText(mileage.totalMiles)) mi")
                        }
                        GridRow {
                            Text("Days logged")
                            amount(mileage.days.formatted())
                        }
                        Divider().gridCellUnsizedAxes(.horizontal)
                        ForEach(mileage.months, id: \.key) { month in
                            GridRow {
                                Text(Fmt.month(month.key))
                                amount("\(MileageEstimate.milesText(month.miles)) mi")
                            }
                        }
                        Divider().gridCellUnsizedAxes(.horizontal)
                        GridRow {
                            Text("Standard mileage estimate").bold()
                            amount(Fmt.money(mileage.totalEstimate)).bold()
                        }
                    }
                    .font(.system(size: 12))
                    Text(MileageEstimate.note)
                        .font(.system(size: 10))
                        .foregroundStyle(.gray)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .foregroundStyle(.black)
        .padding(48)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
    }

    private func amount(_ text: String) -> some View {
        Text(text)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
#endif
