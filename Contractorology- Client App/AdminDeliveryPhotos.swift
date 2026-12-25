#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Photos): the multi shot camera, the photo library picker,
// the Pickup / Drop off choice, and the Photos section. New photos are saved on the phone and uploaded
// through the outbox, so they work with no signal.

import AVFoundation
import CoreLocation
import ImageIO
import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Camera service

/// Owns the AVCaptureSession. All session work runs on a private serial queue,
/// so this type is safe to call from the main actor.
nonisolated final class CameraService: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "co.contractorology.admin.camera")
    private let lock = NSLock()
    /// Completion handlers for in-flight captures, keyed by the settings' unique id.
    private var handlers: [Int64: @Sendable (Data?) -> Void] = [:]

    /// The back camera, once `configure()` succeeds.
    private(set) var device: AVCaptureDevice?

    var hasFlash: Bool { device?.hasFlash ?? false }

    /// Sets up the back camera and photo output. Returns false when there is no camera (Simulator).
    func configure() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.configureOnQueue())
            }
        }
    }

    private func configureOnQueue() -> Bool {
        if device != nil { return true }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: camera) else { return false }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        guard session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.addInput(input)
        session.addOutput(output)
        device = camera
        return true
    }

    func start() {
        queue.async {
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    /// Takes one photo. `completion` receives the photo file data (HEIC or JPEG) or nil on failure.
    func capture(rotationAngle: CGFloat, flash: Bool, completion: @escaping @Sendable (Data?) -> Void) {
        queue.async {
            if let connection = self.output.connection(with: .video),
               connection.isVideoRotationAngleSupported(rotationAngle) {
                connection.videoRotationAngle = rotationAngle
            }

            let settings = AVCapturePhotoSettings()
            if self.output.supportedFlashModes.contains(.auto) {
                settings.flashMode = flash ? .auto : .off
            }

            self.lock.lock()
            self.handlers[settings.uniqueID] = completion
            self.lock.unlock()

            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    // MARK: AVCapturePhotoCaptureDelegate

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        lock.lock()
        let handler = handlers.removeValue(forKey: photo.resolvedSettings.uniqueID)
        lock.unlock()
        handler?(error == nil ? photo.fileDataRepresentation() : nil)
    }
}

// MARK: - Image processing

/// A photo ready to upload: resized JPEG plus when it was taken (if known).
nonisolated struct ProcessedPhoto: Identifiable, Sendable {
    let id = UUID()
    let jpeg: Data
    let takenAt: Date?
}

/// Resizes photos to 2000 px on the long side and re-encodes as JPEG at quality 0.8. Runs off the main thread.
nonisolated enum ImageProcessing {
    static let maxPixelSize: CGFloat = 2000
    static let jpegQuality: CGFloat = 0.8

    /// Processes original image data (JPEG, HEIC, etc. from the camera or photo library).
    /// Orientation is baked in, so the uploaded JPEG is always upright.
    @concurrent
    static func process(_ data: Data) async -> ProcessedPhoto? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let jpeg = encodeJPEG(cgImage) else { return nil }

        return ProcessedPhoto(jpeg: jpeg, takenAt: captureDate(from: source))
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: jpegQuality]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Reads EXIF DateTimeOriginal ("2026:12:11 14:10:05", local time) when present.
    private static func captureDate(from source: CGImageSource) -> Date? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }
}

