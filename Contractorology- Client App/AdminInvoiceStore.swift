#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// The invoice list from the portal (the only place invoices live), with a small copy on the phone so the
// list opens with no signal. Every change goes through the Outbox and shows here right away.

import Foundation
import Observation
import UserNotifications

@Observable
final class InvoiceStore {
    static let shared = InvoiceStore()

    /// The portal's copies, highest number first.
    private(set) var serverInvoices: [Invoice] = []
    private(set) var hasLoaded = false
    private(set) var isRefreshing = false
    /// Why the last refresh failed (nil after a good one).
    private(set) var lastError: String?
    private(set) var lastSyncedAt: Date?
    /// `off`, `test` or `live`.
    private(set) var onlinePayments: String?

    /// `server_time` from the first page of the last full or partial load, sent as `updated_since` next time.
    @ObservationIgnored private var serverTime: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private let api: APIClient

    private struct CacheFile: Codable {
        var version = 1
        var serverTime: String?
        var syncedAt: Date?
        var onlinePayments: String?
        var invoices: [Invoice]
    }

    init(api: APIClient = .shared) {
        self.api = api
        if let cache = OfflineCache.finance(CacheFile.self, name: "invoices") {
            serverInvoices = cache.invoices
            serverTime = cache.serverTime
            lastSyncedAt = cache.syncedAt
            onlinePayments = cache.onlinePayments
            hasLoaded = true
        }
    }

    // MARK: - What the screens show

    /// Invoices waiting for a number first (newest first), then the portal's invoices with any waiting
    /// changes laid on top, highest number first.
    var invoices: [Invoice] {
        EditorTrace.measure("InvoiceStore.invoices") { mergedInvoices() }
    }

    private func mergedInvoices() -> [Invoice] {
        var list = serverInvoices
        var pending: [(Date, Invoice)] = []
        for item in Outbox.shared.items {
            switch item.action {
            case .invoiceCreate(let create):
                if let index = list.firstIndex(where: { $0.clientRef == create.clientRef }) {
                    // Already on the portal (sent again after a lost answer): the queued copy wins.
                    list[index] = Self.applying(JSONData.decode(create.body), to: list[index]) ?? list[index]
                } else if let local = Self.localInvoice(create, createdAt: item.createdAt) {
                    pending.append((item.createdAt, local))
                }
            case .invoicePatch(let patch):
                let body = JSONData.decode(patch.body)
                if let index = list.firstIndex(where: { Self.matches($0, id: patch.invoiceID, clientRef: patch.clientRef) }) {
                    list[index] = Self.applying(body, to: list[index]) ?? list[index]
                } else if let index = pending.firstIndex(where: { Self.matches($0.1, id: nil, clientRef: patch.clientRef) }) {
                    pending[index].1 = Self.applying(body, to: pending[index].1) ?? pending[index].1
                }
            default:
                break
            }
        }
        return pending.sorted { $0.0 > $1.0 }.map(\.1) + list
    }

    func invoice(id: String) -> Invoice? {
        invoices.first { $0.id == id }
    }

    /// One invoice the portal already has, found by `client_ref` (or id), with only its own waiting changes
    /// laid on top. Gives the same result as `invoice(id:)` for that invoice without rebuilding the whole
    /// list, and does no JSON work when nothing is waiting for it.
    func portalInvoice(clientRef: String, id: String?) -> Invoice? {
        guard var result = serverInvoices.first(where: { $0.clientRef == clientRef || (id != nil && $0.id == id) }) else {
            return nil
        }
        for item in Outbox.shared.items {
            switch item.action {
            case .invoiceCreate(let create) where create.clientRef == result.clientRef:
                result = Self.applying(JSONData.decode(create.body), to: result) ?? result
            case .invoicePatch(let patch) where Self.matches(result, id: patch.invoiceID, clientRef: patch.clientRef):
                result = Self.applying(JSONData.decode(patch.body), to: result) ?? result
            default:
                break
            }
        }
        return result
    }

    func invoice(clientRef: String) -> Invoice? {
        invoices.first { $0.clientRef == clientRef }
    }

