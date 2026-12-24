#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/LocationSharing.swift).

import CoreLocation
import Foundation
import Observation
import os

/// Shares the phone's live location with the server (`POST /location`) while at least one delivery
/// has `tracking: true` or a work day is running (`LiveDayManager`), so customers can follow the truck.
///
/// - Gets locations from `SharedLocationManager` (the same GPS feed the mileage counter uses), which holds
///   a `CLBackgroundActivitySession` so updates keep coming with the phone locked or another app open.
///   Stopping here never stops the mileage count.
/// - At most one send every 20 seconds (`SendRules`), for both the work day and tracked deliveries.
/// - While a work day is sharing, any new fix is sent once 20 seconds have passed.
/// - Tracked deliveries only: skips sends after moving less than 30 meters, but sends at least once a
///   minute while moving (crawling in traffic).
/// - Parked during a work day: `liveUpdates` stops sending fixes while the phone is still. Once no new fix
///   has arrived for 90 seconds (nothing pending, last send succeeded), the last fix is re-sent every
///   2 minutes as speed 0. The server shows Stopped after 3 minutes still and No signal only after
///   15 minutes with no location, so this keeps the customer's map on Stopped.
/// - Offline: only the newest unsent location is kept and retried; old points are never queued.
/// - Stops (and removes the blue pill) when nothing is tracked and no work day is sharing: the server says
///   `tracking_deliveries: 0`, a refresh shows no tracked deliveries, the day ends or hits its cutoff, or logout.
/// - After a launch that resumed sharing, the server is asked whether a delivery is tracked or a day runs
///   on this phone; if neither, sharing stops. With no signal it keeps asking and keeps sharing meanwhile.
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

    private let api: APIClient
    private var location: SharedLocationManager { .shared }
    private var retryTask: Task<Void, Never>?
    /// After a launch that resumed sharing: asks the server whether sharing should go on.
    private var launchCheckTask: Task<Void, Never>?
    /// How long to wait before asking again when the launch check gets no answer (no signal).
    private let launchCheckRetry: Duration = .seconds(30)
    /// False after a send failed (no signal, 5xx, or a dropped 4xx) until the next one succeeds.
    /// The parked heartbeat waits for this, so it never covers up a connection problem.
    private var lastSendSucceeded = true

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
    /// The jobs list only calls this after the server answered, so it also settles the launch check.
    func update(trackedDeliveryIDs ids: Set<String>) {
        launchCheckTask?.cancel()
        launchCheckTask = nil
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
    /// Then the server confirms whether sharing should continue (`checkAfterLaunch`), because after a launch
    /// nothing is known to be tracked yet and, without that check, GPS could run with nothing to send.
    func resumeAfterLaunch() {
        guard UserDefaults.standard.bool(forKey: Keys.wasSharing), api.token != nil else { return }
        start()
        checkAfterLaunch()
    }

    /// Asks the server for the active deliveries and the work day. If no delivery is tracked and this phone
    /// isn't running a day, sharing stops. With no signal (or a server error) it tries again every
    /// 30 seconds and keeps sharing meanwhile, so a real day never stops for lack of signal.
    /// `LiveDayManager.resumeAfterLaunch` runs before this task does, so a day saved on this phone has already
    /// turned `liveDayOn` on; `refresh()` only turns it off if the server says the day ended or moved.
    private func checkAfterLaunch() {
        launchCheckTask?.cancel()
        let session = generation
        launchCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isSharing, self.generation == session, self.api.token != nil else { return }
                do {
                    let active = try await self.api.deliveries(status: "active", limit: 500)
                    guard !Task.isCancelled, self.isSharing, self.generation == session else { return }
                    // Tracked deliveries first, so a day the refresh ends doesn't stop sharing a tracked one.
                    let tracked = active.map { Outbox.shared.overlay($0) }.filter(\.isTracking)
                    self.trackedIDs = Set(tracked.map(\.id))
                    await LiveDayManager.shared.refresh()
                    guard !Task.isCancelled, self.isSharing, self.generation == session else { return }
                    #if DEBUG
                    print("LocationSharing: launch check found \(tracked.count) tracked, work day \(self.liveDayOn ? "on" : "off")")
                    #endif
                    self.launchCheckTask = nil
                    self.applyWanted()
                    return
                } catch {
                    // A 401 has already logged out (which stops sharing). Anything else: keep sharing and ask again.
                    #if DEBUG
                    print("LocationSharing: launch check failed, trying again: \(error)")
                    #endif
                }
                try? await Task.sleep(for: self.launchCheckRetry)
            }
        }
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
        launchCheckTask?.cancel()
        launchCheckTask = nil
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
        lastSendSucceeded = true
        isSending = false
    }

    // MARK: - Sending

    private func handle(_ location: CLLocation) {
        #if DEBUG
        GPSDebugStats.count(.fix)
        #endif
        guard isSharing, location.horizontalAccuracy >= 0 else { return }

        if pending != nil {
            // Offline: just remember the newest point. The retry loop sends it when the signal returns.
            pending = location
            return
        }
        guard !isSending,
              SendRules.shouldSend(location, now: .now, liveDay: liveDayOn, tracking: !trackedIDs.isEmpty,
                                   lastAttemptAt: lastAttemptAt, lastSentLocation: lastSentLocation,
                                   lastSentAt: lastSentAt)
        else { return }
        Task { await send(location) }
    }

    /// While parked, `liveUpdates` stops delivering fixes (it sends one update marked stationary, then goes
    /// quiet until the phone moves). Once no new fix has arrived for 90 seconds, re-send the last one (as of
    /// now, speed 0) every 2 minutes so the server knows the truck is stopped, not out of signal.
    /// The last fix's speed isn't used: it can still show the truck slowing down. Never while a location is
    /// waiting to be sent or after a failed send, so a dead zone isn't reported as parked.
    /// The task sleeps until the next time a send could be due instead of waking on a fixed beat.
    private func startHeartbeat() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                let wait = self.map { me in
                    SendRules.heartbeatDelay(now: .now, lastFixAt: SharedLocationManager.shared.lastLocation?.timestamp,
                                             lastAttemptAt: me.lastAttemptAt)
                } ?? 0
                // At least 15 seconds, so a heartbeat held back (pending, sending, last send failed) rechecks
                // calmly instead of spinning.
                try? await Task.sleep(for: .seconds(max(wait, 15)))
                guard let self, !Task.isCancelled, self.liveDayOn, self.isSharing else { return }
                guard let last = SharedLocationManager.shared.lastLocation,
                      SendRules.heartbeatIsDue(now: .now, lastFixAt: last.timestamp, lastAttemptAt: self.lastAttemptAt,
                                               hasPending: self.pending != nil, isSending: self.isSending,
                                               lastSendSucceeded: self.lastSendSucceeded)
                else { continue }
                let still = CLLocation(
                    coordinate: last.coordinate, altitude: last.altitude,
                    horizontalAccuracy: last.horizontalAccuracy, verticalAccuracy: last.verticalAccuracy,
                    course: -1, speed: 0, timestamp: .now)
                #if DEBUG
                GPSDebugStats.count(.heartbeat)
                #endif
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
            #if DEBUG
            GPSDebugStats.count(.uploadSent)
            #endif
            guard session == generation else { return }
            lastSendSucceeded = true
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
            #if DEBUG
            GPSDebugStats.count(.uploadFailed)
            #endif
            guard session == generation else { return }
            lastSendSucceeded = false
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

