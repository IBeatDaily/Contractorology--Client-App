#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Expenses and receipts from the portal (GET /expenses, GET /expenses/summary), with a copy on the phone.
// Adding, editing, deleting and receipt uploads all go through the Outbox, so they work offline.

import Foundation
import Observation

@Observable
final class ExpenseStore {
    static let shared = ExpenseStore()

    /// The portal's expenses (not deleted), newest first.
    private(set) var serverExpenses: [Expense] = []
    /// GET /expenses/summary for each year looked at.
    private(set) var summaries: [Int: ExpenseSummary] = [:]
    private(set) var hasLoaded = false
    private(set) var isRefreshing = false
    private(set) var lastError: String?
    private(set) var lastSyncedAt: Date?

    /// Expenses deleted on the portal while the app was open, so Undo can show them again right away.
    @ObservationIgnored private var recentlyDeleted: [String: Expense] = [:]
    @ObservationIgnored private var serverTime: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private let api: APIClient

    private struct CacheFile: Codable {
        var version = 1
        var serverTime: String?
        var syncedAt: Date?
        var expenses: [Expense]
        var summaries: [Int: ExpenseSummary]
    }

    init(api: APIClient = .shared) {
        self.api = api
        if let cache = OfflineCache.finance(CacheFile.self, name: "expenses") {
            serverExpenses = cache.expenses
            summaries = cache.summaries
            serverTime = cache.serverTime
            lastSyncedAt = cache.syncedAt
            hasLoaded = true
        }
    }

    // MARK: - What the screens show

    /// The portal's expenses with every waiting change laid on top, newest date first.
    var expenses: [Expense] {
        var list = serverExpenses
        for item in Outbox.shared.items {
            switch item.action {
            case .expenseCreate(let create):
                if let index = list.firstIndex(where: { $0.clientRef == create.clientRef }) {
                    list[index] = Self.applying(JSONData.decode(create.body), to: list[index])
                } else {
                    var body = JSONData.decode(create.body)
                    body["id"] = Self.localPrefix + create.clientRef
                    body["created_at"] = APIClient.isoString(from: item.createdAt)
                    if let local = JSONData.value(Expense.self, from: body) { list.append(local) }
                }
            case .expensePatch(let patch):
                if let index = list.firstIndex(where: { Self.matches($0, patch.target) }) {
                    list[index] = Self.applying(JSONData.decode(patch.body), to: list[index])
                }
            case .expenseReceipt(let receipt):
                if let index = list.firstIndex(where: { Self.matches($0, receipt.target) }) {
                    list[index].receipt = ExpenseReceipt(name: receipt.name, contentType: receipt.contentType,
                                                         bytes: nil, url: nil)
                }
            case .expenseReceiptDelete(let target):
                if let index = list.firstIndex(where: { Self.matches($0, target) }) { list[index].receipt = nil }
            case .expenseDelete(let target):
                list.removeAll { Self.matches($0, target) }
            case .expenseRestore(let target):
                if !list.contains(where: { Self.matches($0, target) }),
                   let deleted = recentlyDeleted.values.first(where: { Self.matches($0, target) }) {
                    list.append(deleted)
                }
            default:
                break
            }
        }
        return list.sorted { ($0.date ?? "", $0.createdAt ?? "") > ($1.date ?? "", $1.createdAt ?? "") }
    }

    static let localPrefix = "local-"

    private static func matches(_ expense: Expense, _ target: OutboxExpenseTarget) -> Bool {
        if let id = target.expenseID, expense.id == id { return true }
        if let ref = target.clientRef, expense.clientRef == ref { return true }
        return false
    }

    private static func applying(_ body: JSONBody, to expense: Expense) -> Expense {
        var merged = JSONData.dictionary(expense)
        for (key, value) in body { merged[key] = value }
        return JSONData.value(Expense.self, from: merged) ?? expense
    }

