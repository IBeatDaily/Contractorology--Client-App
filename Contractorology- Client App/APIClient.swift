import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Models
//
// Codable models matching API.md. The decoder uses `.convertFromSnakeCase`, so `dropoff_address`
// becomes `dropoffAddress`. Every field the API may leave out or send as null is optional, and status
// values are kept as raw strings with a safe enum view on top, so a new value never crashes decoding.

/// Decodes a boolean that the server may send as `true/false`, `0/1`, or a string (SQLite rows).
nonisolated struct FlexBool: Codable, Hashable, Sendable {
    let value: Bool

    init(_ value: Bool) { self.value = value }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) {
            value = b
        } else if let i = try? c.decode(Int.self) {
            value = i != 0
        } else if let s = try? c.decode(String.self) {
            value = ["1", "true", "yes"].contains(s.lowercased())
        } else {
            value = false
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

nonisolated enum UserRole: String, Sendable {
    case admin
    case customerAdmin = "customer_admin"
    case customer
    case unknown
}

nonisolated struct User: Codable, Hashable, Sendable {
    let id: String
    let name: String?
    let email: String?
    let phone: String?
    let role: String?
    let companyId: String?
    let companyName: String?
    /// Whether two step login is turned on. Optional so responses from older servers still decode.
    var twoStep: FlexBool? = nil
    /// Customer logins: pushes and emails when a delivery is picked up or delivered. Missing means on.
    var deliveryAlerts: FlexBool? = nil

    var roleKind: UserRole { UserRole(rawValue: role ?? "") ?? .unknown }
}

nonisolated struct AuthResponse: Codable, Sendable {
    let token: String
    let user: User
}

nonisolated enum DeliveryStatus: String, CaseIterable, Sendable {
    case new
    case accepted
    case pickedUp = "picked_up"
    case delivered
    case cancelled
    case unknown
}

nonisolated enum LoadType: String, CaseIterable, Identifiable, Sendable {
    case bed
    case pipeRack = "pipe_rack"
    case trailer

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bed: "Bed"
        case .pipeRack: "Pipe rack"
        case .trailer: "Trailer"
        }
    }
}

nonisolated struct DeliveryInvoiceSummary: Codable, Hashable, Sendable {
    let id: String
    let number: Int?
    let status: String?
    let total: Double?
    let needsPrice: Bool?
    let pdfUrl: String?
    /// What's still owed. Always show and collect this, not `total`. Missing from older servers.
    var amountDue: Double? = nil
    var paidAmount: Double? = nil
    var payUrl: String? = nil
    var paidVia: String? = nil
}

/// Where the job is, step by step (`stage` on the delivery). `status` stays the coarse version.
nonisolated enum DeliveryStage: String, CaseIterable, Sendable {
    case new
    case accepted
    case toPickup = "to_pickup"
    case atPickup = "at_pickup"
    case loading
    case toDropoff = "to_dropoff"
    case atDropoff = "at_dropoff"
    case unloading
    case delivered
    case cancelled

    /// Only used when the server's `status_label` is missing, or for a change still waiting to upload.
    var label: String {
        switch self {
        case .new: "New"
        case .accepted: "Accepted"
        case .toPickup: "On the way to pickup"
        case .atPickup: "At pickup"
        case .loading: "Loading"
        case .toDropoff: "On the way to drop off"
        case .atDropoff: "At drop off"
        case .unloading: "Unloading"
        case .delivered: "Delivered"
        case .cancelled: "Cancelled"
        }
    }
}

/// One stop's waiting time (`wait.pickup` / `wait.dropoff`). Customers only get the times.
nonisolated struct DeliveryWaitStop: Codable, Hashable, Sendable {
    var arrivedAt: String?
    var endedAt: String?
    var estimated: FlexBool?
    var minutes: Double?
    var suggestedCharge: Double?
    var billedMinutes: Double?
}

/// `wait` on the delivery: when Brandon arrived at each stop and when loading or unloading started.
nonisolated struct DeliveryWait: Codable, Hashable, Sendable {
    var pickup: DeliveryWaitStop?
    var dropoff: DeliveryWaitStop?
    var suggestedCharge: Double?
    var decided: FlexBool?
}

/// One order file (`attachments` on `GET /deliveries/{id}`). Never on the public share link.
nonisolated struct DeliveryAttachment: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let kind: String?
    let kindLabel: String?
    let filename: String?
    let contentType: String?
    let bytes: Int?
    let createdAt: String?
    let uploadedByName: String?
    let url: String?

    var isPDF: Bool {
        contentType?.contains("pdf") == true || filename?.lowercased().hasSuffix(".pdf") == true
    }

    /// The file's path, from `url` or `GET /attachments/{id}`.
    var path: String { url.flatMap { $0.isEmpty ? nil : $0 } ?? "/attachments/\(id)" }
}

/// `kind` of an order file.
nonisolated enum AttachmentKind: String, CaseIterable, Identifiable, Sendable {
    case pickTicket = "pick_ticket"
    case purchaseOrder = "purchase_order"
    case materialList = "material_list"
    case instructions
    case materialPhoto = "material_photo"
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pickTicket: "Pick ticket"
        case .purchaseOrder: "Purchase order"
        case .materialList: "Material list"
        case .instructions: "Instructions"
        case .materialPhoto: "Material photo"
        case .other: "Other"
        }
    }
}

/// A damage or shortage report (`issues` on `GET /deliveries/{id}`).
nonisolated struct DeliveryIssue: Codable, Identifiable, Hashable, Sendable {
    nonisolated struct Photo: Codable, Identifiable, Hashable, Sendable {
        let id: String
        let url: String?
    }

    let id: String
    let stage: String?
    let stageLabel: String?
    let reason: String?
    let reasonLabel: String?
    let note: String?
    let createdAt: String?
    let resolvedAt: String?
    let resolution: String?
    let photos: [Photo]?

    var isResolved: Bool { resolvedAt.map { !$0.isEmpty } ?? false }
}

/// One saved job site, shared by a customer's whole team (`GET /sites`).
nonisolated struct JobSite: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let companyId: String?
    let name: String?
    let address: String?
    let lat: Double?
    let lng: Double?
    let contact: String?
    let phone: String?
    let notes: String?
    let createdAt: String?
    let updatedAt: String?
}

/// `client_call` (admin only): who to call about the order. Null when there's no number.
nonisolated struct DeliveryClientCall: Codable, Hashable, Sendable {
    let name: String?
    let phone: String?
}

