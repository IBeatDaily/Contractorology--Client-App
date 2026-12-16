#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (ExpensesView.swift, AddExpenseView): add or edit an expense with a
// receipt from the document scanner, the camera, Photos or Files. The receipt is read on the phone (text
// recognition plus Apple Intelligence when available) to fill in the merchant, amount, date and category.
// Saving goes through the Outbox (POST /expenses, then PUT /expenses/{id}/receipt), so it works offline.

import AVFoundation
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VisionKit

private enum ReceiptScannerSheet: Identifiable {
    case documentScanner
    case cameraCapture

    var id: Int {
        switch self {
        case .documentScanner: 1
        case .cameraCapture: 2
        }
    }
}

struct AddExpenseView: View {
    @Environment(\.dismiss) private var dismiss
    let expense: Expense?
    @State private var date: Date
    @State private var title: String
    @State private var category: ExpenseCategory
    @State private var amount: Double
    @State private var notes: String
    @State private var receiptData: Data?
    @State private var receiptFileName: String?
    /// Whether the receipt on screen is a new one (to upload), or the saved one was removed.
    @State private var receiptChanged = false
    @State private var loadingSavedReceipt = false
    @State private var showingReceiptImporter = false
    @State private var showingPhotoPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var activeScannerSheet: ReceiptScannerSheet?
    @State private var isProcessingReceipt = false
    @State private var importError: String?
    @State private var receiptReviewHints: [String] = []
    @State private var shouldOfferRetake = false
    @State private var receiptPreviewURL: URL?
    @State private var saveError: String?

    init(expense: Expense? = nil) {
        self.expense = expense
        _date = State(initialValue: PortalDay.date(expense?.date) ?? Date())
        _title = State(initialValue: expense?.title ?? "")
        _category = State(initialValue: expense?.categoryKind ?? .fuel)
        _amount = State(initialValue: expense?.amount ?? 0)
        _notes = State(initialValue: expense?.notes ?? "")
        _receiptFileName = State(initialValue: expense?.receipt?.name)
    }

