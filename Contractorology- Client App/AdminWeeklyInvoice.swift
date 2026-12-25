#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (Models.swift and Portal.swift): weekly day rate invoices built from
// service days and adjustments, written to the portal as plain invoice lines in exactly the format the
// invoice app sends, so invoices from either app look the same and the invoice app can still read them.

import Foundation

// MARK: - Day types

nonisolated enum DayKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case service, winsupplyCancel, contractorCancel

    var id: String { rawValue }

    var pickerLabel: String {
        switch self {
        case .service: "Service day"
        case .winsupplyCancel: "Winsupply cancelled same day"
        case .contractorCancel: "I cancelled same day (credit)"
        }
    }

    /// The line description on the invoice. The invoice app matches these exactly when reading lines back.
    var invoiceLabel: String {
        switch self {
        case .service: "Service day"
        case .winsupplyCancel: "Same day cancellation by Winsupply"
        case .contractorCancel: "Credit, same day cancellation by Contractorology"
        }
    }
}

// MARK: - Miles from the mileage log

/// What the mileage log says about one client's miles on one day.
nonisolated enum LoggedDayMiles: Hashable, Sendable {
    /// The confirmed trips for the client that day, added up and rounded to whole miles.
    case confirmed(Int)
    /// The client has trips that day, but none are confirmed yet.
    case unconfirmed
    /// No trips for the client that day.
    case none
}

extension MileageTrip {
    /// The portal fills in `miles`; the odometer, then GPS, are fallbacks in case it doesn't.
    var effectiveMiles: Double {
        if let miles { return miles }
        if let start = startOdometer, let end = endOdometer, end >= start { return end - start }
        return gpsMiles ?? 0
    }

    /// The trip's date, `YYYY-MM-DD`.
    var day: String { String(date.prefix(10)) }
}

