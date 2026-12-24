#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Detail/DeliveryDetailView.swift). This replaces the admin
// parts of the shared DeliveryDetailView, which is now the customer screen only.

import SwiftUI
import UIKit

/// The delivery screen for a pushed `DeliveryRoute` in the admin tabs. Starts from the jobs list's copy
/// and keeps the list up to date with every change.
struct AdminDeliveryDestination: View {
    let id: String
    @Environment(JobsListModel.self) private var jobs

    var body: some View {
        AdminDeliveryDetailView(id: id, initial: jobs.delivery(withID: id)) { updated in
            jobs.apply(updated)
            jobs.refreshSoon()
        }
    }
}

/// Full delivery: pickup, drop off, details, signature, photos, history, the big button that moves the job
/// forward, and a ••• menu for less common actions.
struct AdminDeliveryDetailView: View {
    @State private var model: AdminDeliveryDetailModel

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    // Dialogs and prompts
    @State private var phoneChoice: PhoneChoice?
    @State private var showPhotoReminder = false
    @State private var showSignatureChoice = false
    @State private var showReceivedBy = false
    @State private var showUnsignedReason = false
    @State private var showCancelReason = false
    @State private var showStatusPicker = false
    @State private var showFinalPrice = false
    @State private var showDriverNotes = false
    @State private var showEdit = false
    @State private var confirmResetLink = false
    /// Shared text for whichever prompt is open (receiver name, reason, price).
    @State private var textInput = ""
    /// Short confirmation at the top, such as "Portal link copied".
    @State private var toast: String?
    @State private var successCount = 0
    /// True while the share link is being made.
    @State private var isSharing = false
    /// Opens the outbox from the "upload problem" banner.
    @State private var showOutbox = false

    // Step by step
    /// "You look about X miles away. Mark arrived anyway?"
    @State private var arrivalPrompt: ArrivalPrompt?
    @State private var undoArrivalStop: WaitStop?
    /// True while On my way is getting the tracking link.
    @State private var isSendingOnMyWay = false

    // Cancel (online only)
    /// The reason typed in the cancel prompt, kept while the late cancellation charge is asked.
    @State private var cancelNote = ""
    @State private var showCancelFee = false

    // Order files, problem reports, book again
    @State private var showReportProblem = false
    @State private var resolvingIssue: DeliveryIssue?
    @State private var showBookAgain = false

    // Payment, waiting and added charges (online only)
    @State private var showPayment = false
    @State private var showAddCharge = false
    @State private var chargeToDelete: DeliveryCharge?
    @State private var showDecideFirst = false

    // Photos
    @State private var capture = PhotoCaptureCoordinator()
    @State private var viewerPhotoID: String?
    @State private var photoToDelete: DeliveryPhoto?

    // Signature
    @State private var signatureRequest: SignatureRequest?
    /// The proof of delivery PDF (online only).
    @State private var showProofOfDelivery = false

    // Invoice
    @State private var invoiceFlow = InvoiceFlow()
    @State private var showInvoicePrice = false
    /// Bumped to scroll the invoice section into view (right after marking a per delivery job delivered).
    @State private var scrollToInvoice = 0

    /// Opens the signature screen. `deliverAfter` marks the job delivered once the signature saves.
    private struct SignatureRequest: Identifiable {
        let id = UUID()
        let deliverAfter: Bool
    }

    /// Arrived outside the radius, with no location, or at a stop with no pin: asks before marking it.
    private struct ArrivalPrompt: Identifiable {
        let id = UUID()
        let stop: WaitStop
        /// When Arrived was tapped (sent as `at`).
        let at: Date
        let message: String
    }

    private struct PhoneChoice: Identifiable {
        let number: String
        var id: String { number }
    }

    private struct PhotoSelection: Identifiable {
        let id: String
    }

    init(id: String, initial: Delivery?, onChange: @escaping (Delivery) -> Void) {
        let model = AdminDeliveryDetailModel(id: id, initial: initial)
        model.onDeliveryChanged = onChange
        _model = State(initialValue: model)
    }

    var body: some View {
        withDialogs(withDeliveryExtras(mainContent))
    }


