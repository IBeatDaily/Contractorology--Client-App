#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Invoices/InvoiceFlow.swift and InvoiceViews.swift): preview
// the delivery invoice PDF and send it through Mail. Invoices need signal (the server builds the PDF).

import MessageUI
import Observation
import QuickLook
import SwiftUI
import UIKit

/// `PATCH /invoices/{id}` with `status: sent`: `{ "invoice", "card_charge" }`. Marking an invoice sent charges
/// the delivery's card when it has one `held` or `saved`.
nonisolated struct InvoiceSentResponse: Decodable, Sendable {
    let invoice: Invoice
    var cardCharge: CardChargeResult?
}

/// `POST /invoices/{id}/charge-card`: `{ "invoice"?, "card_charge" }`.
nonisolated struct InvoiceCardChargeResponse: Decodable, Sendable {
    var invoice: Invoice?
    var cardCharge: CardChargeResult?
}

/// Preview and Send for one invoice at a time.
///
/// Send: fetch the invoice fresh (for its email, total, and status), download the PDF from the server,
/// then open Mail with the PDF attached. Without a Mail account it falls back to the share sheet and asks
/// "Did you send it?" afterwards. Sent invoices are marked with `PATCH /invoices/{id}`, which can charge
/// the card on file: when it will, the amount and card are confirmed before Mail opens, and the card
/// result is shown afterwards with Try again (only ever on a tap, never automatically).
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

    /// "Charge $X to Visa ending 1111?" before something that charges the card.
    struct CardPrompt: Identifiable {
        enum Next {
            /// Open Mail (or the share sheet) for this invoice.
            case compose(deliveryTitle: String?)
            /// Mark it sent (Mark as Sent, or Mail already sent it from another screen).
            case markSent
            /// `POST /invoices/{id}/charge-card` (Try again).
            case chargeCard
        }

        let id = UUID()
        let invoice: Invoice
        let next: Next

        var amount: String { Fmt.invoiceMoney(invoice.due) }
        var cardName: String { invoice.card?.label?.nilIfBlank ?? "the card on file" }

        var title: String {
            switch next {
            case .chargeCard: "Charge \(amount) to \(cardName)?"
            case .compose, .markSent: "Sending charges \(amount) to \(cardName)"
            }
        }

        var message: String {
            switch next {
            case .chargeCard:
                "Only the amount due on invoice \(invoice.numberLabel) is charged."
            case .compose:
                "Invoice \(invoice.numberLabel) uses the card on file. Once the email is sent and the invoice is "
                    + "marked sent, \(amount) is charged to \(cardName)."
            case .markSent:
                "Marking invoice \(invoice.numberLabel) sent charges \(amount) to \(cardName)."
            }
        }

        var button: String {
            switch next {
            case .chargeCard: "Charge \(amount)"
            case .compose: "Continue to Email"
            case .markSent: "Mark Sent and Charge \(amount)"
            }
        }
    }

    /// A `card_charge` from sending or charging, shown with Try again when it was declined or Square
    /// couldn't be reached.
    struct CardResult: Identifiable {
        let id = UUID()
        let invoice: Invoice
        let result: CardChargeResult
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
    var cardPrompt: CardPrompt?
    /// Shown as a sheet unless `onCardCharge` handles it.
    var cardResult: CardResult?

    /// Called after the invoice changed, with a short confirmation to show (nil: just reload).
    var onChanged: ((String?) -> Void)?
    /// Called with the server's copy after marking sent or charging.
    var onSaved: ((Invoice) -> Void)?
    /// Shows a `card_charge` on the screen itself (the delivery screens). Without it a sheet shows it.
    var onCardCharge: ((CardChargeResult) -> Void)?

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
            try await composeOrConfirm(invoice, deliveryTitle: deliveryTitle)
        }
    }

    func confirmResend(_ prompt: ResendPrompt) {
        run("Getting the PDF…") { [self] in
            // Fetch again so the PDF and total are current.
            let fresh = try await api.invoice(id: prompt.invoice.id)
            try await composeOrConfirm(fresh, deliveryTitle: prompt.deliveryTitle)
        }
    }

    /// Asks first when sending will charge the card, otherwise opens Mail.
    private func composeOrConfirm(_ invoice: Invoice, deliveryTitle: String?) async throws {
        if Self.sendingChargesCard(invoice) {
            cardPrompt = CardPrompt(invoice: invoice, next: .compose(deliveryTitle: deliveryTitle))
        } else {
            try await compose(invoice, deliveryTitle: deliveryTitle)
        }
    }

    /// The card prompt was confirmed.
    func confirmCard(_ prompt: CardPrompt) {
        switch prompt.next {
        case .compose(let deliveryTitle):
            run("Getting the PDF…") { [self] in
                try await compose(prompt.invoice, deliveryTitle: deliveryTitle)
            }
        case .markSent:
            markSent(prompt.invoice)
        case .chargeCard:
            chargeCard(prompt.invoice)
        }
    }

    // MARK: - The card on file

    /// Marking this invoice sent charges the delivery's card (`held` or `saved`) for what's due. The server
    /// only charges when a draft becomes sent, so an invoice already sent is emailed again with no card
    /// prompt (Charge card is the way to charge it then).
    static func sendingChargesCard(_ invoice: Invoice) -> Bool {
        guard ["held", "saved"].contains(invoice.card?.status ?? "") else { return false }
        guard invoice.statusKind == .draft else { return false }
        return (invoice.due ?? 0) > 0
    }

    /// Delivery invoices (and any with a card) are marked sent online, never through the outbox, so the
    /// card result can be shown and a charge never happens later on its own.
    static func sendsOnline(_ invoice: Invoice) -> Bool {
        invoice.deliveryId?.nilIfBlank != nil || invoice.card != nil
    }

    /// Mark as Sent from a list or editor: confirms the card first when sending will charge it.
    /// `reopening` is Reopen as Sent on a paid invoice.
    func markSentAsking(_ invoice: Invoice, reopening: Bool = false) {
        guard !isBusy else { return }
        run("Checking the invoice…") { [self] in
            // Fresh, so the amount and card in the prompt are current.
            let fresh = (try? await api.invoice(id: invoice.id)) ?? invoice
            if Self.sendingChargesCard(fresh) {
                cardPrompt = CardPrompt(invoice: fresh, next: .markSent)
            } else if fresh.statusKind != .paid || reopening {
                busyMessage = "Marking sent…"
                try await markSentWork(fresh)
            }
        }
    }

    /// Try again after a declined card or Square error: confirms the amount and card first.
    func retryCharge(_ invoice: Invoice) {
        run("Checking the invoice…") { [self] in
            let fresh = try await api.invoice(id: invoice.id)
            cardPrompt = CardPrompt(invoice: fresh, next: .chargeCard)
        }
    }

    /// `POST /invoices/{id}/charge-card`. Charges only the balance, and only after a tap.
    private func chargeCard(_ invoice: Invoice) {
        run("Charging the card…") { [self] in
            do {
                let response: InvoiceCardChargeResponse = try await api.send(
                    "POST", "/invoices/\(invoice.id)/charge-card", body: [:])
                var updated = response.invoice
                if updated == nil { updated = try? await api.invoice(id: invoice.id) }
                let current = updated ?? invoice
                saved(current)
                if let result = response.cardCharge { show(result, invoice: current) }
                onChanged?(nil)
            } catch let error as APIError where Self.isUnconfirmed(error) {
                errorMessage = "Couldn't confirm this went through. The invoice was reloaded, so check it "
                    + "before trying again."
                await reloadAfterLostAnswer(invoice)
            } catch let error as APIError where error.isOffline {
                errorMessage = "Charging the card needs signal. Nothing was charged, so try again once you're online."
            }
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
    /// shouldn't undo the payment). The card prompt (when it applies) was already confirmed.
    func markSent(_ invoice: Invoice) {
        if invoice.statusKind == .paid {
            onChanged?("Invoice \(invoice.numberLabel) sent (still marked Paid)")
            return
        }
        markSentNow(invoice)
    }

    private func markSentNow(_ invoice: Invoice) {
        run("Marking sent…") { [self] in
            try await markSentWork(invoice)
        }
    }

    private func markSentWork(_ invoice: Invoice) async throws {
        // Edits still waiting in the outbox go first, so the card is charged the right amount.
        try await waitForUploads(invoice)
        var body: JSONBody = ["status": "sent"]
        if let email = invoice.sentTo?.nilIfBlank ?? invoice.billToEmail?.nilIfBlank { body["sent_to"] = email }
        do {
            let response: InvoiceSentResponse = try await api.send("PATCH", "/invoices/\(invoice.id)", body: body)
            saved(response.invoice)
            if let result = response.cardCharge { show(result, invoice: response.invoice) }
            onChanged?(response.invoice.statusKind == .paid
                       ? "Invoice \(invoice.numberLabel) sent and paid"
                       : "Invoice \(invoice.numberLabel) marked sent")
        } catch let error as APIError where Self.isUnconfirmed(error) {
            errorMessage = "Couldn't confirm this went through. The invoice was reloaded, so check it "
                + "before trying again."
            await reloadAfterLostAnswer(invoice)
        } catch let error as APIError where error.isOffline {
            errorMessage = "Marking invoice \(invoice.numberLabel) sent needs signal. Nothing was changed, so "
                + "try again once you're online."
        }
    }

    /// Waits (up to 20 seconds) for this invoice's queued edits to reach the portal.
    private func waitForUploads(_ invoice: Invoice) async throws {
        let store = InvoiceStore.shared
        guard !store.pendingItems(for: invoice).isEmpty else { return }
        Outbox.shared.resume()
        let deadline = Date.now.addingTimeInterval(20)
        while Date.now < deadline, !store.pendingItems(for: invoice).isEmpty, Connectivity.shared.isOnline {
            try await Task.sleep(for: .milliseconds(500))
        }
        if !store.pendingItems(for: invoice).isEmpty {
            throw APIError.server(status: 409, message: "Changes to invoice \(invoice.numberLabel) are still "
                + "waiting to upload. Nothing was sent. Try again once they've gone through (see the outbox).")
        }
    }

    private func saved(_ invoice: Invoice) {
        let store = InvoiceStore.shared
        if store.invoice(id: invoice.id) != nil, store.pendingItems(for: invoice).isEmpty {
            store.serverSaved(invoice, clientRef: invoice.clientRef)
        }
        onSaved?(invoice)
    }

    private func show(_ result: CardChargeResult, invoice: Invoice) {
        if let onCardCharge {
            onCardCharge(result)
        } else {
            cardResult = CardResult(invoice: invoice, result: result)
        }
    }

    /// A timeout, a connection lost after sending, an unreadable answer or a server failure (5xx).
    private static func isUnconfirmed(_ error: APIError) -> Bool {
        error.mayHaveReachedServer || (error.status ?? 0) >= 500
    }

    /// Reloads the invoice (and the screen) after an answer was lost, before another try is allowed.
    private func reloadAfterLostAnswer(_ invoice: Invoice) async {
        busyMessage = "Reloading…"
        if let fresh = try? await api.invoice(id: invoice.id) {
            saved(fresh)
            if cardResult?.invoice.id == fresh.id, let result = cardResult?.result {
                cardResult = CardResult(invoice: fresh, result: result)
            }
        }
        onChanged?(nil)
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
                flow.cardPrompt?.title ?? "",
                isPresented: Binding(get: { flow.cardPrompt != nil }, set: { if !$0 { flow.cardPrompt = nil } }),
                presenting: flow.cardPrompt
            ) { prompt in
                Button(prompt.button) { flow.confirmCard(prompt) }
                Button("Cancel", role: .cancel) {}
            } message: { prompt in
                Text(prompt.message)
            }
            .sheet(item: $flow.cardResult) { card in
                InvoiceCardResultSheet(flow: flow, card: card)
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

/// The card result after sending or charging, with Try again for a declined card or a Square error.
private struct InvoiceCardResultSheet: View {
    let flow: InvoiceFlow
    let card: InvoiceFlow.CardResult

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    CardChargeResultView(result: card.result, isBusy: flow.isBusy) {
                        dismiss()
                        flow.retryCharge(card.invoice)
                    }
                }
                .brandRow()
                Section {
                    LabeledContent("Invoice", value: card.invoice.numberLabel)
                    LabeledContent("Amount due", value: Fmt.invoiceMoney(card.invoice.due))
                }
                .brandRow()
            }
            .listStyle(.insetGrouped)
            .brandListBackground()
            .navigationTitle("Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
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
