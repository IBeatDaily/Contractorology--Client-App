#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/Outbox.swift).

import Foundation
import Observation
import UIKit

// MARK: - Queued actions

/// `POST /deliveries/{id}/status`, recorded at the moment the driver tapped.
nonisolated struct OutboxStatusAction: Codable, Sendable {
    var status: DeliveryStatus
    var note: String?
    var lat: Double?
    var lng: Double?
    var receivedBy: String?
    var force: Bool
    /// When the button was tapped. Sent as `at` so the timeline shows the real time.
    var at: Date
}

/// One photo for `POST /deliveries/{id}/photos`. The JPEG stays on disk until the server confirms it.
nonisolated struct OutboxPhotoAction: Codable, Sendable {
    /// Made when the photo was taken. Sent as `client_id`, so a retry is never saved twice.
    let clientID: UUID
    let kind: PhotoKind
    let takenAt: Date
    let lat: Double?
    let lng: Double?
    let fileName: String
}

/// `POST /deliveries/{id}/signature`. The PNG stays on disk until the server confirms it.
nonisolated struct OutboxSignatureAction: Codable, Sendable {
    let signerName: String
    /// When they signed. Sent as `signed_at`, which is what makes a retry safe.
    let signedAt: Date
    let lat: Double?
    let lng: Double?
    let fileName: String
}

/// `POST /invoices` for an invoice made in the app. The JSON body is kept exactly as built (the invoice
/// app's line format). `client_ref` makes a retry return the invoice already made.
nonisolated struct OutboxInvoiceCreate: Codable, Sendable {
    var clientRef: String
    var body: Data
}

/// `PATCH /invoices/{id}`. `invoiceID` is nil while the invoice's own create is still waiting; the id is
/// then found by `client_ref` once the portal has it.
nonisolated struct OutboxInvoicePatch: Codable, Sendable {
    var invoiceID: String?
    var clientRef: String?
    var body: Data
    /// "Invoice #1005" for the outbox list.
    var label: String
}

/// `POST /expenses` with a `client_ref` made on the phone.
nonisolated struct OutboxExpenseCreate: Codable, Sendable {
    var clientRef: String
    var body: Data
    /// The expense's description, for the outbox list.
    var label: String
}

/// Which expense a change is for: the portal's id, or the `client_ref` of one still waiting to be saved.
nonisolated struct OutboxExpenseTarget: Codable, Hashable, Sendable {
    var expenseID: String?
    var clientRef: String?
    var label: String
}

/// `PATCH /expenses/{id}`.
nonisolated struct OutboxExpensePatch: Codable, Sendable {
    var target: OutboxExpenseTarget
    var body: Data
}

/// `PUT /expenses/{id}/receipt` with the file as the body. The file stays on disk until the portal has it.
nonisolated struct OutboxExpenseReceipt: Codable, Sendable {
    var target: OutboxExpenseTarget
    /// The file in the outbox folder.
    var fileName: String
    /// The name the portal shows, like `Scan-2026-12-14.pdf`.
    var name: String
    var contentType: String
}

nonisolated enum OutboxAction: Codable, Sendable {
    case status(OutboxStatusAction)
    /// Start driving (`true`) or Stop sharing (`false`).
    case tracking(on: Bool)
    /// Arrived, Loading / Unloading started, or Undo arrival (`POST /deliveries/{id}/wait`).
    case wait(OutboxWaitAction)
    /// A damage or shortage report with its photos (`POST /deliveries/{id}/issues`).
    case issue(OutboxIssueAction)
    case photo(OutboxPhotoAction)
    case signature(OutboxSignatureAction)
    /// `PATCH /deliveries/{id}` with `driver_notes` (nil clears them).
    case driverNotes(String?)
    /// `PATCH /deliveries/{id}` with `final_price` (nil clears it). The server redoes a draft invoice.
    case finalPrice(Double?)
    case mileage(MileageUpload)
    /// Work day: Start day, Switch, End day, Keep going, and Confirm miles. All in one lane, in order.
    case liveDayStart(LiveDayStartAction)
    case liveDaySwitch(LiveDaySwitchAction)
    case liveDayEnd(LiveDayEndAction)
    case liveDayExtend(minutes: Int)
    case mileageConfirm(MileageConfirmAction)
    /// Invoices (all in one lane, so an edit never goes before the invoice it changes).
    case invoiceCreate(OutboxInvoiceCreate)
    case invoicePatch(OutboxInvoicePatch)
    /// Expenses and receipts (one lane, in order).
    case expenseCreate(OutboxExpenseCreate)
    case expensePatch(OutboxExpensePatch)
    case expenseReceipt(OutboxExpenseReceipt)
    case expenseReceiptDelete(OutboxExpenseTarget)
    case expenseDelete(OutboxExpenseTarget)
    case expenseRestore(OutboxExpenseTarget)
    /// `PATCH /admin/app-settings` (rates) and `PATCH /admin/invoice-settings` (business).
    case appSettings(Data)
    case invoiceSettings(Data)

    var isInvoice: Bool {
        switch self {
        case .invoiceCreate, .invoicePatch: true
        default: false
        }
    }

    var isExpense: Bool {
        switch self {
        case .expenseCreate, .expensePatch, .expenseReceipt, .expenseReceiptDelete, .expenseDelete, .expenseRestore: true
        default: false
        }
    }

    var isSettings: Bool {
        switch self {
        case .appSettings, .invoiceSettings: true
        default: false
        }
    }

    var isLiveDay: Bool {
        switch self {
        case .liveDayStart, .liveDaySwitch, .liveDayEnd, .liveDayExtend, .mileageConfirm: true
        default: false
        }
    }
}

