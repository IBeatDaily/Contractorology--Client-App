#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
//
// API.md "Arrived and waiting time", "Added charges, balances and the card on file" and "Cancelling, and
// the late cancellation charge": the waiting card, added charges, card charge results and the Payment
// screen. Everything here needs signal and goes straight to the server, never through the outbox, and a
// card is only ever charged when Brandon taps (never retried automatically).

import SwiftUI
import UIKit

// MARK: - Request and response bodies

/// `POST /deliveries/{id}/wait-charge`. Both 0 means no charge.
nonisolated struct WaitChargeRequest: Encodable, Sendable {
    let pickupMinutes: Int
    let dropoffMinutes: Int
    /// `false` keeps the waiting charge off the card on file. Left out when no card is involved.
    var chargeCard: Bool?
}

/// `POST /deliveries/{id}/charges`: overnight hold or something else.
nonisolated struct AddChargeRequest: Encodable, Sendable {
    let type: String
    var nights: Int?
    var redelivery: Bool?
    var label: String?
    var amount: Double?
    var chargeCard: Bool?
    /// Made when the Add a charge form opens and sent again on every retry, so it's never added twice.
    let clientId: String
}

/// `{ "delivery", "charges", "card_charge" }` (any of them may be missing).
nonisolated struct DeliveryChangeResponse: Decodable, Sendable {
    var delivery: Delivery?
    var charges: [DeliveryCharge]?
    var cardCharge: CardChargeResult?
}

// MARK: - Delivery helpers

extension Delivery {
    /// Waiting is shown for timed customers once Brandon arrived somewhere (or it was decided).
    var showsWaiting: Bool {
        guard !isDayRate, statusKind != .cancelled else { return false }
        return waitCharge != nil || [wait?.pickup, wait?.dropoff].contains { $0?.hasTime == true }
    }

    /// Waiting time that costs something was recorded but nothing was chosen yet (Add $X or No charge).
    /// A short stop with no suggested charge never holds up sending or charging.
    var waitingUndecided: Bool {
        showsWaiting && wait?.decided?.value != true && waitCharge == nil && (wait?.suggestedCharge ?? 0) > 0
    }

    var isWaitDecided: Bool { wait?.decided?.value == true || waitCharge != nil }

    /// The invoice went out (sent or paid): waiting can't change any more, added charges can't be deleted.
    var invoiceWasSent: Bool { invoice?.statusKind.wasSent ?? false }

    /// The server's rule: waiting and overnight charges added now go on the card right away only when
    /// `card_for_extras` is true and the invoice is paid.
    var cardTakesExtras: Bool {
        cardForExtras?.value == true && invoice?.statusKind == .paid
    }

    /// The invoice went out but isn't paid: a new charge is added to it and asked for with it.
    var extrasGoOnInvoice: Bool { invoice?.statusKind == .sent }

    var cardName: String { cardLabel?.nilIfBlank ?? "the card on file" }
}

extension DeliveryWaitStop {
    var hasTime: Bool { arrivedAt?.nilIfBlank != nil || minutes != nil || billedMinutes != nil }
}

extension DeliveryInvoiceSummary {
    /// What's still owed (`amount_due`), or the total from a server that doesn't send it yet.
    var due: Double? { amountDue ?? total }
}

extension Invoice {
    var due: Double? { amountDue ?? total }
}

// MARK: - Waiting card

/// Minutes and the suggested charge for each stop, editable, then Add $X for waiting or No charge.
/// Nothing is billed until one of those is tapped.
struct WaitingCard: View {
    let delivery: Delivery
    let rates: RateWaiting
    let isBusy: Bool
    /// Pickup minutes, drop off minutes, and whether to charge the card (nil when no card is involved).
    let onDecide: (Int, Int, Bool?) -> Void

    @State private var pickupText = ""
    @State private var dropoffText = ""
    @State private var chargeCard = true
    @State private var confirmCard = false

