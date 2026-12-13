import SwiftUI
import MapKit

/// Customer-only Live map: Brandon's truck during a work day shared with this company
/// (GET /company/live-driver). Asks every 20 seconds while the screen is showing and the app is in
/// the foreground. Never asks for the user's own location.
struct LiveMapView: View {
    @Environment(AppSession.self) private var session

    @State private var live: LiveDriver?
    /// When `live` arrived, so "Updated … ago" can count up between checks.
    @State private var fetchedAt = Date()
    @State private var loadError: String?
    @State private var isLoading = false
    @State private var position: MapCameraPosition = .region(Self.region(around: Self.portland))
    /// The last place the truck was seen, so the map stays put if the signal drops.
    @State private var lastCoordinate: CLLocationCoordinate2D?
    /// Where the truck is drawn; moves smoothly toward `lastCoordinate`.
    @State private var truckCoordinate: CLLocationCoordinate2D?
    @State private var glideTask: Task<Void, Never>?

    private static let pollInterval: Duration = .seconds(20)
    private static let portland = CLLocationCoordinate2D(latitude: 45.5152, longitude: -122.6784)

    var body: some View {
        content
            .background(Brand.background)
            .navigationTitle("Live map")
            .brandNavigationBar()
            .livePolling(every: Self.pollInterval) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let live {
            if live.isActive {
                activeView(live)
            } else {
                EmptyStateView(title: "Not on the road",
                               systemImage: "truck.box",
                               message: "Brandon isn't on the road for you right now.")
            }
        } else if let loadError {
            ErrorStateView(message: loadError) {
                self.loadError = nil
                Task { await load() }
            }
        } else {
            LoadingStateView()
        }
    }

    // MARK: Active day

    private func activeView(_ live: LiveDriver) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Map(position: $position) {
                    if Self.coordinate(of: live) != nil, let truckCoordinate {
                        Marker(live.driverName ?? "Brandon", systemImage: "truck.box.fill", coordinate: truckCoordinate)
                            .tint(Brand.truckLime)
                    }
                }

                // The user moved the map themselves: stop following and offer a way back.
                if position.positionedByUser, lastCoordinate != nil {
                    Button {
                        recenter(animated: true)
                    } label: {
                        Label("Recenter", systemImage: "location.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .foregroundStyle(Brand.ink)
                    .padding(12)
                }
            }

            statusPanel(live)
        }
    }

    private func statusPanel(_ live: LiveDriver) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Self.statusColor(live.statusKind))
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text(Self.statusText(live.statusKind))
                    .font(.headline)
                    .foregroundStyle(Brand.ink)
            }
            // Re-renders every second so the age counts up between checks.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let text = updatedText(live, now: context.date) {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            if let loadError {
                Text(loadError)
                    .font(.footnote)
                    .foregroundStyle(Brand.danger)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Brand.card)
        .accessibilityElement(children: .combine)
    }

    // MARK: Loading

    private func load() async {
        // "Try again" and the 20 second loop can overlap; one request at a time keeps answers in order.
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await session.api.liveDriver()
            live = result
            fetchedAt = Date()
            loadError = nil
            if !result.isActive {
                // Day over: forget where the truck was and go back to following for the next day.
                glideTask?.cancel()
                lastCoordinate = nil
                truckCoordinate = nil
                position = .region(Self.region(around: Self.portland))
            } else if let newCoordinate = Self.coordinate(of: result) {
                lastCoordinate = newCoordinate
                // Glide the marker from where it's drawn now to the new point. While following,
                // the camera moves with it in the same steps, unless the user takes over mid-glide.
                glideTask?.cancel()
                glideTask = Task {
                    await TruckGlide.run(from: truckCoordinate, to: newCoordinate) { point in
                        truckCoordinate = point
                        if !position.positionedByUser {
                            position = .region(Self.region(around: point))
                        }
                    }
                }
            }
        } catch {
            if let message = userMessage(for: error) { loadError = message }
        }
    }

    private func recenter(animated: Bool) {
        guard let lastCoordinate else { return }
        let target = MapCameraPosition.region(Self.region(around: lastCoordinate))
        if animated {
            withAnimation { position = target }
        } else {
            position = target
        }
    }

    // MARK: Helpers

    private static func coordinate(of live: LiveDriver) -> CLLocationCoordinate2D? {
        guard let lat = live.lat, let lng = live.lng else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    private static func region(around center: CLLocationCoordinate2D) -> MKCoordinateRegion {
        MKCoordinateRegion(center: center, latitudinalMeters: 3000, longitudinalMeters: 3000)
    }

    private static func statusText(_ status: LiveDriver.Status) -> String {
        switch status {
        case .onTheRoad: "On the road"
        case .stopped: "Stopped"
        case .noSignal: "No signal right now"
        }
    }

    private static func statusColor(_ status: LiveDriver.Status) -> Color {
        switch status {
        case .onTheRoad: Brand.truckLime
        case .stopped: Brand.steel
        case .noSignal: .gray
        }
    }

    /// "Updated 20 seconds ago": the location's age from the server plus the time since we asked.
    private func updatedText(_ live: LiveDriver, now: Date) -> String? {
        let age: Double
        if let serverAge = live.ageSeconds {
            age = serverAge + now.timeIntervalSince(fetchedAt)
        } else if let recorded = Fmt.parseISO(live.recordedAt) {
            age = now.timeIntervalSince(recorded)
        } else {
            return nil
        }
        return Fmt.updatedAgo(age)
    }
}