    /// The outbox items still waiting for this invoice.
    func pendingItems(for invoice: Invoice) -> [OutboxItem] {
        Outbox.shared.items.filter { item in
            switch item.action {
            case .invoiceCreate(let create): create.clientRef == invoice.clientRef
            case .invoicePatch(let patch): Self.matches(invoice, id: patch.invoiceID, clientRef: patch.clientRef)
            default: false
            }
        }
    }

    private static func matches(_ invoice: Invoice, id: String?, clientRef: String?) -> Bool {
        if let id, invoice.id == id { return true }
        if let clientRef, invoice.clientRef == clientRef { return true }
        return false
    }

    /// An invoice still waiting in the outbox, shown as "Number pending".
    private static func localInvoice(_ create: OutboxInvoiceCreate, createdAt: Date) -> Invoice? {
        var body = JSONData.decode(create.body)
        body["id"] = InvoiceDraft.localPrefix + create.clientRef
        body["created_at"] = APIClient.isoString(from: createdAt)
        body["updated_at"] = body["created_at"]
        return applying(body, to: nil)
    }

    /// The invoice with a queued body laid on top, totals worked out from the lines like the portal does.
    private static func applying(_ body: JSONBody, to invoice: Invoice?) -> Invoice? {
        var merged = invoice.map { JSONData.dictionary($0) } ?? [:]
        for (key, value) in body { merged[key] = value }
        if let lines = body["lines"] as? [JSONBody] {
            let amounts = lines.map { ($0["amount"] as? Double) ?? 0 }
            merged["subtotal"] = amounts.filter { $0 > 0 }.reduce(0, +)
            merged["credits"] = amounts.filter { $0 < 0 }.reduce(0, +)
            merged["total"] = InvoiceDraft.cents(amounts.reduce(0, +))
        }
        // The portal sends no pay_url while the pay link is off, so a queued "off" hides it here too.
        if let payOnline = body["pay_online"] as? Bool, !payOnline {
            merged["pay_url"] = NSNull()
        }
        if let status = body["status"] as? String {
            let now = APIClient.isoString(from: .now)
            switch status {
            case "sent":
                if merged["sent_at"] == nil || merged["sent_at"] is NSNull { merged["sent_at"] = now }
                merged["paid_at"] = NSNull()
                merged["paid_amount"] = NSNull()
            case "paid":
                if merged["paid_at"] == nil || merged["paid_at"] is NSNull { merged["paid_at"] = now }
            case "void":
                merged["voided_at"] = now
            case "draft":
                for key in ["sent_at", "sent_to", "paid_at", "paid_amount", "voided_at"] { merged[key] = NSNull() }
            default:
                break
            }
        }
        // What's still owed, worked out the way the portal does, so totals, reminders and the email
        // match the queued lines and status. Left alone when there's no total.
        if let total = Self.number(merged["total"]) {
            let status = merged["status"] as? String
            if status == "paid" || status == "void" {
                merged["amount_due"] = 0.0
            } else {
                let paid = Self.number(merged["paid_amount"]) ?? 0
                merged["amount_due"] = InvoiceDraft.cents(max(0, total - paid))
            }
        }
        return JSONData.value(Invoice.self, from: merged) ?? invoice
    }

