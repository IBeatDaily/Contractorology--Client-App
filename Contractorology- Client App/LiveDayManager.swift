#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/LiveDay/LiveDayManager.swift).

import CoreLocation
import Foundation
import Observation
import UserNotifications

/// The live work day: Start day, Switch and End day decide who can see the truck on a map
/// (`/admin/live-day`), and each part of the day (a segment) becomes one mileage trip whose miles are
/// confirmed against the odometer.
///
/// - Everything works offline. Start, Switch, End, Keep going and Confirm miles go through the outbox
///   in order, with the real time in `at`. The odometer and GPS numbers for Confirm miles always come
///   from the phone, so the sheet never needs the server.
/// - While the day runs (until the 7:00 PM Pacific cutoff, or later after Keep going) GPS keeps running
///   in the background with When In Use permission, `LocationSharing` sends the location, and GPS miles
///   are counted for the open segment.
/// - Route points are kept only on this phone (Application Support, excluded from backups), deleted as
///   soon as their segment's miles are confirmed, and never kept longer than 7 days.
@Observable
final class LiveDayManager {
    static let shared = LiveDayManager()

    // MARK: - Types

    nonisolated struct Segment: Codable, Sendable, Identifiable, Equatable {
        /// Made by the app and sent as `client_id`; it names this segment's trip on the server.
        let id: String
        let companyID: String?
        let companyName: String
        let startedAt: Date
        let startOdometer: Double
        var endedAt: Date?
        var endOdometer: Double?
        /// GPS distance counted on this phone.
        var meters: Double = 0
        var lastPoint: RoutePoint?
        /// GPS miles other phones counted for this trip (`gps_carry` from the Switch or End reply).
        var gpsCarry: Double?

        var isOpen: Bool { endedAt == nil }
        /// This phone's own GPS miles (sent as `day_gps_miles` while it holds the day).
        var ownGPSMiles: Double { LiveDayManager.roundTenth(meters / LiveDayManager.metersPerMile) }
        /// The GPS miles for Confirm miles: this phone's count plus what other phones counted.
        var gpsMiles: Double { LiveDayManager.roundTenth(meters / LiveDayManager.metersPerMile + (gpsCarry ?? 0)) }
        /// Ending minus starting odometer reading.
        var odometerMiles: Double? { endOdometer.map { LiveDayManager.roundTenth($0 - startOdometer) } }

        /// "Winsupply Portland" or "Contractorology".
        var shortName: String {
            companyID == nil ? "Contractorology" : companyName
        }

        /// "Winsupply Portland, Mon Dec 15"
        @MainActor var title: String {
            "\(shortName), \(LiveDayManager.dayLabel(startedAt))"
        }
    }

