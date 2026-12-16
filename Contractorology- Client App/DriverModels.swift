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
        statusLabel = newStatus.label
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
    }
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

/// `POST /admin/live-day/start|switch|end|extend`. `ended_trip` comes back from switch and end.
nonisolated struct LiveDayActionResponse: Decodable, Sendable {
    let liveDay: LiveDayState
    var endedTrip: MileageTrip? = nil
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
}
#endif
