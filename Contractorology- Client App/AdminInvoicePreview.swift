#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (InvoicePreview.swift): the portal's PDF of the invoice with Email
// (Mail with the PDF attached), Share, Save, Print and Copy pay link.

import MessageUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct InvoicePreviewSheet: View {
    /// The invoice's `client_ref` (used to find it once a new invoice has been saved).
    let clientRef: String?
    /// The portal's id, when it's already known.
    let invoiceID: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(AppSession.self) private var session

    @State private var invoice: Invoice?
    @State private var pdfURL: URL?
    @State private var pdfData: Data?
    @State private var waitingMessage: String?
    @State private var problem: String?
    @State private var exporting = false
    @State private var mailDraft: InvoiceFlow.MailDraft?
    @State private var mailUnavailableMessage: String?
    @State private var errorMessage: String?
    @State private var copiedNotice = false
    /// Marks delivery invoices sent online and shows the card result.
    @State private var flow = InvoiceFlow()
    /// Sending this draft charges the card on file: confirmed before Mail opens.
    @State private var cardConfirm: Invoice?
    /// The load started by the pay link switch (a newer switch cancels the older one).
    @State private var reloadTask: Task<Void, Never>?

    private var store: InvoiceStore { .shared }

    private var fileName: String {
        invoice?.pdfFilename ?? "Invoice.pdf"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let problem {
                    Label(problem, systemImage: "clock")
                        .font(.footnote)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.15))
                }
                if let pdfURL {
                    PDFKitView(url: pdfURL)
                        .ignoresSafeArea(edges: .bottom)
                } else if let waitingMessage {
                    ProgressView(waitingMessage)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if problem != nil {
                    Spacer()
                    Button("Try Again") { Task { await load() } }
                        .buttonStyle(PrimaryButtonStyle(compact: true))
                    Spacer()
                } else {
                    Spacer()
                }
            }
            .background(Color(white: 0.93))
            .navigationTitle(invoice?.number.map { "Invoice #\(String($0))" } ?? "New Invoice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 12) {
                        Button("Email", systemImage: "envelope") { emailInvoice() }
                            .disabled(pdfData == nil)
                            .accessibilityIdentifier("emailInvoiceButton")
                        if let pdfURL {
                            ShareLink(item: pdfURL) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                        }
                        Menu {
                            Button("Save PDF", systemImage: "folder") { exporting = true }
                                .disabled(pdfData == nil)
                            Button("Print", systemImage: "printer") {
                                if let pdfURL { printInvoice(url: pdfURL) }
                            }
                            .disabled(pdfURL == nil)
                            if let payURL = invoice?.payUrl?.nilIfBlank {
                                Button("Copy pay link", systemImage: "link") {
                                    UIPasteboard.general.string = payURL
                                    copiedNotice = true
                                }
                            }
                            if let shown = invoice ?? currentInvoice(),
                               shown.statusKind == .draft || shown.statusKind == .sent {
                                Toggle("Show pay link", systemImage: "creditcard", isOn: payLinkBinding(shown))
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .accessibilityLabel("More")
                        }
                    }
                }
            }
            .task { await load() }
            .onDisappear { reloadTask?.cancel() }
            .fileExporter(
                isPresented: $exporting,
                document: InvoicePDFFile(data: pdfData ?? Data()),
                contentType: .pdf,
                defaultFilename: (fileName as NSString).deletingPathExtension
            ) { result in
                if case .failure(let error) = result {
                    errorMessage = "The PDF couldn't be saved: \(error.localizedDescription)"
                }
            }
            .sheet(item: $mailDraft) { draft in
                MailComposeView(draft: draft) { result, error in
                    mailDraft = nil
                    switch result {
                    case .sent:
                        // Emailing a draft sends it: mark it Sent (a Paid or Sent invoice is left as is).
                        // Delivery invoices go online (it can charge the card); others through the outbox.
                        if let invoice, invoice.statusKind == .draft {
                            if InvoiceFlow.sendsOnline(invoice) {
                                flow.markSent(invoice)
                            } else {
                                store.setStatus(.sent, on: invoice, rate: FinanceSettingsStore.shared.dayRate)
                            }
                        }
                    case .failed:
                        errorMessage = error?.localizedDescription ?? "The email couldn't be sent."
                    default:
                        break
                    }
                }
                .ignoresSafeArea()
            }
            .alert(
                "Can't Open Mail",
                isPresented: Binding(get: { mailUnavailableMessage != nil }, set: { if !$0 { mailUnavailableMessage = nil } })
            ) {
                Button("OK") {}
            } message: {
                Text(mailUnavailableMessage ?? "")
            }
            .alert("Pay link copied", isPresented: $copiedNotice) {
                Button("OK") {}
            }
            .alert(
                cardConfirm.map { "Sending charges \(Fmt.invoiceMoney($0.due)) to \(Self.cardName($0))" } ?? "",
                isPresented: Binding(get: { cardConfirm != nil }, set: { if !$0 { cardConfirm = nil } }),
                presenting: cardConfirm
            ) { invoice in
                Button("Continue to Email") { openMail(invoice) }
                Button("Cancel", role: .cancel) {}
            } message: { invoice in
                Text("Invoice \(invoice.numberLabel) uses the card on file. Once the email is sent and the invoice is "
                     + "marked sent, \(Fmt.invoiceMoney(invoice.due)) is charged to \(Self.cardName(invoice)).")
            }
            .modifier(InvoiceFlowModifier(flow: flow))
            .onAppear {
                flow.onChanged = { _ in
                    reloadTask?.cancel()
                    reloadTask = Task { await load() }
                }
            }
            .errorAlert($errorMessage)
        }
    }

    // MARK: Loading

    /// Waits for the invoice's queued changes to reach the portal (so the PDF matches the screen), then
    /// downloads the portal's PDF.
    private func load() async {
        problem = nil
        waitingMessage = "Saving to the portal…"
        defer { waitingMessage = nil }

        Outbox.shared.resume()
        let deadline = Date.now.addingTimeInterval(25)
        while Date.now < deadline, !Task.isCancelled {
            guard let current = currentInvoice() else { break }
            let waiting = store.pendingItems(for: current)
            if waiting.isEmpty { break }
            if waiting.contains(where: \.isBlocked) {
                problem = "The portal refused a change to this invoice. Open More > Outbox to fix or discard it."
                return
            }
            if !Connectivity.shared.isOnline { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        // A newer load (from the pay link switch) took over.
        if Task.isCancelled { return }

        guard let current = currentInvoice(), !current.isNumberPending,
              !current.id.hasPrefix(InvoiceDraft.localPrefix) else {
            problem = "Number pending. This invoice can be saved, shared or emailed once the portal gives it a number."
            return
        }
        if !store.pendingItems(for: current).isEmpty {
            problem = "Changes to this invoice haven't reached the portal yet, so the PDF may not show them."
        }

        waitingMessage = "Getting the PDF from the portal…"
        do {
            // Fresh copy for the pay link and email.
            if let fresh = try? await APIClient.shared.invoice(id: current.id), store.pendingItems(for: current).isEmpty {
                store.serverSaved(fresh, clientRef: current.clientRef)
            }
            invoice = store.invoice(id: current.id) ?? current
            let url = try await APIClient.shared.invoicePDF(id: current.id, number: current.number)
            pdfData = try Data(contentsOf: url)
            pdfURL = url
        } catch {
            if Task.isCancelled { return }
            invoice = current
            problem = userMessage(for: error) ?? "The PDF couldn't be loaded."
        }
    }

    /// "Show pay link": shows the new value right away, queues it through the outbox (works offline),
    /// then loads again so the PDF and Copy pay link match.
    private func payLinkBinding(_ shown: Invoice) -> Binding<Bool> {
        Binding {
            shown.isPayOnline
        } set: { newValue in
            guard newValue != shown.isPayOnline else { return }
            let target = currentInvoice() ?? shown
            store.updateFields(["pay_online": newValue], on: target)
            var updated = store.invoice(id: target.id) ?? target
            updated.payOnline = FlexBool(newValue)
            if !newValue { updated.payUrl = nil }
            invoice = updated
            reloadTask?.cancel()
            reloadTask = Task { await load() }
        }
    }

    private func currentInvoice() -> Invoice? {
        if let clientRef, let found = store.invoice(clientRef: clientRef) { return found }
        if let invoiceID { return store.invoice(id: invoiceID) }
        return nil
    }

    // MARK: Email

    /// Opens a new email to the client with the PDF attached (the invoice app's subject and message).
    private func emailInvoice() {
        guard let invoice, pdfData != nil, invoice.number != nil else { return }
        guard MFMailComposeViewController.canSendMail() else {
            mailUnavailableMessage = "Mail isn't set up on this device. Use Share to send the PDF with another email app."
            return
        }
        // Emailing a draft marks it sent, which charges the card on file: confirm the amount and card first.
        if invoice.statusKind == .draft && InvoiceFlow.sendingChargesCard(invoice) {
            cardConfirm = invoice
        } else {
            openMail(invoice)
        }
    }

    private static func cardName(_ invoice: Invoice) -> String {
        invoice.card?.label?.nilIfBlank ?? "the card on file"
    }

    private func openMail(_ invoice: Invoice) {
        guard let pdfData, let number = invoice.number else { return }
        let business = FinanceSettingsStore.shared.business
        let client = session.clients.client(id: invoice.companyId)
        let to = invoice.billToEmail?.nilIfBlank
            ?? client?.billingEmail?.nilIfBlank
            ?? (invoice.companyId == nil ? InvoiceDefaults.clientEmails : nil)
        mailDraft = InvoiceFlow.MailDraft(
            invoice: invoice,
            recipients: InvoiceDefaults.recipients(to),
            subject: Self.emailSubject(number: number, business: business),
            body: Self.emailBody(invoice, number: number, business: business),
            pdf: pdfData
        )
    }

    static func emailSubject(number: Int, business: BusinessInfo) -> String {
        "Invoice #\(number) from \((business.name?.nilIfBlank ?? "Contractorology").capitalized)"
    }

    static func emailBody(_ invoice: Invoice, number: Int, business: BusinessInfo) -> String {
        var period = ""
        if let start = PortalDay.date(invoice.periodStart), let end = PortalDay.date(invoice.periodEnd) {
            period = " for service \((min(start, end)..<max(start, end)).formatted(.interval.month(.abbreviated).day().year()))"
        }
        let signature = [business.owner, business.name?.capitalized, business.phone]
            .compactMap { $0?.nilIfBlank }
            .joined(separator: "\n")
        let due = invoice.dueDay.map { $0.formatted(.dateTime.month(.abbreviated).day().year()) } ?? ""
        return """
        Hello,

        Attached is invoice #\(number)\(period). The total is \((invoice.total ?? 0).formatted(.currency(code: "USD"))), due \(due).

        Thank you,
        \(signature)
        """
    }

    // MARK: Print

    private func printInvoice(url: URL) {
        guard UIPrintInteractionController.isPrintingAvailable else {
            errorMessage = "Printing isn't available on this device."
            return
        }
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = invoice?.number.map { "Invoice #\($0)" } ?? "Invoice"
        controller.printInfo = info
        controller.printingItem = url
        controller.present(animated: true, completionHandler: nil)
    }
}

/// The PDF for Save PDF (Files).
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
#endif
