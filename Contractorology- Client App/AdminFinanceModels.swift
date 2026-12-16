#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app: the shapes of the portal's invoice pages, app settings, invoice
// settings and expenses. The portal is the only place this data lives; the app keeps a small cache.

import Foundation

// MARK: - Invoices

/// One page of `GET /invoices`.
nonisolated struct InvoicesPage: Decodable, Sendable {
    var invoices: [Invoice]
    var more: Bool?
    var nextOffset: Int?
    var serverTime: String?
    var nextNumber: Int?
    /// `off`, `test` or `live`.
    var onlinePayments: String?
}

/// `{ "invoice": Invoice }` from POST and PATCH /invoices.
nonisolated struct InvoiceResponseBody: Decodable, Sendable {
    var invoice: Invoice
}

// MARK: - App settings (GET /admin/app-settings)

/// An IRS business mileage rate, in effect from `start` until the next one starts.
nonisolated struct MileageRateSetting: Codable, Hashable, Identifiable, Sendable {
    /// `YYYY-MM-DD`
    var start: String
    var centsPerMile: Double

    var id: String { start }
}

/// What weekly day rate invoices are built from.
nonisolated struct DayRate: Codable, Hashable, Sendable {
    var daily: Double
    var includedMiles: Int
    var extraPerMile: Double
    var setupFee: Double

    /// The service agreement's rates, used until the portal's settings have loaded once.
    static let standard = DayRate(daily: 450, includedMiles: 300, extraPerMile: 1.5, setupFee: 2000)

    private enum CodingKeys: String, CodingKey {
        case daily, includedMiles, extraPerMile, setupFee
    }

    init(daily: Double, includedMiles: Int, extraPerMile: Double, setupFee: Double) {
        self.daily = daily
        self.includedMiles = includedMiles
        self.extraPerMile = extraPerMile
        self.setupFee = setupFee
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let standard = DayRate.standard
        daily = (try? c.decodeIfPresent(Double.self, forKey: .daily)) ?? standard.daily
        // The portal may send whole miles as 300 or 300.0.
        if let whole = try? c.decodeIfPresent(Int.self, forKey: .includedMiles) {
            includedMiles = whole
        } else if let value = try? c.decodeIfPresent(Double.self, forKey: .includedMiles) {
            includedMiles = Int(value.rounded())
        } else {
            includedMiles = standard.includedMiles
        }
        extraPerMile = (try? c.decodeIfPresent(Double.self, forKey: .extraPerMile)) ?? standard.extraPerMile
        setupFee = (try? c.decodeIfPresent(Double.self, forKey: .setupFee)) ?? standard.setupFee
    }
}

/// The business printed on invoices (`business` in both settings endpoints).
nonisolated struct BusinessInfo: Codable, Hashable, Sendable {
    var name: String?
    var tagline: String?
    var owner: String?
    var address: String?
    var phone: String?
    var email: String?

    static let standard = BusinessInfo(
        name: "CONTRACTOROLOGY",
        tagline: "Build. Haul. Deliver.",
        owner: "Brandon Koch",
        address: "2103 SW 257th Ave Apt. 9\nTroutdale, OR 97060",
        phone: "(503) 503-0019",
        email: "Contractorology@gmail.com"
    )
}

nonisolated struct AppSettings: Codable, Hashable, Sendable {
    var mileageRates: [MileageRateSetting]?
    var dayRate: DayRate?
    var setupFeeAdjustment: Double?
    var business: BusinessInfo?
    var categories: [String]?
}

nonisolated struct AppSettingsResponse: Codable, Sendable {
    var settings: AppSettings
}

// MARK: - Invoice settings (GET /admin/invoice-settings)

nonisolated struct InvoiceSettings: Codable, Hashable, Sendable {
    var invoiceNextNumber: Int?
    var highestNumber: Int?
    var nextNumber: Int?
    var business: BusinessInfo?
    var deliveryFooter: String?
    var weeklyFooter: String?
}

nonisolated struct InvoiceSettingsResponse: Codable, Sendable {
    var settings: InvoiceSettings
}

