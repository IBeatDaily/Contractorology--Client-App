#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
//
// Models brought over from the driver app for the outbox, the live work day and mileage. Where this app
// already had a model (Delivery, DeliveryStatus, MileageSummary for GET /mileage), it is extended here
// instead of copied.

import Foundation

// MARK: - Delivery status and overlay

extension DeliveryStatus: Codable {
    var label: String {
        switch self {
        case .new: "New"
        case .accepted: "Accepted"
        case .pickedUp: "Picked up"
        case .delivered: "Delivered"
        case .cancelled: "Cancelled"
        case .unknown: "Updated"
        }
    }
}

extension Delivery {
    var isTracking: Bool { tracking ?? false }

    /// Applies a status change the way the server does, so a queued change shows on screen right away.
    mutating func applyStatus(_ newStatus: DeliveryStatus, at: Date, receivedBy name: String?) {
        guard newStatus != statusKind || name != nil else { return }
        status = newStatus.rawValue
        let time = APIClient.isoString(from: at)
        switch newStatus {
        case .accepted: acceptedAt = acceptedAt ?? time
        case .pickedUp: pickedUpAt = pickedUpAt ?? time
        case .delivered: deliveredAt = deliveredAt ?? time
        case .cancelled: cancelledAt = cancelledAt ?? time
        case .new, .unknown: break
        }
        if let name { receivedBy = name }
        // Tracking turns on when picked up and off when delivered, cancelled, or reset to new.
        switch newStatus {
        case .pickedUp: tracking = true
        case .new, .delivered, .cancelled: tracking = false
        case .accepted, .unknown: break
        }
        // Only when the server works in stages (an older server sends none, and none is made up here).
        if serverStage != nil {
            switch newStatus {
            case .new: stage = DeliveryStage.new.rawValue
            case .accepted: stage = (isTracking ? DeliveryStage.toPickup : .accepted).rawValue
            case .pickedUp: stage = DeliveryStage.toDropoff.rawValue
            case .delivered: stage = DeliveryStage.delivered.rawValue
            case .cancelled: stage = DeliveryStage.cancelled.rawValue
            case .unknown: break
            }
        }
        showQueuedLabel(fallback: newStatus.label)
    }

    /// Start driving (`true`) or Stop sharing (`false`), waiting to upload.
    mutating func applyTracking(_ on: Bool) {
        tracking = on
        guard let current = serverStage else { return }
        if on && current == .accepted {
            stage = DeliveryStage.toPickup.rawValue
            showQueuedLabel(fallback: nil)
        } else if !on && current == .toPickup {
            stage = DeliveryStage.accepted.rawValue
            showQueuedLabel(fallback: nil)
        }
    }

    /// Arrived, Loading / Unloading started, or Undo arrival, waiting to upload.
    mutating func applyWait(_ change: OutboxWaitAction) {
        var stop = (change.stop == .pickup ? wait?.pickup : wait?.dropoff) ?? DeliveryWaitStop()
        let time = APIClient.isoString(from: change.at)
        switch change.action {
        case .arrived:
            if stop.arrivedAt?.nilIfBlank == nil { stop.arrivedAt = time }
            stop.endedAt = nil
            stage = (change.stop == .pickup ? DeliveryStage.atPickup : .atDropoff).rawValue
        case .started:
            if stop.arrivedAt?.nilIfBlank == nil { stop.arrivedAt = time }
            stop.endedAt = time
            stage = (change.stop == .pickup ? DeliveryStage.loading : .unloading).rawValue
        case .undo:
            stop.arrivedAt = nil
            stop.endedAt = nil
            stage = (change.stop == .pickup ? DeliveryStage.toPickup : .toDropoff).rawValue
        }
        var updated = wait ?? DeliveryWait()
        if change.stop == .pickup { updated.pickup = stop } else { updated.dropoff = stop }
        wait = updated
        showQueuedLabel(fallback: nil)
    }

    /// A change waiting to upload has no label from the server yet, so the stage's own is shown.
    private mutating func showQueuedLabel(fallback: String?) {
        statusLabel = serverStage?.label ?? fallback ?? statusLabel
    }