/// Small thumbnails of files saved on the phone, made off the main thread.
nonisolated enum LocalThumbnail {
    @concurrent
    static func load(_ url: URL, maxPixelSize: CGFloat = 300) async -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Camera screen

/// Camera state for the multi shot capture screen.
@Observable
final class CameraModel {
    enum Access { case checking, authorized, denied, unavailable }

    private(set) var access: Access = .checking
    private(set) var shots: [ProcessedPhoto] = []
    private(set) var lastThumbnail: UIImage?
    /// Photos taken but still being resized. Done waits for these.
    private(set) var processingCount = 0
    /// Brief white flash on the preview when the shutter fires.
    private(set) var shutterBlink = false
    var flashAuto = false
    /// "That photo didn't take" for a few seconds after a shot fails.
    private(set) var captureFailedMessage: String?
    private var captureFailedTask: Task<Void, Never>?

    private func showCaptureFailed() {
        captureFailedMessage = "That photo didn't take. Try again."
        captureFailedTask?.cancel()
        captureFailedTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            captureFailedMessage = nil
        }
    }

    let service = CameraService()
    /// Tracks how the phone is held so captured photos come out upright.
    var rotationCoordinator: AVCaptureDevice.RotationCoordinator?

    func setUp() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                access = .denied
                return
            }
        default:
            access = .denied
            return
        }

        guard await service.configure() else {
            access = .unavailable
            return
        }
        access = .authorized
        service.start()
    }

    func capture() {
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        processingCount += 1
        shutterBlink = true
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            shutterBlink = false
        }

        service.capture(rotationAngle: angle, flash: flashAuto) { [weak self] data in
            Task { @MainActor in
                await self?.finishCapture(data)
            }
        }
    }

    private func finishCapture(_ data: Data?) async {
        defer { processingCount -= 1 }
        guard let data, let processed = await ImageProcessing.process(data) else {
            showCaptureFailed()
            return
        }
        shots.append(processed)
        lastThumbnail = UIImage(data: processed.jpeg)?.preparingThumbnail(of: CGSize(width: 160, height: 160))
    }
}

/// Full screen camera that stays open so several photos can be taken in a row.
/// Done hands back all the shots; Cancel discards them (after confirming).
struct CameraCaptureView: View {
    let onDone: ([ProcessedPhoto]) -> Void
    let onCancel: () -> Void

    @State private var model = CameraModel()
    @State private var confirmDiscard = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch model.access {
            case .checking:
                ProgressView().tint(.white).controlSize(.large)
            case .authorized:
                CameraPreview(model: model)
                    .ignoresSafeArea()
                    .overlay {
                        Color.white.opacity(model.shutterBlink ? 0.5 : 0)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
            case .denied:
                CameraMessage(
                    title: "Camera access is off",
                    message: "Turn on Camera for this app in Settings to take delivery photos.",
                    showSettingsButton: true
                )
            case .unavailable:
                CameraMessage(
                    title: "No camera available",
                    message: "This device doesn't have a camera. Use Photo Library instead.",
                    showSettingsButton: false
                )
            }

            controls
        }
        .statusBarHidden()
        .task { await model.setUp() }
        .onDisappear { model.service.stop() }
        .confirmationDialog(
            "Discard \(model.shots.count) photo\(model.shots.count == 1 ? "" : "s")?",
            isPresented: $confirmDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard Photos", role: .destructive) { onCancel() }
            Button("Keep Taking Photos", role: .cancel) {}
        }
    }

    private var controls: some View {
        VStack {
            HStack {
                Button {
                    if model.shots.isEmpty { onCancel() } else { confirmDiscard = true }
                } label: {
                    Text("Cancel")
                        .font(.headline)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 48)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                Spacer()
                if model.access == .authorized, model.service.hasFlash {
                    Button {
                        model.flashAuto.toggle()
                    } label: {
                        Image(systemName: model.flashAuto ? "bolt.badge.automatic.fill" : "bolt.slash.fill")
                            .font(.title2)
                            .frame(width: 52, height: 52)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .accessibilityLabel(model.flashAuto ? "Flash auto" : "Flash off")
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal)

            Spacer()

            if let message = model.captureFailedMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Brand.danger, in: Capsule())
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("captureFailedMessage")
            }

            HStack(alignment: .center) {
                thumbnail
                    .frame(width: 80, alignment: .leading)
                Spacer()
                Button {
                    model.capture()
                } label: {
                    ZStack {
                        Circle().fill(.white).frame(width: 74, height: 74)
                        Circle().stroke(.white, lineWidth: 4).frame(width: 88, height: 88)
                    }
                }
                .disabled(model.access != .authorized)
                .accessibilityLabel("Take photo")
                .accessibilityIdentifier("shutterButton")
                Spacer()
                Button {
                    onDone(model.shots)
                } label: {
                    Group {
                        if model.processingCount > 0 {
                            ProgressView().tint(Brand.navy)
                        } else {
                            Text("Done")
                        }
                    }
                    .font(.headline.weight(.bold))
                    .foregroundStyle(Brand.navy)
                    .frame(width: 80, height: 52)
                    .background(Brand.lime, in: Capsule())
                }
                .disabled(model.shots.isEmpty || model.processingCount > 0)
                .opacity(model.shots.isEmpty ? 0.4 : 1)
                .accessibilityIdentifier("cameraDoneButton")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(.black.opacity(0.45))
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let image = model.lastThumbnail {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) {
                    Text("\(model.shots.count)")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(Brand.navy)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Brand.lime, in: Capsule())
                        .offset(x: 8, y: -8)
                }
                .accessibilityLabel("\(model.shots.count) photos taken")
        } else {
            Color.clear.frame(width: 60, height: 60)
        }
    }
}

