#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/LocationSharing.swift).

import CoreLocation
import Foundation
import Observation

/// Shares the phone's live location with the server (`POST /location`) while at least one delivery
/// has `tracking: true` or a work day is running (`LiveDayManager`), so customers can follow the truck.
///
/// - Gets locations from `SharedLocationManager` (the same GPS feed the mileage counter uses), which holds
///   a `CLBackgroundActivitySession` so updates keep coming with the phone locked or another app open.
///   Stopping here never stops the mileage count.
/// - Throttling for tracked deliveries: at most one send every 15 seconds, skips sends after moving less
///   than 30 meters, but sends at least once a minute while moving.
/// - While a work day is sharing: every 30 seconds or every 200 meters, whichever comes first. When the
///   truck is parked (no new fix for 30 seconds and the last one was at walking speed or slower), the last
///   fix is re-sent every 30 seconds so the customer's map shows Stopped instead of No signal.
/// - Offline: only the newest unsent location is kept and retried; old points are never queued.
/// - Stops (and removes the blue pill) when nothing is tracked and no work day is sharing: the server says
///   `tracking_deliveries: 0`, a refresh shows no tracked deliveries, the day ends or hits its cutoff, or logout.
@Observable
final class LocationSharing {
    static let shared = LocationSharing()

    /// True while live updates and the background session are running.
    private(set) var isSharing = false
    /// When the server last accepted a location. Kept across launches for the Settings screen.
    private(set) var lastSentAt: Date? {
        didSet { UserDefaults.standard.set(lastSentAt, forKey: Keys.lastSentAt) }
    }
    /// A location is waiting to be sent because the last attempt failed (usually no signal).
    private(set) var isWaitingForSignal = false

    /// True when the driver has turned location off for this app, so nothing can be shared.
    var isLocationDenied: Bool {
        location.isDenied
    }

    // Throttle rules from the spec.
    private let minimumInterval: TimeInterval = 15
    private let minimumDistance: CLLocationDistance = 30
    private let maximumSilenceWhileMoving: TimeInterval = 60
    /// Speed (m/s, about 2 mph) above which the phone counts as moving.
    private let movingSpeed: CLLocationSpeed = 1
    // Work day rules: every 30 seconds or 200 meters, never closer together than 5 seconds.
    private let liveDayInterval: TimeInterval = 30
    private let liveDayDistance: CLLocationDistance = 200
    private let liveDayMinimumGap: TimeInterval = 5
    /// At or below this (m/s, about walking pace) the last fix counts as parked. Unknown speed (-1) counts too.
    private let parkedSpeed: CLLocationSpeed = 2

    private let api: APIClient
    private var location: SharedLocationManager { .shared }
    private var retryTask: Task<Void, Never>?

    /// Deliveries known to be tracked. Filled from the jobs list and from detail screen changes.
    private var trackedIDs: Set<String> = []
    /// True while a work day is running and before its sharing cutoff (set by `LiveDayManager`).
    private var liveDayOn = false
    private var heartbeatTask: Task<Void, Never>?

    private var wantsSharing: Bool { liveDayOn || !trackedIDs.isEmpty }

    private var isSending = false
    private var lastAttemptAt: Date?
    /// The last location the server accepted, for the distance check.
    private var lastSentLocation: CLLocation?
    /// Newest location that failed to send. Replaced (never queued) when a newer one arrives.
    private var pending: CLLocation? {
        didSet { isWaitingForSignal = pending != nil }
    }
    /// Bumped on every start/stop so a request from an earlier session can't change state.
    private var generation = 0

    private enum Keys {
        static let wasSharing = "locationSharing.wasSharing"
        static let lastSentAt = "locationSharing.lastSentAt"
    }

    init(api: APIClient = .shared) {
        self.api = api
        lastSentAt = UserDefaults.standard.object(forKey: Keys.lastSentAt) as? Date
    }

    // MARK: - Deciding when to share

    /// Called after the jobs list loads every active delivery: the full set of tracked deliveries.
    func update(trackedDeliveryIDs ids: Set<String>) {
        trackedIDs = ids
        applyWanted()
    }

