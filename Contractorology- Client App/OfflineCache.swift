#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/OfflineCache.swift).

import Foundation

/// Saves the last loaded jobs lists and each opened delivery to disk, so the Active list and delivery
/// screens still open with no signal. Stored in Application Support (iOS doesn't purge it like Caches).
nonisolated enum OfflineCache {
    private static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "OfflineCache", directoryHint: .isDirectory)
    }

    // MARK: - Jobs lists

    /// `key` is the list filter (`active`, `delivered`, `all`) or `activeAll` for every active job.
    static func saveList(_ deliveries: [Delivery], key: String) {
        write(deliveries, to: "list-\(key).json")
    }

    static func list(key: String) -> [Delivery]? {
        read([Delivery].self, from: "list-\(key).json")
    }

    // MARK: - Delivery details

    static func saveDetail(_ detail: DeliveryDetail) {
        write(detail, to: "delivery-\(safe(detail.delivery.id)).json")
    }

    static func detail(id: String) -> DeliveryDetail? {
        read(DeliveryDetail.self, from: "delivery-\(safe(id)).json")
    }

    /// Deletes saved deliveries nobody has opened in 30 days, so the folder doesn't grow forever.
    static func prune() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date.now.addingTimeInterval(-30 * 86_400)
        for file in files where file.lastPathComponent.hasPrefix("delivery-") {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    // MARK: - Invoices, expenses and settings

    /// Saves any value under `finance-<name>.json` (the invoice, expense and settings caches).
    static func saveFinance<Value: Encodable>(_ value: Value, name: String) {
        write(value, to: "finance-\(name).json")
    }

    static func finance<Value: Decodable>(_ type: Value.Type, name: String) -> Value? {
        read(type, from: "finance-\(name).json")
    }

    /// Forgets the invoice, expense and settings caches (on log out).
    static func clearFinance() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix("finance-") {
            try? fileManager.removeItem(at: file)
        }
    }

    /// Removes everything (used when the driver logs out and deletes waiting changes).
    static func clear() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Files

    private static func write<Value: Encodable>(_ value: Value, to name: String) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(
                to: folder.appending(path: name),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            #if DEBUG
            print("OfflineCache: couldn't save \(name): \(error)")
            #endif
        }
    }

    private static func read<Value: Decodable>(_ type: Value.Type, from name: String) -> Value? {
        guard let data = try? Data(contentsOf: folder.appending(path: name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Delivery ids are UUIDs; strip anything that couldn't be a file name just in case.
    private static func safe(_ id: String) -> String {
        String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" })
    }
}
#endif