    /// A JSON number as a Double, whether it came through as Int, Double or NSNumber. Nil for null,
    /// missing or anything else.
    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let value as Double: value
        case let value as Int: Double(value)
        case let value as NSNumber: value.doubleValue
        default: nil
        }
    }

    // MARK: - Loading

    /// Loads from the portal page by page. The first time (or `full`), everything; after that only what
    /// changed since the saved `server_time`.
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
            var collected: [Invoice] = []
            while true {
                var query = [URLQueryItem(name: "limit", value: "500"), URLQueryItem(name: "offset", value: String(offset))]
                if let since { query.append(URLQueryItem(name: "updated_since", value: since)) }
                let page: InvoicesPage = try await api.send(.get, "/invoices", query: query)
                if offset == 0 {
                    // The cursor comes from the first page, so nothing changed while paging is missed.
                    firstServerTime = page.serverTime
                    onlinePayments = page.onlinePayments ?? onlinePayments
                }
                collected += page.invoices
                guard page.more == true, let next = page.nextOffset, next > offset else { break }
                offset = next
            }
            if since == nil {
                serverInvoices = collected
            } else {
                for invoice in collected { upsert(invoice) }
            }
            sortInvoices()
            serverTime = firstServerTime ?? serverTime
            hasLoaded = true
            lastSyncedAt = .now
            lastError = nil
            saveCache()
        } catch {
            if let apiError = error as? APIError, apiError.isOffline {
                lastError = "No connection. Showing the invoices saved on this iPhone."
            } else {
                lastError = userMessage(for: error)
            }
        }
    }

    // MARK: - From the outbox

    /// The portal saved an invoice (create or edit): keep its copy.
    func serverSaved(_ invoice: Invoice, clientRef: String?) {
        var saved = invoice
        if saved.clientRef == nil { saved.clientRef = clientRef }
        upsert(saved)
        sortInvoices()
        saveCache()
    }

    /// The portal's id for a queued edit, found by `client_ref` once its create has gone through.
    func resolveID(_ id: String?, clientRef: String?) async throws -> String {
        if let id { return id }
        guard let clientRef else { throw APIError.server(status: 404, message: "This invoice isn't on the portal yet.") }
        if let found = serverInvoices.first(where: { $0.clientRef == clientRef }) { return found.id }
        await refresh()
        if let found = serverInvoices.first(where: { $0.clientRef == clientRef }) { return found.id }
        if lastError != nil { throw APIError.network("Can't reach Contractorology right now.") }
        throw APIError.server(status: 404, message: "This invoice isn't on the portal yet.")
    }

    // MARK: - Changes (all through the outbox)

    /// Saves the editor's copy: a new invoice is created (or its waiting create updated); an existing one
    /// gets a PATCH with the fields this app edits. Returns the invoice's id to show (local or server).
    @discardableResult
    func save(_ draft: InvoiceDraft, baseline: InvoiceDraft?, rate: DayRate, clientEmail: String?) -> String {
        let outbox = Outbox.shared
        if draft.serverID == nil {
            let body = JSONData.encode(draft.createBody(rate, clientEmail: clientEmail))
            let action = OutboxAction.invoiceCreate(OutboxInvoiceCreate(clientRef: draft.clientRef, body: body))
            if let waiting = createItem(clientRef: draft.clientRef) {
                if outbox.replaceAction(waiting.id, with: action) {
                    return InvoiceDraft.localPrefix + draft.clientRef
                }
                // Being sent right now: the changes follow as an edit once it has an id.
                queuePatch(draft.payload(rate, includeStatus: draft.status != baseline?.status, clientEmail: clientEmail),
                           invoiceID: nil, clientRef: draft.clientRef, label: "New invoice")
            } else if serverInvoices.contains(where: { $0.clientRef == draft.clientRef }) {
                queuePatch(draft.payload(rate, includeStatus: draft.status != baseline?.status, clientEmail: clientEmail),
                           invoiceID: nil, clientRef: draft.clientRef, label: "New invoice")
            } else {
                outbox.enqueue(action, deliveryID: nil, deliveryTitle: nil)
            }
            return InvoiceDraft.localPrefix + draft.clientRef
        }
        let body = draft.payload(rate, includeStatus: draft.status != baseline?.status, clientEmail: clientEmail)
        queuePatch(body, invoiceID: draft.serverID, clientRef: draft.clientRef, label: Self.label(draft.number))
        return draft.serverID ?? ""
    }

    /// Mark as Sent, Mark as Paid, Reopen and Void from the list.
    func setStatus(_ status: InvoiceStatus, on invoice: Invoice, rate: DayRate) {
        var body: JSONBody = ["status": status.rawValue]
        switch status {
        case .sent:
            let clientEmail = AppSession.shared.clients.client(id: invoice.companyId)?.billingEmail
            let to = [invoice.sentTo, invoice.billToEmail, clientEmail].compactMap { $0?.nilIfBlank }.first
                ?? ((invoice.kind ?? "weekly") == "weekly" && invoice.companyId == nil ? InvoiceDefaults.clientEmails : nil)
            if let to { body["sent_to"] = to }
        case .paid:
            body["paid_at"] = APIClient.isoString(from: .now)
            body["paid_amount"] = invoice.total ?? 0
        default:
            break
        }
        updateFields(body, on: invoice)
    }

    /// Any change to an invoice from the list or preview.
    func updateFields(_ body: JSONBody, on invoice: Invoice) {
        if invoice.isNumberPending, let ref = invoice.clientRef, let waiting = createItem(clientRef: ref),
           case .invoiceCreate(let create) = waiting.action,
           Outbox.shared.replaceAction(waiting.id, with: .invoiceCreate(
               OutboxInvoiceCreate(clientRef: ref, body: JSONData.merge(create.body, body)))) {
            return
        }
        let id = invoice.id.hasPrefix(InvoiceDraft.localPrefix) ? nil : invoice.id
        queuePatch(body, invoiceID: id, clientRef: invoice.clientRef, label: Self.label(invoice.number))
    }

    /// Keys that send or charge an invoice. A refused edit carrying any of them is never resent on its own.
    private static let sendingKeys: Set<String> = ["status", "sent_to", "paid_at", "paid_amount"]

    /// Queues a PATCH, folding it into a waiting edit of the same invoice when that's the last thing
    /// queued for it, so a burst of edits goes as one request.
    private func queuePatch(_ body: JSONBody, invoiceID: String?, clientRef: String?, label: String) {
        let outbox = Outbox.shared
        let forThisInvoice = outbox.items.filter { item in
            switch item.action {
            case .invoiceCreate(let create): create.clientRef == clientRef
            case .invoicePatch(let patch):
                (invoiceID != nil && patch.invoiceID == invoiceID) || (clientRef != nil && patch.clientRef == clientRef)
            default: false
            }
        }
        if replaceRefusedEdit(in: forThisInvoice, with: body, invoiceID: invoiceID) { return }
        if let last = forThisInvoice.last, case .invoicePatch(var patch) = last.action, !last.isBlocked {
            patch.body = JSONData.merge(patch.body, body)
            patch.invoiceID = patch.invoiceID ?? invoiceID
            if outbox.replaceAction(last.id, with: .invoicePatch(patch)) { return }
        }
        let patch = OutboxInvoicePatch(invoiceID: invoiceID, clientRef: clientRef, body: JSONData.encode(body), label: label)
        outbox.enqueue(.invoicePatch(patch), deliveryID: nil, deliveryTitle: nil)
    }

    /// A newer edit replaces this invoice's refused edit (for example one the portal turned down for having
    /// no lines), so the invoices lane isn't stuck behind it. The refused edit, any later edits of the same
    /// invoice still waiting behind it, and the new one become one item in the refused one's place, newer
    /// values winning. Not done when the refused edit sends or charges the invoice (status, sent_to, paid_at,
    /// paid_amount): that stays refused until Try again or Discard. False when nothing was changed.
    /// `items` holds only this invoice's outbox items, oldest first.
    private func replaceRefusedEdit(in items: [OutboxItem], with body: JSONBody, invoiceID: String?) -> Bool {
        let outbox = Outbox.shared
        guard let refusedIndex = items.firstIndex(where: \.isBlocked),
              case .invoicePatch(var patch) = items[refusedIndex].action,
              !outbox.isSending(items[refusedIndex].id),
              Self.sendingKeys.isDisjoint(with: JSONData.decode(patch.body).keys) else { return false }
        var absorbed: [UUID] = []
        for later in items[(refusedIndex + 1)...] {
            // Only waiting edits can be folded in; anything else keeps the queue as it is.
            guard case .invoicePatch(let laterPatch) = later.action, !later.isBlocked, !outbox.isSending(later.id) else {
                return false
            }
            patch.body = JSONData.merge(patch.body, JSONData.decode(laterPatch.body))
            patch.invoiceID = patch.invoiceID ?? laterPatch.invoiceID
            absorbed.append(later.id)
        }
        patch.body = JSONData.merge(patch.body, body)
        patch.invoiceID = patch.invoiceID ?? invoiceID
        return outbox.replaceRefused(items[refusedIndex].id, with: .invoicePatch(patch), absorbing: absorbed)
    }

    private func createItem(clientRef: String) -> OutboxItem? {
        Outbox.shared.items.first {
            if case .invoiceCreate(let create) = $0.action { return create.clientRef == clientRef }
            return false
        }
    }

    // MARK: - Deleting a draft that never got a number

    /// What Undo puts back.
    struct DeletedDraft: Identifiable {
        let id = UUID()
        let items: [OutboxItem]
    }

    /// Only drafts still waiting for their number can be deleted (and not while they're being sent).
    func canDelete(_ invoice: Invoice) -> Bool {
        guard invoice.isNumberPending, let ref = invoice.clientRef, let item = createItem(clientRef: ref) else { return false }
        return !Outbox.shared.isSending(item.id)
    }

    /// Takes the draft out of the outbox. Nil if it can't be deleted any more.
    func deleteDraft(_ invoice: Invoice) -> DeletedDraft? {
        guard canDelete(invoice) else { return nil }
        let items = pendingItems(for: invoice)
        for item in items { Outbox.shared.discard(item.id) }
        return DeletedDraft(items: items)
    }

    /// Undo: queues the draft again, as it was.
    func restore(_ deleted: DeletedDraft) {
        for item in deleted.items {
            Outbox.shared.enqueue(item.action, deliveryID: nil, deliveryTitle: nil, createdAt: item.createdAt)
        }
    }

    // MARK: - Internals

    private func upsert(_ invoice: Invoice) {
        if let index = serverInvoices.firstIndex(where: { $0.id == invoice.id }) {
            serverInvoices[index] = invoice
        } else {
            serverInvoices.append(invoice)
        }
    }

    private func sortInvoices() {
        serverInvoices.sort { ($0.number ?? Int.max) > ($1.number ?? Int.max) }
    }

    private func saveCache() {
        OfflineCache.saveFinance(
            CacheFile(serverTime: serverTime, syncedAt: lastSyncedAt, onlinePayments: onlinePayments, invoices: serverInvoices),
            name: "invoices"
        )
    }

    /// Log out: forget the copy on the phone.
    func clear() {
        serverInvoices = []
        serverTime = nil
        hasLoaded = false
        lastSyncedAt = nil
        lastError = nil
    }

    static func label(_ number: Int?) -> String {
        number.map { "Invoice #\($0)" } ?? "New invoice"
    }
}