nonisolated struct Delivery: Codable, Identifiable, Hashable, Sendable {
    let id: String
    /// Background count only. Never shown (see `title`).
    let number: Int?
    /// The ID alone ("CTR482913"). Null for day rate customers, whose deliveries don't get IDs.
    let ref: String?
    /// The delivery's name from the server ("Delivery CTR482913", "Delivery to Smith job").
    let title: String?
    // `var` so the admin build's outbox can show queued status, tracking, signature, driver notes and
    // final price changes right away.
    var status: String?
    var statusLabel: String?
    /// The detailed step (see `DeliveryStage`). Missing from servers older than the step by step update.
    var stage: String?
    var wait: DeliveryWait?
    /// Late cancellation charge on a cancelled delivery: dollars, `0` or null.
    let cancelFee: Double?
    /// How many order files and unresolved problem reports it has.
    var attachmentCount: Int? = nil
    var openIssues: Int? = nil
    #if ADMIN
    /// The late cancellation charge that may be added when cancelling, or null when it doesn't apply.
    var lateCancelFee: Double? = nil
    var clientCall: DeliveryClientCall? = nil
    /// Waiting charge: null (not decided), `0` (no charge) or dollars.
    var waitCharge: Double? = nil
    /// Added charges (overnight, other), when the server sends them on the delivery.
    var charges: [DeliveryCharge]? = nil
    /// Waiting and overnight charges added later go on the card the invoice was paid with.
    var cardForExtras: FlexBool? = nil
    /// `saved`, `held`, `charged`, `failed`… (Cards on file), and "Visa ending 1111".
    var cardStatus: String? = nil
    var cardLabel: String? = nil
    #endif
    let companyId: String?
    let companyName: String?
    let createdBy: String?
    let createdByName: String?
    let poNumber: String?
    let pickupName: String?
    let pickupAddress: String?
    let pickupContact: String?
    let pickupPhone: String?
    let dropoffName: String?
    let dropoffAddress: String?
    let dropoffContact: String?
    let dropoffPhone: String?
    let requestedDate: String?
    let requestedWindow: String?
    let items: String?
    let notes: String?
    let signatureRequired: Bool?
    var hasSignature: Bool?
    let signatureUrl: String?
    var receivedBy: String?
    var signedAt: String?
    var driverNotes: String?
    let photoCount: Int?
    let loadType: String?
    let loadTypeLabel: String?
    let miles: Double?
    let milesSource: String?
    let pickupLat: Double?
    let pickupLng: Double?
    let dropoffLat: Double?
    let dropoffLng: Double?
    let rush: Bool?
    let afterHours: Bool?
    let extraStops: Int?
    let showPrice: Bool?
    let priceEstimate: Double?
    var finalPrice: Double?
    let companyBilling: String?
    let invoice: DeliveryInvoiceSummary?
    let shareUrl: String?
    let source: String?
    var tracking: Bool?
    var acceptedAt: String?
    var pickedUpAt: String?
    var deliveredAt: String?
    var cancelledAt: String?
    let createdAt: String?
    let updatedAt: String?

    var statusKind: DeliveryStatus { DeliveryStatus(rawValue: status ?? "") ?? .unknown }

    /// Day rate customers don't receive the price fields at all.
    var pricesVisible: Bool { showPrice ?? (priceEstimate != nil || finalPrice != nil) }

    var displayTitle: String {
        if let name = dropoffName, !name.isEmpty { return name }
        return dropoffAddress ?? "Delivery"
    }

    /// The delivery's name: the server's `title`, or (from an older server) "Delivery to <drop off>".
    /// Never built from `number`, and day rate deliveries (no `ref`) never show an ID.
    var name: String {
        if let title = Self.filled(title) { return title }
        if let place = Self.filled(dropoffName) ?? Self.filled(dropoffAddress) { return "Delivery to \(place)" }
        return "Delivery"
    }

    /// The text, or nil when it's missing or blank.
    private static func filled(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// The drop off line under the name, or nil when the name already says it.
    var placeSubtitle: String? {
        let place = displayTitle
        return name.localizedCaseInsensitiveContains(place) ? nil : place
    }

    /// The server's stage, or nil when it didn't send one (older server).
    var serverStage: DeliveryStage? { stage.flatMap(DeliveryStage.init(rawValue:)) }

    /// The stage, worked out from `status` (and tracking) when the server didn't send one.
    var stageKind: DeliveryStage? {
        if let serverStage { return serverStage }
        switch statusKind {
        case .new: return .new
        case .accepted: return tracking == true ? .toPickup : .accepted
        case .pickedUp: return .toDropoff
        case .delivered: return .delivered
        case .cancelled: return .cancelled
        case .unknown: return nil
        }
    }

    /// What the status pill says: the server's label (it follows the stage), else the stage's.
    var stageText: String? { Self.filled(statusLabel) ?? stageKind?.label }
}

nonisolated struct DeliveryPhoto: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let kind: String?
    let caption: String?
    let takenAt: String?
    let createdAt: String?
    let contentType: String?
    let url: String?
}

nonisolated struct DeliveryEvent: Codable, Hashable, Sendable {
    let id: Int?
    let type: String?
    let message: String?
    let userName: String?
    let createdAt: String?
}

nonisolated struct DeliveryDetail: Codable, Sendable {
    let delivery: Delivery
    let photos: [DeliveryPhoto]?
    let events: [DeliveryEvent]?
    /// Order files (pick tickets, POs…). Missing from servers older than the order files update.
    var attachments: [DeliveryAttachment]? = nil
    /// Damage and shortage reports.
    var issues: [DeliveryIssue]? = nil
    #if ADMIN
    /// Added charges (`GET /deliveries/{id}`).
    var charges: [DeliveryCharge]? = nil
    #endif
}

#if ADMIN
/// One added charge: `{ "id", "type", "label", "amount" }`. `type` is `overnight`, `other`, …
nonisolated struct DeliveryCharge: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let type: String?
    let label: String?
    let amount: Double?
    /// The `client_id` it was added with, when the server sends it back.
    var clientId: String? = nil
}

/// `card_charge`: what happened when a card on file was charged. Null means it wasn't charged.
nonisolated struct CardChargeResult: Codable, Hashable, Sendable {
    /// `succeeded`, `failed` (declined), `processing`, `error` (couldn't reach Square) or `skipped`.
    let status: String?
    let amountCents: Int?
    let error: String?
    let reason: String?
}
#endif

nonisolated struct TrackPoint: Codable, Hashable, Sendable {
    let lat: Double?
    let lng: Double?
    let address: String?
    let name: String?
}

nonisolated struct DriverLocation: Codable, Hashable, Sendable {
    let lat: Double
    let lng: Double
    let heading: Double?
    let speed: Double?
    let recordedAt: String?
    let ageSeconds: Double?
}

nonisolated struct TrackingInfo: Codable, Sendable {
    let status: String?
    let active: Bool?
    let phase: String?
    let pickup: TrackPoint?
    let dropoff: TrackPoint?
    let driver: DriverLocation?
}

/// GET /company/live-driver: where Brandon's truck is during a work day shared with this company.
/// `{ "active": false }` when no day is running for the company (or sharing has ended for the day).
nonisolated struct LiveDriver: Codable, Sendable {
    nonisolated enum Status: String, Sendable {
        case onTheRoad = "on_the_road"
        case stopped
        case noSignal = "no_signal"
    }

    let active: Bool?
    let driverName: String?
    let status: String?
    let lat: Double?
    let lng: Double?
    let heading: Double?
    let recordedAt: String?
    let ageSeconds: Double?

    var isActive: Bool { active ?? false }

    /// Anything unknown is treated as no signal, so a new server value never shows a wrong status.
    var statusKind: Status { Status(rawValue: status ?? "") ?? .noSignal }
}

nonisolated struct ShareLinkResponse: Codable, Sendable {
    let url: String
    let token: String?
}

nonisolated struct Company: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let phone: String?
    let address: String?
    let billing: String?
    let billingEmail: String?
    let billingAttn: String?
    let termsDays: Int?
    let userCount: Int?
    let deliveryCount: Int?
    let activeCount: Int?
    let createdAt: String?
    // Shared client list fields (GET /admin/companies).
    let archived: FlexBool?
    let updatedAt: String?
    let lastDeliveryAt: String?
    let lastInvoiceDate: String?
    #if ADMIN
    /// Whether new invoices for this client show the pay link. Missing (older cached clients) means on.
    var payOnline: FlexBool? = nil
    #endif

    var isDayRate: Bool { billing == "day_rate" }
    var billingLabel: String { isDayRate ? "Day rate" : "Per delivery" }
    var isArchived: Bool { archived?.value ?? false }
    #if ADMIN
    var isPayOnline: Bool { payOnline?.value ?? true }
    #endif
}

#if ADMIN
/// GET /admin/companies: the clients plus the cursor for the next `updated_since`.
nonisolated struct CompaniesPage: Codable, Sendable {
    let companies: [Company]
    let serverTime: String?
}
#endif

nonisolated struct CompanyUser: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let email: String?
    let phone: String?
    let role: String?
    let active: FlexBool?
    let createdAt: String?
    let lastLoginAt: String?
    #if ADMIN
    /// GET /admin/companies/{id}/users: "You" when Brandon made the invite, the owner's name when they did.
    var invitedByName: String? = nil
    #endif

    var isActive: Bool { active?.value ?? true }

    /// Deleted by its owner (DELETE /me): the server swaps in a placeholder email, and it can't be restored.
    var isDeleted: Bool { email?.lowercased().hasSuffix("@deleted.invalid") == true }

    var roleLabel: String {
        switch UserRole(rawValue: role ?? "") ?? .unknown {
        case .customerAdmin: "Account owner"
        case .customer: "Staff"
        case .admin: "Admin"
        case .unknown: role ?? "—"
        }
    }
}

nonisolated struct CompanyResponse: Codable, Sendable {
    let company: Company?
    let users: [CompanyUser]?
}

