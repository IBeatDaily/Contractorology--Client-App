#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Invoices/InvoiceFlow.swift and InvoiceViews.swift): preview
// the delivery invoice PDF and send it through Mail. Invoices need signal (the server builds the PDF).

import MessageUI
import Observation
import QuickLook
import SwiftUI
import UIKit

/// Preview and Send for one invoice at a time.
///
/// Send: fetch the invoice fresh (for its email, total, and status), download the PDF from the server,
/// then open Mail with the PDF attached. Without a Mail account it falls back to the share sheet and asks
/// "Did you send it?" afterwards. Sent invoices are marked with `PATCH /invoices/{id}`.
@Observable
final class InvoiceFlow {
    struct PreviewFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    struct MailDraft: Identifiable {
        let id = UUID()
        let invoice: Invoice
        let recipients: [String]
        let subject: String
        let body: String
        let pdf: Data
    }

    struct ResendPrompt: Identifiable {
        let id = UUID()
        let invoice: Invoice
        let deliveryTitle: String?
        let title: String
    }

    /// Asks for the client's billing email when an invoice is sent and the client has none.
    struct EmailPrompt: Identifiable {
        let id = UUID()
        let invoice: Invoice
        let companyID: String
        let clientName: String
        let deliveryTitle: String?
    }

    /// Shown as a spinner over the screen while something downloads.
    private(set) var busyMessage: String?
    var preview: PreviewFile?
    var mailDraft: MailDraft?
    var resendPrompt: ResendPrompt?
    var emailPrompt: EmailPrompt?
    /// Set after the share sheet closes, to ask "Did you send it?"
    var askDidSend: Invoice?
    var errorMessage: String?

    /// Called after the invoice was marked sent, with a short confirmation to show.
    var onChanged: ((String) -> Void)?

    private let api: APIClient

    init(api: APIClient = .shared) {
        self.api = api
    }

    var isBusy: Bool { busyMessage != nil }

    // MARK: - Preview

    /// Downloads the PDF (named like `Invoice-1005.pdf`) and shows it in QuickLook.
    func preview(invoiceID: String) {
        run("Loading invoice…") { [self] in
            let invoice = try await api.invoice(id: invoiceID)
            preview = PreviewFile(url: try await downloadPDF(invoice))
        }
    }

    // MARK: - Send

    /// Starts sending. `deliveryTitle` is used in the email body; it's looked up when not given.
    func send(invoiceID: String, deliveryTitle: String? = nil) {
        run("Loading invoice…") { [self] in
            let invoice = try await api.invoice(id: invoiceID)
            guard !invoice.lacksPrice else {
                errorMessage = "Invoice \(invoice.numberLabel) has no price yet. Set the price before sending it."
                return
            }
            if invoice.statusKind.wasSent {
                let when = Self.sentDay(invoice.sentAt).map { " on \($0)" } ?? ""
                resendPrompt = ResendPrompt(
                    invoice: invoice,
                    deliveryTitle: deliveryTitle,
                    title: "Invoice \(invoice.numberLabel) was already sent\(when). Send it again?"
                )
                return
            }
            try await compose(invoice, deliveryTitle: deliveryTitle)
        }
    }

    func confirmResend(_ prompt: ResendPrompt) {
        run("Getting the PDF…") { [self] in
            // Fetch again so the PDF and total are current.
            let fresh = try await api.invoice(id: prompt.invoice.id)
            try await compose(fresh, deliveryTitle: prompt.deliveryTitle)
        }
    }

    /// The email typed into the "Email for invoices" prompt: saved to the client
    /// (`PATCH /admin/companies/{id}`) and to this invoice, then Mail opens with it filled in.
    func saveEmailAndSend(_ prompt: EmailPrompt, email: String) {
        let email = email.trimmed
        guard !email.isEmpty else { return }
        run("Saving email…") { [self] in
            _ = try await AppSession.shared.clients.update(id: prompt.companyID, ["billing_email": email])
            let updated = try await api.updateInvoice(id: prompt.invoice.id, ["bill_to_email": email])
            try await compose(updated, deliveryTitle: prompt.deliveryTitle)
        }
    }

