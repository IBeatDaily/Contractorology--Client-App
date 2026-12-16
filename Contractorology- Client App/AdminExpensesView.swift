#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (ExpensesView.swift): the yearly card with category tiles, income by
// client, the year's mileage, and the transactions, now from GET /expenses and GET /expenses/summary.

import SwiftUI

struct ExpensesView: View {
    @State private var showingEditor = false
    @State private var expenseBeingEdited: Expense?
    @State private var showingTaxExport = false
    @State private var searchText = ""
    /// The search field is active (Find, ⌘F, on the Mac).
    @State private var isSearching = false
    @State private var path: [ExpenseCategory] = []
    // Always opens on the current year, so the card never reopens on a stale year.
    @State private var selectedYear = Calendar.current.component(.year, from: .now)
    @State private var toDelete: Expense?
    @State private var recentlyDeleted: ExpenseStore.DeletedExpense?
    @State private var errorMessage: String?

    private var store: ExpenseStore { .shared }

    var body: some View {
        let all = store.expenses
        let yearExpenses = all.filter { $0.year == selectedYear }
        let shown = visible(all, yearExpenses)
        let lastShownID = shown.last?.id
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let error = store.lastError {
                        Label(error, systemImage: Connectivity.shared.isOnline ? "exclamationmark.icloud" : "icloud.slash")
                            .font(.caption)
                            .foregroundStyle(Connectivity.shared.isOnline ? Brand.danger : Brand.secondaryText)
                    }

                    ExpenseYearlySummary(
                        expenses: yearExpenses,
                        income: store.summaries[selectedYear]?.income?.total,
                        selectedYear: $selectedYear,
                        yearChoices: yearChoices(all),
                        path: $path
                    )

                    // Paid income for the same year, by client.
                    IncomeByClientSection(year: selectedYear, summary: store.summaries[selectedYear])

                    // Portal mileage for the same year; information only, no totals change.
                    MileageYearSection(year: selectedYear)

                    VStack(alignment: .leading, spacing: 10) {
                        Text(searchText.isEmpty ? "\(String(selectedYear)) Transactions" : "Search Results (All Years)")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Brand.ink)

                        if shown.isEmpty {
                            if !store.hasLoaded && store.isRefreshing {
                                LoadingStateView(text: "Loading expenses…")
                            } else {
                                ContentUnavailableView(
                                    searchText.isEmpty ? "No expenses in \(String(selectedYear))" : "No matching expenses",
                                    systemImage: "creditcard",
                                    description: Text(searchText.isEmpty ? "Add an expense to get started." : "Try another search.")
                                )
                            }
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(shown) { expense in
                                    Button {
                                        edit(expense)
                                    } label: {
                                        ExpenseRow(expense: expense)
                                            .padding(.horizontal, 12)
                                    }
                                    .buttonStyle(.plain)
                                    .expenseRowActions(for: expense, onEdit: edit, onDelete: { toDelete = $0 })
                                    .overlay(alignment: .bottom) {
                                        if expense.id != lastShownID {
                                            Divider().padding(.leading, 66)
                                        }
                                    }
                                }
                            }
                            .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Brand.background)
            .navigationTitle("Expenses")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .navigationDestination(for: ExpenseCategory.self) { category in
                CategoryExpensesView(
                    category: category,
                    year: selectedYear,
                    expenses: store.expenses,
                    onSelectExpense: edit,
                    onDeleteExpense: { toDelete = $0 }
                )
            }
            .searchable(text: $searchText, isPresented: $isSearching, prompt: "Search expenses")
            .macCommands(new: {
                                expenseBeingEdited = nil
                                showingEditor = true
                            },
                         refresh: { Task { await refresh(full: true) } },
                         find: $isSearching)
            .refreshable { await refresh(full: true) }
            .task { await refresh(full: false) }
            .task(id: selectedYear) { await store.loadSummary(year: selectedYear) }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Export Tax Summary", systemImage: "square.and.arrow.up") {
                        showingTaxExport = true
                    }
                    Button("Add Expense", systemImage: "plus") {
                        expenseBeingEdited = nil
                        showingEditor = true
                    }
                    .accessibilityIdentifier("addExpenseButton")
                }
            }
            .sheet(isPresented: $showingEditor, onDismiss: { expenseBeingEdited = nil }) {
                AddExpenseView(expense: expenseBeingEdited)
            }
            .sheet(isPresented: $showingTaxExport) {
                ExpenseTaxExportView(expenses: store.expenses)
            }
            .confirmationDialog(
                "Delete this expense?",
                isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                titleVisibility: .visible,
                presenting: toDelete
            ) { expense in
                Button("Delete", role: .destructive) {
                    recentlyDeleted = store.delete(expense)
                    toDelete = nil
                }
            } message: { expense in
                Text("\(expense.title ?? "This expense") (\(Fmt.money(expense.amount))) and its receipt will be removed.")
            }
            .task(id: recentlyDeleted?.id) {
                guard recentlyDeleted != nil else { return }
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { recentlyDeleted = nil }
            }
            .overlay(alignment: .bottom) {
                if let deleted = recentlyDeleted {
                    UndoBanner(text: "Expense deleted") {
                        store.undoDelete(deleted)
                        recentlyDeleted = nil
                    }
                }
            }
            .animation(.default, value: recentlyDeleted == nil)
            .errorAlert($errorMessage)
        }
    }

    private func refresh(full: Bool) async {
        async let expenses: Void = store.refresh(full: full)
        async let summary: Void = store.loadSummary(year: selectedYear)
        async let settings: Void = FinanceSettingsStore.shared.refresh()
        _ = await (expenses, summary, settings)
    }

    private func yearChoices(_ all: [Expense]) -> [Int] {
        let current = Calendar.current.component(.year, from: .now)
        return Array(Set(all.compactMap(\.year) + [current])).sorted(by: >)
    }

    /// The selected year's expenses; a search looks through every year.
    private func visible(_ all: [Expense], _ yearExpenses: [Expense]) -> [Expense] {
        let query = searchText.trimmed
        guard !query.isEmpty else { return yearExpenses }
        return all.filter {
            ($0.title ?? "").localizedCaseInsensitiveContains(query)
                || $0.categoryKind.rawValue.localizedCaseInsensitiveContains(query)
                || ($0.notes ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private func edit(_ expense: Expense) {
        expenseBeingEdited = expense
        showingEditor = true
    }
}

// MARK: - Income by client

/// "Income by client" under the yearly card: paid invoices in the year, from the portal's summary.
private struct IncomeByClientSection: View {
    let year: Int
    let summary: ExpenseSummary?

    var body: some View {
        let rows = (summary?.income?.byClient ?? []).filter { ($0.total ?? 0) != 0 }
        VStack(alignment: .leading, spacing: 10) {
            Text("Income by client")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Brand.ink)
            VStack(spacing: 0) {
                if summary == nil {
                    Text(Connectivity.shared.isOnline ? "Loading…" : "Income shows once the portal can be reached.")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else if rows.isEmpty {
                    Text("No paid invoices in \(String(year)).")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name?.nilIfBlank ?? "No client")
                                    .font(.subheadline.weight(.semibold))
                                let count = row.invoices ?? 0
                                Text("\(count) paid \(count == 1 ? "invoice" : "invoices")")
                                    .font(.caption)
                                    .foregroundStyle(Brand.secondaryText)
                            }
                            Spacer()
                            Text(Fmt.money(row.total))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .overlay(alignment: .bottom) {
                            if index < rows.count - 1 { Divider().padding(.leading, 12) }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

// MARK: - Yearly card

private struct ExpenseYearlySummary: View {
    let expenses: [Expense]
    /// Money collected from invoices paid during the selected year (nil until the portal answers).
    let income: Double?
    @Binding var selectedYear: Int
    let yearChoices: [Int]
    @Binding var path: [ExpenseCategory]

    private var currentYear: Int { Calendar.current.component(.year, from: .now) }
    private var earliestYear: Int { yearChoices.min() ?? currentYear }
    private var total: Double { expenses.reduce(0) { $0 + ($1.amount ?? 0) } }

    var body: some View {
        // Group once instead of filtering all expenses again for each category tile.
        let categoryTotals = expenses.reduce(into: [ExpenseCategory: Double]()) { $0[$1.categoryKind, default: 0] += $1.amount ?? 0 }
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("YEARLY TOTAL")
                        .font(.caption.weight(.semibold))
                        .tracking(1.2)
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Button {
                        selectedYear -= 1
                    } label: {
                        Image(systemName: "chevron.left")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedYear <= earliestYear)
                    .opacity(selectedYear <= earliestYear ? 0.35 : 1)
                    .accessibilityLabel("Previous year")

                    Menu {
                        ForEach(yearChoices, id: \.self) { year in
                            Button {
                                selectedYear = year
                            } label: {
                                if year == selectedYear {
                                    Label(String(year), systemImage: "checkmark")
                                } else {
                                    Text(String(year))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "calendar")
                            Text(String(selectedYear))
                        }
                        .font(.caption.weight(.semibold))
                        .fixedSize()
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .accessibilityLabel("Select expense year")

                    Button {
                        selectedYear += 1
                    } label: {
                        Image(systemName: "chevron.right")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedYear >= currentYear)
                    .opacity(selectedYear >= currentYear ? 0.35 : 1)
                    .accessibilityLabel("Next year")
                }
                .foregroundStyle(.white)
                Text(Fmt.money(total))
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text("\(expenses.count) \(expenses.count == 1 ? "expense" : "expenses")")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }

            // Income from paid invoices against this year's expenses.
            HStack(spacing: 10) {
                summaryTile("Income (paid invoices)", value: income)
                summaryTile((income ?? 0) - total < 0 ? "Loss" : "Profit", value: income.map { $0 - total })
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(ExpenseCategory.allCases) { category in
                    Button {
                        path.append(category)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: category.symbol)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(category.rawValue)
                                    .font(.caption)
                                    .lineLimit(1)
                                Text(Fmt.money(categoryTotals[category] ?? 0))
                                    .font(.subheadline.weight(.semibold))
                                    .monospacedDigit()
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        .foregroundStyle(.white)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [Brand.navy, Color(hex: 0x2A4370)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
    }

    private func summaryTile(_ title: String, value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value.map { Fmt.money($0) } ?? "—")
                .font(.headline)
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - One category, month by month

private struct CategoryExpensesView: View {
    let category: ExpenseCategory
    let year: Int
    let expenses: [Expense]
    let onSelectExpense: (Expense) -> Void
    let onDeleteExpense: (Expense) -> Void
    @State private var selectedMonthStart: Date

    init(category: ExpenseCategory, year: Int, expenses: [Expense],
         onSelectExpense: @escaping (Expense) -> Void, onDeleteExpense: @escaping (Expense) -> Void) {
        self.category = category
        self.year = year
        self.expenses = expenses
        self.onSelectExpense = onSelectExpense
        self.onDeleteExpense = onDeleteExpense
        _selectedMonthStart = State(initialValue: Self.initialMonth(for: category, year: year, expenses: expenses))
    }

    nonisolated private static func date(_ expense: Expense) -> Date? { PortalDay.date(expense.date) }

    /// Opens on the current month for the current year. For past years, opens on the latest month that has
    /// expenses in this category, or December if there are none.
    private static func initialMonth(for category: ExpenseCategory, year: Int, expenses: [Expense]) -> Date {
        let calendar = Calendar.current
        let now = Date()
        if year == calendar.component(.year, from: now) {
            return calendar.dateInterval(of: .month, for: now)?.start ?? now
        }
        let latest = expenses
            .filter { $0.categoryKind == category && $0.year == year }
            .compactMap(date)
            .max()
        let fallback = calendar.date(from: DateComponents(year: year, month: 12, day: 1)) ?? now
        let month = latest ?? fallback
        return calendar.dateInterval(of: .month, for: month)?.start ?? month
    }

    private var allCategoryExpenses: [Expense] {
        expenses.filter { $0.categoryKind == category }
    }

    private var monthExpenses: [Expense] {
        guard let next = Calendar.current.date(byAdding: .month, value: 1, to: selectedMonthStart) else { return [] }
        return allCategoryExpenses.filter {
            guard let date = Self.date($0) else { return false }
            return date >= selectedMonthStart && date < next
        }
    }

    private var selectedYearTotal: Double {
        let year = Calendar.current.component(.year, from: selectedMonthStart)
        return allCategoryExpenses.filter { $0.year == year }.reduce(0) { $0 + ($1.amount ?? 0) }
    }

    private var currentMonthStart: Date {
        Calendar.current.dateInterval(of: .month, for: .now)?.start ?? .now
    }

    /// Months that have expenses in this category, plus the current and selected months.
    private var monthChoices: [Date] {
        let calendar = Calendar.current
        let stored = allCategoryExpenses.compactMap(Self.date).compactMap { calendar.dateInterval(of: .month, for: $0)?.start }
        return Array(Set(stored + [currentMonthStart, selectedMonthStart])).sorted(by: >)
    }

    var body: some View {
        let shown = monthExpenses
        let total = shown.reduce(0) { $0 + ($1.amount ?? 0) }
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    // Borderless styles keep each control independently tappable inside a List row.
                    HStack {
                        Button {
                            shiftMonth(by: -1)
                        } label: {
                            Image(systemName: "chevron.left").frame(width: 28, height: 28)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Previous month")

                        Spacer()

                        Menu {
                            ForEach(monthChoices, id: \.self) { month in
                                Button {
                                    selectedMonthStart = month
                                } label: {
                                    if month == selectedMonthStart {
                                        Label(month.formatted(.dateTime.month(.wide).year()), systemImage: "checkmark")
                                    } else {
                                        Text(month.formatted(.dateTime.month(.wide).year()))
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "calendar")
                                Text(selectedMonthStart.formatted(.dateTime.month(.wide).year()))
                                    .lineLimit(1)
                            }
                            .font(.subheadline.weight(.semibold))
                            .fixedSize()
                        }
                        .menuStyle(.button)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Select month")
                        .accessibilityValue(selectedMonthStart.formatted(.dateTime.month(.wide).year()))

                        Spacer()

                        Button {
                            shiftMonth(by: 1)
                        } label: {
                            Image(systemName: "chevron.right").frame(width: 28, height: 28)
                        }
                        .buttonStyle(.borderless)
                        .disabled(selectedMonthStart >= currentMonthStart)
                        .accessibilityLabel("Next month")
                    }
                    .tint(Brand.tint)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(Fmt.money(total))
                            .font(.system(.largeTitle, design: .rounded, weight: .bold))
                            .monospacedDigit()
                        Text("\(shown.count) \(shown.count == 1 ? "expense" : "expenses") · \(String(Calendar.current.component(.year, from: selectedMonthStart))) total \(Fmt.money(selectedYearTotal))")
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            }
            .brandRow()

            Section("Transactions") {
                if shown.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: category.symbol)
                            .font(.title2)
                            .foregroundStyle(Brand.secondaryText)
                        Text("No expenses in \(selectedMonthStart.formatted(.dateTime.month(.wide).year()))")
                            .font(.headline)
                        Text("Use the arrows or the calendar menu to view other months.")
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                } else {
                    ForEach(shown) { expense in
                        Button {
                            onSelectExpense(expense)
                        } label: {
                            ExpenseRow(expense: expense)
                        }
                        .buttonStyle(.plain)
                        .expenseRowActions(for: expense, onEdit: onSelectExpense, onDelete: onDeleteExpense)
                    }
                }
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle(category.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
    }

    private func shiftMonth(by amount: Int) {
        let calendar = Calendar.current
        guard let newMonth = calendar.date(byAdding: .month, value: amount, to: selectedMonthStart) else { return }
        let monthStart = calendar.dateInterval(of: .month, for: newMonth)?.start ?? newMonth
        guard monthStart <= currentMonthStart else { return }
        selectedMonthStart = monthStart
    }
}

// MARK: - Row and its actions

/// Swipe to delete plus the Share / Edit / Delete menu on every expense list. Delete asks first.
private struct ExpenseRowActions: ViewModifier {
    let expense: Expense
    let onEdit: (Expense) -> Void
    let onDelete: (Expense) -> Void
    @State private var sharing = false

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing) {
                Button("Delete", systemImage: "trash", role: .destructive) { onDelete(expense) }
            }
            .contextMenu {
                if expense.receipt != nil {
                    Button("AirDrop / Share Receipt", systemImage: "square.and.arrow.up") { shareReceipt() }
                }
                Button("Edit Expense", systemImage: "pencil") { onEdit(expense) }
                Button("Delete", systemImage: "trash", role: .destructive) { onDelete(expense) }
            }
    }

    private func shareReceipt() {
        guard !sharing else { return }
        sharing = true
        Task {
            defer { sharing = false }
            if let url = try? await ExpenseStore.shared.receiptFile(for: expense) {
                ShareSheet.present(items: [url]) {}
            }
        }
    }
}

private extension View {
    func expenseRowActions(for expense: Expense, onEdit: @escaping (Expense) -> Void,
                           onDelete: @escaping (Expense) -> Void) -> some View {
        modifier(ExpenseRowActions(expense: expense, onEdit: onEdit, onDelete: onDelete))
    }
}

private struct ExpenseRow: View {
    let expense: Expense

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: expense.categoryKind.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Brand.tint)
                .frame(width: 42, height: 42)
                .background(Brand.tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 4) {
                Text(expense.title ?? "Expense")
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(expense.category ?? expense.categoryKind.rawValue)
                    Text("·")
                    Text(Fmt.longDay(expense.date) ?? "")
                    if expense.receipt != nil {
                        Image(systemName: "paperclip")
                            .foregroundStyle(Brand.tint)
                            .accessibilityLabel("Has a receipt")
                    }
                    if expense.id.hasPrefix(ExpenseStore.localPrefix) {
                        Image(systemName: "icloud.and.arrow.up")
                            .accessibilityLabel("Waiting to upload")
                    }
                }
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
            }
            Spacer(minLength: 8)
            Text(Fmt.money(expense.amount))
                .font(.headline.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Mileage for the year

/// The portal's mileage for one period, priced with the IRS rates from App settings (information only).
nonisolated struct MileageEstimate: Hashable, Sendable {
    struct Month: Hashable, Sendable {
        /// `YYYY-MM`
        var key: String
        var miles: Double
    }

    struct Line: Hashable, Sendable {
        var day: String
        var miles: Double
        var purpose: String
        var centsPerMile: Double?
        var estimate: Double
    }

    var totalMiles: Double
    var days: Int
    var months: [Month]
    var lines: [Line]
    var totalEstimate: Double

    static let note = "Estimate only. You can use the standard mileage rate or actual vehicle costs (gas, repairs, insurance) for the truck, not both. Ask your tax preparer which is better."

    @MainActor
    init(summary: MileageSummary, rates: [MileageRateSetting]) {
        let trips = (summary.trips ?? []).sorted { $0.day < $1.day }
        lines = trips.map { trip in
            let rate = rates.filter { $0.start <= trip.day }.max { $0.start < $1.start }
            // Each trip is rounded to the cent, so the lines always add up to the total.
            let estimate = ((trip.effectiveMiles * (rate?.centsPerMile ?? 0)).rounded()) / 100
            return Line(day: trip.day, miles: trip.effectiveMiles, purpose: trip.purpose ?? "",
                        centsPerMile: rate?.centsPerMile, estimate: estimate)
        }
        totalEstimate = lines.reduce(0) { $0 + $1.estimate }
        totalMiles = summary.totalMiles ?? lines.reduce(0) { $0 + $1.miles }
        days = summary.days ?? Set(lines.map(\.day)).count
        var byMonth = summary.byMonth ?? [:]
        if summary.byMonth == nil {
            for line in lines where line.day.count >= 7 {
                byMonth[String(line.day.prefix(7)), default: 0] += line.miles
            }
        }
        months = byMonth.map { Month(key: $0.key, miles: $0.value) }.sorted { $0.key < $1.key }
    }

    /// The Mileage section of the tax summary.
    static func milesText(_ miles: Double) -> String {
        miles.formatted(.number.precision(.fractionLength(1)))
    }
}

/// Loads the portal's mileage for one period, showing the last copy saved on the phone while it updates
/// and when the portal can't be reached.
@Observable
final class MileageLoader {
    enum Status: Equatable {
        case idle, loading, loaded, failed
    }

    private struct Entry: Codable {
        var fetchedAt: Date
        var summary: MileageSummary
    }

    private(set) var summary: MileageSummary?
    private(set) var fetchedAt: Date?
    private(set) var status: Status = .idle

    func load(from: String, to: String) async {
        let name = "mileage-\(from)_\(to)"
        let cached = OfflineCache.finance(Entry.self, name: name)
        summary = cached?.summary
        fetchedAt = cached?.fetchedAt
        status = .loading
        do {
            let query = [URLQueryItem(name: "from", value: from), URLQueryItem(name: "to", value: to)]
            let fresh: MileageSummary = try await APIClient.shared.send(.get, "/mileage", query: query)
            guard !Task.isCancelled else { return }
            let entry = Entry(fetchedAt: .now, summary: fresh)
            OfflineCache.saveFinance(entry, name: name)
            summary = fresh
            fetchedAt = entry.fetchedAt
            status = .loaded
        } catch {
            // A newer period was picked; that load takes over.
            guard !Task.isCancelled else { return }
            status = .failed
        }
    }
}

/// "As of Dec 12, 3:42 PM", "Updating…" or "Couldn't update mileage", in small gray text.
struct MileageStatusLine: View {
    let loader: MileageLoader

    var body: some View {
        HStack(spacing: 6) {
            if loader.status == .loading {
                ProgressView().controlSize(.small)
                Text("Updating…")
            } else if loader.status == .failed {
                Text("Couldn't update mileage")
            }
            if let fetchedAt = loader.fetchedAt {
                Text("As of \(fetchedAt, format: .dateTime.month(.abbreviated).day().hour().minute())")
            }
        }
        .font(.caption)
        .foregroundStyle(Brand.secondaryText)
    }
}

/// The Mileage section under the yearly card. Information only: it doesn't change the income, expense or
/// profit totals.
private struct MileageYearSection: View {
    let year: Int
    @State private var loader = MileageLoader()

    private var from: String { "\(String(year))-01-01" }
    private var to: String { "\(String(year))-12-31" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(String(year)) Mileage")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Brand.ink)
            content
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
        }
        .task(id: from) { await loader.load(from: from, to: to) }
    }

    @ViewBuilder
    private var content: some View {
        if let summary = loader.summary {
            let estimate = MileageEstimate(summary: summary, rates: FinanceSettingsStore.shared.mileageRates)
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    stat("Business miles", value: "\(MileageEstimate.milesText(estimate.totalMiles)) mi")
                    Spacer()
                    stat("Days logged", value: estimate.days.formatted())
                }
                if estimate.months.isEmpty {
                    Text("No miles logged in \(String(year)).")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                } else {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        ForEach(estimate.months, id: \.key) { month in
                            GridRow {
                                Text(Fmt.month(month.key))
                                Text("\(MileageEstimate.milesText(month.miles)) mi")
                                    .monospacedDigit()
                                    .gridColumnAlignment(.trailing)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            .font(.subheadline)
                        }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Standard mileage estimate")
                            .font(.subheadline)
                        Spacer()
                        Text(Fmt.money(estimate.totalEstimate))
                            .font(.headline)
                            .monospacedDigit()
                    }
                    Text(MileageEstimate.note)
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                MileageStatusLine(loader: loader)
            }
        } else if loader.status == .failed {
            Text("Couldn't update mileage")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading mileage…")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
    }

    private func stat(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
