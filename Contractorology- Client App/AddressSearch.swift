import SwiftUI
import MapKit

/// An address typed into the form. `coordinate` is only set when it was picked from a suggestion
/// (or came from the server), so a hand typed address never gets route miles.
struct AddressValue: Equatable {
    var text: String = ""
    var latitude: Double?
    var longitude: Double?
    /// The text as it was when picked, to notice later hand edits.
    var pickedText: String?
    var mapItem: MKMapItem?

    var hasCoordinate: Bool { latitude != nil && longitude != nil }

    var coordinateKey: String {
        guard let latitude, let longitude else { return "-" }
        return "\(latitude),\(longitude)"
    }

    static func == (lhs: AddressValue, rhs: AddressValue) -> Bool {
        lhs.text == rhs.text && lhs.latitude == rhs.latitude && lhs.longitude == rhs.longitude
    }

    /// Item for MKDirections, built from the coordinate when there's no search result.
    var routeItem: MKMapItem? {
        if let mapItem { return mapItem }
        guard let latitude, let longitude else { return nil }
        return MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)))
    }
}

/// Address and business suggestions from MapKit, biased to the Portland area.
/// Main actor isolated: MapKit calls the delegate on the main thread and `results` drives the UI.
@MainActor
@Observable
final class AddressCompleter: NSObject {
    private(set) var results: [MKLocalSearchCompletion] = []

    /// Made on first use, not in `init`: SwiftUI builds a throwaway `AddressCompleter` every time a form
    /// with an `AddressField` re-renders (`@State` evaluates its initial value each time), so `init` must be cheap.
    @ObservationIgnored private var searchCompleter: MKLocalSearchCompleter?

    private var completer: MKLocalSearchCompleter {
        if let searchCompleter { return searchCompleter }
        let made = MKLocalSearchCompleter()
        made.delegate = self
        made.region = Self.portlandRegion
        made.resultTypes = [.address, .pointOfInterest]
        searchCompleter = made
        return made
    }

    /// About 80 km across, centered on downtown Portland, OR.
    static let portlandRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 45.5152, longitude: -122.6784),
        latitudinalMeters: 80_000,
        longitudinalMeters: 80_000
    )

    func update(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 3 {
            clear()
        } else {
            completer.queryFragment = trimmed
        }
    }

    func clear() {
        searchCompleter?.cancel()
        if !results.isEmpty { results = [] }
    }

    /// Looks up the coordinate for a suggestion.
    func resolve(_ completion: MKLocalSearchCompletion) async throws -> AddressValue {
        let request = MKLocalSearch.Request(completion: completion)
        request.region = Self.portlandRegion
        let response = try await MKLocalSearch(request: request).start()
        guard let item = response.mapItems.first else {
            throw APIError.network("Couldn't find that address. Try another suggestion or type it in.")
        }
        let text = Self.displayText(for: item) ?? Self.displayText(for: completion)
        let coordinate = item.placemark.coordinate
        return AddressValue(text: text, latitude: coordinate.latitude, longitude: coordinate.longitude,
                            pickedText: text, mapItem: item)
    }

    /// "Name, street, city, state ZIP" for a business, or just "street, city, state ZIP" for a plain address.
    /// Returns nil when MapKit didn't give enough pieces to build an address.
    static func displayText(for item: MKMapItem) -> String? {
        let placemark = item.placemark
        let street = [placemark.subThoroughfare, placemark.thoroughfare]
            .compactMap { $0?.nilIfBlank }
            .joined(separator: " ")
        let stateZip = [placemark.administrativeArea, placemark.postalCode]
            .compactMap { $0?.nilIfBlank }
            .joined(separator: " ")
        let addressParts = [street, placemark.locality ?? "", stateZip].filter { !$0.isEmpty }
        guard !street.isEmpty || addressParts.count >= 2 else { return nil }
        let address = addressParts.joined(separator: ", ")

        // A plain address comes back with its street as the name; a business has its own name.
        if let name = item.name?.nilIfBlank,
           item.pointOfInterestCategory != nil || (name != street && !address.hasPrefix(name)) {
            return "\(name), \(address)"
        }
        return address
    }

    static func displayText(for completion: MKLocalSearchCompletion) -> String {
        completion.subtitle.isEmpty ? completion.title : "\(completion.title), \(completion.subtitle)"
    }
}