    /// Opens Mail with no recipient (for sending this one somewhere else without saving an email).
    func sendWithoutEmail(_ prompt: EmailPrompt) {
        run("Getting the PDF…") { [self] in
            try await compose(prompt.invoice, deliveryTitle: prompt.deliveryTitle, askForEmail: false)
        }
    }

    /// Mail closed. Only `.sent` changes anything.
    func mailFinished(_ result: MFMailComposeResult, error: Error?, draft: MailDraft) {
        mailDraft = nil
        switch result {
        case .sent:
            markSent(draft.invoice)
        case .failed:
            errorMessage = error?.localizedDescription ?? "The email couldn't be sent."
        default:
            break
        }
    }

    /// `PATCH /invoices/{id}` with `status: sent`. A Paid invoice is left as Paid (re-sending a copy
    /// shouldn't undo the payment).
    func markSent(_ invoice: Invoice) {
        if invoice.statusKind == .paid {
            onChanged?("Invoice \(invoice.numberLabel) sent (still marked Paid)")
            return
        }
        run("Marking sent…") { [self] in
            var body: JSONBody = ["status": "sent"]
            if let email = invoice.billToEmail?.nilIfBlank { body["sent_to"] = email }
            _ = try await api.updateInvoice(id: invoice.id, body)
            onChanged?("Invoice \(invoice.numberLabel) marked sent")
        }
    }

    // MARK: - Internals

    private func compose(_ invoice: Invoice, deliveryTitle: String?, askForEmail: Bool = true) async throws {
        var invoice = invoice
        // No email on the invoice: use the client's, or ask for it once and save it to the client.
        if askForEmail, invoice.billToEmail?.nilIfBlank == nil, let companyID = invoice.companyId {
            busyMessage = "Checking the client's email…"
            let client = await fetchClient(companyID)
            if let email = client?.billingEmail?.nilIfBlank {
                invoice = try await api.updateInvoice(id: invoice.id, ["bill_to_email": email])
            } else {
                emailPrompt = EmailPrompt(
                    invoice: invoice,
                    companyID: companyID,
                    clientName: client?.name?.nilIfBlank ?? invoice.billToName?.nilIfBlank ?? "this client",
                    deliveryTitle: deliveryTitle
                )
                return
            }
        }

        busyMessage = "Getting the PDF…"
        let pdfURL = try await downloadPDF(invoice)
        let pdf = try Data(contentsOf: pdfURL)

        var title = deliveryTitle
        if title == nil, let deliveryID = invoice.deliveryId {
            // Only used for the email text.
            title = try? await api.delivery(id: deliveryID).delivery.name
        }

        // The delivery's public photos and signature link (the same link every time). If it can't be
        // made, the email goes out without that line rather than being held up.
        var shareURL: String?
        if let deliveryID = invoice.deliveryId {
            shareURL = try? await api.shareLink(id: deliveryID).url
        }

        let subject = "Invoice \(invoice.numberLabel) from Contractorology"
        let body = Self.emailBody(invoice, deliveryTitle: title, shareURL: shareURL)

        if MFMailComposeViewController.canSendMail() {
            mailDraft = MailDraft(
                invoice: invoice,
                recipients: invoice.billToEmail?.nilIfBlank.map { [$0] } ?? [],
                subject: subject,
                body: body,
                pdf: pdf
            )
        } else {
            // No Mail account on this phone: share the PDF any other way, then ask if it went out.
            busyMessage = nil
            ShareSheet.present(items: [pdfURL]) { [weak self] in
                self?.askDidSend = invoice
            }
        }
    }

    /// The client from the saved list, or from the server when it isn't there.
    private func fetchClient(_ id: String) async -> Company? {
        if let saved = AppSession.shared.clients.client(id: id), saved.billingEmail?.nilIfBlank != nil {
            return saved
        }
        if let fresh = try? await api.adminCompany(id: id) {
            AppSession.shared.clients.upsert(fresh)
            return fresh
        }
        return AppSession.shared.clients.client(id: id)
    }

    /// Always downloads fresh (the server builds the PDF on request).
    private func downloadPDF(_ invoice: Invoice) async throws -> URL {
        try await api.invoicePDF(id: invoice.id, number: invoice.number)
    }