/// `GET /company/card` (see "Clients (customer side)" in API.md).
nonisolated struct CompanyCard: Codable, Sendable {
    var available: FlexBool?
    var testMode: FlexBool?
    var cardOnFile: FlexBool?
    var cardLabel: String?
    var cardDeliveriesLeft: Int?

    var isAvailable: Bool { available?.value == true }
    var hasCard: Bool { cardOnFile?.value == true }
    /// Shown in Account when cards are taken and this company has one or uses card bookings.
    var showsRow: Bool { isAvailable && (hasCard || (cardDeliveriesLeft ?? 0) > 0) }
}

/// `POST /company/card`
nonisolated struct CardPageResponse: Codable, Sendable {
    let url: String
}

nonisolated struct Invite: Codable, Identifiable, Hashable, Sendable {
    let code: String
    let role: String?
    let note: String?
    let companyName: String?
    let createdAt: String?
    let expiresAt: String?
    let usedAt: String?
    let usedByName: String?
    let link: String?

    var id: String { code }
}

nonisolated struct InviteCreated: Codable, Sendable {
    let code: String
    let link: String
}

#if ADMIN
/// Someone asking for portal access (from the website or the portal's Request access form).
nonisolated struct InviteRequest: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let company: String?
    let email: String?
    let phone: String?
    let message: String?
    let source: String?
    let status: String?
    let companyId: String?
    let companyName: String?
    let inviteCode: String?
    let hasLogin: FlexBool?
    let createdAt: String?
    let handledAt: String?

    var alreadyHasLogin: Bool { hasLogin?.value ?? false }
}

/// POST /admin/invite-requests/{id}/approve.
nonisolated struct InviteApproval: Codable, Sendable {
    nonisolated struct Emailed: Codable, Sendable {
        let sent: FlexBool?
        let skipped: FlexBool?
        let error: String?
    }

    let code: String?
    let link: String?
    let company: Company?
    let role: String?
    let emailed: Emailed?

    var wasEmailed: Bool { emailed?.sent?.value ?? false }
}

nonisolated struct InviteRequestsEnvelope: Codable, Sendable { let requests: [InviteRequest] }

/// One of a customer's invite links not used yet (GET /admin/companies/{id}/users).
nonisolated struct CompanyPendingInvite: Codable, Identifiable, Hashable, Sendable {
    let code: String
    let role: String?
    let note: String?
    let createdAt: String?
    let expiresAt: String?
    let createdByName: String?
    let link: String?

    var id: String { code }
}

/// GET /admin/companies/{id}/users: the customer's people and their invite links not used yet.
nonisolated struct CompanyPeople: Codable, Sendable {
    let users: [CompanyUser]?
    let invites: [CompanyPendingInvite]?
}
#endif

nonisolated struct InviteCheck: Codable, Sendable {
    let code: String?
    let type: String?
    let companyName: String?
    let role: String?

    var isNewCompany: Bool { type != "join_company" }
}

nonisolated struct ResetLink: Codable, Sendable {
    let link: String
    let hours: Int?
}

nonisolated struct MessageResponse: Codable, Sendable {
    let ok: Bool?
    let message: String?
}

/// One place this account is logged in (GET /me/sessions).
nonisolated struct LoginSession: Codable, Hashable, Sendable {
    let createdAt: String?
    let lastUsedAt: String?
    let device: String?
    let thisOne: FlexBool?

    var isThisOne: Bool { thisOne?.value ?? false }
}

nonisolated struct LoginSessionsResponse: Codable, Sendable {
    let sessions: [LoginSession]?
}

/// POST /me/logout-others: how many other logins were ended.
nonisolated struct LogoutOthersResponse: Codable, Sendable {
    let ok: FlexBool?
    let loggedOut: Int?
}

#if ADMIN
nonisolated enum InvoiceStatus: String, Sendable {
    case draft, sent, paid, void, unknown
}

nonisolated struct InvoiceLine: Codable, Hashable, Sendable {
    var date: String?
    var description: String?
    var miles: Double?
    var extra: String?
    var amount: Double?
}

/// `card` on an invoice: the delivery's card on file (`held`, `saved`, `failed`…) and its label.
nonisolated struct InvoiceCard: Codable, Hashable, Sendable {
    var status: String?
    var label: String?
}

nonisolated struct Invoice: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var number: Int?
    var kind: String?
    var status: String?
    var companyId: String?
    var deliveryId: String?
    var billToName: String?
    var billToAttn: String?
    var billToAddress: String?
    var billToEmail: String?
    var invoiceDate: String?
    var periodStart: String?
    var periodEnd: String?
    var dueDate: String?
    var extraColLabel: String?
    var lines: [InvoiceLine]?
    var subtotal: Double?
    var credits: Double?
    var total: Double?
    var summary: String?
    var footer: String?
    var notes: String?
    var needsPrice: Bool?
    var sentAt: String?
    var sentTo: String?
    var paidAt: String?
    var paidAmount: Double?
    var voidedAt: String?
    var source: String?
    var pdfUrl: String?
    var filename: String?
    var createdAt: String?
    var updatedAt: String?
    /// The app's own id for the invoice, sent on create so a retry never makes a second one.
    var clientRef: String? = nil
    /// The customer pay link (only while online payment is live and the invoice can be paid).
    var payUrl: String? = nil
    /// `square` or `card` when paid online, nil otherwise.
    var paidVia: String? = nil
    /// The card on file for the invoice's delivery, if any.
    var card: InvoiceCard? = nil
    /// Whether the PDF and `pay_url` carry the pay link. Missing (older cached invoices) means on.
    var payOnline: FlexBool? = nil
    /// What's still owed. Always show and collect this, not `total`. Missing from older servers.
    var amountDue: Double? = nil

    var statusKind: InvoiceStatus { InvoiceStatus(rawValue: status ?? "") ?? .unknown }
    var isPayOnline: Bool { payOnline?.value ?? true }
    var numberText: String { number.map { "#\($0)" } ?? "#—" }
}

nonisolated struct MileageSummary: Codable, Sendable {
    let from: String?
    let to: String?
    let totalMiles: Double?
    let days: Int?
    let byMonth: [String: Double]?
    /// The trips in the range (used by the work day to find a segment's trip).
    var trips: [MileageTrip]? = nil
}

nonisolated struct Backup: Codable, Identifiable, Hashable, Sendable {
    let date: String
    let bytes: Double?
    let savedAt: String?
    let counts: [String: Double]?

    var id: String { date }
}

nonisolated struct BackupList: Codable, Sendable {
    let backups: [Backup]?
    let keepDays: Int?
}

/// One device approved to log in to the admin account (GET /me/trusted-devices).
nonisolated struct TrustedDevice: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let approvedAt: String?
    let lastSeenAt: String?
    let lastIp: String?
    let thisDevice: FlexBool?

    var isThisDevice: Bool { thisDevice?.value ?? false }

    private enum CodingKeys: String, CodingKey {
        case id, name, approvedAt, lastSeenAt, lastIp, thisDevice
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The id may come as a number (SQLite row id) or a string.
        if let text = try? c.decode(String.self, forKey: .id) {
            id = text
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
        name = try c.decodeIfPresent(String.self, forKey: .name)
        approvedAt = try c.decodeIfPresent(String.self, forKey: .approvedAt)
        lastSeenAt = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
        lastIp = try c.decodeIfPresent(String.self, forKey: .lastIp)
        thisDevice = try c.decodeIfPresent(FlexBool.self, forKey: .thisDevice)
    }
}

nonisolated struct TrustedDevicesResponse: Codable, Sendable {
    let approvalOn: FlexBool?
    let devices: [TrustedDevice]?
}

/// `GET /me/two-step`.
nonisolated struct TwoStepStatus: Decodable, Sendable {
    let enabled: FlexBool?
    let backupCodesLeft: Int?

    var isOn: Bool { enabled?.value ?? false }
}

/// `POST /me/two-step/start`. Kept in memory only while the setup screen is open; never saved.
nonisolated struct TwoStepSetup: Decodable, Sendable {
    let key: String
    let keySpaced: String?
    let otpauthUrl: String?
}

/// `POST /me/two-step/confirm` and `/me/two-step/backup-codes`.
nonisolated struct BackupCodesResponse: Decodable, Sendable {
    let backupCodes: [String]?
}

/// `POST /mileage/import-from-invoices`.
nonisolated struct MileageImportResult: Decodable, Sendable {
    let added: Int?
    let miles: Double?
    let skippedExisting: Int?
}

