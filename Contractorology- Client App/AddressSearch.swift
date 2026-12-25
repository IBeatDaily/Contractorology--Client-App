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
    /// Called when the field loses focus with text but no pin (typed by hand), and no suggestion is being
    /// picked, so the form can look the pin up.
    var onEndEditing: (() -> Void)? = nil
    /// Bump to close the suggestions and end editing (the form does this when a client is picked).
    var closeSuggestions = 0

    @State private var completer = AddressCompleter()
    @State private var resolving = false
    @FocusState private var focused: Bool
    /// The text as last typed in this field, to tell typing from the form filling the field in.
    @State private var typedText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField(title, text: Binding(
                    get: { value.text },
                    set: { typedText = $0; value.text = $0 }
                ), axis: .vertical)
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
            guard focused else { return }
            if newText != typedText && !resolving {
                // Filled in by the form (picking a client, a job site): close the suggestions.
                completer.clear()
                focused = false
            } else if value.pickedText == nil {
                completer.update(query: newText)
            }
        }
        .onChange(of: closeSuggestions) {
            completer.clear()
            focused = false
        }
        .onChange(of: focused) { _, isFocused in
            guard !isFocused else { return }
            completer.clear()
            // Typed by hand and left without a pin. A suggestion tapped meanwhile still wins: its pin
            // arrives with its own text, and the form drops a lookup result once the address has a pin.
            if !resolving, !value.hasCoordinate, !value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onEndEditing?()
            }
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

/// Finds the pin for an address that has text but no pin: one the app filled in (a company or client
/// address, a remembered pickup, a copied delivery, a job site saved without a pin) or one typed by hand.
/// So miles and the estimate work without picking it from the suggestions.
enum AddressLookup {
    /// How long to wait for MapKit before leaving the address without a pin.
    nonisolated static let timeout: Duration = .seconds(8)

    /// The address with its pin, keeping `text` exactly as it was. Nil unless MapKit finds a street address
    /// in the Portland area that matches the text (see `bestMatch`), or after `timeout`.
    static func pinned(_ text: String, timeout: Duration = timeout) async -> AddressValue? {
        guard let wanted = Wanted(text) else { return nil }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = await RouteMiles.firstResult(within: timeout) { () -> [MKMapItem]? in
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.region = AddressCompleter.portlandRegion
            request.resultTypes = .address
            return try? await MKLocalSearch(request: request).start().mapItems
        } ?? []
        let candidates = items.map { item in
            Candidate(number: item.placemark.subThoroughfare, street: item.placemark.thoroughfare,
                      zip: item.placemark.postalCode, city: item.placemark.locality)
        }
        guard let index = bestMatch(for: wanted, in: candidates) else { return nil }
        let item = items[index]
        let coordinate = item.placemark.coordinate
        // pickedText is the text as filled in, so editing it by hand still clears the pin.
        return AddressValue(text: text, latitude: coordinate.latitude, longitude: coordinate.longitude,
                            pickedText: text, mapItem: item)
    }

    // MARK: Matching

    /// What the text asks for: the house number, then everything after it (street, city, state, ZIP),
    /// normalized.
    nonisolated struct Wanted {
        let number: String
        /// Words after the house number, normalized ("sw 257th ave troutdale or 97060").
        let rest: [String]
        /// How many of `rest` are in the same comma separated part as the house number (the whole of
        /// `rest` when the text has no commas).
        let streetPartCount: Int
        /// The 5 digit ZIP, when the text has one.
        let zip: String?

        /// Nil when the text has no house number (a business name or a typed place).
        init?(_ text: String) {
            // The house number starts the first comma separated part that begins with a digit
            // ("Acme Supply, 2103 SW 257th Ave, ...").
            let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let start = parts.firstIndex(where: { $0.first?.isNumber == true }) else { return nil }
            let words = AddressLookup.words(parts[start...].joined(separator: " "))
            guard let first = words.first else { return nil }
            number = first
            rest = Array(words.dropFirst())
            streetPartCount = max(0, AddressLookup.words(parts[start]).count - 1)
            zip = rest.last(where: { $0.count >= 5 && $0.prefix(5).allSatisfy(\.isNumber) && ($0.count == 5 || $0.dropFirst(5).first == "-") })
                .map { String($0.prefix(5)) }
        }
    }

