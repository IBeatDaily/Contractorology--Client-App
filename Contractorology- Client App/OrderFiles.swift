// Both apps. Order files (API.md "Order attachments"): pick tickets, POs, material lists and photos added
// from the camera, the photo library or Files, on New Delivery and on a delivery. Each file is its own
// upload with its own `client_id`, so a retry is never saved twice and a failed file can be retried alone.

import ImageIO
import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Preparing files

enum OrderFilePrep {
    /// The server takes 15 MB per file.
    static let maxBytes = 15 * 1024 * 1024

    /// A PDF as it is, or any image iOS can read as a JPEG about 2400 px on the long side.
    static func prepare(_ data: Data) throws -> (data: Data, type: UploadFileType) {
        if UploadFileType.detect(data) == .pdf {
            guard data.count <= maxBytes else { throw PrepError("This PDF is over 15 MB, so it can't be added.") }
            return (data, .pdf)
        }
        guard let jpeg = resizedJPEG(data) else {
            throw PrepError("This file isn't a photo or a PDF, so it can't be added.")
        }
        guard jpeg.count <= maxBytes else { throw PrepError("This photo is over 15 MB, so it can't be added.") }
        return (jpeg, .jpeg)
    }

    static func prepare(_ image: UIImage) throws -> (data: Data, type: UploadFileType) {
        guard let data = image.jpegData(compressionQuality: 0.9) else {
            throw PrepError("This photo couldn't be read.")
        }
        return try prepare(data)
    }

    private static func resizedJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
    }

    struct PrepError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

/// `POST /deliveries/{id}/attachments` → `{ "attachments": [...] }` (`"duplicate": true` for a retry).
nonisolated struct AttachmentsResponse: Decodable, Sendable {
    let attachments: [DeliveryAttachment]?
    let duplicate: Bool?
}

// MARK: - Upload queue

/// Files picked on the phone, waiting to upload, uploading, or failed (with Retry).
@Observable
final class OrderFileQueue {
    enum State: Equatable {
        case waiting
        case uploading
        case failed(String)
    }

    struct Item: Identifiable {
        /// Sent as `client_id`, the same on every retry.
        let id: UUID
        let data: Data
        let type: UploadFileType
        let name: String
        var kind: AttachmentKind
        var state: State = .waiting
    }

    private(set) var items: [Item] = []

    var isUploading: Bool { items.contains { $0.state == .uploading } }
    var failedCount: Int { items.count { if case .failed = $0.state { true } else { false } } }

    func add(_ new: [Item]) { items.append(contentsOf: new) }

    func remove(_ id: UUID) { items.removeAll { $0.id == id && $0.state != .uploading } }

    func setKind(_ kind: AttachmentKind, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].kind = kind
    }

    func clear() { items.removeAll() }

    /// Uploads every waiting or failed file, one at a time. Files that go through leave the queue; the
    /// rest stay with their error so each can be retried on its own. Returns true when all went through.
    @discardableResult
    func uploadAll(deliveryID: String) async -> Bool {
        for item in items where item.state != .uploading {
            await upload(item.id, deliveryID: deliveryID)
        }
        return items.isEmpty
    }

    /// Uploads one file (Retry).
    func upload(_ id: UUID, deliveryID: String) async {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].state != .uploading else { return }
        items[index].state = .uploading
        let item = items[index]
        var form = MultipartForm()
        form.addField("kind", item.kind.rawValue)
        form.addField("client_id", item.id.uuidString.lowercased())
        form.addFile("file", filename: item.name, mimeType: item.type.mimeType, data: item.data)
        do {
            let _: AttachmentsResponse = try await APIClient.shared.upload("/deliveries/\(deliveryID)/attachments", form: form)
            items.removeAll { $0.id == id }
        } catch {
            let message = userMessage(for: error) ?? "The file didn't upload."
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].state = .failed(message) }
        }
    }

    static func item(_ prepared: (data: Data, type: UploadFileType), kind: AttachmentKind, name: String?) -> Item {
        let id = UUID()
        let base = name.map { ($0 as NSString).deletingPathExtension }.flatMap { $0.isEmpty ? nil : $0 }
            ?? (prepared.type == .pdf ? "Document" : "Photo")
        return Item(id: id, data: prepared.data, type: prepared.type,
                    name: "\(base).\(prepared.type.fileExtension)", kind: kind)
    }
}