/// One waiting change. Saved to disk the moment it's made and removed only after the server confirms it.
nonisolated struct OutboxItem: Codable, Identifiable, Sendable {
    let id: UUID
    /// Nil for mileage entries.
    let deliveryID: String?
    /// Saved by older versions of the app. Never shown.
    let deliveryNumber: Int?
    /// The delivery's name ("Delivery CTR482913"), for the outbox list. Missing on items saved before it.
    var deliveryTitle: String? = nil
    /// When the driver made the change. Items are sent oldest first.
    let createdAt: Date
    var action: OutboxAction
    /// The last failure, shown in the outbox list.
    var lastError: String?
    /// The server refused it (4xx other than 401). Its delivery's queue is stopped until it's fixed or discarded.
    var isBlocked = false
    /// HTTP status of the refusal (for example 409 when a signature is missing).
    var errorStatus: Int?

    /// Items in the same lane are sent strictly in order; lanes don't wait for each other.
    var lane: String {
        if let deliveryID { return deliveryID }
        if action.isLiveDay { return "liveDay" }
        if action.isInvoice { return "invoices" }
        if action.isExpense { return "expenses" }
        if action.isSettings { return "settings" }
        return "mileage"
    }

    /// The file this item keeps on disk, if any.
    var fileName: String? {
        switch action {
        case .photo(let photo): photo.fileName
        case .signature(let signature): signature.fileName
        case .expenseReceipt(let receipt): receipt.fileName
        case .issue(let issue): issue.fileNames.first
        default: nil
        }
    }

    /// Every file this item keeps on disk (a problem report can have several photos).
    var fileNames: [String] {
        if case .issue(let issue) = action { return issue.fileNames }
        return fileName.map { [$0] } ?? []
    }

    /// True for a Delivered status refused because the signature is missing (409): fixable with a note and `force`.
    var needsUnsignedReason: Bool {
        guard isBlocked, errorStatus == 409, case .status(let status) = action else { return false }
        return status.status == .delivered && !status.force
    }

    /// "Delivered", "Drop off photo", "Signature (Joe)", "Mileage for Dec 12"…
    @MainActor var title: String {
        switch action {
        case .status(let status):
            return status.status == .delivered && status.force ? "Delivered (not signed)" : status.status.label
        case .tracking(let on):
            return on ? "Start driving" : "Stop sharing location"
        case .wait(let wait):
            return wait.title
        case .issue(let issue):
            return issue.title
        case .photo(let photo):
            return "\(photo.kind.label) photo"
        case .signature(let signature):
            return "Signature (\(signature.signerName))"
        case .driverNotes(let notes):
            return notes == nil ? "Clear driver notes" : "Driver notes"
        case .finalPrice(let price):
            return price.flatMap { Fmt.price($0) }.map { "Final price \($0)" } ?? "Clear final price"
        case .mileage(let upload):
            let day = Fmt.day(upload.date) ?? upload.date
            return upload.endedAt == nil ? "Mileage for \(day) (day running)" : "Mileage for \(day)"
        case .liveDayStart(let start):
            return "Start day at \(Fmt.editable(start.odometer))"
        case .liveDaySwitch(let change):
            return "Switch customer at \(Fmt.editable(change.odometer))"
        case .liveDayEnd(let end):
            return "End day at \(Fmt.editable(end.odometer))"
        case .liveDayExtend(let minutes):
            return "Keep sharing \(minutes) more minutes"
        case .mileageConfirm(let confirm):
            return "Confirm \(Fmt.milesOneDecimal(confirm.miles)) for \(Fmt.day(confirm.date) ?? confirm.date)"
        case .invoiceCreate(let create):
            let total = (JSONData.decode(create.body)["lines"] as? [JSONBody] ?? [])
                .reduce(0.0) { $0 + (($1["amount"] as? Double) ?? 0) }
            return "New invoice (\(Fmt.invoiceMoney(total)))"
        case .invoicePatch(let patch):
            switch JSONData.decode(patch.body)["status"] as? String {
            case "sent": return "Mark sent"
            case "paid": return "Mark paid"
            case "void": return "Void"
            case "draft": return "Reopen as draft"
            default: return "Edit invoice"
            }
        case .expenseCreate(let create):
            return "New expense: \(create.label)"
        case .expensePatch(let patch):
            return "Edit expense: \(patch.target.label)"
        case .expenseReceipt(let receipt):
            return "Receipt \(receipt.name)"
        case .expenseReceiptDelete(let target):
            return "Remove receipt: \(target.label)"
        case .expenseDelete(let target):
            return "Delete expense: \(target.label)"
        case .expenseRestore(let target):
            return "Undo delete: \(target.label)"
        case .appSettings:
            return "Rates"
        case .invoiceSettings:
            return "Business details"
        }
    }

    /// "Delivery CTR482913", "Mileage" or "Work day".
    var subject: String {
        if case .invoicePatch(let patch) = action { return patch.label }
        if case .invoiceCreate = action { return "Invoice" }
        if action.isExpense { return "Expense" }
        if action.isSettings { return "Settings" }
        if let deliveryTitle, !deliveryTitle.isEmpty { return deliveryTitle }
        if action.isLiveDay { return "Work day" }
        return deliveryID == nil ? "Mileage" : "Delivery"
    }
}