    /// Called whenever one delivery changes or reloads (Start driving, Picked up, Delivered, Stop sharing).
    func deliveryChanged(_ delivery: Delivery) {
        if delivery.isTracking {
            trackedIDs.insert(delivery.id)
            start()
        } else if trackedIDs.remove(delivery.id) != nil {
            applyWanted()
        }
    }

    /// Start day / Switch turn this on; End day and the 7 PM cutoff turn it off.
    func setLiveDay(_ on: Bool) {
        liveDayOn = on
        if on {
            start()
            startHeartbeat()
        } else {
            heartbeatTask?.cancel()
            heartbeatTask = nil
            applyWanted()
        }
    }

    private func applyWanted() {
        if wantsSharing {
            start()
        } else {
            stop()
        }
    }

    /// From `application(_:didFinishLaunchingWithOptions:)`. If iOS relaunched the app (possibly in the
    /// background) while sharing was on, the background session must be recreated right away.
    /// The jobs list refresh or the next server reply then confirms whether sharing should continue.
    func resumeAfterLaunch() {
        guard UserDefaults.standard.bool(forKey: Keys.wasSharing), api.token != nil else { return }
        start()
    }

    // MARK: - Start / stop

    func start() {
        #if targetEnvironment(macCatalyst)
        // Location sharing is iPhone only.
        return
        #else
        // One phone at a time: while the work day runs on another phone, this one sends nothing.
        guard !isSharing, !LiveDayManager.shared.isDayOnOtherPhone else { return }
        isSharing = true
        generation += 1
        UserDefaults.standard.set(true, forKey: Keys.wasSharing)

        let session = generation
        location.start(.liveTracking) { [weak self] location in
            guard let self, self.isSharing, self.generation == session else { return }
            self.handle(location)
        }
        #endif
    }

    /// Ends live updates. GPS and the blue location pill go away unless the mileage counter is running.
    func stop() {
        trackedIDs = []
        liveDayOn = false
        heartbeatTask?.cancel()
        heartbeatTask = nil
        pending = nil
        guard isSharing || location.isRunning(for: .liveTracking) else { return }
        isSharing = false
        generation += 1
        UserDefaults.standard.set(false, forKey: Keys.wasSharing)

        location.stop(.liveTracking)
        retryTask?.cancel()
        retryTask = nil
        lastSentLocation = nil
        lastAttemptAt = nil
        isSending = false
    }

    // MARK: - Sending

    private func handle(_ location: CLLocation) {
        guard isSharing, location.horizontalAccuracy >= 0 else { return }

        if pending != nil {
            // Offline: just remember the newest point. The retry loop sends it when the signal returns.
            pending = location
            return
        }
        guard !isSending, shouldSend(location, now: .now) else { return }
        Task { await send(location) }
    }

    private func shouldSend(_ location: CLLocation, now: Date) -> Bool {
        if liveDayOn, liveDayAllows(location, now: now) { return true }
        guard !trackedIDs.isEmpty else { return false }
        if let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < minimumInterval {
            return false
        }
        guard let lastSentLocation, let lastSentAt else { return true }

        let distance = location.distance(from: lastSentLocation)
        if distance >= minimumDistance { return true }

        // Crawling in traffic: still send once a minute so the customer's map doesn't look stuck.
        let isMoving = location.speed >= movingSpeed
        return isMoving && now.timeIntervalSince(lastSentAt) >= maximumSilenceWhileMoving
    }

    /// Work day: 30 seconds since the last try, or 200 meters from the last sent point.
    private func liveDayAllows(_ location: CLLocation, now: Date) -> Bool {
        guard let lastAttemptAt else { return true }
        let since = now.timeIntervalSince(lastAttemptAt)
        if since < liveDayMinimumGap { return false }
        if since >= liveDayInterval { return true }
        guard let lastSentLocation else { return true }
        return location.distance(from: lastSentLocation) >= liveDayDistance
    }

