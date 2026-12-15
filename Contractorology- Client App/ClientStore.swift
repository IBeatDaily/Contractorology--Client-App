#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import Foundation
import Observation

/// The admin's local copy of the shared client list (GET /admin/companies).
///
/// The list is saved as a JSON file in Application Support so pickers open instantly and work with no
/// signal. The server is the source of truth: the file is excluded from backups and is only a cache.
/// After the first full load, refreshes ask only for clients changed since the last `server_time`
/// and merge them in by `id`.
@Observable
final class ClientStore {
    /// Every client the app knows about, archived ones included (they're hidden from pickers).
    private(set) var clients: [Company] = []
    /// True once there's a list to show, from the saved file or the server.
    private(set) var hasLoaded = false
    private(set) var isRefreshing = false
    /// The last refresh error, cleared by the next successful refresh. The saved list still shows.
    private(set) var refreshError: String?

    /// The `server_time` from the last load, sent as `updated_since` next time.
    @ObservationIgnored private var serverTime: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private let api: APIClient

    init(api: APIClient) {
        self.api = api
        loadCache()
    }

    // MARK: Reading

    /// Clients for pickers: not archived, most recently used first, then A to Z.
    var activeClients: [Company] {
        clients.filter { !$0.isArchived }.sorted { Self.pickerOrder($0, $1) }
    }

    /// Active clients matching the search text (name, contact, email or phone), on the device.
    func matching(_ query: String) -> [Company] {
        let list = activeClients
        let q = query.trimmed
        guard !q.isEmpty else { return list }
        let digits = q.filter(\.isNumber)
        return list.filter { client in
            let fields = [client.name, client.billingAttn, client.billingEmail, client.phone]
            if fields.contains(where: { ($0 ?? "").localizedCaseInsensitiveContains(q) }) { return true }
            // "5035550100" should find "(503) 555-0100".
            if digits.count >= 3, (client.phone ?? "").filter(\.isNumber).contains(digits) { return true }
            return false
        }
    }

    func client(id: String?) -> Company? {
        guard let id else { return nil }
        return clients.first { $0.id == id }
    }

    static func pickerOrder(_ a: Company, _ b: Company) -> Bool {
        let ra = a.lastUsed ?? ""
        let rb = b.lastUsed ?? ""
        if ra != rb { return ra > rb }
        return (a.name ?? "").localizedStandardCompare(b.name ?? "") == .orderedAscending
    }

    // MARK: Syncing

    /// Loads changes from the server. Calls made while a refresh is running wait for that one.
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { await performRefresh() }
        refreshTask = task
        await task.value
        // Only clear our own task: clear() may have started over with a new one meanwhile.
        if refreshTask == task { refreshTask = nil }
    }

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            if let since = serverTime {
                let page = try await api.adminCompanies(updatedSince: since)
                // Logged out while loading: don't bring the old list back.
                guard !Task.isCancelled else { return }
                merge(page.companies)
                if let time = page.serverTime { serverTime = time }
            } else {
                let page = try await api.adminCompanies()
                guard !Task.isCancelled else { return }
                clients = page.companies
                serverTime = page.serverTime
            }
            hasLoaded = true
            refreshError = nil
            saveCache()
        } catch {
            if let message = userMessage(for: error) { refreshError = message }
        }
    }

    /// The archived clients, A to Z (GET /admin/companies?include_archived=1).
    func loadArchived() async throws -> [Company] {
        let page = try await api.adminCompanies(includeArchived: true)
        guard api.token != nil else { return [] }  // Logged out while loading.
        merge(page.companies)
        saveCache()
        return page.companies
            .filter(\.isArchived)
            .sorted { ($0.name ?? "").localizedStandardCompare($1.name ?? "") == .orderedAscending }
    }

    // MARK: Writing

    /// POST /admin/companies. Throws `APIError.duplicate` when the server thinks it's already a client.
    func create(_ body: JSONBody) async throws -> Company {
        let company = try await api.createAdminCompany(body)
        upsert(company)
        return company
    }

    /// PATCH /admin/companies/{id}, including `archived` true or false.
    func update(id: String, _ body: JSONBody) async throws -> Company {
        let company = try await api.updateAdminCompany(id: id, body)
        upsert(company)
        return company
    }

    /// Adds or replaces one client in the cache.
    func upsert(_ company: Company) {
        merge([company])
        saveCache()
    }

    /// Forgets everything (on logout).
    func clear() {
        refreshTask?.cancel()
        refreshTask = nil
        clients = []
        serverTime = nil
        hasLoaded = false
        refreshError = nil
        if let url = Self.cacheURL { try? FileManager.default.removeItem(at: url) }
    }

    private func merge(_ changed: [Company]) {
        guard !changed.isEmpty else { return }
        var list = clients
        var index = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, $0) })
        for company in changed {
            if let i = index[company.id] {
                list[i] = company
            } else {
                index[company.id] = list.count
                list.append(company)
            }
        }
        clients = list
    }

    // MARK: Saved file

    private struct CacheFile: Codable {
        var version = 1
        var serverTime: String?
        var clients: [Company]
    }

    private static var cacheURL: URL? {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        return support.appendingPathComponent("ClientCache", isDirectory: true)
            .appendingPathComponent("clients.json")
    }

    /// Screenshot mode never reads or writes the real saved list.
    private var cacheDisabled: Bool {
        #if DEBUG
        return DemoMode.isOn
        #else
        return false
        #endif
    }

    private func loadCache() {
        guard !cacheDisabled, let url = Self.cacheURL,
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(CacheFile.self, from: data),
              file.version == 1 else { return }
        clients = file.clients
        serverTime = file.serverTime
        hasLoaded = true
    }

    private func saveCache() {
        guard !cacheDisabled, let url = Self.cacheURL else { return }
        var folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Only a cache of the server's list: keep it out of iCloud backups.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            let data = try JSONEncoder().encode(CacheFile(serverTime: serverTime, clients: clients))
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Not fatal: the list still works in memory and is fetched again next launch.
        }
    }
}

extension Company {
    /// The newest of the last delivery and last invoice dates, for "most recently used first".
    /// ISO timestamps and plain YYYY-MM-DD dates compare correctly as text.
    var lastUsed: String? {
        [lastDeliveryAt, lastInvoiceDate].compactMap { $0?.nilIfBlank }.max()
    }

    /// The gray second line in pickers: contact and phone.
    var contactLine: String? {
        let parts = [billingAttn, phone].compactMap { $0?.nilIfBlank }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
#endif