    /// The arrival time at the stop Brandon is at now (`at_pickup` / `at_dropoff`), for the wait timer.
    var currentArrival: Date? {
        switch serverStage {
        case .atPickup?: Fmt.parseISO(wait?.pickup?.arrivedAt)
        case .atDropoff?: Fmt.parseISO(wait?.dropoff?.arrivedAt)
        default: nil
        }
    }
}

// MARK: - Arrived and waiting

/// `POST /deliveries/{id}/wait`: which stop.
nonisolated enum WaitStop: String, Codable, Sendable {
    case pickup
    case dropoff

    var label: String { self == .pickup ? "pickup" : "drop off" }
}

/// `POST /deliveries/{id}/wait`: what happened.
nonisolated enum WaitAction: String, Codable, Sendable {
    case arrived
    case started
    case undo
}

/// `POST /deliveries/{id}/wait` body, recorded at the moment of the tap (sent as `at`, so it can be queued
/// offline). Safe to retry: the server answers `"unchanged": true`.
nonisolated struct OutboxWaitAction: Codable, Sendable {
    let stop: WaitStop
    let action: WaitAction
    let at: Date

    /// "Arrived at pickup", "Loading started", "Undo arrival at drop off".
    var title: String {
        switch action {
        case .arrived: "Arrived at \(stop.label)"
        case .started: stop == .pickup ? "Loading started" : "Unloading started"
        case .undo: "Undo arrival at \(stop.label)"
        }
    }
}

/// `POST /deliveries/{id}/status` with `cancelled`, sent directly (never through the outbox).
nonisolated struct CancelDeliveryRequest: Encodable, Sendable {
    let status = DeliveryStatus.cancelled
    var note: String?
    var lat: Double?
    var lng: Double?
    /// Only `true` when Brandon chose to charge the late cancellation fee. Left out otherwise.
    var chargeCancelFee: Bool?
}

// MARK: - Delivery request bodies

/// Body for `POST /deliveries/{id}/status`. Nil fields are left out of the JSON.
nonisolated struct StatusUpdateRequest: Encodable, Sendable {
    let status: DeliveryStatus
    var note: String?
    var lat: Double?
    var lng: Double?
    var receivedBy: String?
    var force: Bool?
    /// When the driver really tapped the button (matters when it was queued offline).
    var at: Date?
}

/// Body for `POST /deliveries/{id}/tracking`: `{ "on": true }` (Start driving) or `{ "on": false }` (Stop sharing).
nonisolated struct TrackingRequest: Encodable, Sendable {
    let on: Bool
}

// MARK: - Photos

/// What a photo shows. Raw values match the API's `kind` field.
nonisolated enum PhotoKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case delivery // drop off
    case pickup
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .delivery: "Drop off"
        case .pickup: "Pickup"
        case .other: "Other"
        }
    }
}

/// Response from `POST /deliveries/{id}/photos`.
nonisolated struct PhotoUploadResponse: Decodable, Sendable {
    nonisolated struct Uploaded: Decodable, Sendable {
        let id: String
        let kind: String?
        let url: String?
    }
    let photos: [Uploaded]
}

// MARK: - Work day

/// `LiveDay` from the `/admin/live-day` endpoints: `{ "active": false }` or the running day.
nonisolated struct LiveDayState: Codable, Sendable, Equatable {
    let active: Bool
    var companyId: String? = nil
    var companyName: String? = nil
    /// The open segment's mileage trip.
    var tripId: String? = nil
    var startedAt: Date? = nil
    /// Sharing stops on its own at this time (7:00 PM Pacific, or later after Keep going).
    var shareUntil: Date? = nil
    var sharing: Bool? = nil
    /// One phone at a time: the phone running the day ("iPhone 14, Admin app") and since when.
    var holderName: String? = nil
    var holderSince: Date? = nil
    /// False on every phone except the one running the day. Missing counts as true.
    var thisDeviceHolds: Bool? = nil
    /// GPS miles other phones counted for the open trip.
    var gpsCarry: Double? = nil
}

