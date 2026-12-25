import PDFKit
import SwiftUI
import UIKit

// The Invoices tab for a customer's account owners (`customer_admin`). Staff logins (`customer`) never
// see it: the portal answers 403 for them, and `CustomerTabView` doesn't show the tab. Drafts and voided
// invoices never come back from the portal. See "Customer invoices" in API.md.

// MARK: - Models

/// One invoice sent to the customer's company (`CustomerInvoice` in API.md).
nonisolated struct CustomerInvoice: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var number: Int?
    /// `weekly`, `delivery` or `manual`.
    var kind: String?
    /// `sent` or `paid`.
    var status: String?
    var invoiceDate: String?
    var dueDate: String?
    var periodStart: String?
    var periodEnd: String?
    var total: Double?
    var balance: Double?
    var paidAt: String?
    /// Pacific date it was paid, `YYYY-MM-DD`.
    var paidDate: String?
    var paidAmount: Double?
    var overdue: FlexBool?
    var deliveryId: String?
    /// Only while it can be paid online and is unpaid.
    var payUrl: String?
    /// `/api/company/invoices/{id}/pdf`; needs the login token.
    var pdfUrl: String?

    var isPaid: Bool { status == "paid" }
    var isOverdue: Bool { !isPaid && overdue?.value == true }
    /// What's left to pay on an unpaid invoice that's been paid in part. Nil otherwise.
    var partPaidBalance: Double? {
        guard !isPaid, let balance, let total, balance > 0.004, balance < total - 0.004 else { return nil }
        return balance
    }
    var title: String { number.map { "Invoice #\($0)" } ?? "Invoice" }
}

/// `GET /company/invoices`
nonisolated struct CustomerInvoiceList: Codable, Sendable {
    let invoices: [CustomerInvoice]
    var openBalance: Double?
    var overdueCount: Int?
}

extension APIClient {
    func companyInvoices() async throws -> CustomerInvoiceList {
        try await send("GET", "/company/invoices")
    }

    /// Downloads the invoice PDF (with the login token) to a temporary file.
    func companyInvoicePDF(_ invoice: CustomerInvoice) async throws -> URL {
        let path = invoice.pdfUrl ?? "/company/invoices/\(invoice.id)/pdf"
        return try await downloadFile(path, fallbackName: "Invoice-\(invoice.number.map(String.init) ?? invoice.id).pdf")
    }
}

private struct CustomerInvoiceRoute: Hashable {
    let invoice: CustomerInvoice
}

// MARK: - List

struct CustomerInvoicesView: View {
    @State private var list: CustomerInvoiceList?
    @State private var errorMessage: String?
    @State private var isLoading = false

