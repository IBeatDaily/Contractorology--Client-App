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

/// Address suggestions from MapKit, biased to the Portland area.
@Observable
final class AddressCompleter: NSObject {
    private(set) var results: [MKLocalSearchCompletion] = []

    @ObservationIgnored private let completer = MKLocalSearchCompleter()

    static let portlandRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 45.5152, longitude: -122.6784),
        span: MKCoordinateSpan(latitudeDelta: 1.2, longitudeDelta: 1.2)
    )

    override init() {
        super.init()
        completer.delegate = self
        completer.region = Self.portlandRegion
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 3 {
            completer.cancel()
            results = []
        } else {
            completer.queryFragment = trimmed
        }
    }

    func clear() {
        completer.cancel()
        results = []
    }

    /// Looks up the coordinate for a suggestion.
    func resolve(_ completion: MKLocalSearchCompletion) async throws -> AddressValue {
        let request = MKLocalSearch.Request(completion: completion)
        request.region = Self.portlandRegion
        let response = try await MKLocalSearch(request: request).start()
        guard let item = response.mapItems.first else {
            throw APIError.network("Couldn't find that address. Try another suggestion or type it in.")
        }
        let text = Self.displayText(for: completion)
        let coordinate = item.placemark.coordinate
        return AddressValue(text: text, latitude: coordinate.latitude, longitude: coordinate.longitude,
                            pickedText: text, mapItem: item)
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
    /// One way driving miles between two addresses, rounded to 0.1.
    static func drivingMiles(from: AddressValue, to: AddressValue) async -> Double? {
        guard let source = from.routeItem, let destination = to.routeItem else { return nil }
        let request = MKDirections.Request()
        request.source = source
        request.destination = destination
        request.transportType = .automobile
        guard let response = try? await MKDirections(request: request).calculate(),
              let route = response.routes.first else { return nil }
        return (route.distance / 1609.344 * 10).rounded() / 10
    }
}