/// One choice in "Who is today for?". `id` is nil for Contractorology (just me).
nonisolated struct LiveDayOption: Codable, Sendable, Hashable, Identifiable {
    let id: String?
    let name: String

    /// The "just me" option, always first (also used before the list has ever loaded).
    static let justMe = LiveDayOption(id: nil, name: "Contractorology (just me)")
}

/// `GET /admin/live-day`
nonisolated struct LiveDayResponse: Decodable, Sendable {
    let liveDay: LiveDayState
    let options: [LiveDayOption]
}

/// `POST /admin/live-day/start|switch|end|extend|take-over`. `ended_trip` and `gps_carry` come back from
/// switch and end; `gps_carry` is the GPS miles other phones counted for the trip that just ended.
nonisolated struct LiveDayActionResponse: Decodable, Sendable {
    let liveDay: LiveDayState
    var endedTrip: MileageTrip? = nil
    var gpsCarry: Double? = nil
}

/// Start day. `clientID` names the first segment's trip, so a retry is safe.
nonisolated struct LiveDayStartAction: Codable, Sendable {
    let companyID: String?
    let odometer: Double
    let clientID: String
    let at: Date
}

/// Switch. `clientID` names the new segment's trip; `endedSegmentID` is the segment that closed.
nonisolated struct LiveDaySwitchAction: Codable, Sendable {
    let companyID: String?
    let odometer: Double
    let clientID: String
    let endedSegmentID: String
    let at: Date
}

/// End day.
nonisolated struct LiveDayEndAction: Codable, Sendable {
    let odometer: Double
    let endedSegmentID: String
    let at: Date
}

/// Confirm miles for one segment. `tripID` is filled in once the switch or end response arrives.
nonisolated struct MileageConfirmAction: Codable, Sendable {
    let segmentID: String
    var tripID: String?
    /// Pacific date of the segment, to look the trip up by `client_id` if its id never arrived.
    let date: String
    let miles: Double
    let gpsMiles: Double
}

nonisolated struct LiveDayStartRequest: Encodable, Sendable {
    let companyId: String?
    let odometer: Double
    let clientId: String
    let at: Date
}

nonisolated struct LiveDayEndRequest: Encodable, Sendable {
    let odometer: Double
    let at: Date
}

nonisolated struct LiveDayExtendRequest: Encodable, Sendable {
    let minutes: Int
}

/// `PATCH /mileage/{id}` with `{ "miles": 139, "gps_miles": 139.2, "confirmed": true }`.
nonisolated struct MileageConfirmRequest: Encodable, Sendable {
    let miles: Double
    let gpsMiles: Double
    let confirmed = true
}

// MARK: - Mileage

/// One mileage log entry, from `GET /mileage`, `POST /mileage`, or `PATCH /mileage/{id}`.
nonisolated struct MileageTrip: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let clientId: String?
    /// Pacific date, plain `YYYY-MM-DD`.
    let date: String
    /// ISO timestamps as the app sent them (kept as text and parsed leniently).
    let startedAt: String?
    let endedAt: String?
    let startOdometer: Double?
    let endOdometer: Double?
    let gpsMiles: Double?
    let miles: Double?
    let purpose: String?
    let companyId: String?
    /// The customer's name (from `company_id`), null for Contractorology. Only in `GET /mileage`.
    var companyName: String? = nil
    let deliveryIds: [String]?
    let notes: String?
    /// `app_gps` or `manual`.
    let source: String?
    /// When the miles were confirmed. Nil for a work day segment that hasn't been confirmed yet.
    var confirmedAt: String? = nil
}

/// `POST /mileage` and `PATCH /mileage/{id}` → `{ "trip": Trip }`
nonisolated struct MileageTripResponse: Decodable, Sendable {
    let trip: MileageTrip
}

/// Body for `POST /mileage` (`source: app_gps`). Sent through the outbox, and sent again with the same
/// `client_id` as the day goes on; the server updates the same entry each time.
nonisolated struct MileageUpload: Codable, Sendable {
    var clientId: String
    /// Pacific date the day started.
    var date: String
    var startedAt: Date
    var endedAt: Date?
    var startOdometer: Double?
    var endOdometer: Double?
    var gpsMiles: Double
    var purpose: String?
    var notes: String?
    var deliveryIds: [String]
    var source = "app_gps"
}