// MARK: - Outbox

/// Every change the driver makes (status, Start/Stop driving, photos, signatures, driver notes, final price,
/// mileage) goes here
/// first and is sent from here, so nothing is lost when there's no signal.
///
/// - Saved in `Application Support/Outbox` (a JSON list plus the photo and signature JPEGs).
/// - Sends right away when there's a connection, so with good signal it feels the same as sending directly.
/// - Sends in order per delivery (picked up always before delivered), oldest first. Different deliveries
///   and the mileage log don't wait for each other.
/// - Retries when the connection comes back, when the app comes to the foreground, after login, and every
///   30 seconds while anything is waiting. Asks iOS for background time so it keeps going after the phone locks.
/// - Network errors, timeouts and 5xx: keep and retry. 401: pause until the driver logs in again.
///   Other 4xx: stop that delivery's queue and mark the item so the driver can fix or discard it.
/// - The server ignores repeats (same status, photo `client_id`, signature `signed_at`, mileage `client_id`),
///   so resending something that may already have gone through is always safe.
@Observable
final class Outbox {
    static let shared = Outbox()

    /// What a screen waiting on one change learns about it.
    enum Outcome {
        /// The server confirmed it. Status, tracking and signature changes return the updated delivery.
        case sent(Delivery?)
        /// Not sent yet (no signal, slow server, or waiting behind an earlier change). It stays queued.
        case queued
        /// The server refused it (4xx). It's still in the outbox, marked with the error.
        case rejected(APIError)
    }

    private(set) var items: [OutboxItem] = []
    /// The item being sent right now.
    private(set) var sendingID: UUID?
    /// Bumped after each item is confirmed, so open screens can reload.
    private(set) var completionTick = 0
    private(set) var lastCompletedDeliveryID: String?

    private let api: APIClient
    private var runTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var waiters: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    /// Outcomes of recently finished items, in case a screen asks right after it finished.
    private var finished: [UUID: Outcome] = [:]

