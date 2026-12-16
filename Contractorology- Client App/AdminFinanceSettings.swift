#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Settings that used to live on each device in the invoice app, now on the portal:
// GET/PATCH /admin/app-settings (day rate, mileage rates, setup fee adjustment) and
// GET/PATCH /admin/invoice-settings (the business printed on invoices). Cached on the phone; changes go
// through the Outbox and show right away.

import Foundation
import Observation

@Observable
final class FinanceSettingsStore {
    static let shared = FinanceSettingsStore()

    /// The portal's copies.
    private(set) var serverApp: AppSettings?
    private(set) var serverInvoice: InvoiceSettings?
    private(set) var lastError: String?
    private(set) var isRefreshing = false

    private let api: APIClient

    private struct CacheFile: Codable {
        var app: AppSettings?
        var invoice: InvoiceSettings?
    }

    init(api: APIClient = .shared) {
        self.api = api
        if let cache = OfflineCache.finance(CacheFile.self, name: "settings") {
            serverApp = cache.app
            serverInvoice = cache.invoice
        }
    }

    // MARK: - With waiting changes laid on top

    var app: AppSettings {
        var dictionary = serverApp.map { JSONData.dictionary($0) } ?? [:]
        for item in Outbox.shared.items {
            guard case .appSettings(let data) = item.action else { continue }
            for (key, value) in JSONData.decode(data) {
                if key == "day_rate", let change = value as? JSONBody {
                    var rate = dictionary["day_rate"] as? JSONBody ?? JSONData.dictionary(DayRate.standard)
                    for (rateKey, rateValue) in change { rate[rateKey] = rateValue }
                    dictionary["day_rate"] = rate
                } else {
                    dictionary[key] = value
                }
            }
        }
        return JSONData.value(AppSettings.self, from: dictionary) ?? serverApp ?? AppSettings()
    }

    var invoiceSettings: InvoiceSettings {
        var dictionary = serverInvoice.map { JSONData.dictionary($0) } ?? [:]
        for item in Outbox.shared.items {
            guard case .invoiceSettings(let data) = item.action else { continue }
            for (key, value) in JSONData.decode(data) {
                if key == "business", let change = value as? JSONBody {
                    var business = dictionary["business"] as? JSONBody ?? [:]
                    for (field, text) in change { business[field] = text }
                    dictionary["business"] = business
                } else {
                    dictionary[key] = value
                }
            }
        }
        return JSONData.value(InvoiceSettings.self, from: dictionary) ?? serverInvoice ?? InvoiceSettings()
    }

    var dayRate: DayRate { app.dayRate ?? .standard }
    var setupFeeAdjustment: Double { app.setupFeeAdjustment ?? 0 }

    /// The IRS rates, oldest first.
    var mileageRates: [MileageRateSetting] {
        (app.mileageRates ?? []).sorted { $0.start < $1.start }
    }

    /// The business printed on invoices and in the email signature.
    var business: BusinessInfo {
        invoiceSettings.business ?? app.business ?? .standard
    }

    // MARK: - Loading

    func refresh() async {
        guard api.token != nil, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            async let appRequest: AppSettingsResponse = api.send(.get, "/admin/app-settings")
            async let invoiceRequest: InvoiceSettingsResponse = api.send(.get, "/admin/invoice-settings")
            let (app, invoice) = try await (appRequest, invoiceRequest)
            serverApp = app.settings
            serverInvoice = invoice.settings
            lastError = nil
            saveCache()
        } catch {
            if let apiError = error as? APIError, apiError.isOffline {
                lastError = "No connection. Showing the settings saved on this iPhone."
            } else {
                lastError = userMessage(for: error)
            }
        }
    }

    // MARK: - Changes (through the outbox)

    /// `PATCH /admin/app-settings` with any of `mileage_rates` (the whole list), `day_rate` (any of its
    /// fields) and `setup_fee_adjustment`. Folded into a waiting change when there is one.
    func updateApp(_ body: JSONBody) {
        queue(body, settings: true)
    }

    /// `PATCH /admin/invoice-settings` with any `business` fields.
    func updateBusiness(_ business: JSONBody) {
        queue(["business": business], settings: false)
    }

    private func queue(_ body: JSONBody, settings isApp: Bool) {
        let outbox = Outbox.shared
        if let last = outbox.items.last(where: { isApp ? isAppItem($0) : isInvoiceItem($0) }), !last.isBlocked {
            let current = isApp ? appData(last) : invoiceData(last)
            var merged = JSONData.decode(current ?? Data())
            for (key, value) in body {
                if let change = value as? JSONBody, var existing = merged[key] as? JSONBody {
                    for (field, fieldValue) in change { existing[field] = fieldValue }
                    merged[key] = existing
                } else {
                    merged[key] = value
                }
            }
            let data = JSONData.encode(merged)
            if outbox.replaceAction(last.id, with: isApp ? .appSettings(data) : .invoiceSettings(data)) { return }
        }
        let data = JSONData.encode(body)
        outbox.enqueue(isApp ? .appSettings(data) : .invoiceSettings(data), deliveryID: nil, deliveryNumber: nil)
    }

    private func isAppItem(_ item: OutboxItem) -> Bool { appData(item) != nil }
    private func isInvoiceItem(_ item: OutboxItem) -> Bool { invoiceData(item) != nil }

    private func appData(_ item: OutboxItem) -> Data? {
        if case .appSettings(let data) = item.action { return data }
        return nil
    }

    private func invoiceData(_ item: OutboxItem) -> Data? {
        if case .invoiceSettings(let data) = item.action { return data }
        return nil
    }

    // MARK: - From the outbox

    func serverSaved(app: AppSettings) {
        serverApp = app
        saveCache()
    }

    func serverSaved(invoice: InvoiceSettings) {
        serverInvoice = invoice
        saveCache()
    }

    private func saveCache() {
        OfflineCache.saveFinance(CacheFile(app: serverApp, invoice: serverInvoice), name: "settings")
    }

    func clear() {
        serverApp = nil
        serverInvoice = nil
        lastError = nil
    }
}

// MARK: - Standard mileage estimate (information only)

extension FinanceSettingsStore {
    /// The newest rate whose start date is on or before `day`. `YYYY-MM-DD` strings sort the same as the
    /// dates they hold, so they're compared directly.
    func centsPerMile(on day: String) -> Double? {
        mileageRates.filter { $0.start <= day }.max { $0.start < $1.start }?.centsPerMile
    }
}
#endif