// MARK: - Truck glide

/// Moves the truck marker smoothly from one location to the next (about 30 steps a second over
/// 1.5 seconds) so it glides instead of jumping when a new location arrives.
enum TruckGlide {
    private static let duration = 1.5
    private static let framesPerSecond = 30.0
    /// Farther than this (signal came back after a long drive, for example) just jumps.
    private static let maxGlideMeters = 5_000.0

    /// Calls `step` with each in-between point, ending exactly on `end`. Stops early if the task is
    /// cancelled (a newer location arrived), so the next glide starts from where the marker is.
    @MainActor
    static func run(from start: CLLocationCoordinate2D?, to end: CLLocationCoordinate2D,
                    step: (CLLocationCoordinate2D) -> Void) async {
        guard let start else { step(end); return }
        let meters = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
        // Barely moved, or too far to glide sensibly: place it directly.
        guard meters > 1, meters < maxGlideMeters else { step(end); return }

        let frames = Int(duration * framesPerSecond)
        for frame in 1...frames {
            if Task.isCancelled { return }
            let t = Double(frame) / Double(frames)
            // Ease in and out so the start and stop don't look abrupt.
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            step(CLLocationCoordinate2D(
                latitude: start.latitude + (end.latitude - start.latitude) * eased,
                longitude: start.longitude + (end.longitude - start.longitude) * eased
            ))
            if frame < frames {
                try? await Task.sleep(for: .seconds(1 / framesPerSecond))
            }
        }
    }
}

// MARK: - Shared live polling

extension Fmt {
    /// "Updated 20 seconds ago", "Updated 3 minutes ago", "Updated 1 hour ago".
    static func updatedAgo(_ age: Double) -> String {
        let seconds = max(0, Int(age))
        if seconds < 60 {
            return "Updated \(seconds) \(seconds == 1 ? "second" : "seconds") ago"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "Updated \(minutes) \(minutes == 1 ? "minute" : "minutes") ago"
        }
        let hours = minutes / 60
        return "Updated \(hours) \(hours == 1 ? "hour" : "hours") ago"
    }
}

extension View {
    /// Runs `action` right away, then on a steady beat, but only while this view is on screen and
    /// the app is in the foreground. Going to the background (or leaving the screen) stops it;
    /// coming back runs it again at once so the map is never stale on return. Changing `id`
    /// restarts it.
    func livePolling<ID: Equatable>(every interval: Duration, id: ID, _ action: @escaping @MainActor () async -> Void) -> some View {
        modifier(LivePollingModifier(interval: interval, id: id, action: action))
    }

    func livePolling(every interval: Duration, _ action: @escaping @MainActor () async -> Void) -> some View {
        livePolling(every: interval, id: 0, action)
    }
}

private struct LivePollingModifier<ID: Equatable>: ViewModifier {
    let interval: Duration
    let id: ID
    let action: @MainActor () async -> Void

    @Environment(\.scenePhase) private var scenePhase

    private struct Key: Equatable {
        let id: ID
        let active: Bool
    }

    func body(content: Content) -> some View {
        content.task(id: Key(id: id, active: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            let clock = ContinuousClock()
            while !Task.isCancelled {
                // Measure the beat from the start of each request, so a slow answer doesn't push
                // every later check back.
                let next = clock.now + interval
                await action()
                try? await Task.sleep(until: next, clock: clock)
            }
        }
    }
}