    /// While parked, `liveUpdates` stops delivering fixes. Re-send the last one (as of now, speed 0) every
    /// 30 seconds so the server knows the truck is stopped, not out of signal. Only when the last fix was
    /// slow, so a tunnel at highway speed isn't reported as stopped.
    private func startHeartbeat() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled, self.liveDayOn else { return }
                guard self.pending == nil, !self.isSending,
                      let last = SharedLocationManager.shared.lastLocation,
                      Date.now.timeIntervalSince(last.timestamp) >= self.liveDayInterval,
                      last.speed < self.parkedSpeed,
                      Date.now.timeIntervalSince(self.lastAttemptAt ?? .distantPast) >= self.liveDayInterval
                else { continue }
                let still = CLLocation(
                    coordinate: last.coordinate, altitude: last.altitude,
                    horizontalAccuracy: last.horizontalAccuracy, verticalAccuracy: last.verticalAccuracy,
                    course: -1, speed: 0, timestamp: .now)
                await self.send(still)
            }
        }
    }

    private func send(_ location: CLLocation) async {
        let session = generation
        isSending = true
        lastAttemptAt = .now
        defer { if session == generation { isSending = false } }

        do {
            // While this phone holds the work day, every location carries its running GPS mile count.
            let report = LocationReport(location, dayGPSMiles: LiveDayManager.shared.dayGPSMilesForServer)
            let response: LocationResponse = try await api.send(.post, "/location", body: report)
            guard session == generation else { return }
            lastSentLocation = location
            lastSentAt = .now
            if let pending, pending.timestamp <= location.timestamp {
                self.pending = nil
            }
            if response.trackingDeliveries == 0, !trackedIDs.isEmpty {
                // No delivery is tracked on the server any more (for example delivered from the portal).
                // A running work day keeps sharing on its own.
                trackedIDs = []
                applyWanted()
            }
        } catch APIError.notHolder(_, let liveDay) {
            guard session == generation else { return }
            // The work day runs on another phone: stop sharing (deliveries too) right away and don't retry.
            // The work day stops its GPS and mile count and keeps showing the day.
            stop()
            LiveDayManager.shared.refusedLocation(liveDay: liveDay)
        } catch let error as APIError {
            guard session == generation else { return }
            if error.isOffline || (error.status ?? 0) >= 500 {
                // Keep only the newest point and try again when the connection returns.
                if (pending?.timestamp ?? .distantPast) < location.timestamp {
                    pending = location
                }
                scheduleRetry()
            }
            // Other errors (bad data, 401 which already logs out) are dropped.
        } catch {
            // APIClient only throws APIError.
        }
    }

    /// Retries the newest unsent location every 15 seconds until it goes through.
    private func scheduleRetry() {
        guard retryTask == nil else { return }
        let session = generation
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, self.generation == session else { return }
                guard let point = self.pending else { break }
                await self.send(point)
            }
            if let self, self.generation == session { self.retryTask = nil }
        }
    }
}

// MARK: - API bodies

/// Body for `POST /location`. Invalid course/speed (negative) are left out.
private nonisolated struct LocationReport: Encodable, Sendable {
    let lat: Double
    let lng: Double
    let heading: Double?
    let speed: Double?
    let accuracy: Double?
    let recordedAt: Date
    /// This phone's running GPS miles for the open work day trip (only while it holds the day).
    let dayGpsMiles: Double?

    init(_ location: CLLocation, dayGPSMiles: Double?) {
        lat = location.coordinate.latitude
        lng = location.coordinate.longitude
        heading = location.course >= 0 ? location.course : nil
        speed = location.speed >= 0 ? location.speed : nil
        accuracy = location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil
        recordedAt = location.timestamp
        dayGpsMiles = dayGPSMiles
    }
}

/// `{ "ok": true, "tracking_deliveries": 1, "live_day": true }`
private nonisolated struct LocationResponse: Decodable, Sendable {
    let ok: Bool?
    let trackingDeliveries: Int?
    let liveDay: Bool?
}
#endif
