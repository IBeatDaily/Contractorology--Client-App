import SwiftUI
import UIKit
import MapKit

// MARK: - Authenticated images

/// Loads photo and signature images that need the Authorization header, with an in-memory cache.
final class ImageLoader {
    static let shared = ImageLoader()

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage, Error>] = [:]

    init() {
        cache.countLimit = 150
        // About 150 MB of decoded pixels; each image costs its bitmap size (see `cost(of:)`).
        cache.totalCostLimit = 150 * 1024 * 1024
    }

    /// Bytes the decoded image takes in memory (4 bytes per pixel).
    private static func cost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage { return cgImage.bytesPerRow * cgImage.height }
        return Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }

    /// Drops every cached image (on sign out).
    func clear() {
        cache.removeAllObjects()
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
    }

    func cached(_ path: String) -> UIImage? {
        cache.object(forKey: path as NSString)
    }

    #if ADMIN
    /// Forgets one image (a photo that was just deleted).
    func remove(path: String?) {
        guard let path else { return }
        cache.removeObject(forKey: path as NSString)
    }
    #endif

    func image(for path: String) async throws -> UIImage {
        if let image = cached(path) { return image }
        if let task = inFlight[path] { return try await task.value }
        let task = Task<UIImage, Error> {
            let (data, _) = try await APIClient.shared.data("GET", path)
            guard let image = UIImage(data: data) else {
                throw APIError.decoding("This image couldn't be opened.")
            }
            return image
        }
        inFlight[path] = task
        defer { inFlight[path] = nil }
        let image = try await task.value
        cache.setObject(image, forKey: path as NSString, cost: Self.cost(of: image))
        return image
    }
}

/// An image from the server, loaded with the auth header.
struct AuthImage: View {
    let path: String
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image = image ?? ImageLoader.shared.cached(path) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if failed {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title2)
                    Button("Try again") { Task { await load() } }
                        .font(.caption)
                }
                .foregroundStyle(Brand.steel)
            } else {
                ProgressView()
            }
        }
        .task(id: path) { await load() }
    }

    private func load() async {
        failed = false
        do {
            image = try await ImageLoader.shared.image(for: path)
        } catch {
            if userMessage(for: error) != nil { failed = true }
        }
    }
}

// MARK: - Full screen photo viewer

struct PhotoViewer: View {
    let photos: [DeliveryPhoto]
    @State var selection: String

    @Environment(\.dismiss) private var dismiss
    @State private var share: ShareItem?

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(photos) { photo in
                    ZoomablePhoto(path: photo.url ?? "")
                        .tag(photo.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: photos.count > 1 ? .always : .never))
            .background(Color.black.ignoresSafeArea())
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if let path = current?.url, let image = ImageLoader.shared.cached(path) {
                            share = ShareItem(image)
                        }
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .shareSheet($share)
        }
    }

    private var current: DeliveryPhoto? { photos.first { $0.id == selection } }

    private var title: String {
        guard let current else { return "Photo" }
        let kind: String = switch current.kind {
        case "pickup": "Pickup"
        case "delivery": "Drop off"
        default: "Photo"
        }
        if let time = Fmt.dateTime(current.takenAt ?? current.createdAt) { return "\(kind), \(time)" }
        return kind
    }
}

/// Pinch to zoom, drag to pan, double tap to reset.
struct ZoomablePhoto: View {
    let path: String

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        AuthImage(path: path, contentMode: .fit)
            .scaleEffect(scale)
            .offset(offset)
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        scale = min(max(lastScale * value.magnification, 1), 6)
                    }
                    .onEnded { _ in
                        lastScale = scale
                        if scale <= 1 { reset() }
                    }
                    .simultaneously(with: DragGesture()
                        .onChanged { value in
                            guard scale > 1 else { return }
                            offset = CGSize(width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height)
                        }
                        .onEnded { _ in lastOffset = offset }
                    )
            )
            .onTapGesture(count: 2) {
                withAnimation(.spring) {
                    if scale > 1 { reset() } else { scale = 2.5; lastScale = 2.5 }
                }
            }
            .accessibilityLabel("Delivery photo")
            .accessibilityAddTraits(.isImage)
    }

    private func reset() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }
}

// MARK: - Live tracking map

/// Pickup, drop off and Brandon's truck, refreshed every 20 seconds while on screen (the phone sends
/// at most every 20 seconds, and `LiveMapView` uses the same interval).
struct TrackingMapView: View {
    let deliveryId: String

    @Environment(AppSession.self) private var session
    @State private var info: TrackingInfo?
    /// When `info` arrived, so "Updated … ago" can count up between checks.
    @State private var fetchedAt = Date()
    /// Where the truck is drawn; moves smoothly toward each new location.
    @State private var truckCoordinate: CLLocationCoordinate2D?
    @State private var glideTask: Task<Void, Never>?
    @State private var loadError: String?
    @State private var position: MapCameraPosition = .automatic
    @State private var framed = false

    private func coordinate(_ point: TrackPoint?) -> CLLocationCoordinate2D? {
        guard let lat = point?.lat, let lng = point?.lng else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                Map(position: $position) {
                    if let pickup = coordinate(info?.pickup) {
                        Marker("Pickup", systemImage: "shippingbox", coordinate: pickup)
                            .tint(Brand.steel)
                    }
                    if let dropoff = coordinate(info?.dropoff) {
                        Marker("Drop off", systemImage: "flag.checkered", coordinate: dropoff)
                            .tint(Brand.navy)
                    }
                    if info?.driver != nil, let truckCoordinate {
                        Annotation("Brandon", coordinate: truckCoordinate) {
                            Image(systemName: "truck.box.fill")
                                .font(.title3)
                                .foregroundStyle(Brand.navy)
                                .padding(8)
                                .background(Circle().fill(Brand.lime))
                                .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                                .shadow(radius: 3)
                                .accessibilityLabel("Brandon's truck")
                        }
                    }
                }
                .frame(height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if info != nil, info?.driver == nil {
                    Text("Location will show once Brandon is on the way.")
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding(10)
                } else if info == nil, let loadError {
                    Text(loadError)
                        .font(.footnote)
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding(10)
                } else if info == nil {
                    ProgressView()
                        .padding(10)
                        .background(.regularMaterial, in: Circle())
                        .padding(10)
                }
            }

            if let driver = info?.driver {
                HStack {
                    Text(info?.phase == "to_pickup" ? "On the way to pickup" : "On the way to you")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let age = driver.ageSeconds {
                        // Counts up every second between checks.
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(Fmt.updatedAgo(age + context.date.timeIntervalSince(fetchedAt)))
                                .font(.caption)
                                .foregroundStyle(Brand.secondaryText)
                        }
                    }
                }
            }
        }
        // Only while on screen and the app is in the foreground; refreshes at once on return.
        .livePolling(every: .seconds(20), id: deliveryId) { await load() }
    }

    private func load() async {
        do {
            let result = try await session.api.tracking(id: deliveryId)
            info = result
            fetchedAt = Date()
            loadError = nil
            // Glide the truck from where it's drawn now to the new point instead of jumping.
            glideTask?.cancel()
            if let driver = result.driver {
                let target = CLLocationCoordinate2D(latitude: driver.lat, longitude: driver.lng)
                glideTask = Task {
                    await TruckGlide.run(from: truckCoordinate, to: target) { truckCoordinate = $0 }
                }
            } else {
                truckCoordinate = nil
            }
            if !framed {
                framed = true
                position = .automatic
            }
        } catch {
            if let message = userMessage(for: error) { loadError = message }
        }
    }
}