    nonisolated struct RoutePoint: Codable, Sendable, Equatable {
        let lat: Double
        let lng: Double
        let timestamp: Date

        var location: CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng),
                altitude: 0, horizontalAccuracy: 0, verticalAccuracy: -1, timestamp: timestamp)
        }
    }

    nonisolated struct State: Codable, Sendable {
        var dayRunning = false
        /// Location sharing (and GPS) stops at this time.
        var shareUntil: Date?
        /// The cutoff passed: location is off and the day waits for End day.
        var sharingStopped = false
        /// The open segment (while the day runs) and ended segments waiting for Confirm miles.
        var segments: [Segment] = []
        /// Server trip id for each segment, from the start, switch and end responses.
        var tripIDs: [String: String] = [:]
        /// One phone at a time: false while the day runs on another phone (`this_device_holds`).
        /// Nil (and anything saved before this existed) means this phone holds it.
        var holdsDay: Bool?
        /// The phone running the day and since when, shown while `holdsDay` is false.
        var holderName: String?
        var holderSince: Date?
    }

    // MARK: - State

    private(set) var state: State
    /// "Who is today for?" choices from the last `GET /admin/live-day` (saved, so the sheet works offline).
    private(set) var options: [LiveDayOption]
    /// Set by the End day button on the 6:30 PM reminder; the home screen opens End day.
    var wantsEndDay = false

    /// The server's day from the last `GET /admin/live-day`. The Mac shows the day from this alone.
    private(set) var serverDay: LiveDayState?

    var isDayRunning: Bool { state.dayRunning }
    /// True while this phone runs the day: only then it shares its location and counts GPS miles.
    var holdsDay: Bool { state.holdsDay != false }
    /// The day runs on another phone: no GPS, location sharing or mile count here.
    /// Also true after a `not_holder` refusal while this phone was still catching up with that day.
    var isDayOnOtherPhone: Bool { (state.dayRunning && !holdsDay) || refusedBeforeAdopting }
    var holderName: String? { state.holderName }
    var holderSince: Date? { state.holderSince }
    var isSharingLocation: Bool { state.dayRunning && !state.sharingStopped && holdsDay }

    /// This phone's running GPS miles for the open trip, sent with every `POST /location` while it holds
    /// the day (nil otherwise).
    var dayGPSMilesForServer: Double? {
        guard state.dayRunning, holdsDay, let open = openSegment else { return nil }
        return open.ownGPSMiles
    }
    var openSegment: Segment? { state.dayRunning ? state.segments.last(where: \.isOpen) : nil }
    /// Ended segments whose miles haven't been confirmed, oldest first.
    var unconfirmedSegments: [Segment] { state.segments.filter { !$0.isOpen } }

    func segment(id: String) -> Segment? {
        state.segments.first { $0.id == id }
    }

    func tripID(forSegment id: String) -> String? {
        state.tripIDs[id]
    }

    /// The last ending odometer, prefilled at the next Start day.
    var lastEndOdometer: Double? {
        get { UserDefaults.standard.object(forKey: Keys.lastEndOdometer) as? Double }
        set { UserDefaults.standard.set(newValue, forKey: Keys.lastEndOdometer) }
    }

    // MARK: - Rules

    nonisolated static let metersPerMile = 1609.344
    /// Only fixes this accurate (meters) or better are counted.
    private let worstAccuracy: CLLocationAccuracy = 25
    /// 90 mph in meters per second. Faster than this between two points is a GPS jump, not driving.
    private let fastestSpeed: CLLocationSpeed = 90 * 1609.344 / 3600
    /// Slower than this (m/s, about 3 mph) is parked or creeping: GPS drift, not driving.
    private let slowestCountedSpeed: CLLocationSpeed = 1.5
    /// Less than this from the last counted point is GPS drift.
    private let minimumStep: CLLocationDistance = 20
    private let saveInterval: TimeInterval = 60
    /// Counted route points are kept in memory and written to disk this often (and on every `save()`:
    /// background, End day, Switch, the cutoff, server replies), instead of opening the file per point.
    private let pointsWriteInterval: TimeInterval = 30
    private let pointsMaxAge: TimeInterval = 7 * 86_400
    private let reminderLead: TimeInterval = 30 * 60

    private let api: APIClient
    private var lastSavedAt = Date.distantPast
    /// Counted route points not written to disk yet, per segment id, oldest first. Any code that deletes a
    /// segment's points file must drop its entry here first, or the next write would bring the file back.
    private var unwrittenPoints: [String: [RoutePoint]] = [:]
    private var lastPointsWriteAt = Date.now
    /// Bumped by every Start, Switch, End, Keep going, Confirm and server reply. A `GET /admin/live-day`
    /// answer is only trusted if nothing changed while it was on its way.
    private var changeCount = 0
    private var cutoffTask: Task<Void, Never>?
    /// True while this class has GPS and sharing turned on.
    private var trackingActive = false
    /// True once this launch has pruned and recounted the saved route points.
    private var didPrepareFiles = false
    /// `POST /location` said the day runs on another phone before this phone had picked that day up.
    private var refusedBeforeAdopting = false

    private enum Keys {
        /// Same key the earlier Start day used, so the prefill carries over.
        static let lastEndOdometer = "mileage.lastEndOdometer"
    }

    nonisolated static let reminderCategory = "LIVE_DAY_REMINDER"
    nonisolated static let keepGoingAction = "LIVE_DAY_KEEP_GOING"
    nonisolated static let endDayAction = "LIVE_DAY_END_DAY"
    private static let reminderID = "liveDay.reminder"

    // MARK: - Files

    private static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "LiveDay", directoryHint: .isDirectory)
    }
    private static var stateFile: URL { folder.appending(path: "state.json") }
    private static var optionsFile: URL { folder.appending(path: "options.json") }
    private static var pointsFolder: URL { folder.appending(path: "Points", directoryHint: .isDirectory) }
    private static func pointsFile(_ segmentID: String) -> URL {
        let safe = String(segmentID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" })
        return pointsFolder.appending(path: "\(safe).csv")
    }

    init(api: APIClient = .shared) {
        self.api = api
        state = Self.read(State.self, from: Self.stateFile) ?? State()
        options = Self.read([LiveDayOption].self, from: Self.optionsFile) ?? [.justMe]
    }

    // MARK: - Launch, login, foreground

    /// From `didFinishLaunching` (iOS may have relaunched the app in the background) and after login:
    /// carry on sharing and counting if a day is running.
    func resumeAfterLaunch() {
        #if targetEnvironment(macCatalyst)
        // The work day is iPhone only.
        return
        #else
        // The file work (reading every route point) only needs doing once per launch, not again after login.
        if !didPrepareFiles {
            didPrepareFiles = true
            prunePoints()
            recountFromPoints()
        }
        checkCutoff()
        applyTracking()
        #endif
    }

    /// Logout: write the route points, stop GPS (the day itself stays saved and carries on after the next login).
    func pauseForLogout() {
        save()
        stopTracking()
    }

    /// The app is going to the background: save the GPS count now.
    func saveNow() {
        save()
    }

    /// `GET /admin/live-day`: refreshes the "Who is today for?" list, and catches up with the server's day
    /// when nothing is waiting in the outbox (for example a day started on another phone).
    func refresh() async {
        guard api.token != nil else { return }
        let countBefore = changeCount
        guard let response: LiveDayResponse = try? await api.send(.get, "/admin/live-day") else { return }
        serverDay = response.liveDay
        #if targetEnvironment(macCatalyst)
        // The Mac never holds the day (no GPS): it only shows it, from `serverDay`.
        return
        #else
        var list = response.options
        if list.first?.id != nil { list.insert(.justMe, at: 0) }
        options = list
        Self.write(list, to: Self.optionsFile)

        guard countBefore == changeCount else { return }
        if !response.liveDay.active { refusedBeforeAdopting = false }
        // Which phone runs the day doesn't depend on anything waiting in the outbox.
        if state.dayRunning, response.liveDay.active { applyHolder(response.liveDay) }

        let waiting = Outbox.shared.items.contains { $0.action.isLiveDay }
        guard !waiting else { return }
        guard response.liveDay.active else {
            // The server has no day running (for example it was ended in the portal) while this phone
            // still thinks one is: stop GPS and sharing here and clear the local day.
            if state.dayRunning { clearDayEndedElsewhere() }
            return
        }
        if state.dayRunning {
            if let until = response.liveDay.shareUntil, until != state.shareUntil {
                state.shareUntil = until
                save()
                checkCutoff()
                applyTracking()
                scheduleReminder()
            }
        } else {
            await adopt(response.liveDay)
        }
        #endif
    }

    /// The day ended somewhere else. Stops GPS, sharing, the cutoff timer and the reminder, and forgets the
    /// open segment and its route points (the server already closed its trip). Segments that ended earlier
    /// and still need Confirm miles are kept.
    private func clearDayEndedElsewhere() {
        let openIDs = state.segments.filter(\.isOpen).map(\.id)
        state.dayRunning = false
        state.sharingStopped = false
        state.shareUntil = nil
        clearHolder()
        state.segments.removeAll { $0.isOpen }
        for id in openIDs {
            state.tripIDs[id] = nil
            unwrittenPoints[id] = nil
            try? FileManager.default.removeItem(at: Self.pointsFile(id))
        }
        wantsEndDay = false
        save()
        cancelReminder()
        stopTracking()
    }

    // MARK: - Start, Switch, End

    /// Why Start day was refused (shown in the sheet). `onOtherPhone` is the server's
    /// `day_on_other_phone`: the sheet then offers Move the day here.
    struct StartRefusal {
        let message: String
        let onOtherPhone: Bool
    }

    /// Start day. Returns the server's refusal, if any.
    func startDay(_ option: LiveDayOption, odometer: Double) async -> StartRefusal? {
        let at = Date.now
        let segment = Segment(id: Self.newID(), companyID: option.id, companyName: option.name,
                              startedAt: at, startOdometer: odometer)
        let action = LiveDayStartAction(companyID: option.id, odometer: odometer, clientID: segment.id, at: at)
        let error = await run(.liveDayStart(action), at: at) {
            state.dayRunning = true
            state.sharingStopped = false
            state.shareUntil = Self.defaultShareUntil(start: at)
            // The phone that taps Start day holds the day.
            clearHolder()
            refusedBeforeAdopting = false
            state.segments.append(segment)
        }
        guard let error else {
            scheduleReminder()
            return nil
        }
        // Most likely "A day is already running": pick it up so it can be switched, ended or moved here.
        await refresh()
        if case .dayOnOtherPhone(let message) = error {
            return StartRefusal(message: message, onOtherPhone: true)
        }
        return StartRefusal(message: error.localizedDescription, onOtherPhone: false)
    }

    /// Move the day here (`POST /admin/live-day/take-over`): this phone holds the day from now on and starts
    /// GPS, sharing and its own mile count. The other phone is refused on its next location. Needs a
    /// connection; returns the message to show if it didn't work.
    func moveDayHere() async -> String? {
        #if targetEnvironment(macCatalyst)
        return "The Mac can't run the work day. Use your iPhone."
        #else
        do {
            let response: LiveDayActionResponse = try await api.send(.post, "/admin/live-day/take-over")
            changeCount += 1
            refusedBeforeAdopting = false
            serverDay = response.liveDay
            let day = response.liveDay
            guard day.active else {
                if state.dayRunning { clearDayEndedElsewhere() }
                return "No day is running."
            }
            if state.dayRunning {
                applyHolder(day)
            } else {
                await adopt(day)
            }
            return nil
        } catch {
            return userMessage(for: error)
        }
        #endif
    }

    /// `POST /location` answered `409` with `not_holder`: the day runs on another phone. GPS, sharing and the
    /// mile count stop right away (`LocationSharing` has already stopped itself), and the day stays shown.
    func refusedLocation(liveDay: LiveDayState?) {
        guard state.dayRunning else {
            // This phone hadn't picked the day up yet: keep sharing off and catch up with the server.
            refusedBeforeAdopting = true
            stopTracking()
            if let liveDay, liveDay.active {
                Task { await adopt(liveDay) }
            } else {
                Task { await refresh() }
            }
            return
        }
        changeCount += 1
        if let liveDay, liveDay.active, liveDay.thisDeviceHolds == false {
            applyHolder(liveDay)
        } else {
            setHolding(false, name: liveDay?.holderName ?? state.holderName,
                       since: liveDay?.holderSince ?? state.holderSince)
        }
    }

    // MARK: - Which phone holds the day

    /// Takes the holder from a server LiveDay that's running.
    private func applyHolder(_ day: LiveDayState) {
        guard state.dayRunning, day.active else { return }
        setHolding(day.thisDeviceHolds ?? true, name: day.holderName, since: day.holderSince)
    }

    private func setHolding(_ holds: Bool, name: String?, since: Date?) {
        let changed = holds != holdsDay
        state.holdsDay = holds ? nil : false
        state.holderName = name
        state.holderSince = since
        if changed, let index = state.segments.lastIndex(where: \.isOpen) {
            // This phone's count starts over: the server added the miles counted so far (by whichever phone
            // held the day) to gps_carry, so keeping them here would count them twice.
            let id = state.segments[index].id
            state.segments[index].meters = 0
            state.segments[index].lastPoint = nil
            unwrittenPoints[id] = nil
            try? FileManager.default.removeItem(at: Self.pointsFile(id))
        }
        save()
        guard changed else { return }
        applyTracking()
        if holds { scheduleReminder() } else { cancelReminder() }
    }

    /// A new day, or no day: nobody else holds it.
    private func clearHolder() {
        state.holdsDay = nil
        state.holderName = nil
        state.holderSince = nil
    }

    /// Switch. Returns the ended segment's id (for Confirm miles), or the server's refusal.
    func switchTo(_ option: LiveDayOption, odometer: Double) async -> Result<String, MessageError> {
        guard let open = openSegment else { return .failure(MessageError("No day is running.")) }
        if odometer < open.startOdometer { return .failure(Self.lowOdometer(open)) }
        let at = Date.now
        let next = Segment(id: Self.newID(), companyID: option.id, companyName: option.name,
                           startedAt: at, startOdometer: odometer)
        let action = LiveDaySwitchAction(companyID: option.id, odometer: odometer, clientID: next.id,
                                         endedSegmentID: open.id, at: at)
        let error = await run(.liveDaySwitch(action), at: at) {
            close(open.id, at: at, odometer: odometer)
            // Measure the new segment from where the truck was, so the first stretch after Switch counts.
            var seeded = next
            seeded.lastPoint = segment(id: open.id)?.lastPoint
            state.segments.append(seeded)
        }
        if let error { return .failure(MessageError(error.localizedDescription)) }
        return .success(open.id)
    }

    /// End day. Returns the ended segment's id (for Confirm miles), or why the reading was refused.
    func endDay(odometer: Double) async -> Result<String, MessageError> {
        guard let open = openSegment else { return .failure(MessageError("No day is running.")) }
        if odometer < open.startOdometer { return .failure(Self.lowOdometer(open)) }
        let at = Date.now
        let action = LiveDayEndAction(odometer: odometer, endedSegmentID: open.id, at: at)
        let error = await run(.liveDayEnd(action), at: at) {
            close(open.id, at: at, odometer: odometer)
            state.dayRunning = false
            state.sharingStopped = false
            state.shareUntil = nil
            clearHolder()
        }
        if let error { return .failure(MessageError(error.localizedDescription)) }
        lastEndOdometer = odometer
        cancelReminder()
        #if DEBUG
        GPSDebugStats.log()
        #endif
        return .success(open.id)
    }

    /// "Keep going for an hour" on the 6:30 PM reminder (also works just after the cutoff).
    func keepGoing(minutes: Int = 60) {
        guard state.dayRunning else { return }
        changeCount += 1
        let base = max(Date.now, state.shareUntil ?? .now)
        state.shareUntil = base.addingTimeInterval(TimeInterval(minutes * 60))
        state.sharingStopped = false
        save()
        Outbox.shared.enqueue(.liveDayExtend(minutes: minutes), deliveryID: nil, deliveryTitle: nil)
        applyTracking()
        // Warn again 30 minutes before the new cutoff.
        scheduleReminder()
    }

    // MARK: - Confirm miles

    /// Save miles: queues `PATCH /mileage/{id}` and forgets the segment and its route points.
    func confirm(segmentID: String, miles: Double) {
        guard let segment = segment(id: segmentID), !segment.isOpen else { return }
        changeCount += 1
        let action = MileageConfirmAction(
            segmentID: segment.id, tripID: state.tripIDs[segment.id],
            date: Fmt.pacificYMD(segment.startedAt), miles: Self.roundTenth(miles), gpsMiles: segment.gpsMiles)
        Outbox.shared.enqueue(.mileageConfirm(action), deliveryID: nil, deliveryTitle: nil)
        state.segments.removeAll { $0.id == segmentID }
        unwrittenPoints[segmentID] = nil
        try? FileManager.default.removeItem(at: Self.pointsFile(segmentID))
        save()
    }

    // MARK: - Server replies (called by the outbox)

    func serverStarted(segmentID: String, response: LiveDayActionResponse) {
        changeCount += 1
        if let tripID = response.liveDay.tripId { state.tripIDs[segmentID] = tripID }
        if openSegment?.id == segmentID, let until = response.liveDay.shareUntil, until != state.shareUntil {
            state.shareUntil = until
            scheduleReminder()
            scheduleCutoff()
        }
        save()
        if openSegment?.id == segmentID { applyHolder(response.liveDay) }
    }

    func serverSwitched(endedSegmentID: String, newSegmentID: String, response: LiveDayActionResponse) {
        changeCount += 1
        if let ended = response.endedTrip { state.tripIDs[endedSegmentID] = ended.id }
        if let tripID = response.liveDay.tripId { state.tripIDs[newSegmentID] = tripID }
        // A retry answers `ended_trip: null` and `gps_carry: 0`; keep the carry from the first answer then.
        if response.endedTrip != nil { setCarry(response.gpsCarry, segmentID: endedSegmentID) }
        save()
        if openSegment?.id == newSegmentID { applyHolder(response.liveDay) }
    }

    func serverEnded(endedSegmentID: String, response: LiveDayActionResponse) {
        changeCount += 1
        if let ended = response.endedTrip { state.tripIDs[endedSegmentID] = ended.id }
        if response.endedTrip != nil { setCarry(response.gpsCarry, segmentID: endedSegmentID) }
        save()
    }

    /// GPS miles other phones counted for a segment that just ended, added to this phone's count in
    /// Confirm miles.
    private func setCarry(_ carry: Double?, segmentID: String) {
        guard let carry, carry > 0,
              let index = state.segments.firstIndex(where: { $0.id == segmentID }) else { return }
        state.segments[index].gpsCarry = carry
    }

    func serverExtended(response: LiveDayActionResponse) {
        changeCount += 1
        if response.liveDay.active { applyHolder(response.liveDay) }
        guard state.dayRunning, let until = response.liveDay.shareUntil else { return }
        let changed = until != state.shareUntil
        state.shareUntil = until
        save()
        scheduleCutoff()
        if changed { scheduleReminder() }
    }

    /// The confirmed trip is saved on the server; its id isn't needed any more.
    func serverConfirmed(segmentID: String) {
        guard state.tripIDs.removeValue(forKey: segmentID) != nil else { return }
        save()
    }

    // MARK: - Running an action

    /// Applies the change on the phone right away, queues it, and waits briefly for the server.
    /// Queued (no signal) counts as done. If the server refuses it, the change is undone and removed
    /// from the outbox, and the message is returned so the driver can fix it.
    private func run(_ action: OutboxAction, at: Date, change: () -> Void) async -> APIError? {
        changeCount += 1
        let before = state
        change()
        save()
        applyTracking()
        let itemID = Outbox.shared.enqueue(action, deliveryID: nil, deliveryTitle: nil, createdAt: at)
        guard case .rejected(let error) = await Outbox.shared.outcome(for: itemID) else { return nil }
        Outbox.shared.discard(itemID)
        var restored = before
        restored.tripIDs.merge(state.tripIDs) { _, new in new }
        // Keep the GPS miles counted while waiting for the answer.
        for index in restored.segments.indices {
            if let current = segment(id: restored.segments[index].id) {
                restored.segments[index].meters = max(restored.segments[index].meters, current.meters)
                restored.segments[index].lastPoint = current.lastPoint ?? restored.segments[index].lastPoint
            }
        }
        state = restored
        save()
        applyTracking()
        return error
    }

    private func close(_ segmentID: String, at: Date, odometer: Double) {
        guard let index = state.segments.firstIndex(where: { $0.id == segmentID }) else { return }
        state.segments[index].endedAt = at
        state.segments[index].endOdometer = odometer
    }

    // MARK: - GPS and sharing

    /// Turns GPS, sharing and the cutoff timer on or off to match the day.
    private func applyTracking() {
        if isSharingLocation, api.token != nil {
            SharedLocationManager.shared.start(.liveDay) { [weak self] location in
                self?.handle(location)
            }
            LocationSharing.shared.setLiveDay(true)
            trackingActive = true
            scheduleCutoff()
        } else {
            stopTracking()
        }
    }

    private func stopTracking() {
        cutoffTask?.cancel()
        cutoffTask = nil
        guard trackingActive else { return }
        trackingActive = false
        SharedLocationManager.shared.stop(.liveDay)
        LocationSharing.shared.setLiveDay(false)
    }

    /// Adds the distance from the last counted point to the open segment, so the GPS miles stay close to the
    /// odometer:
    /// - only fixes accurate to 25 meters or better are used;
    /// - nothing is added while the truck moves slower than 1.5 m/s, or less than 20 meters from the last
    ///   counted point (GPS drift while parked or creeping);
    /// - a jump that would mean more than 90 mph is a bad fix and is ignored.
    /// A fix that isn't counted never becomes the new base: the distance is measured from the last counted
    /// point, so slow real movement still adds up once it's far enough. Every counted point is kept on the phone.
    private func handle(_ location: CLLocation) {
        if checkCutoff() { return }
        guard isSharingLocation, let index = state.segments.lastIndex(where: \.isOpen) else { return }
        var segment = state.segments[index]
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= worstAccuracy else {
            #if DEBUG
            GPSDebugStats.count(.inaccurate)
            #endif
            return
        }
        guard location.timestamp >= segment.startedAt else { return }

        if let last = segment.lastPoint {
            let distance = location.distance(from: last.location)
            let seconds = location.timestamp.timeIntervalSince(last.timestamp)
            guard seconds > 0 else { return }
            // The phone's own speed reading; when it has none (-1), the average since the last counted point.
            let speed = location.speed >= 0 ? location.speed : distance / seconds
            guard speed >= slowestCountedSpeed, distance >= minimumStep else { return }
            guard distance / seconds <= fastestSpeed else { return }
            segment.meters += distance
        }
        let point = RoutePoint(lat: location.coordinate.latitude, lng: location.coordinate.longitude,
                               timestamp: location.timestamp)
        segment.lastPoint = point
        state.segments[index] = segment
        unwrittenPoints[segment.id, default: []].append(point)

        if Date.now.timeIntervalSince(lastSavedAt) >= saveInterval {
            save()
        } else if Date.now.timeIntervalSince(lastPointsWriteAt) >= pointsWriteInterval {
            writePoints()
        }
    }

    // MARK: - 7 PM cutoff and the 6:30 reminder

    /// Stops sharing once `shareUntil` has passed. The day stays open until End day. Returns true if stopped.
    @discardableResult
    func checkCutoff() -> Bool {
        guard state.dayRunning, !state.sharingStopped, let until = state.shareUntil, Date.now >= until else {
            return false
        }
        state.sharingStopped = true
        save()
        stopTracking()
        cancelReminder()
        return true
    }

    /// Sleeps until the cutoff (works in the foreground and while GPS keeps the app running).
    private func scheduleCutoff() {
        cutoffTask?.cancel()
        guard isSharingLocation, let until = state.shareUntil else { return }
        cutoffTask = Task { [weak self] in
            let wait = max(0, until.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(wait + 1))
            guard !Task.isCancelled else { return }
            self?.checkCutoff()
        }
    }

    /// "Still working?" 30 minutes before the cutoff, with Keep going and End day buttons.
    private func scheduleReminder() {
        cancelReminder()
        guard isSharingLocation, let until = state.shareUntil else { return }
        let fireAt = until.addingTimeInterval(-reminderLead)
        guard fireAt > .now else { return }

        let content = UNMutableNotificationContent()
        content.body = "Still working? Your location sharing turns off at \(Fmt.pacificTime(until))."
        content.sound = .default
        content.categoryIdentifier = Self.reminderCategory
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fireAt.timeIntervalSinceNow, repeats: false)
        let request = UNNotificationRequest(identifier: Self.reminderID, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func cancelReminder() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderID])
    }

    /// The reminder's buttons, registered at launch.
    nonisolated static var notificationCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: reminderCategory,
            actions: [
                UNNotificationAction(identifier: keepGoingAction, title: "Keep going for an hour", options: []),
                UNNotificationAction(identifier: endDayAction, title: "End day", options: [.foreground]),
            ],
            intentIdentifiers: [])
    }

    /// A button on the reminder was tapped.
    func handleReminderAction(_ identifier: String) {
        switch identifier {
        case Self.keepGoingAction:
            keepGoing(minutes: 60)
        case Self.endDayAction:
            wantsEndDay = true
        default:
            break
        }
    }

    /// Sharing stops at 7:00 PM Pacific on the start date, or 3 hours after starting if that's later
    /// (the same rule as the server, used until its `share_until` arrives).
    private static func defaultShareUntil(start: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Fmt.pacific
        let seven = calendar.date(bySettingHour: 19, minute: 0, second: 0, of: start)
        if let seven, seven > start { return seven }
        return start.addingTimeInterval(3 * 3600)
    }

    // MARK: - Catching up with the server

    /// The server has a running day this phone doesn't know about: rebuild the open segment from its trip.
    private func adopt(_ day: LiveDayState) async {
        guard let tripID = day.tripId, let startedAt = day.startedAt else { return }
        let date = Fmt.pacificYMD(startedAt)
        let query = [URLQueryItem(name: "from", value: date), URLQueryItem(name: "to", value: date)]
        guard let log: MileageSummary = try? await api.send(.get, "/mileage", query: query),
              let trip = (log.trips ?? []).first(where: { $0.id == tripID }),
              let startOdometer = trip.startOdometer,
              // An answer from before End day reached the server can still say "active": the trip is
              // already ended then, so don't bring the day back.
              trip.endedAt == nil,
              !state.dayRunning else { return }
        let segmentID = trip.clientId ?? trip.id
        guard segment(id: segmentID) == nil else { return }
        let tripStart = trip.startedAt.flatMap(APIClient.parseISODate) ?? startedAt
        state.dayRunning = true
        state.sharingStopped = false
        state.shareUntil = day.shareUntil ?? Self.defaultShareUntil(start: startedAt)
        // Usually started on another phone: then it only shows here until Move the day here.
        state.holdsDay = day.thisDeviceHolds == false ? false : nil
        state.holderName = day.holderName
        state.holderSince = day.holderSince
        refusedBeforeAdopting = false
        state.segments.append(Segment(
            id: segmentID, companyID: day.companyId,
            companyName: day.companyName ?? LiveDayOption.justMe.name,
            startedAt: tripStart, startOdometer: startOdometer))
        state.tripIDs[segmentID] = trip.id
        save()
        checkCutoff()
        applyTracking()
        scheduleReminder()
    }

    // MARK: - Helpers

    nonisolated struct MessageError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static func lowOdometer(_ segment: Segment) -> MessageError {
        MessageError("Ending odometer is lower than the starting odometer (\(Fmt.editable(segment.startOdometer)))")
    }

    private static func newID() -> String { UUID().uuidString.lowercased() }

    nonisolated static func roundTenth(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    /// "Mon Dec 15" in Pacific time.
    static func dayLabel(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = Fmt.pacific
        return date.formatted(style.locale(Locale(identifier: "en_US"))).replacingOccurrences(of: ",", with: "")
    }

    // MARK: - Disk

    /// Saves the state and writes any route points still in memory.
    private func save() {
        lastSavedAt = .now
        Self.write(state, to: Self.stateFile)
        writePoints()
    }

    /// Creates the folder once and keeps it out of iCloud and computer backups.
    private static func prepareFolder(_ url: URL) {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: url.path) else { return }
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        var root = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private static func write<Value: Encodable>(_ value: Value, to url: URL) {
        prepareFolder(url.deletingLastPathComponent())
        do {
            try JSONEncoder().encode(value).write(
                to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            #if DEBUG
            print("LiveDay: couldn't save \(url.lastPathComponent): \(error)")
            #endif
        }
    }

    private static func read<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: - Route points (one line per point: seconds since 1970, latitude, longitude)

    /// Appends the route points kept in memory to their segments' files: one file open per segment.
    /// Points of a segment that's gone (for example a refused Start day) are dropped.
    private func writePoints() {
        lastPointsWriteAt = .now
        guard !unwrittenPoints.isEmpty else { return }
        let batches = unwrittenPoints
        unwrittenPoints = [:]
        for (segmentID, points) in batches where !points.isEmpty && segment(id: segmentID) != nil {
            Self.appendPoints(points, segmentID: segmentID)
        }
    }

    private static func appendPoints(_ points: [RoutePoint], segmentID: String) {
        let url = pointsFile(segmentID)
        let text = points.map { "\($0.timestamp.timeIntervalSince1970),\($0.lat),\($0.lng)\n" }.joined()
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            prepareFolder(pointsFolder)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static func readPoints(_ url: URL) -> [RoutePoint] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: ",")
            guard parts.count == 3, let seconds = Double(parts[0]), let lat = Double(parts[1]),
                  let lng = Double(parts[2]) else { return nil }
            return RoutePoint(lat: lat, lng: lng, timestamp: Date(timeIntervalSince1970: seconds))
        }
    }

    /// Deletes route points of segments that are gone (confirmed) and every point older than 7 days.
    private func prunePoints() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: Self.pointsFolder, includingPropertiesForKeys: nil)
        else { return }
        let keep = Set(state.segments.map { Self.pointsFile($0.id).lastPathComponent })
        let cutoff = Date.now.addingTimeInterval(-pointsMaxAge)
        for file in files {
            guard keep.contains(file.lastPathComponent) else {
                try? fileManager.removeItem(at: file)
                continue
            }
            let points = Self.readPoints(file)
            let fresh = points.filter { $0.timestamp >= cutoff }
            guard fresh.count != points.count else { continue }
            if fresh.isEmpty {
                try? fileManager.removeItem(at: file)
            } else {
                let text = fresh.map { "\($0.timestamp.timeIntervalSince1970),\($0.lat),\($0.lng)\n" }.joined()
                try? Data(text.utf8).write(
                    to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }

    /// After the app was closed, the saved count can be up to a minute behind: recount from the points.
    private func recountFromPoints() {
        var changed = false
        for index in state.segments.indices {
            let points = Self.readPoints(Self.pointsFile(state.segments[index].id))
            guard points.count > 1 else { continue }
            var meters: Double = 0
            for (previous, next) in zip(points, points.dropFirst()) {
                meters += next.location.distance(from: previous.location)
            }
            if meters > state.segments[index].meters {
                state.segments[index].meters = meters
                state.segments[index].lastPoint = points.last
                changed = true
            }
        }
        if changed { save() }
    }
}
#endif