    /// One MapKit result's address parts.
    nonisolated struct Candidate {
        var number: String?
        var street: String?
        var zip: String?
        var city: String?
    }

    /// The result to use: the one whose house number, direction, street name and street type match the
    /// text, and whose ZIP matches (or, when the text has no ZIP, whose city is in the text). If none
    /// matches that exactly, and exactly one result has the same house number, street name and ZIP, that one
    /// (MapKit sometimes files an address under another direction or street type, like "NE 257th Dr" for
    /// "SW 257th Ave"). Otherwise nil.
    nonisolated static func bestMatch(for wanted: Wanted, in candidates: [Candidate]) -> Int? {
        let number = wanted.number
        let exact = candidates.indices.first { i in
            let c = candidates[i]
            guard c.number.map(normalizedNumber) == normalizedNumber(number),
                  let street = c.street.map(words), !street.isEmpty,
                  wanted.rest.starts(with: street) else { return false }
            // "257th" in MapKit must not match "257th Ave" in the text, or "Main St" match "Main St N". Only
            // within the street's own comma part, so a city like "West Linn" after a comma is fine.
            if street.count < wanted.streetPartCount, let next = wanted.rest.dropFirst(street.count).first,
               streetTypes.contains(next) || directions.contains(next) {
                return false
            }
            let after = Array(wanted.rest.dropFirst(street.count))
            if let zip = wanted.zip {
                return c.zip.map { String($0.prefix(5)) } == zip
            }
            // No ZIP in the text: its city has to be there instead.
            guard let city = c.city.map(words), !city.isEmpty else { return false }
            return contains(after, city)
        }
        if let exact { return exact }

        guard let zip = wanted.zip else { return nil }
        let textName = Array(wanted.rest.drop(while: { directions.contains($0) }))
        let loose = candidates.indices.filter { i in
            let c = candidates[i]
            guard c.number.map(normalizedNumber) == normalizedNumber(number),
                  c.zip.map({ String($0.prefix(5)) }) == zip,
                  let street = c.street.map(words) else { return false }
            let name = streetName(street)
            return !name.isEmpty && textName.starts(with: name)
        }
        return loose.count == 1 ? loose[0] : nil
    }

    /// A street without its direction and type: "nw st helens rd" gives "st helens".
    nonisolated private static func streetName(_ street: [String]) -> [String] {
        var name = street
        while let first = name.first, directions.contains(first) { name.removeFirst() }
        while let last = name.last, directions.contains(last) || streetTypes.contains(last) { name.removeLast() }
        return name
    }

    nonisolated private static func contains(_ words: [String], _ part: [String]) -> Bool {
        guard !part.isEmpty, words.count >= part.count else { return false }
        return (0...(words.count - part.count)).contains { Array(words[$0..<($0 + part.count)]) == part }
    }

    /// Lowercase words with punctuation removed and common spellings made the same:
    /// "N.W. Saint Helens Road" gives ["nw", "st", "helens", "rd"].
    nonisolated static func words(_ text: String) -> [String] {
        let cleaned = text.lowercased()
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : " " }
        return String(cleaned).split(separator: " ").map { abbreviations[String($0)] ?? String($0) }
    }

    nonisolated private static func normalizedNumber(_ number: String) -> String {
        number.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    nonisolated private static let abbreviations: [String: String] = [
        "north": "n", "south": "s", "east": "e", "west": "w",
        "northeast": "ne", "northwest": "nw", "southeast": "se", "southwest": "sw",
        "avenue": "ave", "av": "ave", "street": "st", "str": "st", "drive": "dr", "road": "rd",
        "boulevard": "blvd", "lane": "ln", "court": "ct", "place": "pl", "parkway": "pkwy", "highway": "hwy",
        "terrace": "ter", "circle": "cir", "trail": "trl", "square": "sq", "freeway": "fwy",
        "expressway": "expy", "crossing": "xing", "alley": "aly", "plaza": "plz", "point": "pt",
        "saint": "st", "mount": "mt", "fort": "ft",
    ]
    nonisolated private static let directions: Set<String> = ["n", "s", "e", "w", "ne", "nw", "se", "sw"]
    nonisolated private static let streetTypes: Set<String> = [
        "ave", "st", "dr", "rd", "blvd", "ln", "ct", "pl", "pkwy", "hwy", "ter", "cir", "trl", "sq", "way",
        "loop", "fwy", "expy", "xing", "aly", "plz", "pt",
    ]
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
