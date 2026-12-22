#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Detail/DeliveryDetailModel.swift).

import CoreLocation
import Foundation
import Observation

/// Loads one delivery with its photos and history, and makes the admin's changes to it. Every change
/// (status, tracking, driver notes, final price; photos and the signature from their own screens) goes
/// through the outbox, so it works with no signal and uploads later.
@Observable
final class AdminDeliveryDetailModel {
    /// What happened to a status change, so the screen can react (for example ask for a signature on 409).
    enum StatusOutcome {
        case success
        /// No signal (or a slow one): saved in the outbox and shown on screen; uploads later.
        case queued
        /// The server refused Delivered because a signature is required (409).
        case needsSignature
        case failed
    }

    /// What happened to an edit (driver notes, final price, tracking, arrived and waiting).
    enum EditOutcome {
        case saved
        case queued
        case failed
    }

    /// Where the phone is compared with the stop, before Arrived.
    enum ArrivalCheck {
        /// Within `rates.arrival.radius_feet`: one tap is enough.
        case inside
        /// Farther than the radius (in miles).
        case far(miles: Double)
        /// No location (turned off, no fix in time, or the Mac).
        case noLocation
        /// The stop has no pin.
        case noCoordinates
    }

    /// Used when the rates don't say (or can't be loaded with no signal).
    static let defaultArrivalRadiusFeet = 1000.0

    let id: String
    private(set) var delivery: Delivery?
    private(set) var photos: [DeliveryPhoto] = []
    private(set) var events: [DeliveryEvent] = []
    /// Added charges (overnight, other).
    private(set) var charges: [DeliveryCharge] = []
    /// Order files and problem reports.
    private(set) var attachments: [DeliveryAttachment] = []
    private(set) var issues: [DeliveryIssue] = []
    /// Order files picked here that are uploading or failed (with Retry).
    let fileQueue = OrderFileQueue()
    /// The last `card_charge` the server answered with, shown until the screen closes.
    var lastCardCharge: CardChargeResult?
    /// `rates.waiting`, for the waiting charge math.
    private(set) var waitingRates: RateWaiting = .standard
    /// `rates.overnight`, the overnight hold price per night by load type (nil until the rates load).
    private(set) var overnightRates: RateOvernight?
    /// The full invoice, once the Payment screen loaded it. Reloaded with the delivery after a change.
    private(set) var invoice: Invoice?
    private(set) var isLoading = false
    /// True while a change is being sent.
    private(set) var isUpdating = false
    /// True while the phone's location is being checked for Arrived.
    private(set) var isCheckingArrival = false
    /// Load failure with nothing to show yet.
    private(set) var loadError: String?
    /// Failure of an action, shown as an alert.
    var actionError: String?

    /// Called whenever the delivery changes, so the jobs list stays current.
    var onDeliveryChanged: ((Delivery) -> Void)?

    private let api: APIClient
    private let location: LocationProvider
    /// True once the server answered while this screen was open.
    private var hasLoaded = false
    private var pendingLoad: Task<Void, Never>?

    init(id: String, initial: Delivery?, api: APIClient = .shared, location: LocationProvider = .shared) {
        self.id = id
        self.delivery = initial.map { Outbox.shared.overlay($0) }
        self.api = api
        self.location = location
    }

    private var outbox: Outbox { .shared }

    /// At least one drop off photo, counting ones still waiting to upload.
    var hasDropoffPhotos: Bool {
        photos.contains { $0.photoKind == .delivery }
            || outbox.hasPendingPhoto(deliveryID: id, kind: .delivery)
    }

    /// Drop off photos, counting ones still waiting to upload.
    var dropoffPhotoCount: Int {
        photos.count { $0.photoKind == .delivery }
            + outbox.pendingPhotos(deliveryID: id).count {
                if case .photo(let photo) = $0.action { return photo.kind == .delivery }
                return false
            }
    }

    /// Photos the server has (with a URL to load them from).
    var viewablePhotos: [DeliveryPhoto] { photos.filter { $0.url?.nilIfBlank != nil } }

    // MARK: - Loading

