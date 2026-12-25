#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Signature): the full screen signature pad with the printed
// name. The signature is saved on the phone and uploaded through the outbox.

import Observation
import PencilKit
import SwiftUI
import UIKit

/// Full screen signature sheet for the person on site. Works in portrait and landscape
/// (landscape gives a wider signing area).
struct SignatureCaptureView: View {
    let delivery: Delivery
    /// Called with the updated delivery after the signature is saved (on the server, or in the outbox
    /// to upload when there's signal). `uploaded` is false when it's still waiting.
    let onSaved: (_ delivery: Delivery, _ uploaded: Bool) -> Void
    let onCancel: () -> Void

    @State private var pad = SignaturePadController()
    @State private var signerName: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var confirmCancel = false
    @FocusState private var nameFocused: Bool

    init(delivery: Delivery, onSaved: @escaping (Delivery, Bool) -> Void, onCancel: @escaping () -> Void) {
        self.delivery = delivery
        self.onSaved = onSaved
        self.onCancel = onCancel
        _signerName = State(initialValue: delivery.dropoffContact?.nilIfBlank ?? "")
    }

    private var canSave: Bool {
        !pad.isEmpty && !signerName.trimmed.isEmpty && !isSaving
    }

    /// Tells the signer what's missing before Save works.
    private var missingHint: String? {
        switch (pad.isEmpty, signerName.trimmed.isEmpty) {
        case (true, true): "Sign above and enter the printed name."
        case (true, false): "Sign in the white box above the line."
        case (false, true): "Enter the printed name."
        default: nil
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height
            Group {
                if isLandscape {
                    HStack(spacing: 16) {
                        SignaturePad(controller: pad)
                        VStack(spacing: 12) {
                            header
                            nameField
                            Spacer(minLength: 0)
                            buttons
                        }
                        .frame(width: min(320, proxy.size.width * 0.38))
                    }
                } else {
                    VStack(spacing: 14) {
                        header
                        SignaturePad(controller: pad)
                        nameField
                        buttons
                    }
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .disabled(isSaving)
        .overlay {
            if isSaving {
                ProgressView("Saving signature…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .alert(
            "Signature not saved",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text((errorMessage ?? "") + "\n\nThe signature is still on screen. Tap Save to try again.")
        }
        .confirmationDialog("Discard this signature?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { onCancel() }
            Button("Keep Signing", role: .cancel) {}
        }
    }

    // MARK: - Pieces

    private var header: some View {
        HStack(alignment: .top) {
            Button("Cancel") {
                if pad.isEmpty { onCancel() } else { confirmCancel = true }
            }
            .font(.headline)
            .frame(minHeight: 44)

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(delivery.name)
                    .font(.headline)
                if let dropoff = delivery.dropoffName?.nilIfBlank ?? delivery.dropoffAddress?.nilIfBlank {
                    Text(dropoff)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Printed name")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("Name of the person signing", text: $signerName)
                .font(.title3)
                .textContentType(.name)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($nameFocused)
                .padding(.horizontal, 14)
                .frame(minHeight: 54)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("signerNameField")
        }
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            if let missingHint {
                Text(missingHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                Button("Clear") { pad.clear() }
                    .buttonStyle(PrimaryButtonStyle(fill: Color(.secondarySystemGroupedBackground), text: Brand.tint))
                    .disabled(pad.isEmpty)
                Button {
                    save()
                } label: {
                    Label("Save", systemImage: "checkmark")
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(!canSave)
                .accessibilityIdentifier("saveSignatureButton")
            }
        }
    }

    // MARK: - Saving

    private func save() {
        nameFocused = false
        guard canSave, let png = pad.renderPNG() else { return }
        isSaving = true
        let name = signerName.trimmed
        Task {
            defer { isSaving = false }
            do {
                let result = try await SignatureUploader.submit(png: png, signerName: name, delivery: delivery)
                onSaved(result.delivery, result.uploaded)
            } catch {
                if case .unauthorized? = error as? APIError { return }
                errorMessage = userMessage(for: error) ?? error.localizedDescription
            }
        }
    }
}

/// Sends a signature to `POST /deliveries/{id}/signature` through the outbox.
enum SignatureUploader {
    /// Saves the signature on the phone and queues it with `signed_at` (the moment Save was tapped).
    /// With signal it uploads right away and returns the server's delivery; without, it returns the delivery
    /// as it will be once uploaded. Throws the server's error if it refuses the signature.
    static func submit(png: Data, signerName: String, delivery: Delivery) async throws -> (delivery: Delivery, uploaded: Bool) {
        let signedAt = Date.now
        let location = await LocationProvider.shared.currentLocation()
        let outbox = Outbox.shared

        let itemID: UUID
        do {
            itemID = try outbox.enqueueSignature(
                png: png, signerName: signerName, signedAt: signedAt,
                lat: location?.coordinate.latitude, lng: location?.coordinate.longitude,
                deliveryID: delivery.id, deliveryTitle: delivery.name
            )
        } catch {
            throw APIError.server(status: 0, message: "The signature couldn't be saved on this phone: \(error.localizedDescription)")
        }

        switch await outbox.outcome(for: itemID, timeout: .seconds(20)) {
        case .sent(let updated):
            return (outbox.overlay(updated ?? delivery), true)
        case .queued:
            return (outbox.overlay(delivery), false)
        case .rejected(let error):
            // Refused while they're still at the screen: drop it and show why (the drawing stays on screen).
            outbox.discard(itemID)
            throw error
        }
    }
}

// MARK: - Signature pad

/// Owns the signing canvas so the screen can clear it, check if it's empty, and render it.
@Observable
final class SignaturePadController {
    private(set) var isEmpty = true
    fileprivate weak var canvas: PKCanvasView?

    func clear() {
        canvas?.drawing = PKDrawing()
        isEmpty = true
    }

    fileprivate func drawingChanged(_ drawing: PKDrawing) {
        isEmpty = drawing.strokes.isEmpty
    }

    /// The signature as a PNG on a white background, cropped to the ink with a margin. The server only
    /// takes signatures whose bytes really are PNG (or JPEG), and the app always sends PNG. Nil when empty.
    func renderPNG() -> Data? {
        guard let drawing = canvas?.drawing, !drawing.strokes.isEmpty else { return nil }
        let rect = drawing.bounds.insetBy(dx: -24, dy: -24)

        // Render in light mode so PencilKit doesn't invert the navy ink for dark mode.
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: rect, scale: 2)
        }
        guard let ink else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        // Always a normal 8 bit sRGB PNG, never a 16 bit wide color one on a wide color display.
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: rect.size, format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: rect.size))
            ink.draw(in: CGRect(origin: .zero, size: rect.size))
        }
    }
}

/// White signing area with a signature line and an "X". Strokes are smooth navy ink drawn with a finger.
struct SignaturePad: View {
    let controller: SignaturePadController

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white)

            // Signature line and X, behind the ink.
            GeometryReader { proxy in
                let lineY = proxy.size.height * 0.72
                Path { path in
                    path.move(to: CGPoint(x: 28, y: lineY))
                    path.addLine(to: CGPoint(x: proxy.size.width - 28, y: lineY))
                }
                .stroke(Brand.steel, lineWidth: 2)

                Text("X")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(Brand.steel)
                    .position(x: 46, y: lineY - 26)

                Text("Sign above the line")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.steel)
                    .position(x: proxy.size.width / 2, y: lineY + 20)
            }
            .allowsHitTesting(false)