    private var receiptFileSizeText: String {
        guard let receiptData else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(receiptData.count), countStyle: .file)
    }

    private var canSave: Bool {
        !title.trimmed.isEmpty && amount > 0 && !isProcessingReceipt
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Expense") {
                    DatePicker(receiptReviewHints.contains("Date") ? "Date • Review" : "Date", selection: $date, displayedComponents: .date)
                    TextField(receiptReviewHints.contains("Merchant") ? "Merchant • Review" : "Description", text: $title)
                    Picker("Category", selection: $category) {
                        ForEach(ExpenseCategory.allCases) { category in
                            Text(category.rawValue).tag(category)
                        }
                    }
                    TextField(receiptReviewHints.contains("Amount") ? "Amount • Review" : "Amount", value: $amount, format: .currency(code: "USD"))
                        .keyboardType(.decimalPad)
                    if !receiptReviewHints.isEmpty {
                        Label("Please review: \(receiptReviewHints.joined(separator: ", "))", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(1...4)
                }

                Section {
                    receiptSection
                } header: {
                    Text("Receipt")
                } footer: {
                    if receiptFileName == nil && !isProcessingReceipt {
                        #if targetEnvironment(macCatalyst)
                    Text("Attach a receipt from your photo library or files. We'll automatically scan and fill in the amount, merchant, and date.")
                    #else
                    Text("Attach a receipt from camera, photo library, or files. We'll automatically scan and fill in the amount, merchant, and date.")
                    #endif
                    }
                }
            }
            .navigationTitle(expense == nil ? "New Expense" : "Edit Expense")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveExpense() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("saveExpenseButton")
                }
                // The decimal pad has no return key, so give it a way to close.
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .task { await loadSavedReceipt() }
            .fileImporter(isPresented: $showingReceiptImporter, allowedContentTypes: [.image, .pdf]) { result in
                importReceipt(result)
            }
            .photosPicker(isPresented: $showingPhotoPicker, selection: $selectedPhotoItem, matching: .images)
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                isProcessingReceipt = true
                Task {
                    defer {
                        isProcessingReceipt = false
                        selectedPhotoItem = nil
                    }
                    do {
                        if let data = try await newItem.loadTransferable(type: Data.self) {
                            await processLoadedData(data, fileName: "Photo-\(PortalDay.string(.now)).jpg")
                        }
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            }
            .fullScreenCover(item: $activeScannerSheet) { sheet in
                switch sheet {
                case .documentScanner:
                    DocumentScannerView(onScan: { pages, name in
                        // Close the scanner right away; building the PDF happens in the background.
                        activeScannerSheet = nil
                        isProcessingReceipt = true
                        Task {
                            let (data, details) = await Task.detached(priority: .userInitiated) {
                                // Read the text from the full-resolution scans; the stored PDF is compressed.
                                let images = pages.compactMap(DocumentScannerView.uprightImage)
                                let data = ReceiptOptimizer.makeScanPDF(pages: images) ?? DocumentScannerView.makePDF(from: pages)
                                let details = try? await ReceiptReader.read(images: images)
                                return (data, details)
                            }.value
                            applyReceipt(data: data, fileName: name, details: details, fromCamera: true)
                            isProcessingReceipt = false
                        }
                    }, onCancel: {
                        activeScannerSheet = nil
                    }, onError: { message in
                        activeScannerSheet = nil
                        importError = message
                    })
                    .ignoresSafeArea()
                case .cameraCapture:
                    ReceiptCameraView(onCapture: { data, name in
                        activeScannerSheet = nil
                        isProcessingReceipt = true
                        Task {
                            await processLoadedData(data, fileName: name, fromCamera: true)
                            isProcessingReceipt = false
                        }
                    }, onCancel: {
                        activeScannerSheet = nil
                    }, onError: { message in
                        activeScannerSheet = nil
                        importError = message
                    })
                    .ignoresSafeArea()
                }
            }
            .alert(shouldOfferRetake ? "Check Scan Quality" : "Couldn’t Add Receipt", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                if shouldOfferRetake {
                    Button("Retake Scan") {
                        importError = nil
                        shouldOfferRetake = false
                        DispatchQueue.main.async { activeScannerSheet = .documentScanner }
                    }
                }
                Button("OK") {
                    importError = nil
                    shouldOfferRetake = false
                }
            } message: {
                Text(importError ?? "")
            }
            .errorAlert($saveError)
            .quickLookPreview($receiptPreviewURL)
        }
    }

    // MARK: Receipt section

    @ViewBuilder
    private var receiptSection: some View {
        if isProcessingReceipt {
            HStack(spacing: 12) {
                ProgressView()
                Text("Analyzing receipt...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
        } else if let receiptFileName {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    let isPDF = receiptData.map(ReceiptOptimizer.isPDF(data:)) ?? receiptFileName.lowercased().hasSuffix(".pdf")
                    Image(systemName: isPDF ? "doc.richtext.fill" : "photo.fill")
                        .font(.title2)
                        .foregroundStyle(Brand.tint)
                        .frame(width: 44, height: 44)
                        .background(Brand.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(receiptFileName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if loadingSavedReceipt {
                            Text("Loading…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if receiptData == nil {
                            Text("Saved on the portal")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(receiptFileSizeText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                if let receiptData {
                    HStack(spacing: 10) {
                        Button("Preview", systemImage: "eye") {
                            previewReceipt()
                        }
                        .buttonStyle(.bordered)

                        let shareItem = ReceiptShareItem(data: receiptData, fileName: receiptFileName)
                        ShareLink(item: shareItem, preview: SharePreview(shareItem.displayName)) {
                            Label("AirDrop / Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    }
                    .font(.subheadline)
                }

                Divider()

                // Every control in this row needs an explicit style; a default-style
                // button would make the whole row tappable and fire on any tap.
                Menu {
                    receiptSourceButtons
                } label: {
                    Label("Replace Receipt", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)

                Button("Remove Receipt", role: .destructive) {
                    self.receiptFileName = nil
                    self.receiptData = nil
                    receiptChanged = true
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
            }
            .padding(.vertical, 4)
        } else {
            receiptSourceButtons
        }
    }

    @ViewBuilder
    private var receiptSourceButtons: some View {
        #if !targetEnvironment(macCatalyst)
        // The scanner and camera are iPhone only; the Mac adds receipts from Photos or a file.
        if VNDocumentCameraViewController.isSupported {
            Button {
                DispatchQueue.main.async { activeScannerSheet = .documentScanner }
            } label: {
                Label("Scan with Camera", systemImage: "doc.viewfinder")
            }
        }
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button {
                DispatchQueue.main.async { activeScannerSheet = .cameraCapture }
            } label: {
                Label("Take Photo", systemImage: "camera")
            }
        }
        #endif
        Button {
            DispatchQueue.main.async { showingPhotoPicker = true }
        } label: {
            Label("Choose from Photos", systemImage: "photo.on.rectangle")
        }
        Button {
            DispatchQueue.main.async { showingReceiptImporter = true }
        } label: {
            Label("Choose File or PDF", systemImage: "folder")
        }
    }

    // MARK: Reading receipts

    /// Editing: loads the saved receipt (waiting upload on the phone, or downloaded from the portal) so it
    /// can be previewed and shared. Offline, the name still shows and the receipt is kept as is.
    private func loadSavedReceipt() async {
        guard let expense, expense.receipt != nil, receiptData == nil else { return }
        loadingSavedReceipt = true
        defer { loadingSavedReceipt = false }
        guard let url = try? await ExpenseStore.shared.receiptFile(for: expense),
              let data = try? Data(contentsOf: url), !receiptChanged else { return }
        receiptData = data
    }

    private func processLoadedData(_ rawData: Data, fileName: String, fromCamera: Bool = false) async {
        let (optimized, details) = await Task.detached(priority: .userInitiated) {
            let optimized = ReceiptOptimizer.optimize(data: rawData, originalFileName: fileName)
            let details = try? await ReceiptReader.read(data: optimized.data, fileName: optimized.fileName)
            return (optimized, details)
        }.value
        applyReceipt(data: optimized.data, fileName: optimized.fileName, details: details, fromCamera: fromCamera)
    }

    /// Attaches a processed receipt and fills in whatever details were read from it.
    private func applyReceipt(data: Data, fileName: String, details: ReceiptDetails?, fromCamera: Bool) {
        receiptData = data
        receiptFileName = fileName
        receiptChanged = true
        receiptReviewHints = details?.reviewHints ?? ["Merchant", "Amount", "Date"]
        let qualityWarning = details?.qualityWarning ?? (details == nil
            ? "The receipt could not be analyzed. Review the attachment or retake the scan."
            : nil)
        shouldOfferRetake = fromCamera && qualityWarning != nil
        if let qualityWarning, fromCamera {
            importError = qualityWarning
        }
        if expense == nil || title.trimmed.isEmpty {
            if let recognizedTitle = details?.title { title = recognizedTitle }
        }
        if expense == nil || amount == 0 {
            if let recognizedAmount = details?.amount { amount = recognizedAmount }
        }
        if expense == nil {
            if let recognizedDate = details?.date { date = recognizedDate }
            if let recognizedCategory = details?.category { category = recognizedCategory }
        }
        if details?.title == nil && details?.amount == nil && qualityWarning == nil {
            importError = "Receipt attached, but details could not be recognized. You can enter them manually."
        }
    }

    private func importReceipt(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                isProcessingReceipt = true
                Task {
                    await processLoadedData(data, fileName: url.lastPathComponent)
                    isProcessingReceipt = false
                }
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    private func previewReceipt() {
        guard let receiptData, let receiptFileName else { return }
        let fileExtension = URL(fileURLWithPath: receiptFileName).pathExtension
        let previewURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension.isEmpty ? (ReceiptOptimizer.isPDF(data: receiptData) ? "pdf" : "jpg") : fileExtension)
        do {
            try receiptData.write(to: previewURL, options: .atomic)
            receiptPreviewURL = previewURL
        } catch {
            importError = error.localizedDescription
        }
    }

    // MARK: Saving

    /// Queues the expense (and its receipt) in the Outbox; it reaches the portal as soon as it can.
    private func saveExpense() {
        let store = ExpenseStore.shared
        let day = PortalDay.string(date)
        let trimmedTitle = title.trimmed
        let rounded = (amount * 100).rounded() / 100
        do {
            if let expense {
                let change: ExpenseStore.ReceiptChange
                if !receiptChanged {
                    change = .keep
                } else if let receiptData, let receiptFileName {
                    change = .replace(data: receiptData, name: receiptFileName)
                } else {
                    change = .remove
                }
                try store.update(expense, date: day, title: trimmedTitle, category: category, amount: rounded,
                                 notes: notes, receipt: change)
            } else {
                let receipt = receiptData.flatMap { data in receiptFileName.map { (data: data, name: $0) } }
                try store.add(date: day, title: trimmedTitle, category: category, amount: rounded, notes: notes,
                              receipt: receipt)
            }
            dismiss()
        } catch {
            saveError = "The receipt couldn't be saved on this iPhone: \(error.localizedDescription)"
        }
    }
}

// MARK: - Document scanner

struct DocumentScannerView: UIViewControllerRepresentable {
    let onScan: ([UIImage], String) -> Void
    let onCancel: () -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    /// The page as an upright image, so text reads the right way up.
    nonisolated static func uprightImage(_ page: UIImage) -> CGImage? {
        if page.imageOrientation == .up, let cgImage = page.cgImage { return cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = page.scale
        return UIGraphicsImageRenderer(size: page.size, format: format).image { _ in
            page.draw(at: .zero)
        }.cgImage
    }

    /// Fallback if the compact scan PDF can't be built: renders pages onto letter-size paper.
    /// Slow for large scans, so call off the main thread.
    nonisolated static func makePDF(from pages: [UIImage]) -> Data {
        let pageBounds = CGRect(origin: .zero, size: CGSize(width: 612, height: 792))
        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        return renderer.pdfData { context in
            for image in pages {
                context.beginPage()
                image.draw(in: AVMakeRect(aspectRatio: image.size, insideRect: pageBounds))
            }
        }
    }

    // The callbacks clear the presenting cover's item, which is what dismisses the scanner.
    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let parent: DocumentScannerView

        init(parent: DocumentScannerView) {
            self.parent = parent
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            guard scan.pageCount > 0 else {
                parent.onCancel()
                return
            }
            let pages = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            parent.onScan(pages, "Scan-\(PortalDay.string(.now)).pdf")
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            parent.onCancel()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            parent.onError("The document scanner failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Camera (Take Photo)

/// The system camera for a single receipt photo. (Named apart from the delivery photo camera.)
struct ReceiptCameraView: UIViewControllerRepresentable {
    let onCapture: (Data, String) -> Void
    let onCancel: () -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: ReceiptCameraView

        init(parent: ReceiptCameraView) {
            self.parent = parent
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage,
               let data = image.jpegData(compressionQuality: 0.8) {
                parent.onCapture(data, "Photo-\(PortalDay.string(.now)).jpg")
            } else {
                parent.onError("The camera did not return a readable image. Please try again.")
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onCancel()
        }
    }
}
#endif