    /// Loads from the server and saves a copy for offline use. With no signal, shows the saved copy.
    /// Changes still waiting in the outbox are always applied on top.
    func load() async {
        isLoading = true
        defer { isLoading = false }

        if !hasLoaded, let cached = OfflineCache.detail(id: id) {
            show(cached)
        }

        if let rates = try? await api.rates() {
            if let waiting = rates.waiting { waitingRates = waiting }
            if let overnight = rates.overnight { overnightRates = overnight }
        }

        do {
            let detail = try await api.delivery(id: id)
            OfflineCache.saveDetail(detail)
            show(detail)
            hasLoaded = true
            loadError = nil
            LocationSharing.shared.deliveryChanged(outbox.overlay(detail.delivery))
        } catch {
            if case .unauthorized? = error as? APIError { return }
            guard let message = userMessage(for: error) else { return }
            if delivery == nil { loadError = message }
        }
    }

    /// Reloads once things settle, so several uploads finishing in a row cause one reload.
    func loadSoon() {
        pendingLoad?.cancel()
        pendingLoad = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.pendingLoad = nil
            await self.load()
        }
    }

    /// Re-applies the outbox after something was queued, discarded or refused (no network call).
    func reapplyOutbox() {
        guard let delivery else { return }
        let base = OfflineCache.detail(id: id)?.delivery ?? delivery
        self.delivery = outbox.overlay(base)
    }

    private func show(_ detail: DeliveryDetail) {
        delivery = outbox.overlay(detail.delivery)
        photos = detail.photos ?? []
        events = detail.events ?? []
        charges = detail.charges ?? detail.delivery.charges ?? []
        attachments = detail.attachments ?? []
        issues = detail.issues ?? []
    }

    // MARK: - Status

    /// Marks a status with the phone's location (gives up on location after about 5 seconds), through the
    /// outbox. With signal it behaves like sending directly (including the 409 when a signature is needed);
    /// without, it's saved, shown on screen, and uploaded later.
    @discardableResult
    func setStatus(_ status: DeliveryStatus, note: String? = nil, receivedBy: String? = nil,
                   force: Bool = false) async -> StatusOutcome {
        guard !isUpdating else { return .failed }
        isUpdating = true
        defer { isUpdating = false }

        // The real time of the tap, sent as `at`.
        let tappedAt = Date.now
        let here = await location.currentLocation()
        let action = OutboxStatusAction(
            status: status,
            note: note?.nilIfBlank,
            lat: here?.coordinate.latitude,
            lng: here?.coordinate.longitude,
            receivedBy: receivedBy?.nilIfBlank,
            force: force,
            at: tappedAt
        )
        let itemID = outbox.enqueue(.status(action), deliveryID: id, deliveryTitle: delivery?.name, createdAt: tappedAt)

        switch await outbox.outcome(for: itemID) {
        case .sent(let updated):
            if let updated { didChange(outbox.overlay(updated)) }
            await load() // the new history entry
            return .success
        case .queued:
            showQueuedChange()
            return .queued
        case .rejected(let error):
            // Refused while the admin is watching: undo it and show why.
            outbox.discard(itemID)
            reapplyOutbox()
            if error.status == 409 && status == .delivered {
                return .needsSignature
            }
            report(error)
            return .failed
        }
    }

    /// Start driving / Share live location (`true`) or Stop sharing (`false`).
    func setTracking(_ on: Bool) async -> EditOutcome {
        await run(.tracking(on: on))
    }

    /// Arrived, Loading / Unloading started, or Undo arrival, recorded at `at` (the real time of the tap,
    /// so it can be queued with no signal). The server never refuses Arrived, so queued taps always work.
    func recordWait(_ stop: WaitStop, _ action: WaitAction, at: Date) async -> EditOutcome {
        await run(.wait(OutboxWaitAction(stop: stop, action: action, at: at)), createdAt: at)
    }

    /// Compares the phone's location with the stop, using `rates.arrival.radius_feet`.
    func arrivalCheck(for stop: WaitStop) async -> ArrivalCheck {
        isCheckingArrival = true
        defer { isCheckingArrival = false }
        let lat = stop == .pickup ? delivery?.pickupLat : delivery?.dropoffLat
        let lng = stop == .pickup ? delivery?.pickupLng : delivery?.dropoffLng
        guard let lat, let lng else { return .noCoordinates }
        guard let here = await location.currentLocation() else { return .noLocation }
        let meters = here.distance(from: CLLocation(latitude: lat, longitude: lng))
        let radiusFeet = await arrivalRadiusFeet()
        if meters * 3.28084 <= radiusFeet { return .inside }
        return .far(miles: meters / 1609.344)
    }

    private func arrivalRadiusFeet() async -> Double {
        let radius = (try? await api.rates())?.arrival?.radiusFeet
        guard let radius, radius > 0 else { return Self.defaultArrivalRadiusFeet }
        return radius
    }

    /// Cancel delivery, sent straight to the server (never through the outbox). `chargeFee` is only true
    /// when Brandon chose to charge the late cancellation fee. Returns true when the server cancelled it.
    func cancelDelivery(note: String?, chargeFee: Bool) async -> Bool {
        guard !isUpdating else { return false }
        if outbox.hasPending(deliveryID: id) {
            actionError = "Changes to this delivery are still waiting to upload. Cancel it once they've gone "
                + "through (see the outbox)."
            return false
        }
        isUpdating = true
        defer { isUpdating = false }
        let here = await location.currentLocation(timeout: .seconds(3))
        let body = CancelDeliveryRequest(
            note: note?.trimmed.nilIfBlank,
            lat: here?.coordinate.latitude,
            lng: here?.coordinate.longitude,
            chargeCancelFee: chargeFee ? true : nil
        )
        do {
            let response: DeliveryResponse = try await api.send(.post, "/deliveries/\(id)/status", body: body)
            didChange(outbox.overlay(response.delivery))
            await load()
            return true
        } catch let error as APIError where Self.isUnconfirmed(error) {
            await reloadAfterLostAnswer()
            return false
        } catch let error as APIError where error.isOffline {
            actionError = "Cancelling needs signal. Nothing was changed, so try again once you're online."
            return false
        } catch {
            report(error)
            return false
        }
    }

    func updateDriverNotes(_ notes: String) async -> EditOutcome {
        await run(.driverNotes(notes.trimmed.nilIfBlank))
    }

    /// Sets the final price, or clears it when `price` is nil. The server redoes a draft invoice from it.
    func updateFinalPrice(_ price: Double?) async -> EditOutcome {
        await run(.finalPrice(price))
    }

    /// Queues one change for this delivery and waits briefly for the server.
    private func run(_ action: OutboxAction, createdAt: Date = .now) async -> EditOutcome {
        guard !isUpdating else { return .failed }
        isUpdating = true
        defer { isUpdating = false }

        let itemID = outbox.enqueue(action, deliveryID: id, deliveryTitle: delivery?.name, createdAt: createdAt)
        switch await outbox.outcome(for: itemID) {
        case .sent(let updated):
            if let updated { didChange(outbox.overlay(updated)) }
            await load()
            return .saved
        case .queued:
            showQueuedChange()
            return .queued
        case .rejected(let error):
            outbox.discard(itemID)
            reapplyOutbox()
            report(error)
            return .failed
        }
    }

    /// Shows a waiting change as if it were done, here and in the jobs list.
    private func showQueuedChange() {
        reapplyOutbox()
        if let delivery { onDeliveryChanged?(delivery) }
    }

    /// After the signature screen saves: show the new signature and history entry.
    func signatureSaved(_ updated: Delivery) async {
        didChange(updated)
        await load()
    }

    /// After the full edit form saves (online only).
    func edited(_ updated: Delivery) {
        didChange(outbox.overlay(updated))
        loadSoon()
    }

    // MARK: - Online only

    /// `DELETE /photos/{id}`.
    func deletePhoto(_ photo: DeliveryPhoto) async {
        isUpdating = true
        defer { isUpdating = false }
        do {
            _ = try await api.data("DELETE", "/photos/\(photo.id)")
            photos.removeAll { $0.id == photo.id }
            ImageLoader.shared.remove(path: photo.url)
            await load()
        } catch {
            report(error)
        }
    }

    /// The public tracking / proof of delivery link (the same one every time). With no signal, the link saved
    /// with the delivery, if there is one. `reset` makes a new link and the old one stops working.
    func shareLink(reset: Bool = false) async -> String? {
        do {
            let response = try await api.shareLink(id: id, reset: reset)
            if reset { await load() }
            return response.url
        } catch let error as APIError where error.isOffline && !reset {
            if let saved = delivery?.shareUrl?.nilIfBlank { return saved }
            report(error)
            return nil
        } catch {
            report(error)
            return nil
        }
    }

    /// `POST /deliveries/{id}/invoice` with `{}`. Returns the new (or existing) invoice number.
    func createInvoice() async -> String? {
        guard !isUpdating else { return nil }
        isUpdating = true
        defer { isUpdating = false }
        do {
            let response: CreateInvoiceResponse = try await api.send(
                .post, "/deliveries/\(id)/invoice", body: EmptyBody())
            await load() // the delivery now carries its invoice
            if let delivery { onDeliveryChanged?(delivery) }
            return response.invoice.numberLabel
        } catch {
            report(error)
            return nil
        }
    }

    // MARK: - Problem reports

    /// Saves the photos to disk and queues the report (one `client_id` for the report, sent on every retry).
    /// Returns nil when sent or queued, or the error to show.
    func reportProblem(stage: WaitStop, reason: IssueReason, note: String?, photos: [Data]) async -> String? {
        guard !isUpdating else { return "Another change is still being sent. Try again in a moment." }
        let clientID = UUID()
        var names: [String] = []
        do {
            for (index, data) in photos.enumerated() {
                let name = "issue-\(clientID.uuidString)-\(index).jpg"
                try outbox.writeFile(data, named: name)
                names.append(name)
            }
        } catch {
            return "The photos couldn't be saved on this phone: \(error.localizedDescription)"
        }
        let action = OutboxIssueAction(clientID: clientID, stage: stage, reason: reason, note: note,
                                       at: .now, fileNames: names)
        switch await run(.issue(action)) {
        case .saved, .queued:
            return nil
        case .failed:
            let message = actionError
            actionError = nil
            return message ?? "The report wasn't saved. Try again."
        }
    }

    /// `PATCH /issues/{id}`: Mark resolved (with a note) or Reopen. Needs signal.
    func setIssueResolved(_ issue: DeliveryIssue, resolved: Bool, resolution: String?) async -> Bool {
        let body = IssueResolveRequest(resolved: resolved, resolution: resolved ? resolution?.trimmed.nilIfBlank : nil)
        return await online { [self] in
            let _: EmptyResponse = try await api.send(.patch, "/issues/\(issue.id)", body: body)
        } == .done
    }

    // MARK: - Waiting, added charges and the card (online only, never through the outbox)

    /// `POST /deliveries/{id}/wait-charge`. Both 0 means no charge. `chargeCard: false` keeps it off the
    /// card on file. Returns true when the server saved it.
    @discardableResult
    func decideWaiting(pickupMinutes: Int, dropoffMinutes: Int, chargeCard: Bool?) async -> Bool {
        let body = WaitChargeRequest(pickupMinutes: pickupMinutes, dropoffMinutes: dropoffMinutes, chargeCard: chargeCard)
        return await online { [self] in
            let response: DeliveryChangeResponse = try await api.send(.post, "/deliveries/\(id)/wait-charge", body: body)
            apply(response)
        } == .done
    }

    /// What happened to an added charge.
    enum AddChargeOutcome {
        /// The server saved it (or it was found after a lost answer).
        case added
        /// No answer came back and it isn't on the delivery after reloading: it may still be saved, so a retry
        /// must send exactly the same charge with the same `client_id`.
        case unconfirmed
        /// The server answered with an error (like 400 or 409): nothing was saved.
        case rejected
        /// It never left the phone: nothing was saved.
        case notSent
    }

    /// `POST /deliveries/{id}/charges`. The request's `client_id` is kept by the caller and sent again on a
    /// retry, so a charge is never added twice.
    func addCharge(_ request: AddChargeRequest) async -> AddChargeOutcome {
        let before = Set(charges.map(\.id))
        let outcome = await online { [self] in
            let response: DeliveryChangeResponse = try await api.send(.post, "/deliveries/\(id)/charges", body: request)
            apply(response)
        }
        switch outcome {
        case .done:
            return .added
        case .unconfirmed:
            // Reloaded already: the charge is there when its client_id came back, or a new one appeared.
            let found = charges.contains { charge in
                if let clientID = charge.clientId { return clientID == request.clientId }
                return !before.contains(charge.id)
            }
            return found ? .added : .unconfirmed
        case .rejected:
            return .rejected
        case .notSent:
            return .notSent
        }
    }

    /// `DELETE /charges/{id}` (until the invoice is sent).
    @discardableResult
    func deleteCharge(_ charge: DeliveryCharge) async -> Bool {
        await online { [self] in
            _ = try await api.data("DELETE", "/charges/\(charge.id)")
            charges.removeAll { $0.id == charge.id }
        } == .done
    }

    /// `POST /invoices/{id}/charge-card`: only ever when Brandon taps (never automatically). The server never
    /// charges more than the balance, so a second tap is safe.
    @discardableResult
    func chargeCard(invoiceID: String) async -> Bool {
        await online { [self] in
            let response: DeliveryChangeResponse = try await api.send(
                .post, "/invoices/\(invoiceID)/charge-card", body: EmptyBody())
            lastCardCharge = response.cardCharge
        } == .done
    }

    /// `DELETE /deliveries/{id}/cancel-fee`: voids the draft invoice and releases any hold.
    @discardableResult
    func removeCancelFee() async -> Bool {
        await online { [self] in
            let response: DeliveryChangeResponse = try await api.send(.delete, "/deliveries/\(id)/cancel-fee")
            apply(response)
        } == .done
    }

    private func apply(_ response: DeliveryChangeResponse) {
        if let updated = response.delivery { didChange(outbox.overlay(updated)) }
        if let updated = response.charges { charges = updated }
        if let cardCharge = response.cardCharge { lastCardCharge = cardCharge }
    }

    /// How an online change ended.
    enum OnlineOutcome: Equatable {
        case done
        /// The request may have reached the server but no answer came back. Already reloaded.
        case unconfirmed
        /// The server answered with an error, so nothing was changed.
        case rejected
        /// It never left the phone, so nothing was changed.
        case notSent
    }

    /// Runs one online change with the busy flag, then reloads. On failure shows what happened: after a lost
    /// answer the delivery and invoice are reloaded (still busy) before another try is allowed.
    private func online(_ work: @escaping () async throws -> Void) async -> OnlineOutcome {
        guard !isUpdating else { return .notSent }
        isUpdating = true
        defer { isUpdating = false }
        do {
            try await work()
            await load()
            await reloadInvoice()
            return .done
        } catch let error as APIError where Self.isUnconfirmed(error) {
            await reloadAfterLostAnswer()
            return .unconfirmed
        } catch let error as APIError where error.isOffline {
            actionError = "This needs signal. Nothing was changed, so try again once you're online."
            return .notSent
        } catch {
            report(error)
            return .rejected
        }
    }

    /// A timeout, a connection lost after sending, an answer that couldn't be read, or a server failure (5xx):
    /// the server may have finished the change.
    private static func isUnconfirmed(_ error: APIError) -> Bool {
        error.mayHaveReachedServer || (error.status ?? 0) >= 500
    }

    /// Says the change couldn't be confirmed and reloads the delivery and invoice, so what's shown is what the
    /// server has before Brandon tries again.
    private func reloadAfterLostAnswer() async {
        await load()
        await reloadInvoice()
        actionError = "Couldn't confirm this went through. The delivery and invoice were reloaded, so check "
            + "them before trying again."
    }

    /// The full invoice (amount due, paid amount, pay link and card). Only once the Payment screen has
    /// loaded it (`force`), so the delivery screen doesn't fetch it for nothing.
    @discardableResult
    func reloadInvoice(force: Bool = false) async -> Error? {
        guard force || invoice != nil else { return nil }
        guard let invoiceID = delivery?.invoice?.id else {
            invoice = nil
            return nil
        }
        do {
            invoice = try await api.invoice(id: invoiceID)
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Helpers

    private func didChange(_ updated: Delivery) {
        delivery = updated
        // Start or stop sharing location as tracking turns on (Start driving, Picked up) or off.
        LocationSharing.shared.deliveryChanged(updated)
        onDeliveryChanged?(updated)
    }

    private func report(_ error: Error) {
        if case .unauthorized? = error as? APIError { return }
        actionError = userMessage(for: error)
    }
}
#endif