/// Message shown instead of the preview when the camera can't be used.
private struct CameraMessage: View {
    let title: String
    let message: String
    let showSettingsButton: Bool

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 44))
            Text(title).font(.title2.weight(.bold))
            Text(message).multilineTextAlignment(.center)
            if showSettingsButton, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { openURL(url) }
                    .buttonStyle(LimeButtonStyle())
                    .frame(maxWidth: 260)
            }
        }
        .foregroundStyle(.white)
        .padding(32)
    }
}

/// Live camera preview, kept upright as the phone rotates.
private struct CameraPreview: UIViewRepresentable {
    let model: CameraModel

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        if let device = model.service.device {
            view.attach(session: model.service.session, device: device)
            model.rotationCoordinator = view.rotationCoordinator
        }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    private(set) var rotationCoordinator: AVCaptureDevice.RotationCoordinator?

    private var previewLayer: AVCaptureVideoPreviewLayer? {
        layer as? AVCaptureVideoPreviewLayer
    }

    func attach(session: AVCaptureSession, device: AVCaptureDevice) {
        guard let previewLayer else { return }
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill

        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        applyPreviewRotation()
    }

    /// Rotating the phone re-lays out the view, which re-applies the preview angle.
    override func layoutSubviews() {
        super.layoutSubviews()
        applyPreviewRotation()
    }

    private func applyPreviewRotation() {
        guard let coordinator = rotationCoordinator,
              let connection = previewLayer?.connection else { return }
        let angle = coordinator.videoRotationAngleForHorizonLevelPreview
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}

// MARK: - Add photos flow

/// Drives "Add photos": choose Camera or Photo Library, collect the photos, ask Pickup or Drop off,
/// then hand them to the outbox.
@Observable
final class PhotoCaptureCoordinator {
    var showSourceChoice = false
    var showCamera = false
    var showLibrary = false
    var libraryItems: [PhotosPickerItem] = []
    var showKindSheet = false
    var kind: PhotoKind = .pickup
    var errorMessage: String?

    /// Photos waiting for the Pickup / Drop off choice.
    private(set) var staged: [ProcessedPhoto] = []
    /// When the photos were taken or picked, for photos without a capture date of their own.
    private var stagedAt = Date.now
    private(set) var isProcessingLibrary = false

    /// Runs after the photos are safely queued (used to continue the "mark delivered" flow).
    private var afterQueued: (() -> Void)?
    /// Location lookup started while the kind is being picked, so it's usually ready by Upload.
    private var locationTask: Task<CLLocation?, Never>?
    /// The location once that lookup has finished (nil until then, or if there's none).
    private var stagedLocation: CLLocation?
    private var stagedLocationDone = false
    /// Shown in the Upload sheet when some photos couldn't be saved; they stay there to try again.
    private(set) var saveError: String?

    /// "Add Photos" button: ask Camera or Photo Library.
    func start(defaultKind: PhotoKind) {
        kind = defaultKind
        afterQueued = nil
        showSourceChoice = true
    }

    /// Opens the camera directly (from the "No drop off photos yet" reminder).
    func openCamera(defaultKind: PhotoKind, afterQueued: (() -> Void)? = nil) {
        kind = defaultKind
        self.afterQueued = afterQueued
        showCamera = true
    }

    /// Opens a picker after the source dialog has finished closing.
    func choose(camera: Bool) {
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            if camera { showCamera = true } else { showLibrary = true }
        }
    }