// MARK: - Expenses

nonisolated enum ExpenseCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case fuel = "Fuel"
    case supplies = "Supplies"
    case meals = "Meals"
    case maintenance = "Maintenance"
    case insurance = "Insurance"
    case phone = "Phone"
    case other = "Other"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .fuel: "fuelpump"
        case .supplies: "wrench.and.screwdriver"
        case .meals: "fork.knife"
        case .maintenance: "car"
        case .insurance: "shield.lefthalf.filled"
        case .phone: "iphone"
        case .other: "ellipsis.circle"
        }
    }

    /// The portal keeps unknown names as typed; those show under Other here. `Food` is `Meals`.
    init(portal name: String?) {
        let text = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text == "food" {
            self = .meals
        } else {
            self = Self.allCases.first { $0.rawValue.lowercased() == text } ?? .other
        }
    }
}

nonisolated struct ExpenseReceipt: Codable, Hashable, Sendable {
    var name: String?
    var contentType: String?
    var bytes: Double?
    var url: String?
}

nonisolated struct Expense: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var clientRef: String?
    /// `YYYY-MM-DD`
    var date: String?
    var title: String?
    var category: String?
    var amount: Double?
    var notes: String?
    var source: String?
    var receipt: ExpenseReceipt?
    var createdAt: String?
    var updatedAt: String?
    var deletedAt: String?

    var categoryKind: ExpenseCategory { ExpenseCategory(portal: category) }
    var isDeleted: Bool { !(deletedAt ?? "").isEmpty }
    /// The 4 digit year of the expense date.
    var year: Int? { date.flatMap { Int($0.prefix(4)) } }
}

nonisolated struct ExpensesPage: Decodable, Sendable {
    var expenses: [Expense]
    var categories: [String]?
    var more: Bool?
    var nextOffset: Int?
    var serverTime: String?
}

nonisolated struct ExpenseResponseBody: Decodable, Sendable {
    var expense: Expense
}

/// `GET /expenses/summary?year=`
nonisolated struct ExpenseSummary: Codable, Hashable, Sendable {
    nonisolated struct CategoryTotal: Codable, Hashable, Sendable {
        var category: String?
        var count: Int?
        var total: Double?
    }

    nonisolated struct ClientIncome: Codable, Hashable, Sendable {
        var companyId: String?
        var name: String?
        var total: Double?
        var invoices: Int?
    }

    nonisolated struct Totals: Codable, Hashable, Sendable {
        var total: Double?
        var count: Int?
        var byCategory: [CategoryTotal]?
    }

    nonisolated struct Income: Codable, Hashable, Sendable {
        var total: Double?
        var byClient: [ClientIncome]?
    }

    nonisolated struct Miles: Codable, Hashable, Sendable {
        var miles: Double?
        var days: Int?
    }

    var year: Int?
    var expenses: Totals?
    var income: Income?
    var profit: Double?
    var mileage: Miles?
}

// MARK: - JSON bodies kept in the outbox

/// Request bodies built as `[String: Any]` (so the exact keys the invoice app sends are kept, including
/// `null`), stored in the outbox as JSON data.
nonisolated enum JSONData {
    static func encode(_ body: JSONBody) -> Data {
        (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func decode(_ data: Data) -> JSONBody {
        (try? JSONSerialization.jsonObject(with: data)) as? JSONBody ?? [:]
    }

    /// Later keys win. Used to fold several queued edits of the same thing into one request.
    static func merge(_ base: Data, _ change: JSONBody) -> Data {
        var merged = decode(base)
        for (key, value) in change { merged[key] = value }
        return encode(merged)
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    /// A model value as a snake_case dictionary, so a queued body can be laid over it.
    static func dictionary<Value: Encodable>(_ value: Value) -> JSONBody {
        guard let data = try? encoder.encode(value) else { return [:] }
        return decode(data)
    }

    /// A model value from a snake_case dictionary.
    static func value<Value: Decodable>(_ type: Value.Type, from body: JSONBody) -> Value? {
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return try? decoder.decode(type, from: data)
    }
}
#endif