// MARK: - Send rules

/// When `LocationSharing` sends, as plain functions of the current state so they can be checked without GPS.
nonisolated enum SendRules {
    /// Never two sends closer together than this, for the work day and tracked deliveries alike.
    static let minimumGap: TimeInterval = 20
    /// Tracked deliveries only: smaller moves than this aren't sent...
    static let trackedMinimumDistance: CLLocationDistance = 30
    /// ...unless the truck is moving (crawling in traffic) and nothing was sent for this long.
    static let maximumSilenceWhileMoving: TimeInterval = 60
    /// Speed (m/s, about 2 mph) above which the phone counts as moving.
    static let movingSpeed: CLLocationSpeed = 1
    /// No new fix for this long counts as parked (the last fix's speed can still show the truck slowing).
    static let parkedAfter: TimeInterval = 90
    /// While parked, the last fix is re-sent this often.
    static let heartbeatInterval: TimeInterval = 120

    /// Whether a new fix should be sent now.
    static func shouldSend(
        _ location: CLLocation, now: Date, liveDay: Bool, tracking: Bool,
        lastAttemptAt: Date?, lastSentLocation: CLLocation?, lastSentAt: Date?
    ) -> Bool {
        guard liveDay || tracking else { return false }
        if let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < minimumGap { return false }
        // Work day: any new fix once 20 seconds have passed.
        if liveDay { return true }
        guard let lastSentLocation, let lastSentAt else { return true }
        if location.distance(from: lastSentLocation) >= trackedMinimumDistance { return true }
        // Crawling in traffic: still send once a minute so the customer's map doesn't look stuck.
        return location.speed >= movingSpeed && now.timeIntervalSince(lastSentAt) >= maximumSilenceWhileMoving
    }

    /// Seconds until a parked heartbeat could be due (0 when it's due now): 90 seconds after the last fix
    /// and 2 minutes after the last send attempt, whichever is later.
    static func heartbeatDelay(now: Date, lastFixAt: Date?, lastAttemptAt: Date?) -> TimeInterval {
        let sinceFix = lastFixAt.map { now.timeIntervalSince($0) } ?? .infinity
        let sinceAttempt = lastAttemptAt.map { now.timeIntervalSince($0) } ?? .infinity
        return max(0, parkedAfter - sinceFix, heartbeatInterval - sinceAttempt)
    }

    /// Whether to re-send the last fix as parked now.
    static func heartbeatIsDue(
        now: Date, lastFixAt: Date, lastAttemptAt: Date?,
        hasPending: Bool, isSending: Bool, lastSendSucceeded: Bool
    ) -> Bool {
        !hasPending && !isSending && lastSendSucceeded
            && heartbeatDelay(now: now, lastFixAt: lastFixAt, lastAttemptAt: lastAttemptAt) == 0
    }
}