/// A login on a new device waiting for approval (GET /me/device-approvals).
nonisolated struct DeviceApproval: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let deviceName: String?
    let place: String?
    let ip: String?
    let createdAt: String?
    let expiresAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, deviceName, place, ip, createdAt, expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The id may come as a number or a string.
        if let text = try? c.decode(String.self, forKey: .id) {
            id = text
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        place = try c.decodeIfPresent(String.self, forKey: .place)
        ip = try c.decodeIfPresent(String.self, forKey: .ip)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
    }
}

nonisolated struct DeviceApprovalsResponse: Codable, Sendable {
    let approvals: [DeviceApproval]?
    /// Only a login on an already approved device can answer.
    let canApprove: FlexBool?
}

/// POST /me/device-approvals/{id}/approve or /deny.
nonisolated struct DeviceApprovalAnswer: Codable, Sendable {
    let ok: FlexBool?
    let approved: FlexBool?
    let message: String?
}

/// One line of GET /admin/security-log.
nonisolated struct SecurityLogEntry: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let createdAt: String?
    let action: String?
    let email: String?
    let detail: String?
    let ip: String?
    let place: String?
    let device: String?
    let companyName: String?

    /// A failed or blocked try (login_failed, login_blocked, password_change_failed, password_reset_failed).
    var isProblem: Bool {
        let action = action ?? ""
        return action.hasSuffix("_failed") || action.hasSuffix("_blocked")
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, action, email, detail, ip, place, device, companyName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The id may come as a number (SQLite row id) or a string.
        if let text = try? c.decode(String.self, forKey: .id) {
            id = text
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        action = try c.decodeIfPresent(String.self, forKey: .action)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        ip = try c.decodeIfPresent(String.self, forKey: .ip)
        place = try c.decodeIfPresent(String.self, forKey: .place)
        device = try c.decodeIfPresent(String.self, forKey: .device)
        companyName = try c.decodeIfPresent(String.self, forKey: .companyName)
    }
}

/// GET /admin/security-log: a page of entries (newest first), the failed tries in the last 24 hours, and
/// whether older entries exist.
nonisolated struct SecurityLogPage: Decodable, Sendable {
    let entries: [SecurityLogEntry]?
    let failedLast24h: Int?
    let more: FlexBool?

    private enum CodingKeys: String, CodingKey {
        case entries, more
        // `.convertFromSnakeCase` may turn `failed_last_24h` into `failedLast24h` or `failedLast24H`.
        case failedLast24h
        case failedLast24H
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = try c.decodeIfPresent([SecurityLogEntry].self, forKey: .entries)
        more = try c.decodeIfPresent(FlexBool.self, forKey: .more)
        failedLast24h = (try? c.decodeIfPresent(Int.self, forKey: .failedLast24h))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .failedLast24H))
    }
}
#endif

// MARK: Rates

nonisolated struct LoadPrices: Codable, Sendable {
    let bed: Double
    let pipeRack: Double
    let trailer: Double

    func price(for type: LoadType) -> Double {
        switch type {
        case .bed: bed
        case .pipeRack: pipeRack
        case .trailer: trailer
        }
    }
}

nonisolated struct RateZone: Codable, Sendable {
    let name: String?
    let label: String?
    let max: Double
    let bed: Double
    let pipeRack: Double
    let trailer: Double

    var prices: LoadPrices { LoadPrices(bed: bed, pipeRack: pipeRack, trailer: trailer) }
}

nonisolated struct LongDistance: Codable, Sendable {
    let afterMiles: Double
    let perMile: LoadPrices
}

nonisolated struct RateAddon: Codable, Sendable {
    let label: String?
    let price: Double
}

nonisolated struct RateAddons: Codable, Sendable {
    let rush: RateAddon?
    let afterHours: RateAddon?
    let extraStop: RateAddon?
}

nonisolated struct RateArrival: Codable, Sendable {
    let radiusFeet: Double?
}

nonisolated struct RateWaiting: Codable, Sendable {
    let freeMinutes: Double?
    let blockMinutes: Double?
    let price: Double?

    /// The rate sheet's numbers, used when the rates can't be loaded.
    static let standard = RateWaiting(freeMinutes: 30, blockMinutes: 15, price: 15)

    /// `ceil(max(0, minutes - free) / block) * price` for one stop: 30 minutes is $0, 31 is $15, 46 is $30.
    func charge(minutes: Double) -> Double {
        let free = freeMinutes ?? 30
        let block = max(1, blockMinutes ?? 15)
        let price = price ?? 15
        return (max(0, minutes - free) / block).rounded(.up) * price
    }
}

/// `rates.overnight`. Every price is optional so a partial answer never stops the rates from loading.
nonisolated struct RateOvernight: Codable, Sendable {
    let bed: Double?
    let pipeRack: Double?
    let trailer: Double?

    func price(for type: LoadType) -> Double? {
        switch type {
        case .bed: bed
        case .pipeRack: pipeRack
        case .trailer: trailer
        }
    }
}

nonisolated struct Rates: Codable, Sendable {
    let zones: [RateZone]?
    let longDistance: LongDistance?
    let addons: RateAddons?
    /// `{ "radius_feet": 1000 }`: how close counts as arrived at a stop.
    var arrival: RateArrival? = nil
    /// `{ "free_minutes": 30, "block_minutes": 15, "price": 15 }` per stop.
    var waiting: RateWaiting? = nil
    /// `{ "bed": 75, "pipe_rack": 75, "trailer": 100 }`: the overnight hold price per night by load type.
    var overnight: RateOvernight? = nil
    let notes: [String]?
    let rateSheetUrl: String?

    /// Same math as the server's rate sheet estimate. Returns nil when miles are unknown.
    func estimate(miles: Double?, loadType: LoadType, rush: Bool, afterHours: Bool, extraStops: Int) -> Double? {
        guard let miles, miles > 0, let zones, !zones.isEmpty else { return nil }
        var total: Double
        if let zone = zones.first(where: { miles <= $0.max }) {
            total = zone.prices.price(for: loadType)
        } else if let last = zones.last, let long = longDistance {
            total = last.prices.price(for: loadType)
                + ((miles - long.afterMiles) * long.perMile.price(for: loadType) * 100).rounded() / 100
        } else {
            return nil
        }
        if rush { total += addons?.rush?.price ?? 0 }
        if afterHours { total += addons?.afterHours?.price ?? 0 }
        let stops = max(0, min(10, extraStops))
        total += Double(stops) * (addons?.extraStop?.price ?? 0)
        return (total * 100).rounded() / 100
    }
}

// MARK: - Envelopes

private nonisolated struct UserEnvelope: Codable, Sendable { let user: User }
private nonisolated struct DeliveriesEnvelope: Codable, Sendable { let deliveries: [Delivery] }
private nonisolated struct DeliveryEnvelope: Codable, Sendable { let delivery: Delivery }
private nonisolated struct RatesEnvelope: Codable, Sendable { let rates: Rates }
private nonisolated struct CompanyEnvelope: Codable, Sendable { let company: Company }
#if ADMIN
private nonisolated struct InvoicesEnvelope: Codable, Sendable { let invoices: [Invoice] }
private nonisolated struct InvoiceEnvelope: Codable, Sendable { let invoice: Invoice }
#endif
private nonisolated struct InvitesEnvelope: Codable, Sendable { let invites: [Invite] }
private nonisolated struct ErrorEnvelope: Codable, Sendable { let error: String? }
/// The 401 body from POST /auth/login when the account has two step login turned on, and the
/// 403 / 429 body when this device still needs Brandon's approval for the admin account.
private nonisolated struct LoginErrorEnvelope: Codable, Sendable {
    let needsCode: FlexBool?
    let needsApproval: FlexBool?
}

/// The 402 body from POST /deliveries when the company has to add a card first.
private nonisolated struct NeedsCardEnvelope: Codable, Sendable {
    let needsCard: FlexBool?
}
#if ADMIN
/// The 409 body from POST /admin/companies when the client looks like one that already exists.
private nonisolated struct DuplicateEnvelope: Codable, Sendable {
    let duplicate: FlexBool?
    let matches: [Company]?
}