/// Which trips in the mileage log belong to a weekly invoice: the invoice's client (`company_id`), or, when
/// the invoice has no client, trips whose customer name is the invoice's Bill To name.
nonisolated enum DayMilesMatch: Hashable, Sendable {
    case company(String)
    case billToName(String)

    /// Changes when a different set of trips would match (reloads the miles).
    var key: String {
        switch self {
        case .company(let id): "company:\(id)"
        case .billToName(let name): "name:\(Self.normalized(name))"
        }
    }

    func matches(_ trip: MileageTrip) -> Bool {
        switch self {
        case .company(let id):
            return trip.companyId == id
        case .billToName(let name):
            guard let tripName = trip.companyName else { return false }
            return Self.normalized(tripName) == Self.normalized(name)
        }
    }

    /// Ignores case and extra spaces, so "Winsupply  portland" matches "Winsupply Portland".
    private static func normalized(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

extension MileageSummary {
    /// Each day's logged miles for the matching trips, keyed by `YYYY-MM-DD`. Days missing from the result
    /// have no trips for that client.
    func loggedMilesByDay(_ match: DayMilesMatch) -> [String: LoggedDayMiles] {
        var confirmed: [String: Double] = [:]
        var unconfirmedDays: Set<String> = []
        for trip in trips ?? [] where match.matches(trip) {
            if trip.isConfirmed {
                confirmed[trip.day, default: 0] += trip.effectiveMiles
            } else {
                unconfirmedDays.insert(trip.day)
            }
        }
        var result: [String: LoggedDayMiles] = [:]
        for day in unconfirmedDays { result[day] = .unconfirmed }
        // Confirmed miles win over unconfirmed trips on the same day.
        for (day, miles) in confirmed { result[day] = .confirmed(Int(miles.rounded())) }
        return result
    }

    /// The matching trips on each day that have both odometer readings, oldest first.
    func odometerTripsByDay(_ match: DayMilesMatch) -> [String: [MileageTrip]] {
        var result: [String: [MileageTrip]] = [:]
        for trip in trips ?? [] where match.matches(trip) && trip.startOdometer != nil && trip.endOdometer != nil {
            result[trip.day, default: []].append(trip)
        }
        return result.mapValues { $0.sorted { ($0.startedAt ?? "") < ($1.startedAt ?? "") } }
    }
}

// MARK: - Service days and adjustments

nonisolated struct WeeklyDay: Identifiable, Hashable, Sendable {
    var id = UUID()
    /// Local midnight.
    var date: Date
    var kind: DayKind = .service
    var miles = 0
    /// The miles the app filled in from the mileage log, so a later fill can replace them. Nil when typed.
    var autoMiles: Int?
    var reference = ""

    var milesFromLog: Bool {
        guard let autoMiles else { return false }
        return autoMiles > 0 && miles == autoMiles
    }

    func extraMiles(_ rate: DayRate) -> Int {
        kind == .service ? max(0, miles - rate.includedMiles) : 0
    }

    func amount(_ rate: DayRate) -> Double {
        switch kind {
        case .service: rate.daily + Double(extraMiles(rate)) * rate.extraPerMile
        case .winsupplyCancel: rate.daily
        case .contractorCancel: -rate.daily
        }
    }

    /// Miles typed by hand. Drops the mileage log tag unless the same number was typed.
    mutating func setMilesByHand(_ value: Int) {
        miles = value
        if autoMiles != nil && autoMiles != value { autoMiles = nil }
    }

    /// "Use" on the mileage log's number: takes it and marks it as from the log, so a later log change
    /// updates it again.
    mutating func useLoggedMiles(_ value: Int) {
        miles = value
        autoMiles = value
    }

    /// Fills in the miles from the mileage log, but only when the field is empty or still shows the number
    /// the app filled in last. Miles typed by hand are never changed.
    mutating func applyLoggedMiles(_ logged: LoggedDayMiles) {
        guard kind == .service, miles == 0 || miles == autoMiles else { return }
        if case .confirmed(let value) = logged, value > 0 {
            miles = value
            autoMiles = value
        } else {
            // Not confirmed, or no trips (any more): leave it blank.
            miles = 0
            autoMiles = nil
        }
    }
}

nonisolated struct WeeklyAdjustment: Identifiable, Hashable, Sendable {
    var id = UUID()
    var title: String
    /// Signed: a credit is a negative number.
    var amount: Double = 0

    /// A credit line left over from the old first time setup fee ("Discount applied to first time setup
    /// fee"). Old invoices keep it; it is not carried into next week's copy.
    var isOldSetupFeeCredit: Bool {
        amount < 0 && title.localizedCaseInsensitiveContains("setup fee")
    }
}

// MARK: - Default client and business (from the invoice app's Settings)

nonisolated enum InvoiceDefaults {
    static let clientName = "Winsupply Portland OR Co."
    static let clientAttention = "Attn: Mark Wager, President/Owner"
    static let clientAddress = "3615 NW Saint Helens Rd.\nPortland, OR 97210"
    static let clientEmails = "mjwager@winsupply.com, vendormaintenance@winsupply.com"
    static let termsDays = 10

    /// "Attn: Mark Wager" -> "Mark Wager"
    static func stripAttention(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Attn:", "Attn", "Attention:"] where trimmed.lowercased().hasPrefix(prefix.lowercased()) {
            return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    /// Addresses separated by commas, semicolons or spaces.
    static func recipients(_ text: String?) -> [String] {
        (text ?? "")
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map(String.init)
            .filter { $0.contains("@") }
    }
}

/// A one line address ("Street, City, ST ZIP") split into the two lines printed under the Bill To name.
nonisolated struct AddressLines: Equatable, Sendable {
    var street: String
    var cityLine: String

    init(_ address: String) {
        let lines = address.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.count >= 2 {
            street = lines[0]
            cityLine = lines.dropFirst().joined(separator: ", ")
            return
        }
        // One line like "10011 SE Division St, Portland, OR 97266": the last two parts are the city and
        // "ST ZIP". Anything else stays on one line as typed.
        let parts = (lines.first ?? "").components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if parts.count >= 3, parts[parts.count - 1].range(of: #"^[A-Za-z]{2}( \d{5}(-\d{4})?)?$"#, options: .regularExpression) != nil {
            street = parts.dropLast(2).joined(separator: ", ")
            cityLine = parts.suffix(2).joined(separator: ", ")
        } else {
            street = lines.first ?? ""
            cityLine = ""
        }
    }

    var twoLines: String {
        [street, cityLine].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

// MARK: - Plain dates

/// `YYYY-MM-DD` in the phone's time zone, like the invoice app.
nonisolated enum PortalDay {
    private static var style: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    }

    static func string(_ date: Date) -> String {
        date.formatted(style)
    }

    /// Midnight of that day in the local time zone.
    static func date(_ text: String?) -> Date? {
        guard let text, text.count >= 10 else { return nil }
        return try? Date(String(text.prefix(10)), strategy: style)
    }

    static func addingDays(_ days: Int, to date: Date) -> Date {
        Calendar.current.date(byAdding: .day, value: days, to: date) ?? date
    }
}

// MARK: - The invoice being edited

/// One invoice as the editor works on it. Weekly and manual invoices made in the apps are turned into
/// service days and adjustments; anything else (delivery invoices, or lines this app wouldn't have
/// written) keeps its lines as they are, read only.
nonisolated struct InvoiceDraft: Hashable, Sendable {
    /// The portal's id; nil until the portal has saved it.
    var serverID: String?
    /// Sent as `client_ref`, so a retry never makes a second invoice.
    var clientRef: String
    var number: Int?
    /// `weekly`, `manual` or `delivery`.
    var kind: String
    var status: InvoiceStatus
    var companyId: String?
    var deliveryId: String?
    var billToName = ""
    var billToAttn = ""
    var billToAddress = ""
    var billToEmail = ""
    var invoiceDate: Date
    var dueDate: Date
    /// The From/To picked in the editor. Nil follows the first and last service days.
    var periodStart: Date?
    var periodEnd: Date?
    var days: [WeeklyDay] = []
    var adjustments: [WeeklyAdjustment] = []
    var notes = ""
    /// Lines kept exactly as the portal has them (not editable here).
    var fixedLines: [InvoiceLine]?
    var sentTo: String?
    var paidAt: String?
    var paidAmount: Double?
    var needsPrice = false

    var isNew: Bool { serverID == nil && number == nil }
    var isNumberPending: Bool { number == nil }
    var isLocked: Bool { status != .draft }
    var usesFixedLines: Bool { fixedLines != nil }
    var isWeekly: Bool { kind == "weekly" }

    var sortedDays: [WeeklyDay] { days.sorted { $0.date < $1.date } }

    /// A new weekly invoice dated today, due after the standard terms.
    static func new(termsDays: Int = InvoiceDefaults.termsDays) -> InvoiceDraft {
        let today = Calendar.current.startOfDay(for: .now)
        return InvoiceDraft(
            serverID: nil, clientRef: UUID().uuidString.lowercased(), number: nil, kind: "weekly", status: .draft,
            invoiceDate: today, dueDate: PortalDay.addingDays(termsDays, to: today)
        )
    }

    /// The saved From/To period, or the first and last service days if none was picked.
    var servicePeriod: ClosedRange<Date>? {
        let days = sortedDays
        guard let start = periodStart ?? days.first?.date,
              let end = periodEnd ?? days.last?.date else { return nil }
        return min(start, end)...max(start, end)
    }

    func total(_ rate: DayRate) -> Double {
        if let fixedLines { return fixedLines.reduce(0) { $0 + ($1.amount ?? 0) } }
        return Self.cents(days.reduce(0) { $0 + $1.amount(rate) } + adjustments.reduce(0) { $0 + $1.amount })
    }

    var serviceDayCount: Int { days.filter { $0.kind == .service }.count }
    var totalMiles: Int { days.filter { $0.kind == .service }.reduce(0) { $0 + $1.miles } }
    func totalExtraMiles(_ rate: DayRate) -> Int { days.reduce(0) { $0 + $1.extraMiles(rate) } }

    static func cents(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    // MARK: Lines in the portal's format

    /// One line per service day, then each adjustment, exactly as the invoice app writes them.
    func lines(_ rate: DayRate) -> [InvoiceLine] {
        if let fixedLines { return fixedLines }
        var lines: [InvoiceLine] = sortedDays.map { day in
            var description = day.kind.invoiceLabel
            let reference = day.reference.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reference.isEmpty { description += "\nRef: \(reference)" }
            let isService = day.kind == .service
            return InvoiceLine(
                date: PortalDay.string(day.date),
                description: description,
                miles: isService ? Double(day.miles) : nil,
                extra: isService ? "+\(day.extraMiles(rate))" : nil,
                amount: Self.cents(day.amount(rate))
            )
        }
        lines += adjustments.map { InvoiceLine(description: $0.title, amount: Self.cents($0.amount)) }
        return lines
    }

    /// A line as JSON, leaving out empty keys like the credit line in API.md.
    static func json(_ line: InvoiceLine) -> JSONBody {
        var o: JSONBody = ["amount": line.amount ?? 0]
        if let date = line.date { o["date"] = date }
        if let description = line.description { o["description"] = description }
        if let miles = line.miles { o["miles"] = miles }
        if let extra = line.extra { o["extra"] = extra }
        return o
    }

    private static func optional(_ text: String) -> Any {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSNull() : trimmed
    }

    /// Who a sent invoice went to: the typed one, the Bill To email, the client's billing email, or for a
    /// weekly invoice with no client, the default client's emails.
    func sentToText(clientEmail: String?) -> String? {
        for candidate in [sentTo, billToEmail, clientEmail] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return isWeekly && companyId == nil ? InvoiceDefaults.clientEmails : nil
    }

    /// The fields this app edits (the invoice app's `portalPayload`). Status keys are added only when
    /// `includeStatus` is set, so saving an edit never re-sends an unchanged Sent or Paid.
    func payload(_ rate: DayRate, includeStatus: Bool, clientEmail: String?) -> JSONBody {
        var p: JSONBody = [
            "invoice_date": PortalDay.string(invoiceDate),
            "due_date": PortalDay.string(dueDate),
            "notes": Self.optional(notes),
            // The Bill To as shown on screen; null clears a field (or unlinks the client).
            "company_id": companyId ?? NSNull(),
            "bill_to_name": Self.optional(billToName),
            "bill_to_attn": Self.optional(billToAttn),
            "bill_to_address": Self.optional(billToAddress),
            "bill_to_email": Self.optional(billToEmail),
        ]
        if !usesFixedLines {
            p["lines"] = lines(rate).map(Self.json)
            if isWeekly { p["extra_col_label"] = "Over \(rate.includedMiles)" }
            if let period = servicePeriod {
                p["period_start"] = PortalDay.string(period.lowerBound)
                p["period_end"] = PortalDay.string(period.upperBound)
            }
        }
        if includeStatus {
            p["status"] = status.rawValue
            switch status {
            case .paid:
                p["paid_at"] = paidAt ?? APIClient.isoString(from: .now)
                p["paid_amount"] = paidAmount ?? total(rate)
            case .sent:
                if let to = sentToText(clientEmail: clientEmail) { p["sent_to"] = to }
            default:
                break
            }
        }
        return p
    }

    /// The body for POST /invoices (the invoice app's `portalCreateBody`).
    func createBody(_ rate: DayRate, clientEmail: String?) -> JSONBody {
        var body = payload(rate, includeStatus: true, clientEmail: clientEmail)
        // Bill To fields sent here win over the client's, so empty ones are left out and the portal
        // fills them in from the client.
        for key in ["company_id", "bill_to_name", "bill_to_attn", "bill_to_address", "bill_to_email"] where body[key] is NSNull {
            body[key] = nil
        }
        body["client_ref"] = clientRef
        body["source"] = "invoice_app"
        body["kind"] = kind
        let name = billToName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty && companyId == nil {
            // No client and nothing typed: bill the default client.
            body["bill_to_name"] = InvoiceDefaults.clientName
            let attn = billToAttn.isEmpty ? InvoiceDefaults.stripAttention(InvoiceDefaults.clientAttention) : billToAttn
            if !attn.isEmpty { body["bill_to_attn"] = attn }
            body["bill_to_address"] = billToAddress.isEmpty ? InvoiceDefaults.clientAddress : billToAddress
        }
        if let deliveryId { body["delivery_id"] = deliveryId }
        return body
    }

    // MARK: Reading an invoice back

    /// Turns portal lines back into service days and adjustments. Nil if any line doesn't match what this
    /// app would have written for it, so nothing is lost or re-priced.
    static func weeklyItems(from lines: [InvoiceLine], rate: DayRate) -> (days: [WeeklyDay], adjustments: [WeeklyAdjustment])? {
        var days: [WeeklyDay] = []
        var adjustments: [WeeklyAdjustment] = []
        for line in lines {
            let description = line.description ?? ""
            let amount = line.amount ?? 0
            if let date = PortalDay.date(line.date) {
                let parts = description.components(separatedBy: "\n")
                guard let kind = DayKind.allCases.first(where: { $0.invoiceLabel == parts.first }) else { return nil }
                var reference = parts.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespaces)
                if reference.hasPrefix("Ref:") {
                    reference = String(reference.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
                let miles = Int((line.miles ?? 0).rounded())
                let day = WeeklyDay(date: date, kind: kind, miles: kind == .service ? miles : 0, reference: reference)
                guard abs(day.amount(rate) - amount) < 0.005 else { return nil }
                days.append(day)
            } else {
                // Kept exactly as signed on the invoice, so a -500 credit stays -500.
                adjustments.append(WeeklyAdjustment(title: description, amount: amount))
            }
        }
        return (days, adjustments)
    }

    /// The editor's copy of an invoice from the portal (or one waiting in the outbox).
    init(invoice: Invoice, rate: DayRate) {
        serverID = invoice.id.hasPrefix(Self.localPrefix) ? nil : invoice.id
        clientRef = invoice.clientRef ?? UUID().uuidString.lowercased()
        number = invoice.number
        kind = invoice.kind ?? "weekly"
        status = invoice.statusKind == .unknown ? .draft : invoice.statusKind
        companyId = invoice.companyId
        deliveryId = invoice.deliveryId
        billToName = invoice.billToName ?? ""
        billToAttn = invoice.billToAttn ?? ""
        billToAddress = invoice.billToAddress ?? ""
        billToEmail = invoice.billToEmail ?? ""
        let today = Calendar.current.startOfDay(for: .now)
        invoiceDate = PortalDay.date(invoice.invoiceDate) ?? today
        dueDate = PortalDay.date(invoice.dueDate) ?? PortalDay.addingDays(InvoiceDefaults.termsDays, to: invoiceDate)
        notes = invoice.notes ?? ""
        sentTo = invoice.sentTo
        paidAt = invoice.paidAt
        paidAmount = invoice.paidAmount
        needsPrice = invoice.needsPrice == true

        let lines = invoice.lines ?? []
        if kind != "delivery", let items = Self.weeklyItems(from: lines, rate: rate) {
            days = items.days
            adjustments = items.adjustments
            fixedLines = nil
            // A saved period that's just the first and last service day keeps following the days.
            let sorted = days.sorted { $0.date < $1.date }
            let followsDays = invoice.periodStart == sorted.first.map { PortalDay.string($0.date) }
                && invoice.periodEnd == sorted.last.map { PortalDay.string($0.date) }
            if !followsDays {
                periodStart = PortalDay.date(invoice.periodStart)
                periodEnd = PortalDay.date(invoice.periodEnd)
            }
        } else {
            fixedLines = lines
            periodStart = PortalDay.date(invoice.periodStart)
            periodEnd = PortalDay.date(invoice.periodEnd)
        }
    }

    init(serverID: String?, clientRef: String, number: Int?, kind: String, status: InvoiceStatus,
         invoiceDate: Date, dueDate: Date) {
        self.serverID = serverID
        self.clientRef = clientRef
        self.number = number
        self.kind = kind
        self.status = status
        self.invoiceDate = invoiceDate
        self.dueDate = dueDate
    }

    /// Ids of invoices still waiting in the outbox start with this.
    static let localPrefix = "local-"

    /// A copy as a new draft with every date moved one week later. It waits for its number from the portal.
    func duplicatedForNextWeek() -> InvoiceDraft {
        var copy = InvoiceDraft(
            serverID: nil, clientRef: UUID().uuidString.lowercased(), number: nil, kind: kind, status: .draft,
            invoiceDate: PortalDay.addingDays(7, to: invoiceDate), dueDate: PortalDay.addingDays(7, to: dueDate)
        )
        copy.companyId = companyId
        copy.billToName = billToName
        copy.billToAttn = billToAttn
        copy.billToAddress = billToAddress
        copy.billToEmail = billToEmail
        copy.notes = notes
        copy.periodStart = periodStart.map { PortalDay.addingDays(7, to: $0) }
        copy.periodEnd = periodEnd.map { PortalDay.addingDays(7, to: $0) }
        copy.days = sortedDays.map { day in
            // Last week's miles don't belong to the new week, and a copy of an invoice loaded from the
            // portal can't tell typed miles from logged ones. Start at 0 so the new week's log fills them in.
            WeeklyDay(date: PortalDay.addingDays(7, to: day.date), kind: day.kind, miles: 0,
                      autoMiles: nil, reference: day.reference)
        }
        // The setup fee is paid off, so an old setup fee credit isn't carried into the new week.
        copy.adjustments = adjustments.filter { !$0.isOldSetupFeeCredit }.map {
            WeeklyAdjustment(title: $0.title, amount: $0.amount)
        }
        return copy
    }
}

// MARK: - Invoice helpers for the list

extension Invoice {
    /// Waiting in the outbox for its number.
    var isNumberPending: Bool { number == nil }

    var dueDay: Date? { PortalDay.date(dueDate) }

    var isOverdue: Bool {
        guard statusKind == .sent, let due = dueDay else { return false }
        return Calendar.current.startOfDay(for: .now) > due
    }

    var overdueDays: Int {
        guard isOverdue, let due = dueDay else { return 0 }
        return Calendar.current.dateComponents([.day], from: due, to: Calendar.current.startOfDay(for: .now)).day ?? 0
    }

    var daysUntilDue: Int {
        guard let due = dueDay else { return 0 }
        return Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: .now), to: due).day ?? 0
    }

    /// Service days on the invoice (dated lines that aren't cancellations).
    var serviceDayCount: Int {
        (lines ?? []).filter { $0.date != nil && ($0.description ?? "").hasPrefix(DayKind.service.invoiceLabel) }.count
    }

    var totalMiles: Int {
        Int((lines ?? []).reduce(0) { $0 + ($1.miles ?? 0) }.rounded())
    }

    /// The order references typed on the days, for search.
    var referencesText: String {
        (lines ?? []).compactMap { $0.description }.joined(separator: " ")
    }
}
#endif
