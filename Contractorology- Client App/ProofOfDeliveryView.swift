import SwiftUI
import UniformTypeIdentifiers

// Used by both builds. The proof of delivery PDF (`GET /deliveries/{id}/pod`, see "Today, expirations and
// PO search" in API.md): customer, PO, addresses, times, who received it, the signature and photos, never
// a price. Shown in the PDF viewer with Share and Save. It needs a connection, and the server answers 409
// until the delivery is delivered.

extension APIClient {
    /// Downloads the proof of delivery PDF (with the login token) to a temporary file.
    func proofOfDeliveryPDF(deliveryID: String) async throws -> URL {
        try await downloadFile("/deliveries/\(deliveryID)/pod", fallbackName: "Proof-of-delivery-\(deliveryID).pdf")
    }
}

/// A sheet with the proof of delivery PDF, Share and Save. The temporary PDF is deleted when it closes.
struct ProofOfDeliveryView: View {
    let deliveryID: String

    @Environment(\.dismiss) private var dismiss

    @State private var pdfURL: URL?
    @State private var pdfData: Data?
    @State private var problem: Problem?
    @State private var exporting = false
    @State private var saveError: String?

    private enum Problem: Equatable {
        case offline
        case notDelivered
        case other(String)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let pdfURL {
                    PDFKitView(url: pdfURL)
                        .ignoresSafeArea(edges: .bottom)
                } else if let problem {
                    problemView(problem)
                } else {
                    LoadingStateView(text: "Getting the PDF…")
                }
            }
            .background(Color(white: 0.93))
            .navigationTitle("Proof of delivery")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let pdfURL {
                        ShareLink(item: pdfURL) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("sharePODButton")
                        Button {
                            exporting = true
                        } label: {
                            Label("Save", systemImage: "folder")
                        }
                        .accessibilityIdentifier("savePODButton")
                    }
                }
            }
            .fileExporter(
                isPresented: $exporting,
                document: InvoicePDFFile(data: pdfData ?? Data()),
                contentType: .pdf,
                defaultFilename: ((pdfURL?.lastPathComponent ?? "Proof of delivery.pdf") as NSString).deletingPathExtension
            ) { result in
                if case .failure(let error) = result {
                    saveError = "The PDF couldn't be saved: \(error.localizedDescription)"
                }
            }
            .errorAlert($saveError)
            .task { await load() }
            .onDisappear { removeFile() }
        }
    }

    @ViewBuilder
    private func problemView(_ problem: Problem) -> some View {
        switch problem {
        case .offline:
            ContentUnavailableView {
                Label("No connection", systemImage: "wifi.slash")
            } description: {
                Text("Proof of delivery needs a connection. Try again when you have signal.")
            } actions: {
                Button("Try again") { Task { await load() } }
                    .buttonStyle(PrimaryButtonStyle(compact: true))
            }
        case .notDelivered:
            ContentUnavailableView {
                Label("Not ready yet", systemImage: "clock")
            } description: {
                Text("Proof of delivery is ready once the delivery is marked delivered. Try again in a moment.")
            } actions: {
                Button("Try again") { Task { await load() } }
                    .buttonStyle(PrimaryButtonStyle(compact: true))
            }
        case .other(let message):
            ErrorStateView(message: message) { Task { await load() } }
        }
    }

    private func load() async {
        problem = nil
        do {
            let url = try await APIClient.shared.proofOfDeliveryPDF(deliveryID: deliveryID)
            // Closed while downloading: don't leave the file behind.
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: url)
                return
            }
            removeFile()
            pdfData = try Data(contentsOf: url)
            pdfURL = url
        } catch let error as APIError where error.isOffline {
            problem = .offline
        } catch let error as APIError where error.status == 409 {
            problem = .notDelivered
        } catch {
            guard let message = userMessage(for: error) else { return }
            problem = .other(message)
        }
    }

    /// Deletes the downloaded PDF (it holds the customer's signature and photos).
    private func removeFile() {
        if let pdfURL { try? FileManager.default.removeItem(at: pdfURL) }
        pdfURL = nil
        pdfData = nil
    }
}

/// A PDF for Save (Files): invoices in the admin build, and proof of delivery in both builds.
struct InvoicePDFFile: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