/// The 409 bodies for one phone at a time: POST /location (`not_holder`) and Start day (`day_on_other_phone`).
private nonisolated struct OnePhoneEnvelope: Codable, Sendable {
    let notHolder: FlexBool?
    let dayOnOtherPhone: FlexBool?
}

/// The server's day in a `not_holder` reply (read with dates, separately, so a bad date can't hide the flag).
private nonisolated struct LiveDayEnvelope: Decodable, Sendable {
    let liveDay: LiveDayState
}
#endif
private nonisolated struct Empty: Codable, Sendable {}

// MARK: - Errors

enum APIError: LocalizedError {
    /// The server answered with an error. `message` is safe to show.
    case server(status: Int, message: String)
    /// The token is missing, expired or revoked.
    case unauthorized(String)
    /// The request failed on the way. `mayHaveReachedServer` is true when it may already have been sent
    /// (a timeout or a dropped connection), so the server could have finished it.
    case network(String, mayHaveReachedServer: Bool = false)
    case decoding(String)
    #if ADMIN
    /// 409 from POST /admin/companies: a client like this already exists. Nothing was saved.
    case duplicate(message: String, matches: [Company])
    /// 409 from POST /location with `not_holder: true`: the work day runs on another phone, so this one
    /// must stop GPS, sharing and the mile count. `liveDay` is the server's day, when it could be read.
    case notHolder(message: String, liveDay: LiveDayState?)
    /// 409 from POST /admin/live-day/start with `day_on_other_phone: true`.
    case dayOnOtherPhone(String)
    #endif
    /// 401 from POST /auth/login with `needs_code: true`: send the login again with a login code.
    case needsCode(String)
    /// 403 from POST /auth/login with `needs_approval: true`: this device isn't approved for the
    /// admin account yet. Brandon was emailed a link; the same login can be sent again after he approves.
    case needsApproval(String)
    /// 402 from POST /deliveries with `needs_card: true`: the company has to add a payment card first.
    /// `message` is the server's text, safe to show.
    case needsCard(String)

    var status: Int? {
        switch self {
        case .server(let status, _): status
        case .unauthorized, .needsCode: 401
        case .needsCard: 402
        case .needsApproval: 403
        #if ADMIN
        case .duplicate, .notHolder, .dayOnOtherPhone: 409
        #endif
        default: nil
        }
    }

    /// The request never reached the server (no signal, airplane mode, server down).
    var isOffline: Bool {
        if case .network = self { return true }
        return false
    }

    /// The server may have done the work even though no answer came back: a timeout or dropped connection
    /// after the request was sent, or an answer that couldn't be read.
    var mayHaveReachedServer: Bool {
        switch self {
        case .network(_, let maybe): maybe
        case .decoding: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .server(_, let message), .unauthorized(let message), .network(let message, _), .decoding(let message),
             .needsCode(let message), .needsApproval(let message), .needsCard(let message):
            message
        #if ADMIN
        case .duplicate(let message, _), .notHolder(let message, _), .dayOnOtherPhone(let message):
            message
        #endif
        }
    }
}

/// Text to show for an error, or nil when the error is just a cancelled task (nothing to show).
func userMessage(for error: Error) -> String? {
    if error is CancellationError { return nil }
    if let urlError = error as? URLError, urlError.code == .cancelled { return nil }
    return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}

// MARK: - Client

/// JSON body for requests. Values are String, Bool, Int, Double or NSNull (to clear a field).
typealias JSONBody = [String: Any]

@Observable
final class APIClient {
    static let shared = APIClient()