// MARK: - Camera

/// The system camera for one photo. Not available on the Mac.
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    let onCancel: () -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) } else { parent.onCancel() }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
    }
}

// MARK: - Add files

/// Pick the kind, then add from the camera, the photo library or Files. `onAdd` gets the prepared files.
struct AddFilesSheet: View {
    var title = "Add files"
    var actionTitle = "Add"
    let onAdd: ([OrderFileQueue.Item]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: AttachmentKind = .pickTicket
    @State private var picked: [OrderFileQueue.Item] = []
    @State private var libraryItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var isReading = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: $kind) {
                        ForEach(AttachmentKind.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    Text("Photos and PDFs, up to 15 MB each.")
                }

                Section {
                    if CameraPicker.isAvailable {
                        Button {
                            showCamera = true
                        } label: {
                            Label("Take a photo", systemImage: "camera.fill")
                        }
                    }
                    PhotosPicker(selection: $libraryItems, maxSelectionCount: 10, matching: .images) {
                        Label("Photo library", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        showFiles = true
                    } label: {
                        Label("Files", systemImage: "folder")
                    }
                    if isReading {
                        ProgressView("Reading…")
                    }
                }

                if !picked.isEmpty {
                    Section("To add") {
                        ForEach(picked) { item in
                            QueuedFileRow(item: item, onKind: { newKind in
                                if let index = picked.firstIndex(where: { $0.id == item.id }) {
                                    picked[index].kind = newKind
                                }
                            })
                        }
                        .onDelete { picked.remove(atOffsets: $0) }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) {
                        onAdd(picked)
                        dismiss()
                    }
                    .fontWeight(.bold)
                    .disabled(picked.isEmpty || isReading)
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker(onImage: { image in
                    showCamera = false
                    add({ try OrderFilePrep.prepare(image) }, name: nil)
                }, onCancel: { showCamera = false })
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image, .pdf],
                          allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                for url in urls {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    add({ try OrderFilePrep.prepare(try Data(contentsOf: url)) }, name: url.lastPathComponent)
                }
            }
            .onChange(of: libraryItems) { _, items in
                guard !items.isEmpty else { return }
                libraryItems = []
                isReading = true
                Task {
                    defer { isReading = false }
                    for item in items {
                        guard let data = try? await item.loadTransferable(type: Data.self) else {
                            errorMessage = "A photo couldn't be read."
                            continue
                        }
                        add({ try OrderFilePrep.prepare(data) }, name: nil)
                    }
                }
            }
            .errorAlert($errorMessage)
        }
    }

    private func add(_ prepare: () throws -> (data: Data, type: UploadFileType), name: String?) {
        do {
            picked.append(OrderFileQueue.item(try prepare(), kind: kind, name: name))
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

/// A file waiting to be added or uploaded: name, size, and its kind (tap to change).
struct QueuedFileRow: View {
    let item: OrderFileQueue.Item
    var onKind: ((AttachmentKind) -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.type == .pdf ? "doc.richtext" : "photo")
                .font(.title3)
                .foregroundStyle(Brand.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                Text(ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
            Spacer(minLength: 8)
            if let onKind {
                Menu {
                    ForEach(AttachmentKind.allCases) { kind in
                        Button(kind.label) { onKind(kind) }
                    }
                } label: {
                    Text(item.kind.label)
                        .font(.subheadline.weight(.semibold))
                }
            } else {
                Text(item.kind.label)
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
    }
}

// MARK: - On a delivery

/// The delivery's order files: open full screen, delete (when allowed), add more, and files still
/// uploading or failed (with Retry). Put it directly in a `List`.
struct OrderFilesSection: View {
    let deliveryID: String
    let attachments: [DeliveryAttachment]
    let canAdd: Bool
    let canDelete: Bool
    let queue: OrderFileQueue
    /// Reloads the delivery after a change.
    let onChanged: () async -> Void

    @State private var showAdd = false
    @State private var viewing: DeliveryAttachment?
    @State private var toDelete: DeliveryAttachment?
    @State private var errorMessage: String?

    var body: some View {
        Section("Order files") {
            if attachments.isEmpty && queue.items.isEmpty {
                Text("No files yet")
                    .foregroundStyle(Brand.secondaryText)
            }
            ForEach(attachments) { attachment in
                HStack(spacing: 12) {
                    Button {
                        viewing = attachment
                    } label: {
                        AttachmentRow(attachment: attachment)
                    }
                    .buttonStyle(.plain)
                    if canDelete {
                        Button(role: .destructive) {
                            toDelete = attachment
                        } label: {
                            Image(systemName: "trash")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(attachment.filename ?? "file")")
                    }
                }
            }
            ForEach(queue.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    QueuedFileRow(item: item)
                    switch item.state {
                    case .waiting:
                        Text("Waiting to upload").font(.caption).foregroundStyle(Brand.secondaryText)
                    case .uploading:
                        ProgressView("Uploading…").font(.caption)
                    case .failed(let message):
                        Text(message).font(.caption).foregroundStyle(Brand.danger)
                        HStack {
                            Button("Retry") {
                                Task {
                                    await queue.upload(item.id, deliveryID: deliveryID)
                                    await onChanged()
                                }
                            }
                            .buttonStyle(.bordered)
                            Button("Remove", role: .destructive) { queue.remove(item.id) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            if canAdd {
                Button {
                    showAdd = true
                } label: {
                    Label("Add files", systemImage: "paperclip")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Brand.tint)
                .accessibilityIdentifier("addOrderFilesButton")
            }
        }
        .brandRow()
        .sheet(isPresented: $showAdd) {
            AddFilesSheet(actionTitle: "Upload") { items in
                queue.add(items)
                Task {
                    await queue.uploadAll(deliveryID: deliveryID)
                    await onChanged()
                }
            }
        }
        .fullScreenCover(item: $viewing) { attachment in
            AttachmentViewer(attachment: attachment)
        }
        .confirmationDialog(
            "Delete \(toDelete?.filename ?? "this file")?",
            isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
            titleVisibility: .visible,
            presenting: toDelete
        ) { attachment in
            Button("Delete File", role: .destructive) {
                Task {
                    do {
                        _ = try await APIClient.shared.data("DELETE", "/attachments/\(attachment.id)")
                        await onChanged()
                    } catch {
                        errorMessage = userMessage(for: error)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .errorAlert($errorMessage)
    }
}

/// File name, kind, who added it and when.
struct AttachmentRow: View {
    let attachment: DeliveryAttachment

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: attachment.isPDF ? "doc.richtext.fill" : "photo.fill")
                .font(.title3)
                .foregroundStyle(Brand.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.filename?.nilIfBlank ?? (attachment.isPDF ? "Document" : "Photo"))
                    .lineLimit(1)
                    .foregroundStyle(Brand.ink)
                let meta = [
                    attachment.kindLabel?.nilIfBlank ?? attachment.kind.flatMap { AttachmentKind(rawValue: $0)?.label },
                    attachment.uploadedByName?.nilIfBlank,
                    Fmt.dateTime(attachment.createdAt),
                ].compactMap { $0 }
                if !meta.isEmpty {
                    Text(meta.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.secondaryText)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the file")
    }
}

// MARK: - Full screen viewer

/// A photo (pinch to zoom) or a PDF, full screen in the app, loaded with the login.
struct AttachmentViewer: View {
    let attachment: DeliveryAttachment

    @Environment(\.dismiss) private var dismiss
    @State private var pdfURL: URL?
    @State private var errorText: String?
    @State private var share: ShareItem?

    var body: some View {
        NavigationStack {
            Group {
                if attachment.isPDF {
                    if let pdfURL {
                        PDFKitView(url: pdfURL)
                    } else if let errorText {
                        ErrorStateView(message: errorText) { Task { await loadPDF() } }
                    } else {
                        LoadingStateView(text: "Loading file…")
                    }
                } else {
                    ZoomablePhoto(path: attachment.path)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.ignoresSafeArea())
                }
            }
            .navigationTitle(attachment.filename ?? "File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if let pdfURL {
                            share = ShareItem(pdfURL)
                        } else if let image = ImageLoader.shared.cached(attachment.path) {
                            share = ShareItem(image)
                        }
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .shareSheet($share)
            .task { if attachment.isPDF { await loadPDF() } }
        }
    }

    private func loadPDF() async {
        errorText = nil
        do {
            pdfURL = try await APIClient.shared.downloadFile(
                attachment.path, fallbackName: attachment.filename?.nilIfBlank ?? "File.pdf")
        } catch {
            errorText = userMessage(for: error) ?? "The file couldn't be opened."
        }
    }
}