    /// Runs one step with a spinner, showing the server's error message on failure.
    private func run(_ message: String, _ work: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        busyMessage = message
        Task {
            defer { busyMessage = nil }
            do {
                try await work()
            } catch {
                if case .unauthorized? = error as? APIError { return }
                errorMessage = userMessage(for: error) ?? error.localizedDescription
            }
        }
    }

    /// "Hi, attached is invoice 1005 for delivery CTR482913 on Dec 11, 2026. Total due: $325.00, due by Dec 21, 2026. ..."
    /// With `shareURL`, adds "Photos and signature: <url>" before "Thank you".
    static func emailBody(_ invoice: Invoice, deliveryTitle: String?, shareURL: String? = nil) -> String {
        var about = "attached is invoice \(invoice.numberLabel)"
        let date = Fmt.day(invoice.periodStart ?? invoice.invoiceDate)
        if let deliveryTitle = deliveryTitle?.nilIfBlank {
            // The server's title ("Delivery CTR482913", "Delivery to Smith job"), mid sentence.
            let name = deliveryTitle.hasPrefix("Delivery ") ? "delivery " + deliveryTitle.dropFirst(9) : deliveryTitle
            about += " for \(name)"
            if let date { about += " on \(date)" }
        } else if let date {
            about += " dated \(date)"
        }
        var due = "Amount due: \(Fmt.invoiceMoney(invoice.due))"
        if let dueDate = Fmt.day(invoice.dueDate) { due += ", due by \(dueDate)" }
        let proof = shareURL?.nilIfBlank.map { "Photos and signature: \($0)\n\n" } ?? ""

        return """
        Hi,

        \(about.prefix(1).uppercased() + about.dropFirst()).

        \(due).

        \(proof)Thank you,
        Brandon Koch
        Contractorology
        (503) 503-0019
        """
    }

    /// "Dec 11" from an ISO timestamp.
    private static func sentDay(_ iso: String?) -> String? {
        guard let date = Fmt.parseISO(iso) else { return nil }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

// MARK: - Presentation

/// Attaches the preview, Mail, resend, "Did you send it?", and error UI for an `InvoiceFlow`.
struct InvoiceFlowModifier: ViewModifier {
    @Bindable var flow: InvoiceFlow
    @State private var emailText = ""

    func body(content: Content) -> some View {
        content
            .alert(
                "Email for invoices",
                isPresented: Binding(get: { flow.emailPrompt != nil }, set: { if !$0 { flow.emailPrompt = nil } }),
                presenting: flow.emailPrompt
            ) { prompt in
                TextField("name@company.com", text: $emailText)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save and Send") {
                    let email = emailText
                    emailText = ""
                    flow.saveEmailAndSend(prompt, email: email)
                }
                .disabled(!emailText.contains("@"))
                Button("Send Without Email") {
                    emailText = ""
                    flow.sendWithoutEmail(prompt)
                }
                Button("Cancel", role: .cancel) { emailText = "" }
            } message: { prompt in
                Text("\(prompt.clientName) has no email for invoices yet. It's saved to the client, so you only type it once.")
            }
            .sheet(item: $flow.preview) { file in
                QuickLookPreview(url: file.url)
                    .ignoresSafeArea()
            }
            .sheet(item: $flow.mailDraft) { draft in
                MailComposeView(draft: draft) { result, error in
                    flow.mailFinished(result, error: error, draft: draft)
                }
                .ignoresSafeArea()
            }
            .alert(
                flow.resendPrompt?.title ?? "",
                isPresented: Binding(get: { flow.resendPrompt != nil }, set: { if !$0 { flow.resendPrompt = nil } }),
                presenting: flow.resendPrompt
            ) { prompt in
                Button("Send Again") { flow.confirmResend(prompt) }
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                "Did you send it?",
                isPresented: Binding(get: { flow.askDidSend != nil }, set: { if !$0 { flow.askDidSend = nil } }),
                presenting: flow.askDidSend
            ) { invoice in
                Button("Yes") { flow.markSent(invoice) }
                Button("No", role: .cancel) {}
            } message: { invoice in
                Text("Yes marks invoice \(invoice.numberLabel) as sent.")
            }
            .alert(
                "Invoice problem",
                isPresented: Binding(get: { flow.errorMessage != nil }, set: { if !$0 { flow.errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(flow.errorMessage ?? "")
            }
            .overlay {
                if let message = flow.busyMessage {
                    ProgressView(message)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
    }
}

/// The system Mail composer with the invoice PDF attached.
struct MailComposeView: UIViewControllerRepresentable {
    let draft: InvoiceFlow.MailDraft
    let onFinish: (MFMailComposeResult, Error?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let mail = MFMailComposeViewController()
        mail.mailComposeDelegate = context.coordinator
        mail.setToRecipients(draft.recipients)
        mail.setSubject(draft.subject)
        mail.setMessageBody(draft.body, isHTML: false)
        mail.addAttachmentData(draft.pdf, mimeType: "application/pdf", fileName: draft.invoice.pdfFilename)
        return mail
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: (MFMailComposeResult, Error?) -> Void

        init(onFinish: @escaping (MFMailComposeResult, Error?) -> Void) {
            self.onFinish = onFinish
        }

        func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: Error?
        ) {
            onFinish(result, error)
        }
    }
}

/// QuickLook for one PDF file, with a Done button. Supports zooming.
struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        context.coordinator.onDone = { dismiss() }
        preview.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { _ in context.coordinator.onDone?() }
        )
        return UINavigationController(rootViewController: preview)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        var onDone: (() -> Void)?

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// Presents the system share sheet from the top-most screen and calls `onClose` when it goes away.
enum ShareSheet {
    static func present(items: [Any], onClose: @escaping () -> Void) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        // The app's own window (not the Face ID cover window).
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        guard var top = window?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }

        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in onClose() }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(activity, animated: true)
    }
}

// MARK: - Invoice rows on the delivery screen

/// Draft / Sent / Paid / Void capsule.
struct InvoiceStatusBadge: View {
    let status: InvoiceStatus