    /// False only when the request surely never left the phone (no signal, no such host, refused before
    /// connecting). A timeout or a connection lost part way may have reached the server.
    nonisolated static func mayHaveBeenSent(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return true }
        switch urlError.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff, .callIsActive, .secureConnectionFailed,
             .badURL, .unsupportedURL, .appTransportSecurityRequiresSecureConnection,
             .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired:
            return false
        default:
            return true
        }
    }

    static let host = URL(string: "https://portal.contractorology.co")!
    static let baseURL = URL(string: "https://portal.contractorology.co/api")!

    /// The saved login token, mirrored from the Keychain.
    private(set) var token: String?
    /// True while the Keychain can't be read because the phone hasn't been unlocked since it restarted.
    /// The saved login is unknown then, not missing: `reloadTokenIfLocked()` reads it again after unlock.
    private(set) var tokenLocked = false

    init() {
        loadStartingToken()
    }

    private func loadStartingToken() {
        #if DEBUG && ADMIN
        // The demo invoice server needs a token so the outbox and invoice list run. Never saved.
        if DemoMode.hasInvoiceServer {
            token = "demo-token"
            return
        }
        #endif
        switch KeychainStore.readToken() {
        case .found(let saved):
            token = saved
            tokenLocked = false
        case .missing:
            token = nil
            tokenLocked = false
        case .locked:
            token = nil
            tokenLocked = true
        }
    }

    /// Protected data became available: read the saved token that couldn't be read before. True when the
    /// Keychain can be read now.
    @discardableResult
    func reloadTokenIfLocked() -> Bool {
        guard tokenLocked else { return true }
        loadStartingToken()
        return !tokenLocked
    }

    /// Called when any request made with a token gets a 401.
    @ObservationIgnored var onUnauthorized: (() -> Void)?

    @ObservationIgnored private var cachedRates: Rates?

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // No on-disk response cache: login and signup responses carry the token and must never be
        // written to a file.
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    // MARK: Token

    func setToken(_ token: String?) {
        self.token = token
        tokenLocked = false
        if let token {
            KeychainStore.saveToken(token)
        } else {
            KeychainStore.deleteToken()
            cachedRates = nil
        }
    }

    // MARK: Core

    /// Builds a URL for an API path (`/deliveries`) or a server path (`/api/photos/…`).
    func url(for path: String, query: [String: String?] = [:]) -> URL? {
        var url: URL?
        if path.hasPrefix("http://") {
            // Never send anything over plain http.
            return nil
        } else if path.hasPrefix("https://") {
            url = URL(string: path)
        } else if path.hasPrefix("/api/") {
            url = URL(string: path, relativeTo: Self.host)?.absoluteURL
        } else {
            url = URL(string: Self.baseURL.absoluteString + path)
        }
        guard let url, !query.isEmpty else { return url }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = comps?.queryItems ?? []
        for (key, value) in query.sorted(by: { $0.key < $1.key }) {
            if let value, !value.isEmpty { items.append(URLQueryItem(name: key, value: value)) }
        }
        comps?.queryItems = items.isEmpty ? nil : items
        return comps?.url
    }

    /// Sends a request and returns the raw body after checking the status code.
    func data(
        _ method: String,
        _ path: String,
        query: [String: String?] = [:],
        body: JSONBody? = nil,
        authorized: Bool = true,
        rawBody: (data: Data, contentType: String)? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        #if DEBUG
        if DemoMode.isOn {
            // Screenshot mode: answer from sample data, never touch the server.
            let latency = UserDefaults.standard.integer(forKey: "DemoLatencyMs")
            try await Task.sleep(for: .milliseconds(latency > 0 ? latency : 150))
            // JSON sent as raw data (the outbox's invoice bodies) is handed over as a dictionary too.
            let demoBody = body ?? rawBody.flatMap { (try? JSONSerialization.jsonObject(with: $0.data)) as? JSONBody }
            guard let (data, status) = DemoMode.response(method: method, path: path, query: query, body: demoBody),
                  let response = HTTPURLResponse(url: Self.baseURL, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw APIError.server(status: 404, message: "Not available in screenshot mode.")
            }
            if !(200..<300).contains(status) {
                let message = (try? decoder.decode(ErrorEnvelope.self, from: data))?.error ?? "Error \(status)"
                #if ADMIN
                if status == 409, let dup = try? decoder.decode(DuplicateEnvelope.self, from: data),
                   dup.duplicate?.value == true {
                    throw APIError.duplicate(message: message, matches: dup.matches ?? [])
                }
                #endif
                throw APIError.server(status: status, message: message)
            }
            return (data, response)
        }
        #endif
        guard let url = url(for: path, query: query), url.scheme?.lowercased() == "https" else {
            throw APIError.network("That address doesn't look right.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The token only ever goes to the portal itself, never to another host.
        let sentToken = authorized && url.host?.lowercased() == Self.host.host?.lowercased() ? token : nil
        if let sentToken {
            request.setValue("Bearer \(sentToken)", forHTTPHeaderField: "Authorization")
        }
        if let timeout { request.timeoutInterval = timeout }
        if let rawBody {
            request.setValue(rawBody.contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = rawBody.data
        } else if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else if method != "GET" && method != "DELETE" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{}".utf8)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.network("Can't reach Contractorology right now. Check your connection and try again.",
                                   mayHaveReachedServer: Self.mayHaveBeenSent(error))
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError.network("No response from the server. Try again.", mayHaveReachedServer: true)
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? decoder.decode(ErrorEnvelope.self, from: data))?.error
                ?? "Something went wrong (error \(http.statusCode)). Try again."
            if http.statusCode == 401, let sentToken {
                // A 401 anywhere means the token sent is no good: clear it and go back to login. Only if
                // it's still the current one, so a late answer to an old login never ends a newer one.
                if sentToken == token {
                    setToken(nil)
                    onUnauthorized?()
                }
                throw APIError.unauthorized(message)
            }
            if http.statusCode == 401,
               (try? decoder.decode(LoginErrorEnvelope.self, from: data))?.needsCode?.value == true {
                // Two step login: the email and password were right, now a login code is needed.
                // The body may have no "error" text; the code field is shown either way.
                let text = (try? decoder.decode(ErrorEnvelope.self, from: data))?.error
                throw APIError.needsCode(text ?? "That code didn't work. Check it and try again.")
            }
            if http.statusCode == 403,
               (try? decoder.decode(LoginErrorEnvelope.self, from: data))?.needsApproval?.value == true {
                // Admin device approval: the login was right but this device isn't approved yet.
                // (A 429 with needs_approval stays a plain server error so its text is shown as is.)
                throw APIError.needsApproval(message)
            }
            if http.statusCode == 402,
               (try? decoder.decode(NeedsCardEnvelope.self, from: data))?.needsCard?.value == true {
                throw APIError.needsCard(message)
            }
            #if ADMIN
            if http.statusCode == 409,
               let dup = try? decoder.decode(DuplicateEnvelope.self, from: data),
               dup.duplicate?.value == true {
                throw APIError.duplicate(message: message, matches: dup.matches ?? [])
            }
            if http.statusCode == 409, let onePhone = try? decoder.decode(OnePhoneEnvelope.self, from: data) {
                if onePhone.notHolder?.value == true {
                    let day = try? Self.typedDecoder.decode(LiveDayEnvelope.self, from: data).liveDay
                    throw APIError.notHolder(message: message, liveDay: day)
                }
                if onePhone.dayOnOtherPhone?.value == true {
                    throw APIError.dayOnOtherPhone(message)
                }
            }
            #endif
            throw APIError.server(status: http.statusCode, message: message)
        }
        return (data, http)
    }

    func send<T: Decodable>(
        _ method: String,
        _ path: String,
        query: [String: String?] = [:],
        body: JSONBody? = nil,
        authorized: Bool = true,
        as type: T.Type = T.self
    ) async throws -> T {
        let (data, _) = try await self.data(method, path, query: query, body: body, authorized: authorized)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding("The server sent something this app didn't understand. Try again, or update the app.")
        }
    }

    /// Downloads a file (PDF, CSV, JSON) with the auth header and saves it to a temporary file.
    func downloadFile(_ path: String, query: [String: String?] = [:], fallbackName: String) async throws -> URL {
        let (data, http) = try await self.data("GET", path, query: query)
        let name = Self.filename(from: http) ?? fallbackName
        // Each download gets its own folder, so the file keeps its name (for Share and Save) but every
        // download has a new URL. A PDF view showing the same URL wouldn't load the new copy.
        let dir = Self.downloadsFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(name)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    private static var downloadsFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Deletes downloaded invoice PDFs, mileage CSVs and exports (on sign out).
    static func clearDownloads() {
        try? FileManager.default.removeItem(at: downloadsFolder)
    }

    /// At launch: deletes downloads more than a day old (anything still on screen is newer than that).
    static func pruneOldDownloads(olderThan age: TimeInterval = 24 * 60 * 60) {
        let fm = FileManager.default
        let cutoff = Date.now.addingTimeInterval(-age)
        guard let entries = try? fm.contentsOfDirectory(
            at: downloadsFolder, includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey]
        ) else { return }
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let date = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if date < cutoff { try? fm.removeItem(at: entry) }
        }
    }

    private static func filename(from response: HTTPURLResponse) -> String? {
        guard let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
              let range = disposition.range(of: "filename=\"") else { return nil }
        let rest = disposition[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let name = String(rest[..<end]).replacingOccurrences(of: "/", with: "-")
        return name.isEmpty ? nil : name
    }

    // MARK: Auth and account

    /// Pass `code` (an authenticator code or a backup code) on the second try when the first answered
    /// `needs_code`. A 429 (too many tries) comes back as `APIError.server` and is never retried.
    /// Every login carries this phone's device id and name, so the server can tell whether the device
    /// is approved for the admin account (customer logins are never affected).
    func login(email: String, password: String, code: String? = nil) async throws -> AuthResponse {
        // Before the first unlock the saved id can't be read; a new one would make this a new device.
        guard let deviceID = KeychainStore.deviceID() else {
            throw APIError.network("This device is still locked. Unlock it and try again.")
        }
        var body: JSONBody = [
            "email": email,
            "password": password,
            "client": "app",
            "device_id": deviceID,
            "device_name": DeviceName.loginName,
        ]
        if let code { body["code"] = code }
        return try await send("POST", "/auth/login", body: body, authorized: false)
    }

    func me() async throws -> User {
        try await send("GET", "/me", as: UserEnvelope.self).user
    }

    func logout() async throws {
        _ = try await data("POST", "/auth/logout")
    }

    /// POST /auth/logout for a token that was never saved (the customer build turning away an admin
    /// login). Best effort: errors are ignored and nothing is stored.
    func logout(token: String) async {
        #if DEBUG
        if DemoMode.isOn { return }
        #endif
        guard let url = url(for: "/auth/logout") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        _ = try? await session.data(for: request)
    }

    func forgotPassword(email: String) async throws -> MessageResponse {
        try await send("POST", "/auth/forgot", body: ["email": email], authorized: false)
    }

    func checkInvite(code: String) async throws -> InviteCheck {
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? code
        return try await send("GET", "/invites/\(encoded)", authorized: false)
    }

    func signup(_ body: JSONBody) async throws -> AuthResponse {
        var body = body
        body["client"] = "app"
        return try await send("POST", "/auth/signup", body: body, authorized: false)
    }

    func updateMe(name: String, phone: String) async throws -> User {
        try await send("PATCH", "/me", body: ["name": name, "phone": phone], as: UserEnvelope.self).user
    }

    /// `PATCH /me` `{ "delivery_alerts": true or false }`: the Pickup and delivery alerts switch.
    func updateDeliveryAlerts(_ on: Bool) async throws -> User {
        try await send("PATCH", "/me", body: ["delivery_alerts": on], as: UserEnvelope.self).user
    }

    func changePassword(current: String, new: String) async throws {
        _ = try await data("POST", "/me/password", body: ["current_password": current, "new_password": new])
    }

    /// Every place this account is logged in, with `this_one` marking this device.
    func loginSessions() async throws -> [LoginSession] {
        try await send("GET", "/me/sessions", as: LoginSessionsResponse.self).sessions ?? []
    }

    /// Ends every other login on the account; this one stays. Returns how many were ended.
    func logoutOtherDevices() async throws -> Int {
        try await send("POST", "/me/logout-others", as: LogoutOthersResponse.self).loggedOut ?? 0
    }

    /// Returns `{ ok, deleted }`; afterwards the token is dead, so the caller signs out locally.
    /// The admin account gets 400. Callers still handle 404/405 in case an older server is running.
    func deleteAccount() async throws {
        _ = try await data("DELETE", "/me")
    }

    // MARK: Deliveries

    func deliveries(status: String? = nil, search: String? = nil, companyId: String? = nil, limit: Int? = nil) async throws -> [Delivery] {
        try await send("GET", "/deliveries", query: [
            "status": status,
            "q": search,
            "company_id": companyId,
            "limit": limit.map(String.init),
        ], as: DeliveriesEnvelope.self).deliveries
    }

    func delivery(id: String) async throws -> DeliveryDetail {
        try await send("GET", "/deliveries/\(id)")
    }

    func createDelivery(_ body: JSONBody) async throws -> Delivery {
        try await send("POST", "/deliveries", body: body, as: DeliveryEnvelope.self).delivery
    }

    func updateDelivery(id: String, _ body: JSONBody) async throws -> Delivery {
        try await send("PATCH", "/deliveries/\(id)", body: body, as: DeliveryEnvelope.self).delivery
    }

    func setStatus(id: String, status: String, note: String? = nil, force: Bool = false) async throws -> Delivery {
        var body: JSONBody = ["status": status]
        if let note, !note.isEmpty { body["note"] = note }
        if force { body["force"] = true }
        return try await send("POST", "/deliveries/\(id)/status", body: body, as: DeliveryEnvelope.self).delivery
    }

    func tracking(id: String) async throws -> TrackingInfo {
        try await send("GET", "/deliveries/\(id)/tracking")
    }

    func shareLink(id: String, reset: Bool = false) async throws -> ShareLinkResponse {
        try await send("POST", "/deliveries/\(id)/share", body: reset ? ["reset": true] : [:])
    }

    func rates() async throws -> Rates {
        if let cachedRates { return cachedRates }
        let rates = try await send("GET", "/rates", authorized: false, as: RatesEnvelope.self).rates
        cachedRates = rates
        return rates
    }

    // MARK: Company (customer side)

    func company() async throws -> CompanyResponse {
        try await send("GET", "/company")
    }

    /// `GET /company/card`: whether cards are taken, and the card on file.
    func companyCard() async throws -> CompanyCard {
        try await send("GET", "/company/card")
    }

    /// `POST /company/card`: the portal's card page (good for 2 hours), to open in Safari.
    func companyCardPage() async throws -> URL {
        let response = try await send("POST", "/company/card", as: CardPageResponse.self)
        let text = response.url.trimmingCharacters(in: .whitespacesAndNewlines)
        // The portal may send a path or a full address; only https is ever opened.
        let url = text.hasPrefix("/") ? URL(string: text, relativeTo: Self.host)?.absoluteURL : URL(string: text)
        guard let url, url.scheme?.lowercased() == "https" else {
            throw APIError.decoding("The card page link didn't look right. Try again.")
        }
        return url
    }

    func liveDriver() async throws -> LiveDriver {
        try await send("GET", "/company/live-driver")
    }

    func updateCompany(_ body: JSONBody) async throws -> Company {
        try await send("PATCH", "/company", body: body, as: CompanyEnvelope.self).company
    }

    func companyInvites() async throws -> [Invite] {
        try await send("GET", "/company/invites", as: InvitesEnvelope.self).invites
    }

    func createCompanyInvite(note: String, role: String) async throws -> InviteCreated {
        var body: JSONBody = ["role": role]
        if !note.isEmpty { body["note"] = note }
        return try await send("POST", "/company/invites", body: body)
    }

    func deleteCompanyInvite(code: String) async throws {
        _ = try await data("DELETE", "/company/invites/\(code)")
    }

    func removeCompanyUser(id: String) async throws {
        _ = try await data("DELETE", "/company/users/\(id)")
    }

    func companyResetLink(userId: String) async throws -> ResetLink {
        try await send("POST", "/company/users/\(userId)/reset-link")
    }

    #if ADMIN
    // MARK: Admin: approved devices

    func trustedDevices() async throws -> TrustedDevicesResponse {
        try await send("GET", "/me/trusted-devices")
    }

    /// Removes an approved device and logs it out. Its next login needs a new approval.
    func removeTrustedDevice(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        _ = try await data("DELETE", "/me/trusted-devices/\(encoded)")
    }

    // MARK: Admin: two step login (never queued or cached; needs a connection)

    func twoStepStatus() async throws -> TwoStepStatus {
        try await send("GET", "/me/two-step")
    }

    /// Checks the password and returns a new key for the authenticator app. Nothing is on yet.
    func startTwoStep(currentPassword: String) async throws -> TwoStepSetup {
        try await send("POST", "/me/two-step/start", body: ["current_password": currentPassword])
    }

    /// Turns two step login on with the first code from the authenticator app. Returns the backup codes,
    /// which the server shows only this once.
    func confirmTwoStep(code: String) async throws -> [String] {
        try await send("POST", "/me/two-step/confirm", body: ["code": code], as: BackupCodesResponse.self).backupCodes ?? []
    }

    /// A new set of backup codes; the old ones stop working.
    func newBackupCodes(currentPassword: String, code: String) async throws -> [String] {
        try await send("POST", "/me/two-step/backup-codes", body: ["current_password": currentPassword, "code": code],
                       as: BackupCodesResponse.self).backupCodes ?? []
    }

    func disableTwoStep(currentPassword: String, code: String) async throws {
        _ = try await data("POST", "/me/two-step/disable", body: ["current_password": currentPassword, "code": code])
    }

    // MARK: Admin: approving new device logins (never queued; needs a connection)

    func deviceApprovals() async throws -> DeviceApprovalsResponse {
        try await send("GET", "/me/device-approvals")
    }

    /// Approves (`approve: true`) or denies a waiting login. Returns the server's answer.
    func answerDeviceApproval(id: String, approve: Bool) async throws -> DeviceApprovalAnswer {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await send("POST", "/me/device-approvals/\(encoded)/\(approve ? "approve" : "deny")")
    }

    // MARK: Admin: customers, people, invites

    /// The shared client list. With `updatedSince`, only clients changed since then (archived ones included).
    /// With `includeArchived`, the full list including archived clients.
    func adminCompanies(updatedSince: String? = nil, includeArchived: Bool = false) async throws -> CompaniesPage {
        try await send("GET", "/admin/companies", query: [
            "updated_since": updatedSince,
            "include_archived": includeArchived ? "1" : nil,
        ])
    }

    func adminCompany(id: String) async throws -> Company {
        try await send("GET", "/admin/companies/\(id)", as: CompanyEnvelope.self).company
    }

    func updateAdminCompany(id: String, _ body: JSONBody) async throws -> Company {
        try await send("PATCH", "/admin/companies/\(id)", body: body, as: CompanyEnvelope.self).company
    }

    func createAdminCompany(_ body: JSONBody) async throws -> Company {
        try await send("POST", "/admin/companies", body: body, as: CompanyEnvelope.self).company
    }

    func adminCompanyPeople(companyId: String) async throws -> CompanyPeople {
        try await send("GET", "/admin/companies/\(companyId)/users")
    }

    func adminResetLink(userId: String) async throws -> ResetLink {
        try await send("POST", "/admin/users/\(userId)/reset-link")
    }

    func adminRemoveUser(id: String) async throws {
        _ = try await data("DELETE", "/admin/users/\(id)")
    }

    func adminRestoreUser(id: String) async throws {
        _ = try await data("POST", "/admin/users/\(id)/restore")
    }

    func adminInvites() async throws -> [Invite] {
        try await send("GET", "/admin/invites", as: InvitesEnvelope.self).invites
    }

    /// A new customer invite, or with `companyId` an invite to join that existing client
    /// (the server makes them the owner if the client has no logins yet).
    func createAdminInvite(note: String, companyId: String? = nil) async throws -> InviteCreated {
        var body: JSONBody = [:]
        if !note.isEmpty { body["note"] = note }
        if let companyId { body["company_id"] = companyId }
        return try await send("POST", "/admin/invites", body: body)
    }

    // MARK: Admin: invite requests

    func inviteRequests(status: String? = nil) async throws -> [InviteRequest] {
        try await send("GET", "/admin/invite-requests", query: ["status": status],
                       as: InviteRequestsEnvelope.self).requests
    }

    /// Throws `APIError.duplicate` when making a new client would duplicate an existing one.
    func approveInviteRequest(id: String, companyId: String?, allowDuplicate: Bool = false) async throws -> InviteApproval {
        var body: JSONBody = [:]
        if let companyId { body["company_id"] = companyId }
        if allowDuplicate { body["allow_duplicate"] = true }
        return try await send("POST", "/admin/invite-requests/\(id)/approve", body: body)
    }

    func dismissInviteRequest(id: String) async throws {
        _ = try await data("POST", "/admin/invite-requests/\(id)/dismiss")
    }

    func deleteAdminInvite(code: String) async throws {
        _ = try await data("DELETE", "/admin/invites/\(code)")
    }

    // MARK: Admin: invoices

    func invoices(status: String?, companyId: String? = nil) async throws -> [Invoice] {
        try await send("GET", "/invoices", query: ["status": status, "company_id": companyId],
                       as: InvoicesEnvelope.self).invoices
    }

    func invoice(id: String) async throws -> Invoice {
        try await send("GET", "/invoices/\(id)", as: InvoiceEnvelope.self).invoice
    }

    func updateInvoice(id: String, _ body: JSONBody) async throws -> Invoice {
        try await send("PATCH", "/invoices/\(id)", body: body, as: InvoiceEnvelope.self).invoice
    }

    func invoicePDF(id: String, number: Int?) async throws -> URL {
        try await downloadFile("/invoices/\(id)/pdf", fallbackName: "Invoice-\(number.map(String.init) ?? id).pdf")
    }

    // MARK: Admin: mileage and backups

    func mileage() async throws -> MileageSummary {
        try await send("GET", "/mileage")
    }

    func mileageCSV() async throws -> URL {
        try await downloadFile("/mileage/export.csv", fallbackName: "Contractorology-mileage.csv")
    }

    func backups() async throws -> BackupList {
        try await send("GET", "/admin/backups")
    }

    func backupNow() async throws {
        _ = try await data("POST", "/admin/backups")
    }

    func exportEverything() async throws -> URL {
        try await downloadFile("/admin/export", fallbackName: "contractorology-portal-backup.json")
    }

    /// One nightly backup, `date` as `YYYY-MM-DD`.
    func downloadBackup(date: String) async throws -> URL {
        let encoded = date.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? date
        return try await downloadFile("/admin/backups/\(encoded)", fallbackName: "contractorology-backup-\(date).json")
    }

    /// Adds a mileage day for every invoice service day with miles that has no mileage yet.
    func importMileageFromInvoices() async throws -> MileageImportResult {
        try await send("POST", "/mileage/import-from-invoices", body: [:])
    }

    // MARK: Admin: security log

    /// `q` searches, `problems` keeps only failed or blocked tries, `before` (an entry id) loads older entries.
    func securityLog(search: String?, problemsOnly: Bool, before: String?) async throws -> SecurityLogPage {
        try await send("GET", "/admin/security-log", query: [
            "q": search,
            "problems": problemsOnly ? "1" : nil,
            "before": before,
        ])
    }
    #endif
}