    func target(for expense: Expense) -> OutboxExpenseTarget {
        OutboxExpenseTarget(
            expenseID: expense.id.hasPrefix(Self.localPrefix) ? nil : expense.id,
            clientRef: expense.clientRef,
            label: expense.title?.nilIfBlank ?? "Expense"
        )
    }

    /// A receipt still waiting in the outbox for this expense (its file is on the phone).
    func pendingReceipt(for expense: Expense) -> OutboxExpenseReceipt? {
        for item in Outbox.shared.items.reversed() {
            if case .expenseReceipt(let receipt) = item.action, Self.matches(expense, receipt.target) { return receipt }
        }
        return nil
    }

    // MARK: - Loading

    /// Everything the first time (or `full`); after that only what changed since the saved `server_time`,
    /// including deleted expenses so they're removed here too.
    func refresh(full: Bool = false) async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { await performRefresh(full: full) }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh(full: Bool) async {
        guard api.token != nil else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let since = full || !hasLoaded ? nil : serverTime
        do {
            var offset = 0
            var firstServerTime: String?
            var collected: [Expense] = []
            while true {
                var query = [URLQueryItem(name: "limit", value: "2000"), URLQueryItem(name: "offset", value: String(offset))]
                if let since { query.append(URLQueryItem(name: "updated_since", value: since)) }
                let page: ExpensesPage = try await api.send(.get, "/expenses", query: query)
                if offset == 0 { firstServerTime = page.serverTime }
                collected += page.expenses
                guard page.more == true, let next = page.nextOffset, next > offset else { break }
                offset = next
            }
            if since == nil {
                serverExpenses = collected.filter { !$0.isDeleted }
            } else {
                for expense in collected {
                    if expense.isDeleted {
                        serverDeleted(id: expense.id, save: false)
                    } else {
                        upsert(expense)
                    }
                }
            }
            serverTime = firstServerTime ?? serverTime
            hasLoaded = true
            lastSyncedAt = .now
            lastError = nil
            saveCache()
        } catch {
            if let apiError = error as? APIError, apiError.isOffline {
                lastError = "No connection. Showing the expenses saved on this iPhone."
            } else {
                lastError = userMessage(for: error)
            }
        }
    }

    /// Income, profit and mileage for a year from the portal.
    func loadSummary(year: Int) async {
        guard api.token != nil else { return }
        do {
            let summary: ExpenseSummary = try await api.send(
                .get, "/expenses/summary", query: [URLQueryItem(name: "year", value: String(year))])
            summaries[year] = summary
            saveCache()
        } catch {
            // The saved summary (if any) stays on screen.
        }
    }

    // MARK: - Changes (all through the outbox)

    /// A new expense. The receipt (if any) is saved on the phone and uploaded after the expense.
    func add(date: String, title: String, category: ExpenseCategory, amount: Double, notes: String?,
             receipt: (data: Data, name: String)?) throws {
        let clientRef = UUID().uuidString.lowercased()
        let body: JSONBody = [
            "client_ref": clientRef, "date": date, "title": title, "category": category.rawValue,
            "amount": InvoiceDraft.cents(amount), "notes": notes?.nilIfBlank ?? NSNull(),
        ]
        let target = OutboxExpenseTarget(expenseID: nil, clientRef: clientRef, label: title)
        // Write the receipt first, so a full disk never leaves an expense queued without it.
        let receiptAction = try receipt.map { try receiptAction($0.data, name: $0.name, target: target) }
        Outbox.shared.enqueue(.expenseCreate(OutboxExpenseCreate(clientRef: clientRef, body: JSONData.encode(body), label: title)),
                              deliveryID: nil, deliveryNumber: nil)
        if let receiptAction {
            Outbox.shared.enqueue(receiptAction, deliveryID: nil, deliveryNumber: nil)
        }
    }

    enum ReceiptChange {
        case keep
        case replace(data: Data, name: String)
        case remove
    }