    func cameraFinished(_ photos: [ProcessedPhoto]) {
        showCamera = false
        stage(photos)
    }

    func cameraCancelled() {
        showCamera = false
        afterQueued = nil
    }

    /// Loads and resizes the photos picked from the library.
    func processLibrarySelection() async {
        let items = libraryItems
        guard !items.isEmpty else { return }
        libraryItems = []
        isProcessingLibrary = true

        var processed: [ProcessedPhoto] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let photo = await ImageProcessing.process(data) {
                processed.append(photo)
            }
        }
        isProcessingLibrary = false

        let failed = items.count - processed.count
        if failed > 0 {
            errorMessage = "\(failed) photo\(failed == 1 ? "" : "s") couldn't be opened and \(failed == 1 ? "was" : "were") skipped."
        }
        stage(processed)
    }

    private func stage(_ photos: [ProcessedPhoto]) {
        guard !photos.isEmpty else {
            afterQueued = nil
            return
        }
        staged = photos
        stagedAt = .now
        saveError = nil
        stagedLocation = nil
        stagedLocationDone = false
        let lookup = Task { await LocationProvider.shared.currentLocation() }
        locationTask = lookup
        Task {
            let location = await lookup.value
            // Only for this batch (a newer one starts its own lookup).
            guard locationTask == lookup else { return }
            stagedLocation = location
            stagedLocationDone = true
        }
        Task {
            // Let the camera or picker finish closing before showing the next sheet.
            try? await Task.sleep(for: .milliseconds(450))
            showKindSheet = true
        }
    }

    /// Saves the staged photos to the outbox with the chosen kind, one item (and one `client_id`) per photo.
    /// Each photo is written to disk right away, before anything waits; the location is added afterwards
    /// if it wasn't known yet. Photos that couldn't be saved stay in the sheet so Upload can try again.
    func confirmUpload(deliveryID: String, deliveryTitle: String?) {
        let photos = staged
        let fallbackTime = stagedAt
        let chosenKind = kind
        let location = stagedLocation

        var failed: [ProcessedPhoto] = []
        var lastError: Error?
        var queued: [UUID] = []
        for photo in photos {
            do {
                let id = try Outbox.shared.enqueuePhoto(
                    jpeg: photo.jpeg,
                    kind: chosenKind,
                    takenAt: photo.takenAt ?? fallbackTime,
                    lat: location?.coordinate.latitude,
                    lng: location?.coordinate.longitude,
                    deliveryID: deliveryID,
                    deliveryTitle: deliveryTitle
                )
                queued.append(id)
            } catch {
                failed.append(photo)
                lastError = error
            }
        }

        if !stagedLocationDone, !queued.isEmpty, let lookup = locationTask {
            // The location wasn't ready: add it to the photos that haven't started uploading yet.
            Task {
                guard let found = await lookup.value else { return }
                Outbox.shared.addLocation(found.coordinate.latitude, found.coordinate.longitude, toPhotos: queued)
            }
        }

        if failed.isEmpty {
            let continuation = afterQueued
            staged = []
            saveError = nil
            afterQueued = nil
            locationTask = nil
            showKindSheet = false
            continuation?()
        } else {
            // Keep only the ones that weren't saved, with the reason, in the open sheet.
            staged = failed
            let count = failed.count
            let saved = photos.count - count
            let reason = lastError?.localizedDescription ?? "Unknown error."
            saveError = (saved > 0 ? "\(saved) saved. " : "")
                + "\(count) photo\(count == 1 ? "" : "s") couldn't be saved on this device: \(reason) Tap Upload to try again."
        }
    }

    func discardStaged() {
        staged = []
        saveError = nil
        afterQueued = nil
        locationTask?.cancel()
        locationTask = nil
        showKindSheet = false
    }
}

