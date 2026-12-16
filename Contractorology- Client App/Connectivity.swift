#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/Connectivity.swift).

import Foundation
import Network
import Observation

/// Watches the phone's connection (`NWPathMonitor`) for the offline bar, and tells the outbox
/// to send right away when the signal comes back.
@Observable
final class Connectivity {
    static let shared = Connectivity()

    /// False while the phone has no usable network path (Airplane Mode, no signal).
    private(set) var isOnline = true

    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let isAvailable = path.status == .satisfied
            Task { @MainActor in self?.update(isAvailable) }
        }
        monitor.start(queue: DispatchQueue(label: "com.brandonkoch.Contractorology.connectivity"))
    }

    private func update(_ isAvailable: Bool) {
        let cameBack = isAvailable && !isOnline
        isOnline = isAvailable
        if cameBack {
            Outbox.shared.connectionReturned()
        }
    }
}
#endif