    /// Problem reports, Book again, Payment and added charges (kept apart so `mainContent` type-checks quickly).
    private func withDeliveryExtras<Content: View>(_ content: Content) -> some View {
        let v = self
        return content
        .sheet(isPresented: v.$showReportProblem) {
            ReportProblemSheet(defaultStage: AdminDeliveryDetailView.problemStage(for: v.model.delivery)) { stage, reason, note, photos in
                let error = await v.model.reportProblem(stage: stage, reason: reason, note: note, photos: photos)
                if error == nil {
                    v.successCount += 1
                    v.toast = Connectivity.shared.isOnline ? "Problem reported" : "Saved, will upload with signal"
                }
                return error
            }
        }
        .sheet(isPresented: v.$showBookAgain) {
            if let delivery = v.model.delivery {
                NavigationStack {
                    DeliveryFormView(mode: .adminCreate, presetCompanyId: delivery.companyId, template: delivery)
                        .appDestinations(isAdmin: true)
                }
            }
        }
        .alert(
            "Mark resolved?",
            isPresented: Binding(get: { v.resolvingIssue != nil }, set: { if !$0 { v.resolvingIssue = nil } }),
            presenting: v.resolvingIssue
        ) { issue in
            TextField("What was done, e.g. sent the rest next day", text: v.$textInput)
            Button("Mark Resolved") {
                let note = v.textInput
                Task {
                    if await v.model.setIssueResolved(issue, resolved: true, resolution: note) { v.toast = "Marked resolved" }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Needs signal. The customer sees the note.")
        }
        .sheet(isPresented: v.$showProofOfDelivery) {
            ProofOfDeliveryView(deliveryID: v.model.id)
        }
        .sheet(isPresented: v.$showPayment) {
            DeliveryPaymentView(model: v.model)
        }
        .sheet(isPresented: v.$showAddCharge) {
            if let delivery = v.model.delivery {
                AddChargeSheet(delivery: delivery, overnightRates: v.model.overnightRates) { request in
                    let outcome = await v.model.addCharge(request)
                    if outcome == .added {
                        v.successCount += 1
                        v.toast = "Charge added"
                    }
                    return outcome
                }
            }
        }
        .confirmationDialog(
            "Delete \(v.chargeToDelete?.label ?? "this charge")?",
            isPresented: Binding(get: { v.chargeToDelete != nil }, set: { if !$0 { v.chargeToDelete = nil } }),
            titleVisibility: .visible,
            presenting: v.chargeToDelete
        ) { charge in
            Button("Delete Charge", role: .destructive) {
                Task { _ = await v.model.deleteCharge(charge) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Decide waiting first", isPresented: v.$showDecideFirst) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Waiting time hasn't been decided. Tap Add for waiting or No charge in Waiting time, then send it.")
        }
    }

    private var mainContent: some View {
        Group {
            if let delivery = model.delivery {
                content(delivery)
            } else if let error = model.loadError {
                ErrorStateView(message: error) { Task { await model.load() } }
            } else {
                LoadingStateView(text: "Loading delivery…")
            }
        }
        .background(Brand.background)
        .navigationTitle(model.delivery?.name ?? "Delivery")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            if let delivery = model.delivery, delivery.statusKind != .cancelled {
                ToolbarItem(placement: .topBarTrailing) { shareButton(delivery) }
            }
            ToolbarItem(placement: .topBarTrailing) { actionsMenu }
        }
        .task { await model.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.load() } }
        }
        .onChange(of: Outbox.shared.completionTick) { _, _ in
            // A queued change for this delivery reached the server: show the server's copy, including a
            // new invoice once Delivered uploads.
            if Outbox.shared.lastCompletedDeliveryID == model.id { model.loadSoon() }
        }
        .onChange(of: Outbox.shared.items(for: model.id).map(\.isBlocked)) { _, _ in
            // Queued, discarded, or refused in the outbox: update what's shown right away.
            model.reapplyOutbox()
        }
        .onChange(of: PushManager.shared.refreshTick) { _, _ in
            // A notification about this delivery (for example the customer changed it).
            if PushManager.shared.lastNotifiedDeliveryID == model.id { model.loadSoon() }
        }
        .sheet(isPresented: $showOutbox) {
            NavigationStack {
                OutboxView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showOutbox = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showEdit) {
            if let delivery = model.delivery {
                NavigationStack {
                    DeliveryFormView(mode: .edit(delivery, isAdmin: true)) { updated in
                        model.edited(updated)
                        showEdit = false
                    }
                }
            }
        }
        .sensoryFeedback(.success, trigger: successCount)
        .modifier(InvoiceFlowModifier(flow: invoiceFlow))
        .onAppear {
            invoiceFlow.onChanged = { message in
                if let message { toast = message }
                Task { await model.load() }
            }
            invoiceFlow.onCardCharge = { result in model.lastCardCharge = result }
        }
        .overlay(alignment: .top) { toastView }
        .modifier(PhotoCaptureModifier(
            coordinator: capture,
            deliveryID: model.id,
            deliveryTitle: model.delivery?.name
        ))
        .fullScreenCover(item: Binding(
            get: { viewerPhotoID.map { PhotoSelection(id: $0) } },
            set: { viewerPhotoID = $0?.id }
        )) { selection in
            PhotoViewer(photos: model.viewablePhotos, selection: selection.id)
        }
        .fullScreenCover(item: $signatureRequest) { request in
            if let delivery = model.delivery {
                SignatureCaptureView(
                    delivery: delivery,
                    onSaved: { updated, uploaded in
                        signatureRequest = nil
                        Task {
                            await model.signatureSaved(updated)
                            if request.deliverAfter {
                                // Signed, so the server now accepts Delivered (received_by comes from the
                                // signature). If the signature is still waiting, Delivered queues behind it.
                                send(.delivered)
                            } else {
                                toast = uploaded ? "Signature saved" : "Signature saved, will upload with signal"
                            }
                        }
                    },
                    onCancel: { signatureRequest = nil }
                )
            }
        }
        .confirmationDialog(
            "Delete this photo?",
            isPresented: Binding(get: { photoToDelete != nil }, set: { if !$0 { photoToDelete = nil } }),
            titleVisibility: .visible,
            presenting: photoToDelete
        ) { photo in
            Button("Delete Photo", role: .destructive) {
                Task { await model.deletePhoto(photo) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It will be removed from the delivery for you and the customer.")
        }
    }

    // MARK: - Content

    private static let invoiceSectionID = "invoiceSection"

    private func content(_ delivery: Delivery) -> some View {
        ScrollViewReader { proxy in
            list(delivery)
                .onChange(of: scrollToInvoice) { _, _ in
                    withAnimation { proxy.scrollTo(Self.invoiceSectionID, anchor: .top) }
                }
        }
    }

    private func list(_ delivery: Delivery) -> some View {
        List {
            Section {
                DeliveryHeader(delivery: delivery, client: AppSession.shared.clients.client(id: delivery.companyId))
            }
            .brandRow()

            if delivery.statusKind.isActive {
                Section {
                    nextStepCard(delivery)
                }
                .brandRow()
            }

            // The admin can add and delete order files at any time.
            OrderFilesSection(
                deliveryID: delivery.id,
                attachments: model.attachments,
                canAdd: true,
                canDelete: true,
                queue: model.fileQueue,
                onChanged: { await model.load() }
            )

            ProblemReportsSection(
                issues: model.issues,
                pending: Outbox.shared.pendingIssues(deliveryID: delivery.id).map(\.title),
                onReport: delivery.statusKind == .new ? nil : { showReportProblem = true },
                onResolve: { issue in
                    textInput = ""
                    resolvingIssue = issue
                },
                onReopen: { issue in
                    Task {
                        if await model.setIssueResolved(issue, resolved: false, resolution: nil) { toast = "Reopened" }
                    }
                }
            )

            if delivery.statusKind == .delivered || delivery.invoice != nil {
                Section("Invoice") {
                    invoiceRows(delivery)
                }
                .id(Self.invoiceSectionID)
                .brandRow()
            }

            if delivery.showsWaiting {
                Section("Waiting time") {
                    WaitingCard(delivery: delivery, rates: model.waitingRates, isBusy: model.isUpdating) { pickup, dropoff, card in
                        Task {
                            if await model.decideWaiting(pickupMinutes: pickup, dropoffMinutes: dropoff, chargeCard: card) {
                                successCount += 1
                                toast = pickup + dropoff > 0 ? "Waiting added" : "No charge for waiting"
                            }
                        }
                    }
                }
                .brandRow()
            }

            if [.accepted, .pickedUp, .delivered].contains(delivery.statusKind) {
                Section("Added charges") {
                    AddedChargesRows(
                        charges: model.charges,
                        canDelete: !delivery.invoiceWasSent,
                        canAdd: true,
                        isBusy: model.isUpdating,
                        onAdd: { showAddCharge = true },
                        onDelete: { chargeToDelete = $0 }
                    )
                }
                .brandRow()
            }

            Section("Pickup") {
                StopRows(
                    name: delivery.pickupName, address: delivery.pickupAddress,
                    contact: delivery.pickupContact, phone: delivery.pickupPhone,
                    lat: delivery.pickupLat, lng: delivery.pickupLng,
                    onPhoneTap: { phoneChoice = PhoneChoice(number: $0) }
                )
            }
            .brandRow()

            Section("Drop off") {
                StopRows(
                    name: delivery.dropoffName, address: delivery.dropoffAddress,
                    contact: delivery.dropoffContact, phone: delivery.dropoffPhone,
                    lat: delivery.dropoffLat, lng: delivery.dropoffLng,
                    onPhoneTap: { phoneChoice = PhoneChoice(number: $0) }
                )
            }
            .brandRow()

            Section("Details") {
                DeliveryDetailsRows(delivery: delivery)
            }
            .brandRow()

            Section("Signature") {
                SignatureSummary(
                    delivery: delivery,
                    pendingImageURL: Outbox.shared.pendingSignature(deliveryID: model.id)
                        .map { Outbox.shared.fileURL($0.signature.fileName) }
                ) {
                    signatureRequest = SignatureRequest(deliverAfter: false)
                }
                if delivery.statusKind == .delivered {
                    Button {
                        showProofOfDelivery = true
                    } label: {
                        Label("Proof of delivery", systemImage: "doc.richtext")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("proofOfDeliveryButton")
                }
            }
            .brandRow()

            Section("Photos") {
                PhotosSectionContent(
                    photos: model.viewablePhotos,
                    pending: Outbox.shared.pendingPhotos(deliveryID: model.id),
                    onAdd: { capture.start(defaultKind: PhotoKind.defaultKind(for: delivery.statusKind)) },
                    onOpen: { viewerPhotoID = $0.id },
                    onDelete: { photoToDelete = $0 }
                )
            }
            .brandRow()

            Section("History") {
                if model.events.isEmpty {
                    Text(model.isLoading ? "Loading…" : "No history yet")
                        .foregroundStyle(Brand.secondaryText)
                } else {
                    ForEach(Array(model.events.enumerated()), id: \.offset) { _, event in
                        EventRow(event: event)
                    }
                }
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .refreshable { await model.load() }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if Outbox.shared.hasPending(deliveryID: delivery.id) {
                    PendingBanner(isBlocked: Outbox.shared.hasBlocked(deliveryID: delivery.id)) {
                        showOutbox = true
                    }
                }
                if delivery.isTracking {
                    LiveBanner()
                }
            }
        }
    }

    // MARK: - Next step

    /// The big next step button and what goes with it (see `DeliveryNextStepCard`).
    private func nextStepCard(_ delivery: Delivery) -> some View {
        DeliveryNextStepCard(
            delivery: delivery,
            step: DeliveryNextStep.next(for: delivery),
            dropoffPhotoCount: model.dropoffPhotoCount,
            isBusy: model.isUpdating || model.isCheckingArrival,
            isSendingOnMyWay: isSendingOnMyWay,
            onStep: { perform($0) },
            onUndoArrival: { undoArrivalStop = $0 },
            onTakePhotos: { capture.start(defaultKind: .delivery) },
            onGetSignature: { signatureRequest = SignatureRequest(deliverAfter: false) },
            onCall: { ExternalLinks.call($0) },
            onOnMyWay: { onMyWay(delivery) }
        )
    }

    /// Pickup until the load is picked up, drop off after that.
    private static func problemStage(for delivery: Delivery?) -> WaitStop {
        switch delivery?.statusKind {
        case .pickedUp?, .delivered?: .dropoff
        default: .pickup
        }
    }

    private func perform(_ step: DeliveryNextStep) {
        switch step {
        case .accept: send(.accepted)
        case .startDriving: setTracking(true)
        case .arrived(let stop): arrive(at: stop)
        case .started(let stop): recordWait(stop, .started, at: .now)
        case .pickedUp: send(.pickedUp)
        case .complete: startDeliver(checkPhotos: true, afterDialog: false)
        }
    }

    /// Arrived: one tap inside `rates.arrival.radius_feet`, otherwise ask first (and always allow it).
    private func arrive(at stop: WaitStop) {
        // The real time of the tap, even if the question below takes a while to answer.
        let tappedAt = Date.now
        Task {
            let place = stop == .pickup ? "the pickup" : "the drop off"
            let message: String
            switch await model.arrivalCheck(for: stop) {
            case .inside:
                recordWait(stop, .arrived, at: tappedAt)
                return
            case .far(let miles):
                message = "You look \(DeliveryNextStepCard.distanceText(miles: miles)) away. Mark arrived anyway?"
            case .noLocation:
                message = "Your location isn't available, so the app can't check you're at \(place). Mark arrived anyway?"
            case .noCoordinates:
                message = "\(place.prefix(1).uppercased() + place.dropFirst()) has no map pin, so the app can't check "
                    + "you're there. Mark arrived anyway?"
            }
            arrivalPrompt = ArrivalPrompt(stop: stop, at: tappedAt, message: message)
        }
    }

    /// Arrived, Loading / Unloading started, or Undo arrival, through the outbox.
    private func recordWait(_ stop: WaitStop, _ action: WaitAction, at: Date) {
        Task {
            switch await model.recordWait(stop, action, at: at) {
            case .saved:
                successCount += 1
            case .queued:
                successCount += 1
                toast = "Saved, will upload with signal"
            case .failed:
                break
            }
        }
    }

    /// Opens Messages to the drop off phone with a short text and the tracking link. Brandon sends it.
    private func onMyWay(_ delivery: Delivery) {
        guard let phone = delivery.dropoffPhone?.nilIfBlank else { return }
        isSendingOnMyWay = true
        Task {
            defer { isSendingOnMyWay = false }
            guard let link = await model.shareLink() else { return }
            let text = DeliveryNextStepCard.onMyWayText(contact: delivery.dropoffContact, link: link)
            ExternalLinks.text(phone, body: text)
        }
    }

    // MARK: - Invoice

    /// Invoice summary with Send / Set price and Preview, or Create invoice when there's none.
    @ViewBuilder
    private func invoiceRows(_ delivery: Delivery) -> some View {
        if Outbox.shared.hasPendingStatus(.delivered, deliveryID: delivery.id) {
            // The server makes the invoice when it gets Delivered, so there's nothing to send yet.
            Label("Invoice will be ready once this uploads", systemImage: "icloud.and.arrow.up")
                .font(.body.weight(.semibold))
                .foregroundStyle(Brand.secondaryText)
                .padding(.vertical, 4)
                .accessibilityIdentifier("invoicePendingUpload")
        } else if let invoice = delivery.invoice {
            InvoiceSummaryRows(
                number: invoice.number, status: invoice.statusKind,
                amountDue: invoice.due, paidAmount: invoice.paidAmount, lacksPrice: invoice.lacksPrice)
            if let result = model.lastCardCharge {
                CardChargeResultView(result: result, isBusy: model.isUpdating) { showPayment = true }
            }
            Button {
                showPayment = true
            } label: {
                Label("Payment", systemImage: "creditcard")
            }
            .buttonStyle(LimeButtonStyle())
            .padding(.vertical, 4)
            .accessibilityIdentifier("paymentButton")
            InvoiceActionButtons(
                status: invoice.statusKind,
                // A cancelled delivery's late cancellation charge never gets Set price.
                lacksPrice: invoice.lacksPrice && delivery.statusKind != .cancelled,
                isBusy: invoiceFlow.isBusy || model.isUpdating,
                onSend: {
                    if delivery.waitingUndecided {
                        showDecideFirst = true
                    } else {
                        invoiceFlow.send(invoiceID: invoice.id, deliveryTitle: delivery.name)
                    }
                },
                onPreview: { invoiceFlow.preview(invoiceID: invoice.id) },
                onSetPrice: { askInvoicePrice(delivery) }
            )
            NavigationLink(value: InvoiceRoute(id: invoice.id)) {
                Label("Open invoice", systemImage: "doc.text")
            }
        } else if delivery.isDayRate {
            Label("Day rate customer, this goes on the weekly invoice", systemImage: "calendar.badge.clock")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
            Button(action: createInvoice) {
                Label("Create invoice", systemImage: "doc.badge.plus")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(Brand.tint)
            .disabled(model.isUpdating)
        } else {
            Button(action: createInvoice) {
                Label("Create invoice", systemImage: "doc.badge.plus")
            }
            .buttonStyle(LimeButtonStyle())
            .disabled(model.isUpdating)
            .padding(.vertical, 4)
            .accessibilityIdentifier("createInvoiceButton")
        }
    }

    private func createInvoice() {
        Task {
            if let number = await model.createInvoice() {
                toast = "Invoice #\(number) ready"
            }
        }
    }

    /// Opens the price prompt, prefilled with the final price or the rate sheet estimate.
    private func askInvoicePrice(_ delivery: Delivery) {
        if let estimate = delivery.finalPrice ?? delivery.priceEstimate, estimate > 0 {
            textInput = Self.priceText(estimate)
        } else {
            textInput = ""
        }
        showInvoicePrice = true
    }

    /// Sends `final_price`; the server rebuilds the draft invoice from it.
    private func saveInvoicePrice() {
        guard let price = Self.parsePrice(textInput), price > 0 else {
            present(afterDialog: true) { model.actionError = "Enter a price like 325 or 152.50." }
            return
        }
        Task {
            switch await model.updateFinalPrice(price) {
            case .saved: toast = "Price saved, invoice updated"
            case .queued: toast = "Price saved, will upload with signal"
            case .failed: break
            }
        }
    }

    // MARK: - Menu

    private var actionsMenu: some View {
        Menu {
            Button {
                showStatusPicker = true
            } label: {
                Label("Set Status…", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                showDriverNotes = true
            } label: {
                Label("Edit Driver Notes", systemImage: "note.text")
            }
            Button {
                textInput = model.delivery?.finalPrice.map { Self.priceText($0) } ?? ""
                showFinalPrice = true
            } label: {
                Label("Set Final Price", systemImage: "dollarsign.circle")
            }
            #if targetEnvironment(macCatalyst)
            // Location sharing is iPhone only, but a phone's sharing can still be turned off from here.
            if model.delivery?.isTracking == true {
                Button(role: .destructive) {
                    setTracking(false)
                } label: {
                    Label("Stop sharing", systemImage: "location.slash.fill")
                }
            }
            #else
            if model.delivery?.isTracking == true {
                Button(role: .destructive) {
                    setTracking(false)
                } label: {
                    Label("Stop sharing", systemImage: "location.slash.fill")
                }
            } else if model.delivery?.statusKind == .pickedUp {
                // Turns sharing back on after stopping it by mistake.
                Button {
                    setTracking(true)
                } label: {
                    Label("Share live location", systemImage: "location.fill")
                }
            }
            #endif
            Button {
                showEdit = true
            } label: {
                Label("Edit Delivery", systemImage: "pencil")
            }
            if model.delivery.map({ $0.statusKind != .new }) == true {
                Button {
                    showReportProblem = true
                } label: {
                    Label("Report a Problem", systemImage: "exclamationmark.bubble")
                }
            }
            if model.delivery?.statusKind == .delivered || model.delivery?.statusKind == .cancelled {
                Button {
                    showBookAgain = true
                } label: {
                    Label("Book Again", systemImage: "arrow.clockwise")
                }
            }
            if model.delivery?.statusKind.isActive == true {
                Button(role: .destructive) {
                    startCancel(afterDialog: false)
                } label: {
                    Label("Cancel Delivery…", systemImage: "xmark.circle")
                }
            }
            Divider()
            Button {
                UIPasteboard.general.string = portalLink
                toast = "Portal link copied"
            } label: {
                Label("Copy Portal Link", systemImage: "link")
            }
            Button {
                if let url = URL(string: portalLink) { openURL(url) }
            } label: {
                Label("Open in Portal", systemImage: "safari")
            }
            Button(role: .destructive) {
                confirmResetLink = true
            } label: {
                Label("Reset Tracking Link", systemImage: "arrow.triangle.2.circlepath")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("More actions")
        .disabled(model.delivery == nil)
    }

    private var portalLink: String {
        "\(APIClient.host.absoluteString)/#/d/\(model.id)"
    }

    // MARK: - Status flow

    /// Marking delivered: remind about drop off photos, then ask for a signature (when required and
    /// missing) or who received it.
    private func startDeliver(checkPhotos: Bool, afterDialog: Bool) {
        guard let delivery = model.delivery else { return }

        if checkPhotos && !model.hasDropoffPhotos && !MacApp.isMac {
            present(afterDialog: afterDialog) { showPhotoReminder = true }
        } else if delivery.needsSignature {
            present(afterDialog: afterDialog) { showSignatureChoice = true }
        } else if delivery.isSigned {
            // The signature already recorded who received it.
            send(.delivered)
        } else {
            textInput = ""
            present(afterDialog: afterDialog) { showReceivedBy = true }
        }
    }

    /// Start driving / Share live location (`true`) or Stop sharing (`false`).
    private func setTracking(_ on: Bool) {
        Task {
            let outcome = await model.setTracking(on)
            guard outcome != .failed else { return }
            successCount += 1
            if on && LocationSharing.shared.isLocationDenied {
                model.actionError = "Location is turned off for this app, so the customer can't see the truck. "
                    + "Turn it on in iOS Settings → Privacy & Security → Location Services (While Using the App)."
            } else if outcome == .queued {
                toast = "Saved, will upload with signal"
            } else {
                toast = on ? "Sharing your location" : "Location sharing stopped"
            }
        }
    }

    private func chooseStatus(_ status: DeliveryStatus) {
        switch status {
        case .delivered:
            startDeliver(checkPhotos: true, afterDialog: true)
        case .cancelled:
            startCancel(afterDialog: true)
        default:
            send(status)
        }
    }

    // MARK: - Cancel (online only)

    /// Cancel delivery: always confirmed, with an optional reason. Never goes through the outbox.
    private func startCancel(afterDialog: Bool) {
        textInput = ""
        present(afterDialog: afterDialog) { showCancelReason = true }
    }

    /// After the reason: ask about the late cancellation charge when there is one, otherwise cancel.
    private func confirmCancel(note: String) {
        cancelNote = note
        if model.delivery?.lateCancelFee != nil {
            present(afterDialog: true) { showCancelFee = true }
        } else {
            cancel(chargeFee: false)
        }
    }

    private func cancel(chargeFee: Bool) {
        let note = cancelNote
        Task {
            guard await model.cancelDelivery(note: note, chargeFee: chargeFee) else { return }
            successCount += 1
            toast = chargeFee ? "Cancelled, charge added to a draft invoice" : "Delivery cancelled"
        }
    }

    private func send(_ status: DeliveryStatus, note: String? = nil, receivedBy: String? = nil, force: Bool = false) {
        Task {
            let outcome = await model.setStatus(status, note: note, receivedBy: receivedBy, force: force)
            switch outcome {
            case .success:
                successCount += 1
                if status == .delivered, model.delivery?.isDayRate == false {
                    // Per delivery job: the invoice was just made, so getting paid is the next step.
                    try? await Task.sleep(for: .milliseconds(300))
                    scrollToInvoice += 1
                    if model.delivery?.invoice != nil { showPayment = true }
                }
            case .queued:
                successCount += 1
                toast = "Saved, will upload with signal"
            case .needsSignature:
                // The server says a signature is required (it may have changed since this loaded).
                present(afterDialog: true) { showSignatureChoice = true }
            case .failed:
                break
            }
        }
    }

    /// Opens a dialog, waiting briefly if another is still closing (SwiftUI drops a second alert presented
    /// in the same moment the first dismisses).
    private func present(afterDialog: Bool, _ show: @escaping () -> Void) {
        guard afterDialog else {
            show()
            return
        }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            show()
        }
    }

    // MARK: - Share link

    /// Makes (or gets) the public tracking / proof of delivery link and opens the share sheet.
    private func shareButton(_ delivery: Delivery) -> some View {
        Button {
            share(delivery, reset: false)
        } label: {
            if isSharing {
                ProgressView()
                    .frame(minWidth: 44, minHeight: 44)
            } else {
                Image(systemName: "square.and.arrow.up")
                    .font(.title3)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .disabled(isSharing)
        .accessibilityLabel("Share link")
        .accessibilityIdentifier("shareLinkButton")
    }

    private func share(_ delivery: Delivery, reset: Bool) {
        isSharing = true
        Task {
            defer { isSharing = false }
            guard let url = await model.shareLink(reset: reset) else { return }
            let current = model.delivery ?? delivery
            let target = current.name
            let text = current.statusKind == .delivered
                ? "Proof of delivery for \(target):"
                : "Track \(target) live:"
            ShareSheet.present(items: ["\(text) \(url)"]) {}
        }
    }

    // MARK: - Toast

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
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: toast) {
                    try? await Task.sleep(for: .seconds(2))
                    withAnimation { self.toast = nil }
                }
        }
    }

    // MARK: - Dialogs

    /// All the alerts and confirmation dialogs, kept together so `body` stays readable.
    private func withDialogs<Content: View>(_ content: Content) -> some View {
        let v = self
        return content
            // Phone: Call or Text
            .confirmationDialog(
                v.phoneChoice?.number ?? "",
                isPresented: Binding(get: { v.phoneChoice != nil }, set: { if !$0 { v.phoneChoice = nil } }),
                titleVisibility: .visible,
                presenting: v.phoneChoice
            ) { choice in
                Button("Call") { ExternalLinks.call(choice.number) }
                Button("Text") { ExternalLinks.text(choice.number) }
                Button("Cancel", role: .cancel) {}
            }
            // No drop off photos yet
            .alert("No drop off photos yet", isPresented: v.$showPhotoReminder) {
                Button("Take Photos") {
                    // Open the camera set to Drop off; once the photos are saved, carry on marking delivered.
                    v.present(afterDialog: true) {
                        v.capture.openCamera(defaultKind: .delivery) {
                            v.startDeliver(checkPhotos: false, afterDialog: true)
                        }
                    }
                }
                Button("Skip") { v.startDeliver(checkPhotos: false, afterDialog: true) }
            } message: {
                Text("Take some now?")
            }
            // Signature required and missing
            .confirmationDialog(
                "This delivery needs a signature",
                isPresented: v.$showSignatureChoice,
                titleVisibility: .visible
            ) {
                #if !targetEnvironment(macCatalyst)
                Button("Get Signature") {
                    v.present(afterDialog: true) {
                        v.signatureRequest = SignatureRequest(deliverAfter: true)
                    }
                }
                #endif
                Button("Deliver Without Signature", role: .destructive) {
                    v.textInput = ""
                    v.present(afterDialog: true) { v.showUnsignedReason = true }
                }
                Button("Cancel", role: .cancel) {}
            }
            // Why it wasn't signed (forced Delivered)
            .alert("Why wasn't it signed?", isPresented: v.$showUnsignedReason) {
                TextField("Reason, e.g. nobody on site", text: v.$textInput)
                Button("Mark Delivered") {
                    let reason = v.textInput.trimmed
                    v.send(.delivered, note: "Not signed: \(reason)", force: true)
                }
                .disabled(v.textInput.trimmed.isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The reason is saved in the history and shown to the customer.")
            }
            // Who received it (no signature required)
            .alert("Who received it?", isPresented: v.$showReceivedBy) {
                TextField("Name (optional)", text: v.$textInput)
                    .textInputAutocapitalization(.words)
                Button("Mark Delivered") {
                    v.send(.delivered, receivedBy: v.textInput)
                }
                Button("Cancel", role: .cancel) {}
            }
            // Set any status
            .confirmationDialog("Set status", isPresented: v.$showStatusPicker, titleVisibility: .visible) {
                ForEach(DeliveryStatus.settable.filter { $0 != v.model.delivery?.statusKind }, id: \.self) { status in
                    Button(status.label, role: status == .cancelled ? .destructive : nil) {
                        v.chooseStatus(status)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            // Cancel, with an optional reason (needs signal)
            .alert("Cancel this delivery?", isPresented: v.$showCancelReason) {
                TextField("Reason (optional)", text: v.$textInput)
                Button("Cancel Delivery", role: .destructive) {
                    v.confirmCancel(note: v.textInput)
                }
                Button("Keep", role: .cancel) {}
            } message: {
                Text("Needs signal. The reason is saved in the history.")
            }
            // Late cancellation charge: asked every time, and never added without a choice
            .alert("Charge for a late cancellation?", isPresented: v.$showCancelFee) {
                Button("No charge") { v.cancel(chargeFee: false) }
                    .keyboardShortcut(.defaultAction)
                if let fee = v.model.delivery?.lateCancelFee {
                    Button("Charge \(Fmt.price(fee) ?? "") for a late cancellation") { v.cancel(chargeFee: true) }
                }
                Button("Don't Cancel", role: .cancel) {}
            } message: {
                Text(v.cancelFeeMessage)
            }
            // Arrived outside the radius, with no location, or at a stop with no pin
            .alert(
                "Mark arrived?",
                isPresented: Binding(get: { v.arrivalPrompt != nil }, set: { if !$0 { v.arrivalPrompt = nil } }),
                presenting: v.arrivalPrompt
            ) { prompt in
                Button("Mark Arrived") { v.recordWait(prompt.stop, .arrived, at: prompt.at) }
                Button("Cancel", role: .cancel) {}
            } message: { prompt in
                Text(prompt.message)
            }
            // Undo the arrival
            .confirmationDialog(
                "Undo arrival at \(v.undoArrivalStop?.label ?? "the stop")?",
                isPresented: Binding(get: { v.undoArrivalStop != nil }, set: { if !$0 { v.undoArrivalStop = nil } }),
                titleVisibility: .visible,
                presenting: v.undoArrivalStop
            ) { stop in
                Button("Undo Arrival", role: .destructive) { v.recordWait(stop, .undo, at: .now) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The wait timer for this stop is cleared.")
            }
            // Final price
            .alert("Final price", isPresented: v.$showFinalPrice) {
                TextField("Amount", text: v.$textInput)
                    .keyboardType(.decimalPad)
                Button("Save") { v.saveFinalPrice() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Leave empty to clear the final price.")
            }
            // Invoice price (needs_price or a $0 total)
            .alert("Set price", isPresented: v.$showInvoicePrice) {
                TextField("Amount", text: v.$textInput)
                    .keyboardType(.decimalPad)
                Button("Save") { v.saveInvoicePrice() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The invoice is rebuilt from this price.")
            }
            // New tracking link
            .confirmationDialog("Reset the tracking link?", isPresented: v.$confirmResetLink, titleVisibility: .visible) {
                Button("Reset Link", role: .destructive) {
                    if let delivery = v.model.delivery { v.share(delivery, reset: true) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The old link stops working. Needs signal.")
            }
            // Driver notes
            .sheet(isPresented: v.$showDriverNotes) {
                DriverNotesSheet(initial: v.model.delivery?.driverNotes ?? "") { notes in
                    switch await v.model.updateDriverNotes(notes) {
                    case .saved:
                        return nil
                    case .queued:
                        v.toast = "Notes saved, will upload with signal"
                        return nil
                    case .failed:
                        // Show it in the sheet (an alert here can't appear over it), and clear it here so it
                        // doesn't pop up after the sheet closes.
                        let message = v.model.actionError ?? "The notes weren't saved. Try again."
                        v.model.actionError = nil
                        return message
                    }
                }
            }
            // Errors from actions
            .errorAlert(Binding(get: { v.model.actionError }, set: { v.model.actionError = $0 }))
    }

    private var cancelFeeMessage: String {
        var text = "Nothing is charged unless you choose to. Charging makes a draft invoice."
        if model.delivery?.serverStage == .accepted {
            text += " Only charge this if the truck had already left for the pickup."
        }
        return text
    }

    private func saveFinalPrice() {
        let price: Double?
        if textInput.trimmed.isEmpty {
            price = nil
        } else if let value = Self.parsePrice(textInput), value >= 0 {
            price = value
        } else {
            present(afterDialog: true) { model.actionError = "Enter a price like 150 or 152.50." }
            return
        }
        Task {
            switch await model.updateFinalPrice(price) {
            case .saved: toast = price == nil ? "Final price cleared" : "Final price saved"
            case .queued: toast = "Price saved, will upload with signal"
            case .failed: break
            }
        }
    }

    private static func parsePrice(_ text: String) -> Double? {
        let cleaned = text.trimmed
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
        return Double(cleaned)
    }

    private static func priceText(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_US")))
    }
}

// MARK: - Banners

/// Gray "Waiting to upload" bar (red when the server refused something) at the top of a delivery.
private struct PendingBanner: View {
    let isBlocked: Bool
    let onReview: () -> Void

    var body: some View {
        Button(action: onReview) {
            HStack(spacing: 8) {
                Image(systemName: isBlocked ? "exclamationmark.circle.fill" : "icloud.and.arrow.up")
                Text(isBlocked ? "A change didn't upload. Tap to fix." : "Waiting to upload")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
            }
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal)
            .frame(minHeight: 40)
            .background(isBlocked ? Color.red : Color(hex: 0x5A6472))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pendingUploadBanner")
    }
}

/// Red bar while customers can see the truck on a map.
private struct LiveBanner: View {
    var body: some View {
        Text("● LIVE, customer can see you")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.red)
            .accessibilityLabel("Live location sharing is on. The customer can see you.")
    }
}

// MARK: - Sections

/// Name, stage, customer (tap for the client), who entered it and when, and key tags.
private struct DeliveryHeader: View {
    let delivery: Delivery
    /// The client from the saved list, so the name can open the client's screen.
    let client: Company?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text(delivery.name)
                    .font(.title.weight(.bold))
                    .foregroundStyle(Brand.ink)
                Spacer()
                StatusPill(delivery: delivery)
            }

            if let company = delivery.companyName?.nilIfBlank {
                if let client {
                    NavigationLink(value: CompanyRoute(company: client)) {
                        HStack(spacing: 6) {
                            Text(company)
                                .font(.title3.weight(.semibold))
                                .multilineTextAlignment(.leading)
                            Image(systemName: "info.circle")
                                .font(.headline)
                        }
                        .foregroundStyle(Brand.tint)
                        .frame(minHeight: 44, alignment: .leading)
                    }
                    .accessibilityHint("Shows the client's details")
                    .accessibilityIdentifier("customerNameButton")
                } else {
                    Text(company)
                        .font(.title3.weight(.semibold))
                }
            }

            if let entered = enteredLine {
                Text(entered)
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }

            if delivery.isRush || delivery.isAfterHours || delivery.needsSignature {
                HStack(spacing: 6) {
                    if delivery.isRush {
                        InfoTag(text: "RUSH", color: .red, systemImage: "bolt.fill")
                    }
                    if delivery.isAfterHours {
                        InfoTag(text: "After hours", color: .indigo, systemImage: "moon.fill")
                    }
                    if delivery.needsSignature {
                        InfoTag(text: "Signature needed", color: Color(hex: 0xC26A00), systemImage: "signature")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var enteredLine: String? {
        let who = delivery.createdByName?.nilIfBlank
        let when = Fmt.timestamp(delivery.createdAt)
        switch (who, when) {
        case let (who?, when?): return "Entered by \(who) · \(when)"
        case let (who?, nil): return "Entered by \(who)"
        case let (nil, when?): return "Entered \(when)"
        default: return nil
        }
    }
}

/// A caption above a value. Shows nothing when the value is blank.
private struct DetailField: View {
    let label: String
    let value: String?

    init(_ label: String, _ value: String?) {
        self.label = label
        self.value = value
    }

    var body: some View {
        if let value = value?.nilIfBlank {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.secondaryText)
                Text(value)
                    .font(.body)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
        }
    }
}

/// A full width tappable row: caption, value, and an icon (address → Maps, phone → Call or Text).
private struct ActionRow: View {
    let label: String
    let value: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Brand.secondaryText)
                    Text(value)
                        .font(.body)
                        .foregroundStyle(Brand.tint)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: systemImage)
                    .font(.title)
                    .foregroundStyle(Brand.tint)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Rows for a pickup or drop off stop.
private struct StopRows: View {
    let name: String?
    let address: String?
    let contact: String?
    let phone: String?
    let lat: Double?
    let lng: Double?
    let onPhoneTap: (String) -> Void

    private var hasCoordinates: Bool { lat != nil && lng != nil }

    var body: some View {
        DetailField("Name", name)

        if address?.nilIfBlank != nil || hasCoordinates {
            ActionRow(
                label: "Address · tap for directions",
                value: address?.nilIfBlank ?? "Pinned location",
                systemImage: "arrow.triangle.turn.up.right.circle.fill"
            ) {
                ExternalLinks.openDirections(name: name, address: address, lat: lat, lng: lng)
            }
        }

        DetailField("Contact", contact)

        if let phone = phone?.nilIfBlank {
            ActionRow(label: "Phone", value: phone, systemImage: "phone.circle.fill") {
                onPhoneTap(phone)
            }
        }

        if [name, address, contact, phone].allSatisfy({ $0?.nilIfBlank == nil }) && !hasCoordinates {
            Text("Not provided")
                .foregroundStyle(Brand.secondaryText)
        }
    }
}

/// Requested date and window, PO, load, miles, options, items, notes, prices, driver notes.
private struct DeliveryDetailsRows: View {
    let delivery: Delivery

    var body: some View {
        DetailField("Requested", Fmt.requested(delivery) ?? "No date given")
        DetailField("PO", delivery.poNumber)
        DetailField("Load type", delivery.loadTypeLabel ?? delivery.loadType.flatMap { LoadType(rawValue: $0)?.label })
        DetailField("Miles (one way)", milesText)
        DetailField("Rush", delivery.isRush ? "Yes" : "No")
        DetailField("After hours / weekend", delivery.isAfterHours ? "Yes" : "No")
        if let stops = delivery.extraStops, stops > 0 {
            DetailField("Extra stops", "\(stops)")
        }
        DetailField("Items", delivery.items)
        DetailField("Notes", delivery.notes)
        DetailField("Estimate", Fmt.price(delivery.priceEstimate) ?? "—")
        DetailField("Final price", Fmt.price(delivery.finalPrice) ?? "Not set")
        DetailField("Billing", delivery.isDayRate ? "Day rate" : "Per delivery")
        DetailField("Driver notes", delivery.driverNotes)
        DetailField("Booked from", delivery.source.map(Self.sourceLabel))
    }

    private var milesText: String? {
        guard let miles = delivery.miles else { return nil }
        let text = Fmt.miles(miles)
        switch delivery.milesSource {
        case "route": return "\(text) (by route)"
        case "manual": return "\(text) (entered by hand)"
        default: return text
        }
    }

    nonisolated private static func sourceLabel(_ source: String) -> String {
        switch source {
        case "portal": "Portal"
        case "app": "App"
        case "website": "Website booking"
        default: source.capitalized
        }
    }
}

/// The signature image, signer and time, plus Get / Redo signature.
private struct SignatureSummary: View {
    let delivery: Delivery
    /// A signature still waiting in the outbox (shown from the phone's copy).
    var pendingImageURL: URL?
    let onCapture: () -> Void

    @State private var pendingImage: UIImage?

    var body: some View {
        if let pendingImageURL {
            Color.white
                .frame(height: 140)
                .overlay {
                    if let pendingImage {
                        Image(uiImage: pendingImage)
                            .resizable()
                            .scaledToFit()
                            .padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Brand.steel.opacity(0.5), lineWidth: 1)
                }
                .accessibilityLabel("Signature, waiting to upload")
                .padding(.vertical, 4)
                .task(id: pendingImageURL) {
                    pendingImage = await LocalThumbnail.load(pendingImageURL, maxPixelSize: 1200)
                }
            Label("Waiting to upload. Saved on this phone.", systemImage: "icloud.and.arrow.up")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
        } else if let path = delivery.signatureImagePath {
            Color.white
                .frame(height: 140)
                .overlay {
                    AuthImage(path: path, contentMode: .fit)
                        .padding(8)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Brand.steel.opacity(0.5), lineWidth: 1)
                }
                .accessibilityLabel("Signature")
                .padding(.vertical, 4)
        }

        statusLine

        #if targetEnvironment(macCatalyst)
        // The signature pad is iPhone only; the Mac shows signatures taken on the phone.
        #else
        if delivery.statusKind != .cancelled {
            Button(action: onCapture) {
                Label(delivery.isSigned ? "Redo Signature" : "Get Signature", systemImage: "signature")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.vertical, 4)
            .accessibilityIdentifier("signatureButton")
        }
        #endif
    }

    @ViewBuilder
    private var statusLine: some View {
        if delivery.isSigned {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Signed by \(delivery.receivedBy?.nilIfBlank ?? "unknown")")
                        .font(.body.weight(.semibold))
                    if let when = Fmt.timestamp(delivery.signedAt) {
                        Text(when).font(.subheadline).foregroundStyle(Brand.secondaryText)
                    }
                }
            } icon: {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
            }
        } else if delivery.isSignatureRequired {
            Label("Signature required, not signed yet", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(hex: 0xC26A00))
                .font(.body.weight(.semibold))
        } else {
            Text("Not required")
                .foregroundStyle(Brand.secondaryText)
            DetailField("Received by", delivery.receivedBy)
        }
    }
}

/// One history entry.
private struct EventRow: View {
    let event: DeliveryEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(event.message?.nilIfBlank
                 ?? event.type?.replacingOccurrences(of: "_", with: " ").capitalized
                 ?? "Update")
                .font(.body)
            let meta = [event.userName?.nilIfBlank, Fmt.timestamp(event.createdAt)].compactMap { $0 }
            if !meta.isEmpty {
                Text(meta.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Driver notes

/// Edits the driver notes. Saving goes through the outbox.
private struct DriverNotesSheet: View {
    let initial: String
    /// Saves the notes. Returns nil when saved (or queued), or the error to show in this sheet.
    let onSave: (String) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    init(initial: String, onSave: @escaping (String) async -> String?) {
        self.initial = initial
        self.onSave = onSave
        _text = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .font(.body)
                .focused($isFocused)
                .padding(.horizontal)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal)
                            .padding(.vertical, 8)
                    }
                }
                .navigationTitle("Driver Notes")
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
                            Button("Save") {
                                isSaving = true
                                errorMessage = nil
                                Task {
                                    let error = await onSave(text)
                                    isSaving = false
                                    if let error {
                                        errorMessage = error
                                    } else {
                                        dismiss()
                                    }
                                }
                            }
                            .fontWeight(.bold)
                            .disabled(text == initial)
                        }
                    }
                }
                .onAppear { isFocused = true }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isSaving)
    }
}

// MARK: - Maps, calls and texts

/// Hand-offs to Apple Maps directions, phone calls and texts.
enum ExternalLinks {
    /// Driving directions in Apple Maps, by coordinates when there are some, otherwise by address.
    static func openDirections(name: String?, address: String?, lat: Double?, lng: Double?) {
        var components = URLComponents(string: "https://maps.apple.com/")
        if let lat, let lng {
            components?.queryItems = [
                URLQueryItem(name: "daddr", value: "\(lat),\(lng)"),
                URLQueryItem(name: "dirflg", value: "d"),
            ]
        } else if let address = address?.nilIfBlank {
            components?.queryItems = [
                URLQueryItem(name: "daddr", value: address),
                URLQueryItem(name: "dirflg", value: "d"),
            ]
        } else {
            return
        }
        if let url = components?.url { UIApplication.shared.open(url) }
    }

    static func call(_ number: String) { open(scheme: "tel", number: number) }

    static func text(_ number: String) { open(scheme: "sms", number: number) }

    /// Messages to `number` with `body` typed in, ready to send (Brandon presses Send).
    static func text(_ number: String, body: String) {
        let digits = number.filter { $0.isNumber || $0 == "+" }
        // Everything but letters, digits and a few safe marks is escaped, so `&`, `+` and `?` survive.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/:")
        guard !digits.isEmpty,
              let encoded = body.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "sms:\(digits)&body=\(encoded)") else { return }
        UIApplication.shared.open(url)
    }

    private static func open(scheme: String, number: String) {
        let digits = number.filter { $0.isNumber || $0 == "+" }
        guard !digits.isEmpty, let url = URL(string: "\(scheme):\(digits)") else { return }
        UIApplication.shared.open(url)
    }
}
#endif
