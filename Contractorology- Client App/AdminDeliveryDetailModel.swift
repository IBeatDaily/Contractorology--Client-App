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