    private var color: Color {
        switch status {
        case .draft: Brand.steel
        case .sent: Color(hex: 0x2F6FD6)
        case .paid: Color(hex: 0x2E8540)
        case .void, .unknown: Color(hex: 0x5A6472)
        }
    }

    var body: some View {
        Text(status.label)
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(color, in: Capsule())
            .accessibilityLabel("Invoice status: \(status.label)")
    }
}

/// "Invoice #1005  [Draft]   $325.00 due", what's already paid, and the red "No price yet" note when needed.
/// Always the amount due, never the total. Returns separate list rows, so put it directly inside a `Section`.
struct InvoiceSummaryRows: View {
    let number: Int?
    let status: InvoiceStatus
    let amountDue: Double?
    var paidAmount: Double? = nil
    let lacksPrice: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Invoice \(number.map { "#\($0)" } ?? "")")
                .font(.title3.weight(.bold))
            InvoiceStatusBadge(status: status)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 0) {
                Text(Fmt.invoiceMoney(amountDue))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text("due")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)

        if let paidAmount, paidAmount > 0 {
            LabeledContent("Already paid", value: Fmt.invoiceMoney(paidAmount))
        }

        if lacksPrice {
            Label("No price yet", systemImage: "exclamationmark.triangle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.red)
        }
    }
}

/// Send (or Set price) and Preview. Each button is its own list row so taps don't overlap.
struct InvoiceActionButtons: View {
    let status: InvoiceStatus
    let lacksPrice: Bool
    let isBusy: Bool
    let onSend: () -> Void
    let onPreview: () -> Void
    let onSetPrice: () -> Void

    var body: some View {
        if lacksPrice {
            Button(action: onSetPrice) {
                Label("Set price", systemImage: "dollarsign.circle.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isBusy)
            .padding(.vertical, 4)
            .accessibilityIdentifier("setInvoicePriceButton")
        } else if status != .void {
            Button(action: onSend) {
                Label(status.wasSent ? "Send again" : "Send invoice", systemImage: "paperplane.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isBusy)
            .padding(.vertical, 4)
            .accessibilityIdentifier("sendInvoiceButton")
        }

        Button(action: onPreview) {
            Label("Preview", systemImage: "doc.text.magnifyingglass")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(Brand.tint)
        .disabled(isBusy)
        .accessibilityIdentifier("previewInvoiceButton")
    }
}
#endif