            SignatureCanvas(controller: controller)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Brand.steel.opacity(0.6), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Signature area. Sign with your finger.")
        .accessibilityIdentifier("signaturePad")
    }
}

/// PencilKit canvas set up for finger signing.
private struct SignatureCanvas: UIViewRepresentable {
    let controller: SignaturePadController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> SignatureCanvasView {
        let canvas = SignatureCanvasView()
        canvas.drawingPolicy = .anyInput
        canvas.tool = PKInkingTool(.pen, color: UIColor(Brand.navy), width: 5)
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.overrideUserInterfaceStyle = .light // keep the ink navy in dark mode
        canvas.delegate = context.coordinator
        controller.canvas = canvas
        return canvas
    }

    func updateUIView(_ uiView: SignatureCanvasView, context: Context) {}

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let controller: SignaturePadController

        init(controller: SignaturePadController) {
            self.controller = controller
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            controller.drawingChanged(canvasView.drawing)
        }
    }
}

/// Keeps the signature inside the pad when the phone rotates by scaling the strokes to the new size.
final class SignatureCanvasView: PKCanvasView {
    private var lastSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        defer { lastSize = size }
        guard lastSize.width > 0, lastSize.height > 0, size != lastSize, !drawing.strokes.isEmpty else { return }
        let scale = min(size.width / lastSize.width, size.height / lastSize.height)
        drawing = drawing.transformed(using: CGAffineTransform(scaleX: scale, y: scale))
    }
}
#endif