    var body: some View {
        content
            .navigationTitle("Invoices")
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .navigationDestination(for: CustomerInvoiceRoute.self) { route in
                CustomerInvoicePDFView(invoice: route.invoice)
            }
            .task { await load() }
            .onAppear {
                // Back from an invoice (maybe just paid online): refresh quietly.
                if list != nil { Task { await load() } }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let list {
            List {
                Section {
                    balanceHeader(list)
                }
                .brandRow()

                if list.invoices.isEmpty {
                    Section {
                        Text("No invoices yet.")
                            .foregroundStyle(Brand.secondaryText)
                    }
                    .brandRow()
                } else {
                    Section {
                        ForEach(list.invoices) { invoice in
                            NavigationLink(value: CustomerInvoiceRoute(invoice: invoice)) {
                                CustomerInvoiceRow(invoice: invoice)
                            }
                            .accessibilityIdentifier("customerInvoiceRow-\(invoice.number ?? 0)")
                        }
                    }
                    .brandRow()
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Brand.danger)
                    }
                    .brandRow()
                }
            }
            .brandListBackground()
            .refreshable { await load() }
        } else if let errorMessage {
            ErrorStateView(message: errorMessage) { Task { await load() } }
        } else {
            LoadingStateView(text: "Loading invoices…")
        }
    }

    private func balanceHeader(_ list: CustomerInvoiceList) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Open balance")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
            Text(Fmt.money(list.openBalance ?? 0))
                .font(.largeTitle.weight(.bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let overdue = list.overdueCount, overdue > 0 {
                Label(overdue == 1 ? "1 invoice is overdue" : "\(overdue) invoices are overdue",
                      systemImage: "exclamationmark.circle.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Brand.danger)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("openBalanceHeader")
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            list = try await APIClient.shared.companyInvoices()
            errorMessage = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            errorMessage = message
        }
    }
}

// MARK: - Row

private struct CustomerInvoiceRow: View {
    let invoice: CustomerInvoice

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(invoice.title)
                    .font(.headline)
                Spacer()
                Text(Fmt.money(invoice.total))
                    .font(.headline.monospacedDigit())
            }
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    if let date = Fmt.longDay(invoice.invoiceDate) {
                        Text(date)
                    }
                    if let due = Fmt.longDay(invoice.dueDate) {
                        Text("Due \(due)")
                    }
                    if let balance = invoice.partPaidBalance {
                        Text("\(Fmt.money(balance)) left to pay")
                            .fontWeight(.semibold)
                            .foregroundStyle(invoice.isOverdue ? Brand.danger : Brand.ink)
                            .accessibilityIdentifier("customerInvoiceBalance")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
                Spacer()
                CustomerInvoiceTag(invoice: invoice)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Due, Overdue or Paid.
struct CustomerInvoiceTag: View {
    let invoice: CustomerInvoice

    var body: some View {
        let (text, fill, foreground): (String, Color, Color) = {
            if invoice.isPaid { return ("Paid", Brand.lime, Brand.navy) }
            if invoice.isOverdue { return ("Overdue", Brand.danger, .white) }
            return ("Due", Brand.steel, .white)
        }()
        Text(text)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .foregroundStyle(foreground)
            .background(Capsule().fill(fill))
    }
}

// MARK: - PDF, Share and Pay online

struct CustomerInvoicePDFView: View {
    let invoice: CustomerInvoice

    @State private var pdfURL: URL?
    @State private var errorMessage: String?
    @State private var payPage: PayPage?

    private struct PayPage: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// The pay link as a full https address (the portal may send a path).
    private var payURL: URL? {
        guard let text = invoice.payUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !invoice.isPaid else { return nil }
        let url = text.hasPrefix("/") ? URL(string: text, relativeTo: APIClient.host)?.absoluteURL : URL(string: text)
        guard let url, url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    var body: some View {
        VStack(spacing: 0) {
            if let pdfURL {
                PDFKitView(url: pdfURL)
                    .ignoresSafeArea(edges: .bottom)
            } else if let errorMessage {
                ErrorStateView(message: errorMessage) { Task { await load() } }
            } else {
                LoadingStateView(text: "Getting the PDF…")
            }
        }
        .background(Color(white: 0.93))
        .navigationTitle(invoice.title)
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let pdfURL {
                    ShareLink(item: pdfURL) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("shareInvoiceButton")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let payURL {
                Button {
                    payPage = PayPage(url: payURL)
                } label: {
                    Label("Pay online", systemImage: "creditcard")
                }
                .buttonStyle(LimeButtonStyle())
                .padding()
                .background(.bar)
                .accessibilityIdentifier("payOnlineButton")
            }
        }
        .sheet(item: $payPage) { page in
            SafariView(url: page.url)
                .ignoresSafeArea()
        }
        .task { await load() }
    }

    private func load() async {
        errorMessage = nil
        do {
            pdfURL = try await APIClient.shared.companyInvoicePDF(invoice)
        } catch {
            guard let message = userMessage(for: error) else { return }
            errorMessage = message
        }
    }
}

// MARK: - PDF view

/// Shows a PDF file (customer invoices, and the admin build's invoice previews).
struct PDFKitView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .secondarySystemBackground
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}