    /// Saves edits to an expense. Only changed fields are sent.
    func update(_ expense: Expense, date: String, title: String, category: ExpenseCategory, amount: Double,
                notes: String?, receipt: ReceiptChange) throws {
        let target = target(for: expense)
        var changes: JSONBody = [:]
        if expense.date != date { changes["date"] = date }
        if expense.title != title { changes["title"] = title }
        if expense.categoryKind != category || expense.category != category.rawValue { changes["category"] = category.rawValue }
        if abs((expense.amount ?? 0) - amount) >= 0.005 { changes["amount"] = InvoiceDraft.cents(amount) }
        if (expense.notes?.nilIfBlank) != notes?.nilIfBlank { changes["notes"] = notes?.nilIfBlank ?? NSNull() }

        var receiptAction: OutboxAction?
        switch receipt {
        case .keep: break
        case .replace(let data, let name): receiptAction = try self.receiptAction(data, name: name, target: target)
        case .remove: receiptAction = expense.receipt == nil ? nil : .expenseReceiptDelete(target)
        }

        if !changes.isEmpty {
            queuePatch(changes, target: target)
        }
        if let receiptAction {
            Outbox.shared.enqueue(receiptAction, deliveryID: nil, deliveryNumber: nil)
        }
    }

    /// Edits of an expense still waiting to be saved go into its create; otherwise they're folded into a
    /// waiting edit of the same expense when that's the last thing queued for it.
    private func queuePatch(_ changes: JSONBody, target: OutboxExpenseTarget) {
        let outbox = Outbox.shared
        let related = outbox.items.filter { item in
            switch item.action {
            case .expenseCreate(let create): create.clientRef == target.clientRef
            case .expensePatch(let patch): patch.target.expenseID == target.expenseID && target.expenseID != nil
                || patch.target.clientRef == target.clientRef && target.clientRef != nil
            default: false
            }
        }
        if let last = related.last, !last.isBlocked {
            switch last.action {
            case .expenseCreate(var create):
                create.body = JSONData.merge(create.body, changes)
                create.label = target.label
                if outbox.replaceAction(last.id, with: .expenseCreate(create)) { return }
            case .expensePatch(var patch):
                patch.body = JSONData.merge(patch.body, changes)
                if outbox.replaceAction(last.id, with: .expensePatch(patch)) { return }
            default:
                break
            }
        }
        outbox.enqueue(.expensePatch(OutboxExpensePatch(target: target, body: JSONData.encode(changes))),
                       deliveryID: nil, deliveryNumber: nil)
    }

    private func receiptAction(_ data: Data, name: String, target: OutboxExpenseTarget) throws -> OutboxAction {
        // The server checks the real file type, so the content type and extension come from the bytes.
        guard let type = UploadFileType.detect(data) else {
            throw APIError.server(status: 400, message: "Receipts must be a JPEG, PNG, HEIC or PDF file.")
        }
        let fileName = "receipt-\(UUID().uuidString).\(type.fileExtension)"
        try Outbox.shared.writeFile(data, named: fileName)
        // Keep the shown name's extension in line with the real type (for example a PNG named ".jpg").
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension.lowercased()
        let matches = ext == type.fileExtension || (type == .jpeg && ext == "jpeg")
        let shownName = matches ? name : "\(base.isEmpty ? "Receipt" : base).\(type.fileExtension)"
        return .expenseReceipt(OutboxExpenseReceipt(
            target: target, fileName: fileName, name: shownName, contentType: type.mimeType))
    }

    /// Deletes (hides) an expense. Returns what Undo needs.
    func delete(_ expense: Expense) -> DeletedExpense {
        let target = target(for: expense)
        recentlyDeleted[expense.id] = expense
        let itemID = Outbox.shared.enqueue(.expenseDelete(target), deliveryID: nil, deliveryNumber: nil)
        return DeletedExpense(itemID: itemID, target: target, expense: expense)
    }

    struct DeletedExpense: Identifiable {
        var id: UUID { itemID }
        let itemID: UUID
        let target: OutboxExpenseTarget
        let expense: Expense
    }

