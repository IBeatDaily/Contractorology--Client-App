#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Core/LocationProvider.swift).

import CoreLocation

/// One-shot location for stamping status updates, photos, and signatures.
///
/// Uses When In Use permission only, and never blocks the caller for long: if a fix doesn't arrive
/// within the timeout (or permission is denied) it returns a recent cached fix or nil.
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    static let shared = LocationProvider()

    private let manager = CLLocationManager()
    /// Callers waiting for a fix, keyed so each caller's own timeout only resumes that caller.
    private var waiters: [UUID: CheckedContinuation<CLLocation?, Never>] = [:]

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    /// Returns the phone's current location, or nil after `timeout` if none is available.
    func currentLocation(timeout: Duration = .seconds(5)) async -> CLLocation? {
        #if targetEnvironment(macCatalyst)
        // No GPS on the Mac app.
        return nil
        #else
        // A fix from the last minute is good enough and instant.
        if let recent = manager.location, abs(recent.timestamp.timeIntervalSinceNow) < 60 {
            return recent
        }
        switch manager.authorizationStatus {
        case .denied, .restricted:
            return nil
        default:
            break
        }

        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            if manager.authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            } else {
                manager.requestLocation()
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resume(id, with: self?.fallbackLocation)
            }
        }
        #endif
    }

    /// A cached fix from the last 10 minutes, used when a fresh one is slow.
    private var fallbackLocation: CLLocation? {
        guard let location = manager.location, abs(location.timestamp.timeIntervalSinceNow) < 600 else { return nil }
        return location
    }

    private func resume(_ id: UUID, with location: CLLocation?) {
        waiters.removeValue(forKey: id)?.resume(returning: location)
    }

    private func resumeAll(with location: CLLocation?) {
        let pending = waiters
        waiters = [:]
        pending.values.forEach { $0.resume(returning: location) }
    }

    // MARK: - CLLocationManagerDelegate (delivered on the main thread, where the manager was created)

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        MainActor.assumeIsolated {
            resumeAll(with: location)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            resumeAll(with: fallbackLocation)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            guard !waiters.isEmpty else { return }
            switch self.manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                self.manager.requestLocation()
            case .denied, .restricted:
                resumeAll(with: nil)
            default:
                break
            }
        }
    }
}
#endif