#if DEBUG
/// Debug builds only: counts GPS fixes, fixes the mile counter skipped for accuracy worse than 25 meters,
/// and location uploads, per Pacific day, so two days can be compared. Totals are kept in UserDefaults
/// (so they survive relaunches) and logged at most every 5 minutes to the unified log
/// (subsystem = bundle id, category "GPSStats"); see them in Console.app or with `log stream`.
enum GPSDebugStats {
    enum Event: String, CaseIterable {
        /// A fix delivered by `liveUpdates` to location sharing.
        case fix
        /// A fix the mile counter skipped for accuracy worse than 25 meters (only while a day runs).
        case inaccurate
        /// `POST /location` accepted (including heartbeats).
        case uploadSent
        /// `POST /location` failed (no signal, 5xx or another error).
        case uploadFailed
        /// A parked heartbeat was sent.
        case heartbeat
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Contractorology", category: "GPSStats")
    private static let logInterval: TimeInterval = 5 * 60
    private static var lastLoggedAt = Date.distantPast

    private static func key(_ day: String) -> String { "debug.gpsStats.\(day)" }

    static func count(_ event: Event) {
        let day = Fmt.pacificYMD(.now)
        var counts = totals(day: day)
        counts[event.rawValue, default: 0] += 1
        UserDefaults.standard.set(counts, forKey: key(day))
        if Date.now.timeIntervalSince(lastLoggedAt) >= logInterval { log(day: day) }
    }

    /// The day's totals ("2026-12-24").
    static func totals(day: String) -> [String: Int] {
        UserDefaults.standard.dictionary(forKey: key(day)) as? [String: Int] ?? [:]
    }

    /// Writes the day's totals to the log now (also called at End day).
    static func log(day: String = Fmt.pacificYMD(.now)) {
        lastLoggedAt = .now
        let counts = totals(day: day)
        let line = Event.allCases.map { "\($0.rawValue)=\(counts[$0.rawValue] ?? 0)" }.joined(separator: " ")
        logger.notice("GPS \(day, privacy: .public): \(line, privacy: .public)")
    }
}
#endif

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