    private var pickup: DeliveryWaitStop? { delivery.wait?.pickup }
    private var dropoff: DeliveryWaitStop? { delivery.wait?.dropoff }
    private var pickupMinutes: Int { Self.minutes(pickupText) }
    private var dropoffMinutes: Int { Self.minutes(dropoffText) }
    private var charge: Double {
        rates.charge(minutes: Double(pickupMinutes)) + rates.charge(minutes: Double(dropoffMinutes))
    }
    /// Until the invoice is sent (or once more after it went out if it was never decided).
    private var canChange: Bool { !delivery.isWaitDecided || !delivery.invoiceWasSent }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if pickup?.hasTime == true || delivery.isWaitDecided {
                stopRow("Pickup", stop: pickup, text: $pickupText)
            }
            if dropoff?.hasTime == true {
                stopRow("Drop off", stop: dropoff, text: $dropoffText)
            }

            Text(ruleText)
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)

            decisionLine

            if canChange {
                if delivery.cardTakesExtras {
                    Toggle(isOn: $chargeCard) {
                        Text("Charge \(delivery.cardName) now")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(Brand.tint)
                    Text(chargeCard
                         ? "The invoice was paid by card, so this goes on \(delivery.cardName) right away."
                         : "It's added to the invoice and asked for with the pay link.")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                } else if delivery.extrasGoOnInvoice {
                    Text("The invoice was sent but isn't paid, so this is added to the invoice.")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }

                Button {
                    if delivery.cardTakesExtras && chargeCard {
                        confirmCard = true
                    } else {
                        decide(charge: true)
                    }
                } label: {
                    Label("Add \(Fmt.money(charge)) for waiting", systemImage: "plus.circle.fill")
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(isBusy || charge <= 0)
                .accessibilityIdentifier("addWaitingButton")

                Button {
                    decide(charge: false)
                } label: {
                    Text("No charge")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Brand.tint)
                .disabled(isBusy)
                .accessibilityIdentifier("noWaitingChargeButton")
            }
        }
        .padding(.vertical, 4)
        .onAppear(perform: fill)
        .onChange(of: delivery.wait) { _, _ in fill() }
        .onChange(of: delivery.waitCharge) { _, _ in fill() }
        .confirmationDialog(
            "Add \(Fmt.money(charge)) for waiting?",
            isPresented: $confirmCard,
            titleVisibility: .visible
        ) {
            Button("Add and Charge \(Fmt.money(charge))") { decide(charge: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(Fmt.money(charge)) will be charged to \(delivery.cardName) now.")
        }
    }

    private func stopRow(_ title: String, stop: DeliveryWaitStop?, text: Binding<String>) -> some View {
        let typed = Double(Self.minutes(text.wrappedValue))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.headline)
                Spacer(minLength: 8)
                if canChange {
                    TextField("0", text: text)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.body.monospacedDigit())
                        .frame(width: 64)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("\(title) waiting minutes")
                } else {
                    Text(text.wrappedValue.isEmpty ? "0" : text.wrappedValue)
                        .font(.body.monospacedDigit())
                }
                Text("min")
                    .foregroundStyle(Brand.secondaryText)
            }
            Text("Suggested \(Fmt.money(Self.suggested(stop: stop, typed: typed, rates: rates)))")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
            if stop?.estimated?.value == true {
                Label("Includes loading time: Loading started wasn't tapped.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(Color(hex: 0xC26A00))
            }
        }
    }

    @ViewBuilder
    private var decisionLine: some View {
        if let decided = delivery.waitCharge, delivery.isWaitDecided {
            Label(decided > 0 ? "Added \(Fmt.money(decided)) for waiting" : "No charge for waiting",
                  systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
            if !canChange {
                Text("The invoice was sent, so this can't be changed.")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        } else {
            Label("Not decided. Nothing is billed until you choose.", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(hex: 0xC26A00))
        }
    }

    private var ruleText: String {
        let free = Int(rates.freeMinutes ?? 30)
        let block = Int(rates.blockMinutes ?? 15)
        return "First \(free) minutes at each stop are free, then \(Fmt.money(rates.price ?? 15)) per \(block) minutes or part of it."
    }

    private func decide(charge: Bool) {
        let card: Bool? = delivery.cardTakesExtras && charge ? chargeCard : nil
        if charge {
            onDecide(pickupMinutes, dropoffMinutes, card)
        } else {
            onDecide(0, 0, nil)
        }
    }

    /// The server's suggestion while the minutes are as measured, otherwise `rates.waiting` on the typed ones.
    private static func suggested(stop: DeliveryWaitStop?, typed: Double, rates: RateWaiting) -> Double {
        if let server = stop?.suggestedCharge, let measured = stop?.minutes, measured.rounded() == typed {
            return server
        }
        return rates.charge(minutes: typed)
    }

    /// Billed minutes once decided, otherwise the measured minutes.
    private func fill() {
        pickupText = Self.text(pickup?.billedMinutes ?? pickup?.minutes)
        dropoffText = Self.text(dropoff?.billedMinutes ?? dropoff?.minutes)
        chargeCard = true
    }

    private static func text(_ minutes: Double?) -> String {
        minutes.map { String(Int($0.rounded())) } ?? ""
    }

    private static func minutes(_ text: String) -> Int {
        max(0, Int(text.filter(\.isNumber)) ?? 0)
    }
}

// MARK: - Added charges

/// The added charges with Delete (until the invoice is sent), and Add a charge.
struct AddedChargesRows: View {
    let charges: [DeliveryCharge]
    let canDelete: Bool
    let canAdd: Bool
    let isBusy: Bool
    let onAdd: () -> Void
    let onDelete: (DeliveryCharge) -> Void

    var body: some View {
        if charges.isEmpty {
            Text("No added charges")
                .foregroundStyle(Brand.secondaryText)
        }
        ForEach(charges) { charge in
            HStack {
                Text(charge.label?.nilIfBlank ?? (charge.type == "overnight" ? "Overnight hold" : "Charge"))
                Spacer(minLength: 8)
                Text(Fmt.invoiceMoney(charge.amount))
                    .monospacedDigit()
                if canDelete {
                    Button(role: .destructive) {
                        onDelete(charge)
                    } label: {
                        Image(systemName: "trash")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityLabel("Delete \(charge.label ?? "charge")")
                }
            }
        }
        if canAdd {
            Button(action: onAdd) {
                Label("Add a charge", systemImage: "plus.circle")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(Brand.tint)
            .disabled(isBusy)
            .accessibilityIdentifier("addChargeButton")
        }
    }
}

/// Overnight hold (nights, and the next day's drop off) or Something else (label and amount).
///
/// After a lost connection the fields lock, so Try again sends exactly the same charge with the same
/// `client_id` (the server never adds it twice). An error answer (400, 409) saved nothing, so the form
/// unlocks with a new `client_id`.
struct AddChargeSheet: View {
    let delivery: Delivery
    /// `rates.overnight` (price per night by load type), when the rates loaded.
    let overnightRates: RateOvernight?
    /// Sends the charge.
    let onSubmit: (AddChargeRequest) async -> AdminDeliveryDetailModel.AddChargeOutcome

    private enum Kind: String, CaseIterable, Identifiable {
        case overnight
        case other
        var id: String { rawValue }
        var label: String { self == .overnight ? "Overnight hold" : "Something else" }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var kind = Kind.overnight
    @State private var nights = 1
    @State private var redelivery = false
    @State private var label = ""
    @State private var amountText = ""
    /// On by default for overnight, off for something else.
    @State private var chargeCard = true
    @State private var confirmCard = false
    @State private var isSaving = false
    /// Made when the form opens and reused on every retry, so the charge is never added twice. A new one
    /// is made only after the server refused the charge.
    @State private var clientID = UUID().uuidString.lowercased()
    /// The charge that may have been saved (no answer came back). While set, the fields are locked and
    /// Try again sends exactly this.
    @State private var unconfirmed: AddChargeRequest?

    private var isLocked: Bool { unconfirmed != nil }

    private var amount: Double? {
        Double(amountText.trimmed.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: ""))
    }

    private var isValid: Bool {
        kind == .overnight || (!label.trimmed.isEmpty && (amount ?? 0) > 0)
    }

    private var cardApplies: Bool { delivery.cardTakesExtras }

    /// The price per night for this delivery's load type.
    private var pricePerNight: Double? {
        guard let type = delivery.loadType.flatMap(LoadType.init(rawValue:)) else { return nil }
        return overnightRates?.price(for: type)
    }

    private var overnightTotal: Double? { pricePerNight.map { $0 * Double(nights) } }

    /// "2 nights × $75 = $150", or nil when the price isn't known.
    private var overnightLine: String? {
        guard let pricePerNight, let overnightTotal else { return nil }
        return "\(nights) \(nights == 1 ? "night" : "nights") × \(Fmt.money(pricePerNight)) = \(Fmt.money(overnightTotal))"
    }

    private let redeliveryNote = "The next day drop off is added at its zone price too."

    var body: some View {
        NavigationStack {
            Form {
                if isLocked {
                    Section {
                        Label("Couldn't confirm this charge was added. The fields are locked so Try again sends "
                              + "exactly the same charge, and it's never added twice.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Color(hex: 0xC26A00))
                    }
                }

                Picker("Charge", selection: $kind) {
                    ForEach(Kind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .disabled(isLocked)

                if kind == .overnight {
                    Section {
                        Stepper("\(nights) \(nights == 1 ? "night" : "nights")", value: $nights, in: 1...14)
                        Toggle("Bill the next day drop off too", isOn: $redelivery)
                            .tint(Brand.tint)
                        if let overnightTotal {
                            LabeledContent("Overnight total") {
                                Text(Fmt.money(overnightTotal))
                                    .monospacedDigit()
                                    .fontWeight(.semibold)
                            }
                            .accessibilityIdentifier("overnightTotal")
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            if let overnightLine {
                                Text(overnightLine)
                            } else {
                                Text("Priced from the rate sheet for this load type.")
                            }
                            if redelivery {
                                Text(redeliveryNote)
                            } else {
                                Text("Turn on the next day drop off when the site couldn't take the load.")
                            }
                        }
                    }
                    .disabled(isLocked)
                } else {
                    Section {
                        TextField("What it's for, like Toll", text: $label)
                            .textInputAutocapitalization(.sentences)
                        TextField("Amount", text: $amountText)
                            .keyboardType(.decimalPad)
                    }
                    .disabled(isLocked)
                }

                if cardApplies {
                    Section {
                        Toggle("Charge \(delivery.cardName) now", isOn: $chargeCard)
                            .tint(Brand.tint)
                            .disabled(isLocked)
                    } footer: {
                        Text(chargeCard
                             ? "The invoice was paid by card, so this charge goes on \(delivery.cardName) right away."
                             : "It's added to the invoice and asked for with the pay link.")
                    }
                } else if delivery.extrasGoOnInvoice {
                    Section {
                        Text("The invoice was sent but isn't paid, so this charge is added to the invoice.")
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                }
            }
            .navigationTitle("Add a charge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button(isLocked ? "Try Again" : "Add") {
                            if needsCardConfirm { confirmCard = true } else { submit() }
                        }
                        .fontWeight(.bold)
                        .disabled(!isValid)
                    }
                }
            }
            .onChange(of: kind) { _, newKind in chargeCard = newKind == .overnight }
            .confirmationDialog(confirmTitle, isPresented: $confirmCard, titleVisibility: .visible) {
                Button("Add and Charge Card") { submit() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(confirmMessage)
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isSaving)
    }

    /// A retry asks again when the locked charge goes on the card.
    private var needsCardConfirm: Bool {
        unconfirmed.map { $0.chargeCard == true } ?? (cardApplies && chargeCard)
    }

    private var confirmTitle: String {
        switch kind {
        case .other: "Charge \(Fmt.money(amount ?? 0)) to \(delivery.cardName)?"
        case .overnight:
            overnightTotal.map { "Charge \(Fmt.money($0)) to \(delivery.cardName)?" } ?? "Add this charge?"
        }
    }

    private var confirmMessage: String {
        switch kind {
        case .other:
            return "\(Fmt.money(amount ?? 0)) will be charged to \(delivery.cardName) now."
        case .overnight:
            var text = overnightLine.map { "Overnight hold: \($0), charged to \(delivery.cardName) now." }
                ?? "The overnight charge will be charged to \(delivery.cardName) now."
            if redelivery { text += " " + redeliveryNote }
            return text
        }
    }

    private func submit() {
        let request = unconfirmed ?? makeRequest()
        isSaving = true
        Task {
            let outcome = await onSubmit(request)
            isSaving = false
            switch outcome {
            case .added:
                dismiss()
            case .unconfirmed:
                // It may be saved: keep exactly this charge and its client_id for Try again.
                unconfirmed = request
            case .rejected:
                // The server answered with an error, so nothing was saved: a fresh charge next time.
                unconfirmed = nil
                clientID = UUID().uuidString.lowercased()
            case .notSent:
                // Never left the phone. Anything already locked stays locked.
                break
            }
        }
    }

    private func makeRequest() -> AddChargeRequest {
        var request = AddChargeRequest(type: kind.rawValue, clientId: clientID)
        switch kind {
        case .overnight:
            request.nights = nights
            request.redelivery = redelivery
            // Overnight goes on the card by default when it applies, so say no explicitly.
            request.chargeCard = cardApplies ? chargeCard : nil
        case .other:
            request.label = label.trimmed
            request.amount = amount
            // Only on the card when asked.
            request.chargeCard = cardApplies && chargeCard
        }
        return request
    }
}

// MARK: - Card charge result

/// Charged, processing, declined, or couldn't reach Square, with Try again for the last two.
struct CardChargeResultView: View {
    let result: CardChargeResult
    let isBusy: Bool
    let onTryAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.semibold))
                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                    }
                }
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(color)
            }
            if canTryAgain {
                Button(action: onTryAgain) {
                    Label("Try again", systemImage: "arrow.clockwise")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Brand.tint)
                .disabled(isBusy)
                .accessibilityIdentifier("retryCardChargeButton")
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("cardChargeResult")
    }

    private var amount: String? {
        result.amountCents.map { Fmt.invoiceMoney(Double($0) / 100) }
    }

    private var canTryAgain: Bool { result.status == "failed" || result.status == "error" }

    private var title: String {
        switch result.status {
        case "succeeded": "Charged\(amount.map { " \($0)" } ?? "") to the card"
        case "processing": "Card charge processing"
        case "failed": "Card declined"
        case "error": "Couldn't reach Square"
        case "skipped": "Nothing to charge"
        default: "Card charge: \(result.status ?? "unknown")"
        }
    }

    private var detail: String? {
        switch result.status {
        case "processing": "Square is still working on it. Check back in a minute."
        case "skipped": result.reason?.nilIfBlank
        default: result.error?.nilIfBlank
        }
    }

    private var icon: String {
        switch result.status {
        case "succeeded": "checkmark.seal.fill"
        case "processing", "skipped": "clock.fill"
        default: "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch result.status {
        case "succeeded": .green
        case "processing", "skipped": Brand.steel
        default: .red
        }
    }
}

// MARK: - Payment screen

/// The delivery's invoice: amount due (never the total), what's already paid, and how to get paid:
/// Paid in full, Charge card, or the pay link and Send invoice. A cancelled delivery with a late
/// cancellation charge uses the same screen without Set price and Add a charge.
struct DeliveryPaymentView: View {
    let model: AdminDeliveryDetailModel

    @Environment(\.dismiss) private var dismiss
    @State private var loadError: String?
    @State private var flow = InvoiceFlow()
    @State private var confirmCharge = false
    @State private var confirmRemoveFee = false
    @State private var showAddCharge = false
    @State private var chargeToDelete: DeliveryCharge?
    @State private var showDecideFirst = false
    @State private var showPrice = false
    @State private var priceText = ""
    @State private var isWorking = false
    @State private var toast: String?

    private var delivery: Delivery? { model.delivery }
    /// The full invoice, kept by the model so it's reloaded with the delivery after every change.
    private var invoice: Invoice? { model.invoice }
    private var isCancelled: Bool { delivery?.statusKind == .cancelled }
    private var due: Double { invoice?.due ?? delivery?.invoice?.due ?? 0 }
    private var paid: Double { invoice?.paidAmount ?? delivery?.invoice?.paidAmount ?? 0 }
    private var status: InvoiceStatus { invoice?.statusKind ?? delivery?.invoice?.statusKind ?? .unknown }
    private var lacksPrice: Bool { invoice?.lacksPrice ?? delivery?.invoice?.lacksPrice ?? false }
    private var isBusy: Bool { model.isUpdating || isWorking || flow.isBusy }

    private var isPaidInFull: Bool { status == .paid || (paid > 0 && due <= 0) }

    /// A card on file that can be charged now: one held, saved or declined on a draft or sent invoice, or the
    /// card already charged for a leftover balance (`card_for_extras`, the invoice sent, something still due).
    private var cardStatus: String? { invoice?.card?.status ?? delivery?.cardStatus }
    private var hasCard: Bool {
        if ["held", "saved", "failed"].contains(cardStatus ?? "") && (status == .draft || status == .sent) {
            return true
        }
        return cardStatus == "charged" && delivery?.cardForExtras?.value == true && status == .sent && due > 0
    }
    /// Sending the invoice charges the card (a hold or a saved card). Only a draft: the server charges when
    /// a draft becomes sent, so an invoice already sent is charged with Charge card instead.
    private var sendingChargesCard: Bool {
        ["held", "saved"].contains(cardStatus ?? "") && status == .draft && due > 0
    }
    private var cardName: String { invoice?.card?.label?.nilIfBlank ?? delivery?.cardName ?? "the card on file" }
    private var payURL: String? { invoice?.payUrl?.nilIfBlank ?? delivery?.invoice?.payUrl?.nilIfBlank }

    var body: some View {
        NavigationStack {
            Group {
                if let delivery, delivery.invoice != nil {
                    content(delivery)
                } else if let loadError {
                    ErrorStateView(message: loadError) { Task { await reload() } }
                } else {
                    LoadingStateView(text: "Loading invoice…")
                }
            }
            .background(Brand.background)
            .navigationTitle("Payment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await reload() }
            .modifier(InvoiceFlowModifier(flow: flow))
            .onAppear {
                flow.onChanged = { message in
                    if let message { toast = message }
                    Task { await reload() }
                }
                flow.onCardCharge = { result in model.lastCardCharge = result }
            }
            .overlay(alignment: .top) { toastView }
            .sheet(isPresented: $showAddCharge) {
                if let delivery {
                    AddChargeSheet(delivery: delivery, overnightRates: model.overnightRates) { request in
                        await model.addCharge(request)
                    }
                }
            }
            .confirmationDialog(
                "Charge \(Fmt.invoiceMoney(due)) to \(cardName)?",
                isPresented: $confirmCharge,
                titleVisibility: .visible
            ) {
                Button("Charge \(Fmt.invoiceMoney(due))") { chargeCard() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only the amount due is charged.")
            }
            .confirmationDialog(
                "Remove the late cancellation charge?",
                isPresented: $confirmRemoveFee,
                titleVisibility: .visible
            ) {
                Button("Remove Charge", role: .destructive) { removeFee() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The draft invoice is voided and any hold on the card is released.")
            }
            .confirmationDialog(
                "Delete \(chargeToDelete?.label ?? "this charge")?",
                isPresented: Binding(get: { chargeToDelete != nil }, set: { if !$0 { chargeToDelete = nil } }),
                titleVisibility: .visible,
                presenting: chargeToDelete
            ) { charge in
                Button("Delete Charge", role: .destructive) {
                    Task {
                        await model.deleteCharge(charge)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Decide waiting first", isPresented: $showDecideFirst) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Waiting time hasn't been decided. Tap Add for waiting or No charge above, then try again.")
            }
            .alert("Set price", isPresented: $showPrice) {
                TextField("Amount", text: $priceText)
                    .keyboardType(.decimalPad)
                Button("Save") { savePrice() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The invoice is rebuilt from this price.")
            }
            .errorAlert(Binding(get: { model.actionError }, set: { model.actionError = $0 }))
        }
    }

    // MARK: Content

    private func content(_ delivery: Delivery) -> some View {
        List {
            Section {
                amountRows(delivery)
            }
            .brandRow()

            if let result = model.lastCardCharge {
                Section("Card") {
                    CardChargeResultView(result: result, isBusy: isBusy) {
                        if !checkWaiting() { confirmCharge = true }
                    }
                }
                .brandRow()
            }

            if delivery.showsWaiting {
                Section("Waiting time") {
                    WaitingCard(delivery: delivery, rates: model.waitingRates, isBusy: isBusy) { pickup, dropoff, card in
                        Task {
                            await model.decideWaiting(pickupMinutes: pickup, dropoffMinutes: dropoff, chargeCard: card)
                        }
                    }
                }
                .brandRow()
            }

            if !isCancelled {
                Section("Added charges") {
                    AddedChargesRows(
                        charges: model.charges,
                        canDelete: !delivery.invoiceWasSent,
                        canAdd: true,
                        isBusy: isBusy,
                        onAdd: { showAddCharge = true },
                        onDelete: { chargeToDelete = $0 }
                    )
                }
                .brandRow()
            }

            Section {
                actions(delivery)
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .refreshable { await reload() }
    }

    @ViewBuilder
    private func amountRows(_ delivery: Delivery) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Invoice \(invoice?.number.map { "#\($0)" } ?? delivery.invoice?.number.map { "#\($0)" } ?? "")")
                .font(.title3.weight(.bold))
            InvoiceStatusBadge(status: status)
            Spacer()
        }
        Text(delivery.name)
            .font(.subheadline)
            .foregroundStyle(Brand.secondaryText)
        if isCancelled, let fee = delivery.cancelFee, fee > 0 {
            LabeledContent("Late cancellation charge", value: Fmt.invoiceMoney(fee))
        }
        VStack(alignment: .leading, spacing: 2) {
            Text("Amount due")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Brand.secondaryText)
            Text(Fmt.invoiceMoney(due))
                .font(.largeTitle.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(Brand.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("amountDue")
        if paid > 0 {
            LabeledContent("Already paid", value: Fmt.invoiceMoney(paid))
        }
        if lacksPrice && !isCancelled {
            Label("No price yet", systemImage: "exclamationmark.triangle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func actions(_ delivery: Delivery) -> some View {
        if isPaidInFull {
            Label("Paid in full", systemImage: "checkmark.seal.fill")
                .font(.title3.weight(.bold))
                .foregroundStyle(.green)
            Button {
                sharePDF()
            } label: {
                Label("Share paid invoice PDF", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(LimeButtonStyle())
            .disabled(isBusy)
        } else if status == .void {
            Text("This invoice is void.")
                .foregroundStyle(Brand.secondaryText)
        } else if lacksPrice && !isCancelled {
            Button {
                priceText = (delivery.finalPrice ?? delivery.priceEstimate).map { Fmt.editable($0) } ?? ""
                showPrice = true
            } label: {
                Label("Set price", systemImage: "dollarsign.circle.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isBusy)
        } else if hasCard {
            Button {
                if !checkWaiting() { confirmCharge = true }
            } label: {
                Label("Charge card", systemImage: "creditcard.fill")
            }
            .buttonStyle(LimeButtonStyle())
            .disabled(isBusy || due <= 0)
            .accessibilityIdentifier("chargeCardButton")
            Text("\(cardName) · \(Fmt.invoiceMoney(due))")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
            sendButton(note: sendingChargesCard
                       ? "Sending the invoice also charges \(cardName) \(Fmt.invoiceMoney(due)). You'll confirm it first."
                       : nil)
        } else {
            if let payURL {
                Button {
                    sharePayLink(payURL)
                } label: {
                    Label("Share pay link", systemImage: "link")
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(isBusy)
                .accessibilityIdentifier("sharePayLinkButton")
            } else {
                Text("No pay link on this invoice (online payment is off for it).")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            sendButton(note: nil)
        }

        if !isPaidInFull, let invoiceID = delivery.invoice?.id {
            Button {
                flow.preview(invoiceID: invoiceID)
            } label: {
                Label("Preview", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(Brand.tint)
            .disabled(isBusy)
        }

        if isCancelled, status == .draft, (delivery.cancelFee ?? 0) > 0 {
            Button(role: .destructive) {
                confirmRemoveFee = true
            } label: {
                Label("Remove this charge", systemImage: "trash")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(isBusy)
            .accessibilityIdentifier("removeCancelFeeButton")
        }
    }

    @ViewBuilder
    private func sendButton(note: String?) -> some View {
        Button {
            guard !checkWaiting(), let delivery, let invoiceID = delivery.invoice?.id else { return }
            flow.send(invoiceID: invoiceID, deliveryTitle: delivery.name)
        } label: {
            Label(status.wasSent ? "Send again" : "Send invoice", systemImage: "paperplane.fill")
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(isBusy)
        .accessibilityIdentifier("sendInvoiceButton")
        if let note {
            Text(note)
                .font(.caption)
                .foregroundStyle(Brand.secondaryText)
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Brand.navy)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Brand.lime, in: Capsule())
                .shadow(radius: 4, y: 2)
                .padding(.top, 8)
                .task(id: toast) {
                    try? await Task.sleep(for: .seconds(2))
                    withAnimation { self.toast = nil }
                }
        }
    }

    // MARK: Actions

    /// True (and asks) when waiting time still has to be decided before sending or charging.
    private func checkWaiting() -> Bool {
        guard model.delivery?.waitingUndecided == true else { return false }
        showDecideFirst = true
        return true
    }

    private func reload() async {
        await model.load()
        await reloadInvoice()
    }

    /// The full invoice (amount due, paid amount, pay link and card).
    private func reloadInvoice() async {
        guard model.delivery?.invoice?.id != nil else {
            if model.delivery != nil { loadError = "This delivery has no invoice yet." }
            return
        }
        if let error = await model.reloadInvoice(force: true) {
            // The delivery's own invoice summary is still shown.
            if model.delivery?.invoice == nil { loadError = userMessage(for: error) }
        } else {
            loadError = nil
        }
    }

    /// The model reloads the delivery and invoice after it (also when the answer was lost).
    private func chargeCard() {
        guard let invoiceID = model.delivery?.invoice?.id else { return }
        Task { await model.chargeCard(invoiceID: invoiceID) }
    }

    private func removeFee() {
        Task {
            if await model.removeCancelFee() { toast = "Charge removed" }
        }
    }

    private func savePrice() {
        let cleaned = priceText.trimmed.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "")
        guard let price = Double(cleaned), price > 0 else {
            model.actionError = "Enter a price like 325 or 152.50."
            return
        }
        Task {
            switch await model.updateFinalPrice(price) {
            case .saved:
                toast = "Price saved, invoice updated"
                await reloadInvoice()
            case .queued:
                toast = "Price saved, will upload with signal"
            case .failed:
                break
            }
        }
    }

    private func sharePayLink(_ url: String) {
        let number = invoice?.number.map { " #\($0)" } ?? ""
        let text = "Invoice\(number) from Contractorology, \(Fmt.invoiceMoney(due)) due. Pay here: \(url)"
        ShareSheet.present(items: [text]) {}
    }

    private func sharePDF() {
        guard let id = model.delivery?.invoice?.id else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let url = try await APIClient.shared.invoicePDF(id: id, number: invoice?.number)
                ShareSheet.present(items: [url]) {}
            } catch {
                model.actionError = userMessage(for: error)
            }
        }
    }
}
#endif