/// Attaches the camera, photo picker, kind sheet, and related dialogs to a screen.
struct PhotoCaptureModifier: ViewModifier {
    @Bindable var coordinator: PhotoCaptureCoordinator
    let deliveryID: String
    let deliveryTitle: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Add photos", isPresented: $coordinator.showSourceChoice, titleVisibility: .visible) {
                Button("Camera") { coordinator.choose(camera: true) }
                Button("Photo Library") { coordinator.choose(camera: false) }
                Button("Cancel", role: .cancel) {}
            }
            .fullScreenCover(isPresented: $coordinator.showCamera) {
                CameraCaptureView(
                    onDone: { coordinator.cameraFinished($0) },
                    onCancel: { coordinator.cameraCancelled() }
                )
            }
            .photosPicker(
                isPresented: $coordinator.showLibrary,
                selection: $coordinator.libraryItems,
                maxSelectionCount: 20,
                matching: .images
            )
            .onChange(of: coordinator.libraryItems) { _, items in
                if !items.isEmpty {
                    Task { await coordinator.processLibrarySelection() }
                }
            }
            .sheet(isPresented: $coordinator.showKindSheet) {
                PhotoKindSheet(coordinator: coordinator) {
                    coordinator.confirmUpload(deliveryID: deliveryID, deliveryTitle: deliveryTitle)
                }
            }
            .overlay {
                if coordinator.isProcessingLibrary {
                    ProgressView("Preparing photos…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert(
                "Photos",
                isPresented: Binding(
                    get: { coordinator.errorMessage != nil },
                    set: { if !$0 { coordinator.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(coordinator.errorMessage ?? "")
            }
    }
}

/// Asks whether the new photos are Pickup or Drop off before uploading.
struct PhotoKindSheet: View {
    @Bindable var coordinator: PhotoCaptureCoordinator
    let onUpload: () -> Void

    @State private var confirmDiscard = false

    private var count: Int { coordinator.staged.count }
    private var photoWord: String { count == 1 ? "photo" : "photos" }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(coordinator.staged) { photo in
                            StagedThumbnail(photo: photo)
                        }
                    }
                    .padding(.horizontal)
                }
                .frame(height: 84)

                Text("What do these \(photoWord) show?")
                    .font(.headline)

                HStack(spacing: 12) {
                    kindButton(.pickup, systemImage: "shippingbox")
                    kindButton(.delivery, systemImage: "mappin.and.ellipse")
                }
                .padding(.horizontal)

                Spacer(minLength: 0)

                if let saveError = coordinator.saveError {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Brand.danger)
                        .padding(.horizontal)
                        .accessibilityIdentifier("photoSaveError")
                }

                Button {
                    onUpload()
                } label: {
                    Label("Upload \(count) \(photoWord)", systemImage: "icloud.and.arrow.up.fill")
                }
                .buttonStyle(LimeButtonStyle())
                .padding(.horizontal)
                .accessibilityIdentifier("uploadPhotosButton")
            }
            .padding(.vertical)
            .navigationTitle("Upload photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { confirmDiscard = true }
                }
            }
            .confirmationDialog("Discard \(count) \(photoWord)?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { coordinator.discardStaged() }
                Button("Keep", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
    }

    private func kindButton(_ kind: PhotoKind, systemImage: String) -> some View {
        let isSelected = coordinator.kind == kind
        return Button {
            coordinator.kind = kind
        } label: {
            VStack(spacing: 6) {
                Image(systemName: systemImage).font(.title2)
                Text(kind.label).font(.headline)
            }
            .foregroundStyle(isSelected ? Brand.navy : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 80)
            .background(
                isSelected ? Brand.lime : Color(.secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Brand.navy, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Small preview of a photo that hasn't been uploaded yet.
private struct StagedThumbnail: View {
    let photo: ProcessedPhoto
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(.secondarySystemBackground)
            }
        }
        .frame(width: 84, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task {
            image = UIImage(data: photo.jpeg)?.preparingThumbnail(of: CGSize(width: 200, height: 200))
        }
    }
}

// MARK: - Photos section

/// Contents of the Photos section on the delivery screen: Add Photos button, then thumbnails grouped by
/// Drop off, Pickup, Other. Photos still waiting in the outbox show in the grid from the phone's copy,
/// with a cloud icon (or a red ! if the server refused one).
struct PhotosSectionContent: View {
    let photos: [DeliveryPhoto]
    let pending: [OutboxItem]
    let onAdd: () -> Void
    let onOpen: (DeliveryPhoto) -> Void
    let onDelete: (DeliveryPhoto) -> Void

    @State private var selectedPending: OutboxItem?
    @State private var confirmDiscard: OutboxItem?

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 8)]

    var body: some View {
        #if targetEnvironment(macCatalyst)
        // Viewing only on the Mac: photos are taken with the iPhone app.
        pendingDialogs(
            Label("Photos are taken with the iPhone app.", systemImage: "iphone")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
        )
        #else
        pendingDialogs(
            Button(action: onAdd) {
                Label("Add Photos", systemImage: "camera.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.vertical, 4)
            .accessibilityIdentifier("addPhotosButton")
        )
        #endif

        if photos.isEmpty && pending.isEmpty {
            Text("No photos yet")
                .foregroundStyle(Brand.secondaryText)
        }

        ForEach(PhotoKind.allCases) { kind in
            let group = photos.filter { $0.photoKind == kind }
            let waiting = pending.filter { Self.kind(of: $0) == kind }
            if !group.isEmpty || !waiting.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(kind.label) (\(group.count + waiting.count))")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Brand.secondaryText)
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(group) { photo in
                            PhotoThumbnail(photo: photo)
                                .onTapGesture { onOpen(photo) }
                                .onLongPressGesture(minimumDuration: 0.5) { onDelete(photo) }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityLabel("\(kind.label) photo")
                                .accessibilityAction(named: "Delete") { onDelete(photo) }
                        }
                        ForEach(waiting) { item in
                            PendingPhotoThumbnail(item: item)
                                .onTapGesture { selectedPending = item }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityLabel(item.isBlocked
                                    ? "\(kind.label) photo, upload problem"
                                    : "\(kind.label) photo, waiting to upload")
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }

        if !pending.isEmpty {
            Label("Photos with a cloud are saved on this phone and upload when you have signal.",
                  systemImage: "icloud.and.arrow.up")
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
        }
        if !photos.isEmpty {
            Text("Tap a photo to view it. Press and hold to delete.")
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
        }
    }

    /// Tap a waiting photo: Upload now / Try again, or delete it (with a confirm).
    private func pendingDialogs<Content: View>(_ content: Content) -> some View {
        content
            .confirmationDialog(
                selectedPending.map { $0.lastError ?? "Waiting to upload" } ?? "",
                isPresented: Binding(get: { selectedPending != nil }, set: { if !$0 { selectedPending = nil } }),
                titleVisibility: .visible,
                presenting: selectedPending
            ) { item in
                Button(item.isBlocked ? "Try Again" : "Upload Now") {
                    if item.isBlocked { Outbox.shared.retry(item.id) } else { Outbox.shared.resume() }
                }
                Button("Delete Photo", role: .destructive) {
                    Task {
                        // Let this dialog close before asking to confirm.
                        try? await Task.sleep(for: .milliseconds(450))
                        confirmDiscard = item
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Delete this photo? It hasn't uploaded yet.",
                isPresented: Binding(get: { confirmDiscard != nil }, set: { if !$0 { confirmDiscard = nil } }),
                titleVisibility: .visible,
                presenting: confirmDiscard
            ) { item in
                Button("Delete Photo", role: .destructive) {
                    Outbox.shared.discard(item.id)
                }
                Button("Keep", role: .cancel) {}
            } message: { _ in
                Text("It will be removed from this phone and can't be recovered.")
            }
    }

    private static func kind(of item: OutboxItem) -> PhotoKind? {
        if case .photo(let photo) = item.action { return photo.kind }
        return nil
    }
}

/// A photo still in the outbox, shown from the JPEG saved on the phone.
private struct PendingPhotoThumbnail: View {
    let item: OutboxItem
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: item.isBlocked ? "exclamationmark.circle.fill" : "icloud.and.arrow.up.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(5)
                    .background(item.isBlocked ? Color.red : Color.black.opacity(0.6), in: Circle())
                    .padding(5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .task(id: item.id) {
                guard case .photo(let photo) = item.action else { return }
                image = await LocalThumbnail.load(Outbox.shared.fileURL(photo.fileName))
            }
    }
}

/// Square, cropped thumbnail loaded with the sign-in token.
private struct PhotoThumbnail: View {
    let photo: DeliveryPhoto

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let url = photo.url {
                    AuthImage(path: url)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}
#endif