extension AddressCompleter: MKLocalSearchCompleterDelegate {
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        results = Array(completer.results.prefix(5))
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        results = []
    }
}

/// A text field with address suggestions underneath while it's being edited.
struct AddressField: View {
    let title: String
    @Binding var value: AddressValue

    @State private var completer = AddressCompleter()
    @State private var resolving = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField(title, text: $value.text, axis: .vertical)
                    .textContentType(.fullStreetAddress)
                    .focused($focused)
                if resolving {
                    ProgressView()
                } else if value.hasCoordinate {
                    Image(systemName: "mappin.circle.fill")
                        .foregroundStyle(Brand.limeText)
                        .accessibilityLabel("Address found on the map")
                }
            }
            if focused && !completer.results.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(completer.results.enumerated()), id: \.offset) { _, result in
                        Button {
                            Task { await pick(result) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if !result.subtitle.isEmpty {
                                    Text(result.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(Brand.secondaryText)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                .padding(.top, 6)
            }
        }
        .onChange(of: value.text) { _, newText in
            // A hand edit after picking a suggestion means we no longer know the coordinate.
            if let picked = value.pickedText, picked != newText {
                value.latitude = nil
                value.longitude = nil
                value.pickedText = nil
                value.mapItem = nil
            }
            if focused && value.pickedText == nil { completer.update(query: newText) }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { completer.clear() }
        }
    }

    private func pick(_ result: MKLocalSearchCompletion) async {
        resolving = true
        defer { resolving = false }
        completer.clear()
        do {
            value = try await completer.resolve(result)
        } catch {
            value.text = AddressCompleter.displayText(for: result)
        }
        focused = false
    }
}

enum RouteMiles {
    /// One way driving miles between two addresses, rounded to 0.1. Nil if there's no route, or none
    /// within `timeout` (on a slow connection), so the form never waits on it for long.
    static func drivingMiles(from: AddressValue, to: AddressValue, timeout: Duration = .seconds(8)) async -> Double? {
        guard let source = from.routeItem, let destination = to.routeItem else { return nil }
        let request = MKDirections.Request()
        request.source = source
        request.destination = destination
        request.transportType = .automobile
        let directions = MKDirections(request: request)
        let miles = await firstResult(within: timeout) { () -> Double? in
            guard let response = try? await directions.calculate(),
                  let route = response.routes.first else { return nil }
            return (route.distance / 1609.344 * 10).rounded() / 10
        }
        // Gave up (or no route): stop a request that may still be running.
        if miles == nil { directions.cancel() }
        return miles
    }

    /// The operation's result, or nil once `limit` has passed. Returns at the limit even if the operation
    /// ignores cancellation; its late result is dropped.
    static func firstResult<T>(within limit: Duration, _ operation: @escaping () async -> T?) async -> T? {
        let gate = FirstResultGate<T>()
        return await withCheckedContinuation { continuation in
            gate.continuation = continuation
            gate.work = Task { gate.finish(await operation()) }
            gate.timer = Task {
                try? await Task.sleep(for: limit)
                gate.finish(nil)
            }
        }
    }
}

/// Hands back whichever of the operation and the timer finishes first, exactly once.
private final class FirstResultGate<T> {
    var continuation: CheckedContinuation<T?, Never>?
    var work: Task<Void, Never>?
    var timer: Task<Void, Never>?

    func finish(_ value: T?) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        work?.cancel()
        continuation.resume(returning: value)
    }
}
