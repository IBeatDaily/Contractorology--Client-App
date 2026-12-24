#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/SharedLocationManager.swift).

import CoreLocation

/// The one continuous GPS feed in the app, shared by live location (`LocationSharing`) and the work day
/// mileage counter (`LiveDayManager`). Each starts and stops its own use; GPS and the background session
/// only end when neither needs them, so ending the day never stops per delivery tracking and vice versa.
///
/// Uses `CLLocationUpdate.liveUpdates` plus a `CLBackgroundActivitySession`, so updates keep coming with
/// the phone locked or another app open while the app only has **When In Use** permission.
/// Always permission is never requested.
final class SharedLocationManager {
    enum Client: Hashable {
        /// Sending `POST /location` (tracked deliveries or a running work day).
        case liveTracking
        /// Counting GPS miles for the open work day segment.
        case liveDay
    }

    static let shared = SharedLocationManager()

    /// The `liveUpdates` configuration. `.default` uses less power than `.automotiveNavigation`
    /// (which this was until December 2026). Change it back here if miles or the live map suffer.
    static let liveConfiguration: CLLocationUpdate.LiveConfiguration = .default

    /// Only used for asking permission and reading its status; locations come from `liveUpdates`.
    private let manager = CLLocationManager()
    private var handlers: [Client: (CLLocation) -> Void] = [:]
    private var backgroundSession: CLBackgroundActivitySession?
    private var updatesTask: Task<Void, Never>?

    /// The newest fix. While the phone sits still, `liveUpdates` stops sending new ones.
    private(set) var lastLocation: CLLocation?

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }

    /// True when location is turned off for this app.
    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    /// Starts (or keeps) GPS running for `client`.
    func start(_ client: Client, onLocation: @escaping (CLLocation) -> Void) {
        #if targetEnvironment(macCatalyst)
        // No GPS on the Mac app.
        return
        #else
        handlers[client] = onLocation

        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        if backgroundSession == nil {
            backgroundSession = CLBackgroundActivitySession()
        }
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            // Runs until `stop` cancels it. If the stream ever ends on its own (an error), start a new one
            // after a short pause instead of leaving GPS off for the rest of the day.
            while !Task.isCancelled {
                do {
                    for try await update in CLLocationUpdate.liveUpdates(Self.liveConfiguration) {
                        guard let self, !Task.isCancelled else { return }
                        self.receive(update)
                    }
                } catch {
                    #if DEBUG
                    print("Location updates failed: \(error)")
                    #endif
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        #endif
    }

    /// Stops GPS for `client`. GPS and the background session really stop only when no one else is using them.
    func stop(_ client: Client) {
        handlers[client] = nil
        guard handlers.isEmpty else { return }
        updatesTask?.cancel()
        updatesTask = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
    }

    func isRunning(for client: Client) -> Bool {
        handlers[client] != nil
    }

    private func receive(_ update: CLLocationUpdate) {
        guard let location = update.location else { return }
        lastLocation = location
        for handler in Array(handlers.values) {
            handler(location)
        }
    }
}
#endif