// MARK: - Pacific time and number formatting (the business runs on Portland time)

extension Fmt {
    static let pacific = TimeZone(identifier: "America/Los_Angeles") ?? .current
    private static let usLocale = Locale(identifier: "en_US")

    /// "5:02 AM" in Pacific time.
    static func pacificTime(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.timeZone = pacific
        return date.formatted(style.locale(usLocale))
    }

    /// "Dec 11, 5:02 AM" in Pacific time (for the outbox list).
    static func pacificTimestamp(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
        style.timeZone = pacific
        return date.formatted(style.locale(usLocale))
    }

    /// The Pacific calendar date as `YYYY-MM-DD`.
    static func pacificYMD(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Always one decimal: "23.4 mi".
    static func milesOneDecimal(_ value: Double?) -> String {
        "\((value ?? 0).formatted(.number.precision(.fractionLength(1)).locale(usLocale))) mi"
    }

    /// Parses a typed number like "365,161.5". Nil when blank or not a number.
    static func number(from text: String) -> Double? {
        let cleaned = text.trimmed.replacingOccurrences(of: ",", with: "")
        guard !cleaned.isEmpty else { return nil }
        return Double(cleaned)
    }

    /// A number for an editable text field: "365161.5" (no grouping, up to one decimal).
    static func editable(_ value: Double?) -> String {
        guard let value else { return "" }
        return value.formatted(.number.precision(.fractionLength(0...1)).grouping(.never).locale(usLocale))
    }

    /// "$140" for whole dollars, "$142.50" otherwise. Nil when there's no price.
    static func price(_ value: Double?) -> String? {
        guard let value else { return nil }
        let isWhole = value.rounded() == value
        return value.formatted(.currency(code: "USD").precision(.fractionLength(isWhole ? 0 : 2)).locale(usLocale))
    }

    /// Always two decimals: "$1,750.00" (invoices).
    static func invoiceMoney(_ value: Double?) -> String {
        (value ?? 0).formatted(.currency(code: "USD").precision(.fractionLength(2)).locale(usLocale))
    }

    /// "Dec 11, 6:10 AM" from an ISO timestamp (adds the year when it isn't this year).
    static func timestamp(_ iso: String?) -> String? {
        guard let date = parseISO(iso) else { return nil }
        let sameYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        let style: Date.FormatStyle = sameYear
            ? .dateTime.month(.abbreviated).day().hour().minute()
            : .dateTime.month(.abbreviated).day().year().hour().minute()
        return date.formatted(style)
    }

    /// "Today", "Tomorrow", or "Mon, Dec 14", then the window: "Mon, Dec 14 · before 10am".
    static func requested(_ delivery: Delivery) -> String? {
        var parts: [String] = []
        if let day = parseYMD(delivery.requestedDate) {
            let calendar = Calendar.current
            if calendar.isDateInToday(day) {
                parts.append("Today")
            } else if calendar.isDateInTomorrow(day) {
                parts.append("Tomorrow")
            } else if calendar.isDateInYesterday(day) {
                parts.append("Yesterday")
            } else {
                parts.append(day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
            }
        }
        if let window = delivery.requestedWindow?.nilIfBlank {
            parts.append(window)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Load type and miles: "Pipe rack · 12.4 mi".
    static func load(_ delivery: Delivery) -> String? {
        let label = delivery.loadTypeLabel?.nilIfBlank ?? delivery.loadType.flatMap { LoadType(rawValue: $0)?.label }
        let parts = [label, delivery.miles.map { miles($0) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Driver views of the shared models

extension DeliveryStatus {
    /// The statuses an admin can set by hand (never `.unknown`).
    static let settable: [DeliveryStatus] = [.new, .accepted, .pickedUp, .delivered, .cancelled]

    /// The next step in the normal flow, or nil when the job is finished.
    var next: DeliveryStatus? {
        switch self {
        case .new: .accepted
        case .accepted: .pickedUp
        case .pickedUp: .delivered
        case .delivered, .cancelled, .unknown: nil
        }
    }

    var isActive: Bool { self == .new || self == .accepted || self == .pickedUp }
}

extension Delivery {
    var isRush: Bool { rush ?? false }
    var isAfterHours: Bool { afterHours ?? false }
    var isSignatureRequired: Bool { signatureRequired ?? false }
    var isSigned: Bool { hasSignature ?? false }
    /// A signature was asked for and hasn't been captured yet.
    var needsSignature: Bool { isSignatureRequired && !isSigned }
    /// Day rate customers go on the weekly invoice instead of a per delivery one.
    var isDayRate: Bool { companyBilling == "day_rate" }
    /// `final_price` if set, otherwise `price_estimate`.
    var displayPrice: Double? { finalPrice ?? priceEstimate }

    /// The server uses the same signature URL after a redo, so the signing time is added to load the
    /// new image instead of a cached one (the server ignores the query).
    var signatureImagePath: String? {
        guard isSigned, let signatureUrl = signatureUrl?.nilIfBlank else { return nil }
        guard let signedAt = Fmt.parseISO(signedAt) else { return signatureUrl }
        return "\(signatureUrl)?v=\(Int(signedAt.timeIntervalSince1970))"
    }
}

extension PhotoKind {
    /// Default for new photos: Pickup until the load is picked up, Drop off after that.
    static func defaultKind(for status: DeliveryStatus) -> PhotoKind {
        switch status {
        case .new, .accepted, .unknown: .pickup
        case .pickedUp, .delivered, .cancelled: .delivery
        }
    }
}

extension DeliveryPhoto {
    /// The photo's kind, treating anything unexpected as Other.
    var photoKind: PhotoKind { kind.flatMap(PhotoKind.init(rawValue:)) ?? .other }
}

extension InvoiceStatus {
    var label: String {
        switch self {
        case .draft: "Draft"
        case .sent: "Sent"
        case .paid: "Paid"
        case .void: "Void"
        case .unknown: "Unknown"
        }
    }

    /// True once the invoice has gone out (so Send becomes "Send again").
    var wasSent: Bool { self == .sent || self == .paid }
}

extension DeliveryInvoiceSummary {
    var statusKind: InvoiceStatus { InvoiceStatus(rawValue: status ?? "") ?? .unknown }
    /// The invoice can't be sent yet: no price, or a $0 total.
    var lacksPrice: Bool { needsPrice == true || (total ?? 0) <= 0 }
}

extension Invoice {
    var lacksPrice: Bool { needsPrice == true || (total ?? 0) <= 0 }

    /// The server's file name, or the same pattern if it's missing.
    var pdfFilename: String {
        if let filename = filename?.nilIfBlank { return filename }
        return "Invoice-\(number.map(String.init) ?? id).pdf"
    }

    /// "1005", or the id when the number is missing.
    var numberLabel: String { number.map(String.init) ?? id }
}

// MARK: - Delivery edits and invoices (request and response bodies)

/// `GET /deliveries` → `{ "deliveries": [...] }`
nonisolated struct DeliveriesResponse: Decodable, Sendable {
    let deliveries: [Delivery]
}

/// `PATCH /deliveries/{id}` with `{ "driver_notes": "..." }`, or `null` to clear them.
nonisolated struct DriverNotesPatch: Encodable, Sendable {
    let driverNotes: String?

    private enum CodingKeys: String, CodingKey { case driverNotes = "driver_notes" }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(driverNotes, forKey: .driverNotes)
    }
}

/// `PATCH /deliveries/{id}` with `{ "final_price": 150 }`, or `null` to clear it.
nonisolated struct FinalPricePatch: Encodable, Sendable {
    let finalPrice: Double?

    private enum CodingKeys: String, CodingKey { case finalPrice = "final_price" }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(finalPrice, forKey: .finalPrice)
    }
}

/// Encodes as `{}`.
nonisolated struct EmptyBody: Encodable, Sendable {}

/// `POST /deliveries/{id}/invoice` reply.
nonisolated struct CreateInvoiceResponse: Decodable, Sendable {
    let invoice: Invoice
    let created: Bool?
}

// MARK: - Mileage log edits

/// Body for `POST /mileage` when a day is added by hand on the Mileage screen.
nonisolated struct ManualTripRequest: Encodable, Sendable {
    let clientId: String
    let date: String
    let miles: Double?
    let startOdometer: Double?
    let endOdometer: Double?
    let purpose: String?
    let companyId: String?
    let notes: String?
    let source = "manual"
}

/// Body for `PATCH /mileage/{id}`. Every field is always sent, with `null` to clear it.
nonisolated struct TripPatch: Encodable, Sendable {
    let date: String
    let miles: Double?
    let startOdometer: Double?
    let endOdometer: Double?
    let purpose: String?
    let companyId: String?
    let notes: String?

    private enum CodingKeys: String, CodingKey {
        case date, miles, purpose, notes
        case startOdometer = "start_odometer"
        case endOdometer = "end_odometer"
        case companyId = "company_id"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(date, forKey: .date)
        try container.encode(miles, forKey: .miles)
        try container.encode(startOdometer, forKey: .startOdometer)
        try container.encode(endOdometer, forKey: .endOdometer)
        try container.encode(purpose, forKey: .purpose)
        try container.encode(companyId, forKey: .companyId)
        try container.encode(notes, forKey: .notes)
    }
}

extension MileageTrip {
    /// Ending minus starting odometer, when both readings are there.
    var odometerMiles: Double? {
        guard let startOdometer, let endOdometer else { return nil }
        return LiveDayManager.roundTenth(endOdometer - startOdometer)
    }

    var isConfirmed: Bool { confirmedAt?.nilIfBlank != nil }

    /// A work day segment from the app whose miles haven't been confirmed. Days added by hand are
    /// confirmed by the server right away.
    var needsConfirming: Bool { !isConfirmed && source == "app_gps" && endedAt?.nilIfBlank != nil }
}

// MARK: - Test notification

/// Response of `POST /admin/test-notification`: Apple's reply for each device, plus the email result.
nonisolated struct TestNotificationResult: Decodable, Sendable {
    nonisolated struct Push: Decodable, Sendable {
        let skipped: String?
        let error: String?
        let devices: [Device]?
    }

    nonisolated struct Device: Decodable, Sendable {
        let device: String?
        let environment: String?
        let status: Int?
        let reason: String?
        let error: String?
    }

    nonisolated struct Email: Decodable, Sendable {
        let sent: Bool?
        let skipped: String?
        let error: String?
    }

    let push: Push?
    let email: Email?

    /// One line per device, plus the email. `thisDevicePrefix` is the start of this phone's token, which
    /// is how the server names devices.
    func summary(thisDevicePrefix: String?) -> [String] {
        var lines: [String] = []

        if let push {
            if let skipped = push.skipped {
                lines.append("Push: skipped (\(skipped)).")
            } else if let error = push.error {
                lines.append("Push failed: \(error)")
            } else if let devices = push.devices {
                if devices.isEmpty { lines.append("Push: no devices are registered.") }
                for device in devices {
                    let isThisPhone = device.device != nil && device.device == thisDevicePrefix
                    let name = isThisPhone ? "This iPhone" : "Device \(device.device ?? "?")…"
                    let env = device.environment.map { " (\($0))" } ?? ""
                    if let error = device.error {
                        lines.append("\(name)\(env): failed, \(error)")
                    } else if device.status == 200 {
                        lines.append("\(name)\(env): sent. Apple accepted it.")
                    } else {
                        let reason = device.reason.map { ", \($0)" } ?? ""
                        lines.append("\(name)\(env): Apple refused it (\(device.status.map(String.init) ?? "?")\(reason)).")
                    }
                }
            }
        }

        if let email {
            if email.sent == true {
                lines.append("Email: sent.")
            } else if let skipped = email.skipped {
                lines.append("Email: skipped (\(skipped)).")
            } else if let error = email.error {
                lines.append("Email failed: \(error)")
            }
        }

        return lines.isEmpty ? ["The server didn't report any results."] : lines
    }
}
#endif