// MARK: - Overdue reminders

/// Reminds you at 9 AM the day after a sent invoice is due, if it still isn't marked paid.
enum OverdueReminders {
    /// The parts of an invoice a reminder needs. Rescheduling runs whenever this list changes.
    struct Item: Hashable, Sendable {
        var number: Int
        /// What's still owed (`amount_due`), so a part paid invoice reminds about its balance.
        var amountDue: Double
        var due: Date
    }

    private static let idPrefix = "overdue-invoice-"

    static func items(for invoices: [Invoice]) -> [Item] {
        invoices.compactMap { invoice in
            guard invoice.statusKind == .sent, let number = invoice.number, let due = invoice.dueDay else { return nil }
            return Item(number: number, amountDue: invoice.due ?? 0, due: due)
        }
    }

    /// Replaces every pending overdue reminder with one per unpaid invoice that isn't due yet. Paying or
    /// reopening an invoice drops its reminder the next time this runs.
    static func reschedule(_ items: [Item]) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let stale = pending.map(\.identifier).filter { $0.hasPrefix(idPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: stale)

        let cal = Calendar.current
        let now = Date()
        let upcoming: [(Item, Date)] = items.compactMap { item in
            guard let dayAfter = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: item.due)),
                  let fireDate = cal.date(bySettingHour: 9, minute: 0, second: 0, of: dayAfter),
                  fireDate > now else { return nil }
            return (item, fireDate)
        }
        guard !upcoming.isEmpty else { return }

        // Asks the first time there's something to remind about; afterwards it just returns the answer.
        guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }

        for (item, fireDate) in upcoming {
            let content = UNMutableNotificationContent()
            content.title = "Invoice #\(item.number) is overdue"
            content.body = "\(item.amountDue.formatted(.currency(code: "USD"))) was due \(item.due.formatted(.dateTime.month(.abbreviated).day().year())) and isn't marked paid yet."
            content.sound = .default
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate),
                repeats: false
            )
            let request = UNNotificationRequest(identifier: idPrefix + String(item.number), content: content, trigger: trigger)
            try? await center.add(request)
        }
    }
}
#endif