// MARK: - Typed requests (outbox, work day, location, push, order files, problem reports)
//
// The driver features send Encodable bodies (snake_case keys, ISO 8601 dates with milliseconds) and decode
// replies that contain real `Date`s. These helpers go through the same `data(...)` pipeline as everything
// else, so the token rules, 401 sign out and error messages are exactly the same.

enum HTTPMethod: String {
    case get = "GET", post = "POST", patch = "PATCH", put = "PUT", delete = "DELETE"
}

/// For endpoints whose reply isn't needed (`{ "ok": true }` or nothing).
nonisolated struct EmptyResponse: Decodable, Sendable {}

/// `{ "delivery": {...} }` from the status, tracking and signature endpoints.
nonisolated struct DeliveryResponse: Decodable, Sendable {
    let delivery: Delivery
}

extension APIClient {
    nonisolated static let typedDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = APIClient.parseISODate(string) { return date }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Invalid ISO 8601 date: \(string)")
        }
        return decoder
    }()

    nonisolated static let typedEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(APIClient.isoString(from: date))
        }
        return encoder
    }()

    /// Parses server timestamps like `2026-12-11T14:10:00.000Z` (fractional seconds optional).
    nonisolated static func parseISODate(_ string: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) { return date }
        return try? Date.ISO8601FormatStyle().parse(string)
    }

    /// Formats a date the way the server writes them (UTC with milliseconds).
    nonisolated static func isoString(from date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// Request with no body (GET, DELETE, or a POST that takes no input).
    func send<Response: Decodable>(
        _ method: HTTPMethod,
        _ path: String,
        query: [URLQueryItem] = [],
        as type: Response.Type = Response.self
    ) async throws -> Response {
        var dictionary: [String: String?] = [:]
        for item in query { dictionary[item.name] = item.value }
        let (data, _) = try await self.data(method.rawValue, path, query: dictionary)
        return try decodeTyped(Response.self, from: data)
    }

    /// Request with a JSON body.
    func send<Body: Encodable, Response: Decodable>(
        _ method: HTTPMethod,
        _ path: String,
        body: Body,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let encoded: Data
        do {
            encoded = try Self.typedEncoder.encode(body)
        } catch {
            throw APIError.decoding("This change couldn't be prepared for sending.")
        }
        let (data, _) = try await self.data(method.rawValue, path, rawBody: (encoded, "application/json"))
        return try decodeTyped(Response.self, from: data)
    }

    /// Request with a JSON body that was already built (invoice and expense bodies kept in the outbox).
    func sendJSON<Response: Decodable>(
        _ method: HTTPMethod,
        _ path: String,
        json: Data,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let (data, _) = try await self.data(method.rawValue, path, rawBody: (json, "application/json"))
        return try decodeTyped(Response.self, from: data)
    }

    /// multipart/form-data upload (photos and signatures), with a 120 second timeout.
    func upload<Response: Decodable>(
        _ path: String,
        form: MultipartForm,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let (data, _) = try await self.data("POST", path, rawBody: (form.encoded(), form.contentType), timeout: 120)
        return try decodeTyped(Response.self, from: data)
    }

    private func decodeTyped<Response: Decodable>(_ type: Response.Type, from data: Data) throws -> Response {
        if Response.self == EmptyResponse.self, let empty = EmptyResponse() as? Response { return empty }
        do {
            return try Self.typedDecoder.decode(Response.self, from: data)
        } catch {
            throw APIError.decoding("The server sent something this app didn't understand. Try again, or update the app.")
        }
    }
}