    private static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "Outbox", directoryHint: .isDirectory)
    }
    private static var filesFolder: URL { folder.appending(path: "Files", directoryHint: .isDirectory) }
    private static var listFile: URL { folder.appending(path: "outbox.json") }

    init(api: APIClient = .shared) {
        self.api = api
        load()
        let center = NotificationCenter.default
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadIfUnread() }
            }
        }
    }

    // MARK: - Queries

    var count: Int { items.count }
    var blockedCount: Int { items.count(where: \.isBlocked) }

    func items(for deliveryID: String) -> [OutboxItem] {
        items.filter { $0.deliveryID == deliveryID }
    }

    func hasPending(deliveryID: String) -> Bool {
        items.contains { $0.deliveryID == deliveryID }
    }

    func hasBlocked(deliveryID: String) -> Bool {
        items.contains { $0.deliveryID == deliveryID && $0.isBlocked }
    }

    /// True while a status change (for example Delivered) for this delivery hasn't reached the server.
    func hasPendingStatus(_ status: DeliveryStatus, deliveryID: String) -> Bool {
        items.contains {
            guard $0.deliveryID == deliveryID, case .status(let action) = $0.action else { return false }
            return action.status == status
        }
    }

    /// Photos for this delivery that haven't uploaded yet, oldest first.
    func pendingPhotos(deliveryID: String) -> [OutboxItem] {
        items.filter {
            guard $0.deliveryID == deliveryID, case .photo = $0.action else { return false }
            return true
        }
    }

    func hasPendingPhoto(deliveryID: String, kind: PhotoKind) -> Bool {
        items.contains {
            guard $0.deliveryID == deliveryID, case .photo(let photo) = $0.action else { return false }
            return photo.kind == kind
        }
    }

    /// The newest signature for this delivery that hasn't uploaded yet.
    func pendingSignature(deliveryID: String) -> (item: OutboxItem, signature: OutboxSignatureAction)? {
        for item in items.reversed() where item.deliveryID == deliveryID {
            if case .signature(let signature) = item.action { return (item, signature) }
        }
        return nil
    }

    func fileURL(_ name: String) -> URL {
        Self.filesFolder.appending(path: name)
    }

    /// The delivery as it will be once everything waiting for it has uploaded: the server's copy with
    /// queued status, tracking and signature changes applied on top.
    func overlay(_ delivery: Delivery) -> Delivery {
        var result = delivery
        for item in items where item.deliveryID == delivery.id {
            switch item.action {
            case .status(let status):
                result.applyStatus(status.status, at: status.at, receivedBy: status.receivedBy)
            case .tracking(let on):
                result.applyTracking(on)
            case .wait(let wait):
                result.applyWait(wait)
            case .signature(let signature):
                result.hasSignature = true
                result.receivedBy = signature.signerName
                result.signedAt = APIClient.isoString(from: signature.signedAt)
            case .driverNotes(let notes):
                result.driverNotes = notes
            case .finalPrice(let price):
                result.finalPrice = price
            default:
                break
            }
        }
        return result
    }

    // MARK: - Adding

    /// Queues a status or tracking change and starts sending. Returns the item's id.
    @discardableResult
    func enqueue(_ action: OutboxAction, deliveryID: String?, deliveryTitle: String?, createdAt: Date = .now) -> UUID {
        let item = OutboxItem(
            id: UUID(), deliveryID: deliveryID, deliveryNumber: nil, deliveryTitle: deliveryTitle,
            createdAt: createdAt, action: action
        )
        insert(item)
        return item.id
    }

    /// Saves the JPEG to disk first, then queues the photo. Throws only if the file can't be written.
    @discardableResult
    func enqueuePhoto(
        jpeg: Data, kind: PhotoKind, takenAt: Date, lat: Double?, lng: Double?,
        deliveryID: String, deliveryTitle: String?
    ) throws -> UUID {
        let clientID = UUID()
        let fileName = "photo-\(clientID.uuidString).jpg"
        try writeFile(jpeg, named: fileName)
        let action = OutboxPhotoAction(
            clientID: clientID, kind: kind, takenAt: takenAt, lat: lat, lng: lng, fileName: fileName)
        return enqueue(.photo(action), deliveryID: deliveryID, deliveryTitle: deliveryTitle, createdAt: takenAt)
    }

    /// Saves the signature PNG to disk first, then queues it. Throws only if the file can't be written.
    @discardableResult
    func enqueueSignature(
        png: Data, signerName: String, signedAt: Date, lat: Double?, lng: Double?,
        deliveryID: String, deliveryTitle: String?
    ) throws -> UUID {
        let fileName = "signature-\(UUID().uuidString).png"
        try writeFile(png, named: fileName)
        let action = OutboxSignatureAction(
            signerName: signerName, signedAt: signedAt, lat: lat, lng: lng, fileName: fileName)
        return enqueue(.signature(action), deliveryID: deliveryID, deliveryTitle: deliveryTitle, createdAt: signedAt)
    }

    /// Swaps a waiting item's change for a newer one (for example the latest copy of an invoice that hasn't
    /// been saved yet). False when it's being sent right now or is gone, so the caller queues a new item.
    @discardableResult
    func replaceAction(_ id: UUID, with action: OutboxAction) -> Bool {
        guard id != sendingID, let index = items.firstIndex(where: { $0.id == id }), !items[index].isBlocked else {
            return false
        }
        items[index].action = action
        save()
        process()
        return true
    }

    /// Adds the location to queued photos that were saved before it was known. Photos already uploading
    /// (or refused) are left as they are.
    func addLocation(_ lat: Double, _ lng: Double, toPhotos ids: [UUID]) {
        var changed = false
        for id in ids where id != sendingID {
            guard let index = items.firstIndex(where: { $0.id == id }), !items[index].isBlocked,
                  case .photo(let photo) = items[index].action, photo.lat == nil, photo.lng == nil else { continue }
            items[index].action = .photo(OutboxPhotoAction(
                clientID: photo.clientID, kind: photo.kind, takenAt: photo.takenAt, lat: lat, lng: lng,
                fileName: photo.fileName))
            changed = true
        }
        if changed { save() }
    }

    /// Replaces a refused item's change with a newer one in the same place in the queue, and takes the
    /// `absorbed` items (later changes already merged into `action`) out of the queue. The refusal is
    /// cleared and sending starts again. False when the item isn't refused any more, or it or any absorbed
    /// item is being sent right now or is gone; nothing is changed then.
    @discardableResult
    func replaceRefused(_ id: UUID, with action: OutboxAction, absorbing absorbed: [UUID]) -> Bool {
        guard id != sendingID, !absorbed.contains(where: { $0 == sendingID }),
              let index = items.firstIndex(where: { $0.id == id }), items[index].isBlocked,
              absorbed.allSatisfy({ later in items.contains { $0.id == later } }) else {
            return false
        }
        items[index].action = action
        items[index].isBlocked = false
        items[index].lastError = nil
        items[index].errorStatus = nil
        items.removeAll { absorbed.contains($0.id) }
        save()
        // Anyone waiting on an absorbed change learns it's still on its way (now inside the refused item).
        for later in absorbed {
            waiters.removeValue(forKey: later)?.resume(returning: .queued)
        }
        process()
        return true
    }

    /// The item is being sent right now (it can't be changed or discarded).
    func isSending(_ id: UUID) -> Bool { sendingID == id }

    // MARK: - Waiting for one item

    /// Waits until the item is sent or refused, or until `timeout`. Lets a screen behave exactly as before
    /// when there's signal (show the server's answer or error), and carry on offline when there isn't.
    func outcome(for id: UUID, timeout: Duration = .seconds(12)) async -> Outcome {
        if let done = finished.removeValue(forKey: id) { return done }
        guard let item = items.first(where: { $0.id == id }) else { return .sent(nil) }
        if item.isBlocked, let message = item.lastError {
            return .rejected(.server(status: item.errorStatus ?? 400, message: message))
        }
        guard Connectivity.shared.isOnline, api.token != nil else { return .queued }

        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.waiters.removeValue(forKey: id)?.resume(returning: .queued)
            }
        }
    }

    // MARK: - Retrying, fixing, discarding

    /// "Try now", foreground, and after login: send everything that isn't refused.
    func resume() {
        for index in items.indices where !items[index].isBlocked && items[index].lastError != nil {
            items[index].lastError = nil
        }
        process()
    }

    /// NWPathMonitor says the signal is back.
    func connectionReturned() {
        process()
    }

    /// Tries a refused item again (for example after fixing the problem in the portal).
    func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isBlocked = false
        items[index].lastError = nil
        items[index].errorStatus = nil
        save()
        process()
    }

    /// Fixes a Delivered refused for a missing signature: adds the "Not signed" note and sends with `force`.
    func resendWithoutSignature(_ id: UUID, reason: String) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              case .status(var status) = items[index].action else { return }
        let extra = status.note?.nilIfBlank.map { " (\($0))" } ?? ""
        status.note = "Not signed: \(reason.trimmed)\(extra)"
        status.force = true
        items[index].action = .status(status)
        retry(id)
    }

    /// Permanently removes a waiting item and its file (only after the driver confirms).
    func discard(_ id: UUID) {
        guard id != sendingID, let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        deleteFile(of: item)
        save()
        waiters.removeValue(forKey: id)?.resume(returning: .queued)
        // The rest of that delivery's changes can go now.
        process()
    }

    // MARK: - Sending

    private enum SendResult {
        case sent
        /// No connection, or signed out: stop this run, try again later.
        case stopRun
        /// The server had a problem with this one (5xx): try the other lanes, retry this one later.
        case skipLane
        /// Refused: this lane is stopped until the driver deals with it.
        case blocked
    }

    /// Sends waiting items one at a time until everything is sent or nothing more can go right now.
    func process() {
        guard runTask == nil, api.token != nil, nextItem(skipping: []) != nil else {
            scheduleRetry()
            return
        }
        beginBackgroundTime()
        runTask = Task { [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        var skippedLanes: Set<String> = []
        while api.token != nil, !Task.isCancelled, let item = nextItem(skipping: skippedLanes) {
            let result = await send(item)
            if result == .stopRun { break }
            if result == .skipLane { skippedLanes.insert(item.lane) }
        }
        runTask = nil
        endBackgroundTime()
        scheduleRetry()
    }

    /// The oldest item that's first in its lane, skipping lanes that are stopped.
    private func nextItem(skipping skipped: Set<String>) -> OutboxItem? {
        var seen: Set<String> = []
        for item in items {
            guard seen.insert(item.lane).inserted else { continue }
            if item.isBlocked || skipped.contains(item.lane) { continue }
            return item
        }
        return nil
    }

    private func send(_ item: OutboxItem) async -> SendResult {
        sendingID = item.id
        defer { sendingID = nil }

        do {
            let delivery = try await perform(item)
            complete(item, delivery: delivery)
            return .sent
        } catch let error as APIError {
            switch error {
            case .unauthorized:
                // The login screen is showing. Carry on from here once logged in again.
                fail(item, message: "Signed out. Will continue after you log in.", outcome: .queued)
                return .stopRun
            case .network:
                fail(item, message: "No connection. Will retry automatically.", outcome: .queued)
                return .stopRun
            case .decoding:
                // The server accepted it (2xx) but sent something unexpected back. It went through.
                complete(item, delivery: nil)
                return .sent
            case .server(let status, let message) where status == 0 || status == 408 || status == 429 || status >= 500:
                fail(item, message: message, outcome: .queued)
                return .skipLane
            case .server(let status, let message):
                block(item, status: status, message: message, error: error)
                return .blocked
            default:
                // Any other refusal (login replies, duplicate client) can't be fixed by retrying.
                block(item, status: error.status ?? 400, message: error.localizedDescription, error: error)
                return .blocked
            }
        } catch {
            // Only reading the saved photo or signature file can fail here.
            let apiError = APIError.server(status: 400, message: "The saved file is missing: \(error.localizedDescription)")
            block(item, status: 400, message: apiError.localizedDescription, error: apiError)
            return .blocked
        }
    }

    /// Sends one item. Returns the updated delivery for status, tracking and signature changes.
    private func perform(_ item: OutboxItem) async throws -> Delivery? {
        let deliveryID = item.deliveryID ?? ""
        switch item.action {
        case .status(let action):
            let body = StatusUpdateRequest(
                status: action.status, note: action.note, lat: action.lat, lng: action.lng,
                receivedBy: action.receivedBy, force: action.force ? true : nil, at: action.at
            )
            let response: DeliveryResponse = try await api.send(.post, "/deliveries/\(deliveryID)/status", body: body)
            return response.delivery

        case .tracking(let on):
            let response: DeliveryResponse = try await api.send(
                .post, "/deliveries/\(deliveryID)/tracking", body: TrackingRequest(on: on))
            return response.delivery

        case .wait(let wait):
            let response: DeliveryResponse = try await api.send(
                .post, "/deliveries/\(deliveryID)/wait", body: wait)
            return response.delivery

        case .issue(let issue):
            var form = MultipartForm()
            form.addField("stage", issue.stage.rawValue)
            form.addField("reason", issue.reason.rawValue)
            form.addField("note", issue.note)
            form.addField("client_id", issue.clientID.uuidString.lowercased())
            form.addField("at", APIClient.isoString(from: issue.at))
            for (index, name) in issue.fileNames.enumerated() {
                let data = try Data(contentsOf: fileURL(name))
                form.addFile("file", filename: "problem-\(index + 1).jpg", mimeType: UploadFileType.jpeg.mimeType, data: data)
            }
            let _: EmptyResponse = try await api.upload("/deliveries/\(deliveryID)/issues", form: form)
            return nil

        case .photo(let photo):
            let saved = try Data(contentsOf: fileURL(photo.fileName))
            // The server checks the real file type: send JPEG or HEIC as is, anything else re-encoded as JPEG.
            let data: Data
            let type: UploadFileType
            switch UploadFileType.detect(saved) {
            case .jpeg?: (data, type) = (saved, .jpeg)
            case .heic?: (data, type) = (saved, .heic)
            default:
                guard let jpeg = UploadFileType.jpegData(from: saved) else {
                    throw APIError.server(status: 400, message: "This photo isn't a JPEG or HEIC image, so it can't be uploaded.")
                }
                (data, type) = (jpeg, .jpeg)
            }
            var form = MultipartForm()
            form.addField("kind", photo.kind.rawValue)
            form.addField("taken_at", APIClient.isoString(from: photo.takenAt))
            form.addField("lat", photo.lat.map { String($0) })
            form.addField("lng", photo.lng.map { String($0) })
            form.addField("client_id", photo.clientID.uuidString.lowercased())
            form.addFile("file", filename: "photo.\(type.fileExtension)", mimeType: type.mimeType, data: data)
            let _: PhotoUploadResponse = try await api.upload("/deliveries/\(deliveryID)/photos", form: form)
            return nil

        case .signature(let signature):
            let saved = try Data(contentsOf: fileURL(signature.fileName))
            // Signatures always go as PNG (one saved as JPEG by an older version is converted here).
            let data: Data
            if UploadFileType.detect(saved) == .png {
                data = saved
            } else if let png = UploadFileType.pngData(from: saved) {
                data = png
            } else {
                throw APIError.server(status: 400, message: "This signature isn't a readable image, so it can't be uploaded.")
            }
            var form = MultipartForm()
            form.addFile("file", filename: "signature.png", mimeType: UploadFileType.png.mimeType, data: data)
            form.addField("signer_name", signature.signerName)
            form.addField("lat", signature.lat.map { String($0) })
            form.addField("lng", signature.lng.map { String($0) })
            form.addField("signed_at", APIClient.isoString(from: signature.signedAt))
            let response: DeliveryResponse = try await api.upload("/deliveries/\(deliveryID)/signature", form: form)
            return response.delivery

        case .driverNotes(let notes):
            let response: DeliveryResponse = try await api.send(
                .patch, "/deliveries/\(deliveryID)", body: DriverNotesPatch(driverNotes: notes))
            return response.delivery

        case .finalPrice(let price):
            let response: DeliveryResponse = try await api.send(
                .patch, "/deliveries/\(deliveryID)", body: FinalPricePatch(finalPrice: price))
            return response.delivery

        case .mileage(let upload):
            let _: MileageTripResponse = try await api.send(.post, "/mileage", body: upload)
            return nil

        case .liveDayStart(let start):
            let body = LiveDayStartRequest(
                companyId: start.companyID, odometer: start.odometer, clientId: start.clientID, at: start.at)
            let response: LiveDayActionResponse = try await api.send(.post, "/admin/live-day/start", body: body)
            LiveDayManager.shared.serverStarted(segmentID: start.clientID, response: response)
            return nil

        case .liveDaySwitch(let change):
            let body = LiveDayStartRequest(
                companyId: change.companyID, odometer: change.odometer, clientId: change.clientID, at: change.at)
            let response: LiveDayActionResponse = try await api.send(.post, "/admin/live-day/switch", body: body)
            LiveDayManager.shared.serverSwitched(endedSegmentID: change.endedSegmentID, newSegmentID: change.clientID,
                                                 response: response)
            return nil

        case .liveDayEnd(let end):
            let body = LiveDayEndRequest(odometer: end.odometer, at: end.at)
            let response: LiveDayActionResponse = try await api.send(.post, "/admin/live-day/end", body: body)
            LiveDayManager.shared.serverEnded(endedSegmentID: end.endedSegmentID, response: response)
            return nil

        case .liveDayExtend(let minutes):
            let response: LiveDayActionResponse = try await api.send(
                .post, "/admin/live-day/extend", body: LiveDayExtendRequest(minutes: minutes))
            LiveDayManager.shared.serverExtended(response: response)
            return nil

        case .mileageConfirm(let confirm):
            let tripID = try await tripID(for: confirm)
            let body = MileageConfirmRequest(miles: confirm.miles, gpsMiles: confirm.gpsMiles)
            let _: MileageTripResponse = try await api.send(.patch, "/mileage/\(tripID)", body: body)
            LiveDayManager.shared.serverConfirmed(segmentID: confirm.segmentID)
            return nil

        case .invoiceCreate(let create):
            let response = try await api.sendJSON(.post, "/invoices", json: create.body, as: InvoiceResponseBody.self)
            InvoiceStore.shared.serverSaved(response.invoice, clientRef: create.clientRef)
            return nil

        case .invoicePatch(let patch):
            let id = try await InvoiceStore.shared.resolveID(patch.invoiceID, clientRef: patch.clientRef)
            let response = try await api.sendJSON(.patch, "/invoices/\(id)", json: patch.body, as: InvoiceResponseBody.self)
            InvoiceStore.shared.serverSaved(response.invoice, clientRef: patch.clientRef)
            return nil

        case .expenseCreate(let create):
            let response = try await api.sendJSON(.post, "/expenses", json: create.body, as: ExpenseResponseBody.self)
            ExpenseStore.shared.serverSaved(response.expense)
            return nil

        case .expensePatch(let patch):
            let id = try await ExpenseStore.shared.resolveID(patch.target)
            let response = try await api.sendJSON(.patch, "/expenses/\(id)", json: patch.body, as: ExpenseResponseBody.self)
            ExpenseStore.shared.serverSaved(response.expense)
            return nil

        case .expenseReceipt(let receipt):
            let id = try await ExpenseStore.shared.resolveID(receipt.target)
            let data = try Data(contentsOf: fileURL(receipt.fileName))
            // The content type always matches the real file (JPEG, PNG, HEIC or PDF).
            guard let type = UploadFileType.detect(data) else {
                throw APIError.server(status: 400, message: "This receipt isn't a JPEG, PNG, HEIC or PDF file, so it can't be uploaded.")
            }
            let (body, _) = try await api.data(
                "PUT", "/expenses/\(id)/receipt", query: ["name": receipt.name],
                rawBody: (data, type.mimeType), timeout: 120
            )
            if let response = try? APIClient.typedDecoder.decode(ExpenseResponseBody.self, from: body) {
                ExpenseStore.shared.serverSaved(response.expense)
            }
            return nil

        case .expenseReceiptDelete(let target):
            let id = try await ExpenseStore.shared.resolveID(target)
            let response: ExpenseResponseBody = try await api.send(.delete, "/expenses/\(id)/receipt")
            ExpenseStore.shared.serverSaved(response.expense)
            return nil

        case .expenseDelete(let target):
            let id = try await ExpenseStore.shared.resolveID(target)
            let _: EmptyResponse = try await api.send(.delete, "/expenses/\(id)")
            ExpenseStore.shared.serverDeleted(id: id)
            return nil

        case .expenseRestore(let target):
            let id = try await ExpenseStore.shared.resolveID(target)
            let (body, _) = try await api.data("POST", "/expenses/\(id)/restore")
            if let response = try? APIClient.typedDecoder.decode(ExpenseResponseBody.self, from: body) {
                ExpenseStore.shared.serverSaved(response.expense)
            } else {
                await ExpenseStore.shared.refresh()
            }
            return nil

        case .appSettings(let body):
            let response = try await api.sendJSON(.patch, "/admin/app-settings", json: body, as: AppSettingsResponse.self)
            FinanceSettingsStore.shared.serverSaved(app: response.settings)
            return nil

        case .invoiceSettings(let body):
            let response = try await api.sendJSON(.patch, "/admin/invoice-settings", json: body, as: InvoiceSettingsResponse.self)
            FinanceSettingsStore.shared.serverSaved(invoice: response.settings)
            return nil
        }
    }

    /// The trip id for Confirm miles: from the switch or end response, or else looked up in the mileage log
    /// by the segment's `client_id` (a retried switch or end answers `ended_trip: null`).
    private func tripID(for confirm: MileageConfirmAction) async throws -> String {
        if let id = confirm.tripID ?? LiveDayManager.shared.tripID(forSegment: confirm.segmentID) { return id }
        let query = [URLQueryItem(name: "from", value: confirm.date), URLQueryItem(name: "to", value: confirm.date)]
        let log: MileageSummary = try await api.send(.get, "/mileage", query: query)
        if let trip = (log.trips ?? []).first(where: { $0.clientId == confirm.segmentID }) {
            return trip.id
        }
        throw APIError.server(status: 404, message: "This trip isn't in the mileage log yet.")
    }

    private func complete(_ item: OutboxItem, delivery: Delivery?) {
        items.removeAll { $0.id == item.id }
        deleteFile(of: item)
        save()
        lastCompletedDeliveryID = item.deliveryID
        completionTick += 1
        if let delivery {
            // Start or stop live location as tracking really turned on or off on the server.
            LocationSharing.shared.deliveryChanged(overlay(delivery))
        }
        finish(item.id, with: .sent(delivery))
    }

    private func fail(_ item: OutboxItem, message: String, outcome: Outcome) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index].lastError = message
            save()
        }
        finish(item.id, with: outcome)
    }

    private func block(_ item: OutboxItem, status: Int, message: String, error: APIError) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index].isBlocked = true
            items[index].lastError = message
            items[index].errorStatus = status
            save()
        }
        finish(item.id, with: .rejected(error))
    }

    private func finish(_ id: UUID, with outcome: Outcome) {
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(returning: outcome)
        } else if case .queued = outcome {
            // Nobody is waiting; a "queued" result isn't worth remembering.
        } else {
            finished[id] = outcome
            if finished.count > 50 { finished.removeAll() }
        }
    }

    /// Every 30 seconds while anything is waiting (and not refused).
    private func scheduleRetry() {
        guard retryTask == nil, nextItem(skipping: []) != nil else { return }
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.nextItem(skipping: []) != nil else { break }
                if self.runTask == nil { self.process() }
            }
            self?.retryTask = nil
        }
    }

    // MARK: - Background time

    /// Keeps sending for a while after the phone is locked or another app is opened.
    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Outbox") { [weak self] in
            self?.endBackgroundTime()
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Disk

    private func insert(_ item: OutboxItem) {
        items.append(item)
        // Oldest first. A photo's time is when it was taken, which can be a little before other taps.
        items.sort { $0.createdAt < $1.createdAt }
        save()
        process()
    }

    private func save() {
        // The saved list couldn't be read yet (before the first unlock): writing now would replace
        // everything in it. The changes stay in memory and are merged in once it can be read.
        guard !savedListUnread else { return }
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(items).write(to: Self.listFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            #if DEBUG
            print("Outbox: couldn't save: \(error)")
            #endif
        }
    }

    /// True while `outbox.json` exists but couldn't be read (the phone hasn't been unlocked since it
    /// restarted). Nothing is written over it until it has been read and merged.
    private(set) var savedListUnread = false

    /// One saved item, or nil if it can't be decoded (for example a kind of change from a newer version).
    /// Lets one bad item be skipped without losing the rest of the list.
    private struct SavedItem: Decodable {
        let item: OutboxItem?

        init(from decoder: Decoder) throws {
            item = try? OutboxItem(from: decoder)
        }
    }

    /// Reads `outbox.json` one item at a time. Nil when the file can't be read or isn't a list at all;
    /// otherwise the good items and how many were skipped.
    nonisolated static func decodeSavedItems(_ data: Data) -> (items: [OutboxItem], skipped: Int)? {
        guard let saved = try? JSONDecoder().decode([SavedItem].self, from: data) else { return nil }
        let good = saved.compactMap(\.item)
        return (good, saved.count - good.count)
    }

    private func load() {
        let url = Self.listFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            savedListUnread = false
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if !UIApplication.shared.isProtectedDataAvailable {
                // Before the first unlock: wait for `protectedDataDidBecomeAvailable` and load again.
                savedListUnread = true
                return
            }
            // Unreadable for another reason. Keep a copy before anything can be written over it.
            savedListUnread = !keepCopyOfSavedList()
            return
        }
        let decoded = Self.decodeSavedItems(data)
        if decoded == nil || decoded?.skipped ?? 0 > 0 {
            // Some (or all) of it can't be read: keep the original beside it before saving over it.
            guard keepCopyOfSavedList() else {
                savedListUnread = true
                return
            }
            #if DEBUG
            print("Outbox: kept a copy of outbox.json; skipped \(decoded.map { String($0.skipped) } ?? "all") item(s)")
            #endif
        }
        let saved = decoded?.items ?? []
        let wasUnread = savedListUnread
        savedListUnread = false
        // Anything added while the list couldn't be read is kept too (the file's copy wins for the same id).
        let savedIDs = Set(saved.map(\.id))
        let addedMeanwhile = items.filter { !savedIDs.contains($0.id) }
        items = (saved + addedMeanwhile).sorted { $0.createdAt < $1.createdAt }
        if wasUnread || decoded == nil || decoded?.skipped ?? 0 > 0 {
            save()
        }
        // Loaded after launch: send what was waiting (at launch, sending starts after the login check).
        if wasUnread { process() }
    }

    /// Copies `outbox.json` to `outbox-unreadable-<time>.json` in the same folder. False if it couldn't.
    private func keepCopyOfSavedList() -> Bool {
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let copy = Self.folder.appending(path: "outbox-unreadable-\(stamp)-\(UUID().uuidString.prefix(8)).json")
        do {
            try FileManager.default.copyItem(at: Self.listFile, to: copy)
            return true
        } catch {
            #if DEBUG
            print("Outbox: couldn't keep a copy of outbox.json: \(error)")
            #endif
            return false
        }
    }

    /// The phone was unlocked (or the app came back): read the saved list if it couldn't be read before.
    private func reloadIfUnread() {
        guard savedListUnread else { return }
        load()
    }

    func writeFile(_ data: Data, named name: String) throws {
        try FileManager.default.createDirectory(at: Self.filesFolder, withIntermediateDirectories: true)
        try data.write(to: fileURL(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func deleteFile(of item: OutboxItem) {
        for name in item.fileNames {
            try? FileManager.default.removeItem(at: fileURL(name))
        }
    }

    /// Problem reports for this delivery still waiting to upload.
    func pendingIssues(deliveryID: String) -> [OutboxIssueAction] {
        items.compactMap {
            guard $0.deliveryID == deliveryID, case .issue(let issue) = $0.action else { return nil }
            return issue
        }
    }
}
#endif