    /// Undo: drops the waiting delete, or restores it on the portal if it already went
    /// (`POST /expenses/{id}/restore`).
    func undoDelete(_ deleted: DeletedExpense) {
        let outbox = Outbox.shared
        if outbox.items.contains(where: { $0.id == deleted.itemID }), !outbox.isSending(deleted.itemID) {
            outbox.discard(deleted.itemID)
            return
        }
        var target = deleted.target
        if target.expenseID == nil, let ref = target.clientRef {
            target.expenseID = recentlyDeleted.values.first { $0.clientRef == ref && !$0.id.hasPrefix(Self.localPrefix) }?.id
        }
        outbox.enqueue(.expenseRestore(target), deliveryID: nil, deliveryNumber: nil)
    }

    // MARK: - From the outbox

    func serverSaved(_ expense: Expense) {
        if expense.isDeleted {
            serverDeleted(id: expense.id)
            return
        }
        recentlyDeleted[expense.id] = nil
        upsert(expense)
        saveCache()
    }

    func serverDeleted(id: String, save: Bool = true) {
        if let index = serverExpenses.firstIndex(where: { $0.id == id }) {
            recentlyDeleted[id] = serverExpenses.remove(at: index)
        }
        if save { saveCache() }
    }

    /// The portal's id for a queued change, found by `client_ref` once its create has gone through.
    func resolveID(_ target: OutboxExpenseTarget) async throws -> String {
        if let id = target.expenseID { return id }
        guard let ref = target.clientRef else {
            throw APIError.server(status: 404, message: "This expense isn't on the portal yet.")
        }
        if let found = (serverExpenses + recentlyDeleted.values).first(where: { $0.clientRef == ref && !$0.id.hasPrefix(Self.localPrefix) }) {
            return found.id
        }
        await refresh()
        if let found = serverExpenses.first(where: { $0.clientRef == ref }) { return found.id }
        if lastError != nil { throw APIError.network("Can't reach Contractorology right now.") }
        throw APIError.server(status: 404, message: "This expense isn't on the portal yet.")
    }

    // MARK: - Receipts

    /// The receipt as a file to preview or share: the copy waiting in the outbox, or downloaded from the portal.
    func receiptFile(for expense: Expense) async throws -> URL {
        if let pending = pendingReceipt(for: expense) {
            let source = Outbox.shared.fileURL(pending.fileName)
            let folder = FileManager.default.temporaryDirectory.appending(path: "Receipts", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: Self.safeName(pending.name, fallbackExtension: source.pathExtension))
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: source, to: copy)
            return copy
        }
        guard !expense.id.hasPrefix(Self.localPrefix), let receipt = expense.receipt else {
            throw APIError.server(status: 404, message: "This expense has no receipt.")
        }
        let name = Self.safeName(receipt.name ?? "Receipt", fallbackExtension: receipt.contentType == "application/pdf" ? "pdf" : "jpg")
        return try await api.downloadFile("/expenses/\(expense.id)/receipt", fallbackName: name)
    }

    private static func safeName(_ name: String, fallbackExtension: String) -> String {
        var clean = name.components(separatedBy: CharacterSet(charactersIn: "/\\?%*|\"<>:")).joined(separator: "_")
        if (clean as NSString).pathExtension.isEmpty { clean += ".\(fallbackExtension)" }
        return clean
    }

    // MARK: - Internals

    private func upsert(_ expense: Expense) {
        if let index = serverExpenses.firstIndex(where: { $0.id == expense.id }) {
            serverExpenses[index] = expense
        } else {
            serverExpenses.append(expense)
        }
    }

    private func saveCache() {
        OfflineCache.saveFinance(
            CacheFile(serverTime: serverTime, syncedAt: lastSyncedAt, expenses: serverExpenses, summaries: summaries),
            name: "expenses"
        )
    }

    func clear() {
        serverExpenses = []
        summaries = [:]
        recentlyDeleted = [:]
        serverTime = nil
        hasLoaded = false
        lastSyncedAt = nil
        lastError = nil
    }
}
#endif