/// Builds a multipart/form-data body. Repeat `addFile` with the same name to send several files.
nonisolated struct MultipartForm: Sendable {
    let boundary = "Boundary-\(UUID().uuidString)"
    private var parts: [Data] = []

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func addField(_ name: String, _ value: String?) {
        guard let value, !value.isEmpty else { return }
        var part = Data()
        part.append(Data("--\(boundary)\r\n".utf8))
        part.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
        part.append(Data("\(value)\r\n".utf8))
        parts.append(part)
    }

    mutating func addFile(_ name: String, filename: String, mimeType: String, data: Data) {
        // A quote or line break would end the header early and break the upload.
        let safeName = filename
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        var part = Data()
        part.append(Data("--\(boundary)\r\n".utf8))
        part.append(Data("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(safeName)\"\r\n".utf8))
        part.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        part.append(data)
        part.append(Data("\r\n".utf8))
        parts.append(part)
    }

    func encoded() -> Data {
        var body = Data()
        parts.forEach { body.append($0) }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }
}

/// The real type of a file, read from its first bytes the same way the server checks uploads. Used so
/// photos, signatures and receipts are always sent as a type the server takes, with a matching content type.
nonisolated enum UploadFileType: Sendable {
    case jpeg, png, heic, pdf

    var mimeType: String {
        switch self {
        case .jpeg: "image/jpeg"
        case .png: "image/png"
        case .heic: "image/heic"
        case .pdf: "application/pdf"
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .heic: "heic"
        case .pdf: "pdf"
        }
    }

    /// nil for anything that isn't JPEG, PNG, HEIC or PDF.
    static func detect(_ data: Data) -> UploadFileType? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if bytes.starts(with: Array("%PDF-".utf8)) { return .pdf }
        // HEIC: an ISO media file ("ftyp" at byte 4) with a HEIF brand.
        if bytes.count >= 12, Array(bytes[4..<8]) == Array("ftyp".utf8),
           let brand = String(bytes: bytes[8..<12], encoding: .ascii),
           ["heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1"].contains(brand) {
            return .heic
        }
        return nil
    }

    /// Re-encodes any image iOS can read as a JPEG. nil if it isn't a readable image.
    static func jpegData(from data: Data, quality: CGFloat = 0.85) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// Re-encodes any image iOS can read as a PNG. nil if it isn't a readable image.
    static func pngData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
