import SwiftUI

struct DeliveryDetailView: View {
    let deliveryId: String
    let isAdmin: Bool

    @Environment(AppSession.self) private var session
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @State private var detail: DeliveryDetail?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var working = false
    @State private var share: ShareItem?
    @State private var viewerPhotoId: String?
    @State private var showEdit = false

    // Cancel
    @State private var confirmCancel = false
    @State private var cancelBlockedMessage: String?

    #if ADMIN
    // Admin
    @State private var confirmStatus: DeliveryStatus?
    @State private var forceDeliverMessage: String?
    @State private var forceReason = ""
    @State private var confirmResetLink = false
    @State private var finalPriceText = ""
    @State private var savingPrice = false
    #endif

    private var delivery: Delivery? { detail?.delivery }

    var body: some View {
        Group {
            if let delivery = detail?.delivery {
                content(delivery)
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading delivery…")
            }
        }
        .background(Brand.background)
        .navigationTitle(delivery.map { "Delivery \($0.numberText)" } ?? "Delivery")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            if delivery != nil {
                ToolbarItem(placement: .primaryAction) { shareMenu }
            }
        }
        .task(id: deliveryId) { await load() }
        .task(id: delivery?.status) {
            // Keep an in-progress delivery fresh so the status and proof show up without pulling.
            guard let status = delivery?.statusKind, status == .accepted || status == .pickedUp else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                await load(quiet: true)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load(quiet: true) } }
        }
        .errorAlert($errorMessage)
        .shareSheet($share)
        .sheet(isPresented: $showEdit) {
            if let delivery {
                NavigationStack {
                    DeliveryFormView(mode: .edit(delivery, isAdmin: isAdmin)) { updated in
                        applyUpdate(updated)
                        showEdit = false
                    }
                }
            }
        }
        .fullScreenCover(item: Binding(
            get: { viewerPhotoId.map { PhotoSelection(id: $0) } },
            set: { viewerPhotoId = $0?.id }
        )) { selection in
            PhotoViewer(photos: (detail?.photos ?? []).filter { $0.url != nil }, selection: selection.id)
        }
        .confirmationDialog("Cancel this delivery?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Cancel delivery", role: .destructive) {
                Task { await changeStatus(.cancelled) }
            }
            Button("Keep it", role: .cancel) {}
        }
        .alert("Can't cancel", isPresented: Binding(
            get: { cancelBlockedMessage != nil },
            set: { if !$0 { cancelBlockedMessage = nil } }
        )) {
            Button("Call Brandon") { openURL(Contact.callURL) }
            Button("OK", role: .cancel) {}
        } message: {
            Text(cancelBlockedMessage ?? "")
        }
        #if ADMIN
        .confirmationDialog(
            confirmStatus.map { "Mark \(StatusPill.defaultLabel(for: $0).lowercased())?" } ?? "",
            isPresented: Binding(get: { confirmStatus != nil }, set: { if !$0 { confirmStatus = nil } }),
            titleVisibility: .visible
        ) {
            if let status = confirmStatus {
                Button(actionTitle(for: status), role: status == .cancelled ? .destructive : nil) {
                    Task { await changeStatus(status) }
                }
            }
        }
        .alert("No signature", isPresented: Binding(
            get: { forceDeliverMessage != nil },
            set: { if !$0 { forceDeliverMessage = nil } }
        )) {
            TextField("Reason (for example: left at gate per Mark)", text: $forceReason)
            Button("Mark delivered") {
                Task { await forceDeliver() }
            }
            Button("Cancel", role: .cancel) { forceReason = "" }
        } message: {
            Text((forceDeliverMessage ?? "") + "\n\nWhy wasn't it signed?")
        }
        .confirmationDialog("Reset the tracking link?", isPresented: $confirmResetLink, titleVisibility: .visible) {
            Button("Reset link", role: .destructive) {
                Task { await shareLink(reset: true) }
            }
        } message: {
            Text("The old link stops working.")
        }
        #endif
    }

    private struct PhotoSelection: Identifiable { let id: String }

    // MARK: Content

    @ViewBuilder
    private func content(_ d: Delivery) -> some View {
        List {
            headerSection(d)

            if d.tracking == true {
                Section("Live map") {
                    TrackingMapView(deliveryId: d.id)
                        .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
                }
                .brandRow()
            }

            if d.statusKind == .delivered || !(detail?.photos ?? []).isEmpty || d.hasSignature == true {
                proofSection(d)
            }

            stopSection(title: "Pickup", name: d.pickupName, address: d.pickupAddress,
                        contact: d.pickupContact, phone: d.pickupPhone, lat: d.pickupLat, lng: d.pickupLng)
            stopSection(title: "Drop off", name: d.dropoffName, address: d.dropoffAddress,
                        contact: d.dropoffContact, phone: d.dropoffPhone, lat: d.dropoffLat, lng: d.dropoffLng)

            detailsSection(d)

            if d.pricesVisible || isAdmin {
                priceSection(d)
            }

            #if ADMIN
            if isAdmin {
                adminSection(d)
            }
            #endif

            timelineSection

            actionsSection(d)
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .refreshable { await load() }
    }

    private func headerSection(_ d: Delivery) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(d.numberText)
                        .font(.title2.weight(.bold).monospacedDigit())
                        .foregroundStyle(Brand.ink)
                    Spacer()
                    StatusPill(delivery: d)
                }
                Text(d.displayTitle)
                    .font(.headline)
                if isAdmin, let company = d.companyName {
                    Label(company, systemImage: "building.2")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
                if let date = Fmt.longDay(d.requestedDate) {
                    Label([date, d.requestedWindow?.nilIfBlank].compactMap { $0 }.joined(separator: ", "), systemImage: "calendar")
                        .font(.subheadline)
                }
                if let po = d.poNumber?.nilIfBlank {
                    // Customers often type "PO 7731" themselves; don't show "PO PO 7731".
                    Label(po.uppercased().hasPrefix("PO") ? po : "PO \(po)", systemImage: "number")
                        .font(.subheadline)
                }
            }
            .padding(.vertical, 4)
        }
        .brandRow()
    }

    @ViewBuilder
    private func proofSection(_ d: Delivery) -> some View {
        let photos = (detail?.photos ?? []).filter { $0.url != nil }
        Section("Proof of delivery") {
            DetailRow(title: "Received by", value: d.receivedBy)
            DetailRow(title: "Signed", value: Fmt.dateTime(d.signedAt))
            DetailRow(title: "Delivered", value: Fmt.dateTime(d.deliveredAt))
            if let signature = d.signatureUrl {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Signature")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                    AuthImage(path: signature, contentMode: .fit)
                        .frame(maxWidth: .infinity, minHeight: 80, maxHeight: 140)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Signature")
                }
                .padding(.vertical, 4)
            }
            if !photos.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
                    ForEach(photos) { photo in
                        Button {
                            viewerPhotoId = photo.id
                        } label: {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { AuthImage(path: photo.url ?? "") }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Photo\(photo.caption.map { ", \($0)" } ?? "")")
                    }
                }
                .padding(.vertical, 4)
            } else if d.statusKind == .delivered && d.signatureUrl == nil && d.receivedBy == nil {
                Text("Proof of delivery isn't available for this delivery.")
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .brandRow()
    }

    @ViewBuilder
    private func stopSection(title: String, name: String?, address: String?, contact: String?, phone: String?,
                             lat: Double?, lng: Double?) -> some View {
        Section(title) {
            if let name = name?.nilIfBlank {
                Text(name).font(.headline)
            }
            if let address = address?.nilIfBlank {
                if let url = Contact.mapsURL(address: address, name: name, lat: lat, lng: lng) {
                    Link(destination: url) {
                        Label(address, systemImage: "map")
                            .multilineTextAlignment(.leading)
                    }
                } else {
                    Label(address, systemImage: "map")
                }
            } else {
                Text("No address").foregroundStyle(Brand.secondaryText)
            }
            if let contact = contact?.nilIfBlank {
                Label(contact, systemImage: "person")
            }
            if let phone = phone?.nilIfBlank {
                if let url = Contact.phoneURL(phone) {
                    Link(destination: url) { Label(phone, systemImage: "phone") }
                } else {
                    Label(phone, systemImage: "phone")
                }
            }
        }
        .brandRow()
    }

    private func detailsSection(_ d: Delivery) -> some View {
        Section("Details") {
            DetailRow(title: "Load", value: d.loadTypeLabel ?? d.loadType)
            DetailRow(title: "Requested", value: Fmt.longDay(d.requestedDate))
            DetailRow(title: "Window", value: d.requestedWindow)
            DetailRow(title: "PO", value: d.poNumber)
            DetailRow(title: "Miles (one way)", value: d.miles.map { Fmt.miles($0) })
            DetailRow(title: "Signature required", value: d.signatureRequired == true ? "Yes" : "No")
            if d.rush == true { DetailRow(title: "Rush", value: "Yes") }
            if d.afterHours == true { DetailRow(title: "After hours", value: "Yes") }
            if let stops = d.extraStops, stops > 0 { DetailRow(title: "Extra stops", value: "\(stops)") }
            if let items = d.items?.nilIfBlank {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Items").font(.subheadline).foregroundStyle(Brand.secondaryText)
                    Text(items).textSelection(.enabled)
                }
            }
            if let notes = d.notes?.nilIfBlank {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes").font(.subheadline).foregroundStyle(Brand.secondaryText)
                    Text(notes).textSelection(.enabled)
                }
            }
            DetailRow(title: "Booked by", value: d.createdByName)
            DetailRow(title: "Booked", value: Fmt.dateTime(d.createdAt))
        }
        .brandRow()
    }

    @ViewBuilder
    private func priceSection(_ d: Delivery) -> some View {
        Section("Price") {
            #if ADMIN
            if isAdmin {
                adminPriceRows(d)
            } else {
                customerPriceRows(d)
            }
            #else
            customerPriceRows(d)
            #endif
        }
        .brandRow()
    }

    @ViewBuilder
    private func customerPriceRows(_ d: Delivery) -> some View {
        if let final = d.finalPrice {
            LabeledContent("Price", value: Fmt.money(final))
        } else if let estimate = d.priceEstimate {
            LabeledContent("Estimate", value: Fmt.money(estimate))
        } else {
            Text("Price will be set once the miles are known.")
                .foregroundStyle(Brand.secondaryText)
        }
    }

    #if ADMIN
    @ViewBuilder
    private func adminPriceRows(_ d: Delivery) -> some View {
        DetailRow(title: "Estimate", value: d.priceEstimate.map { Fmt.money($0) } ?? "No miles yet")
        HStack {
            Text("Final price")
            Spacer()
            TextField("Not set", text: $finalPriceText)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 140)
        }
        Button {
            Task { await saveFinalPrice() }
        } label: {
            HStack {
                Text("Save final price")
                if savingPrice { Spacer(); ProgressView() }
            }
        }
        .disabled(savingPrice || finalPriceText.trimmed == Self.priceText(d.finalPrice))
    }

    @ViewBuilder
    private func adminSection(_ d: Delivery) -> some View {
        Section("Admin") {
            DetailRow(title: "Source", value: d.source.map { Self.sourceLabel($0) })
            DetailRow(title: "Billing", value: d.companyBilling == "day_rate" ? "Day rate" : "Per delivery")
            if let notes = d.driverNotes?.nilIfBlank {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Driver notes").font(.subheadline).foregroundStyle(Brand.secondaryText)
                    Text(notes).textSelection(.enabled)
                }
            }
            if let invoice = d.invoice {
                NavigationLink(value: InvoiceRoute(id: invoice.id)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Invoice \(invoice.number.map { "#\($0)" } ?? "")")
                            .font(.headline)
                        Text([invoice.status?.capitalized, invoice.total.map { Fmt.money($0) }]
                            .compactMap { $0 }.joined(separator: " • "))
                            .font(.subheadline)
                            .foregroundStyle(Brand.secondaryText)
                        if invoice.needsPrice == true {
                            Text("Needs a price: set the final price above.")
                                .font(.footnote)
                                .foregroundStyle(Brand.danger)
                        }
                    }
                }
            }
        }
        .brandRow()
    }
    #endif

    @ViewBuilder
    private var timelineSection: some View {
        let events = detail?.events ?? []
        Section("Timeline") {
            if events.isEmpty {
                Text("No history yet.").foregroundStyle(Brand.secondaryText)
            }
            ForEach(Array(events.enumerated()), id: \.offset) { index, event in
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 0) {
                        Circle()
                            .fill(index == events.count - 1 ? Brand.lime : Brand.steel)
                            .frame(width: 10, height: 10)
                            .padding(.top, 5)
                        if index < events.count - 1 {
                            Rectangle()
                                .fill(Brand.steel.opacity(0.4))
                                .frame(width: 2)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.message ?? event.type?.replacingOccurrences(of: "_", with: " ").capitalized ?? "Update")
                            .font(.subheadline)
                        if let time = Fmt.dateTime(event.createdAt) {
                            Text(time)
                                .font(.caption)
                                .foregroundStyle(Brand.secondaryText)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .brandRow()
    }

    @ViewBuilder
    private func actionsSection(_ d: Delivery) -> some View {
        let status = d.statusKind
        Section {
            #if ADMIN
            if isAdmin {
                adminActions(d, status: status)
            } else {
                customerActions(status: status)
            }
            #else
            customerActions(status: status)
            #endif
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
        .listRowSeparator(.hidden)
        .disabled(working)
    }

    #if ADMIN
    @ViewBuilder
    private func adminActions(_ d: Delivery, status: DeliveryStatus) -> some View {
        switch status {
        case .new:
            Button("Accept") { Task { await changeStatus(.accepted) } }
                .buttonStyle(LimeButtonStyle())
        case .accepted:
            Button("Mark picked up") { confirmStatus = .pickedUp }
                .buttonStyle(LimeButtonStyle())
        case .pickedUp:
            Button("Mark delivered") { confirmStatus = .delivered }
                .buttonStyle(LimeButtonStyle())
        default:
            EmptyView()
        }
        Button("Open in Driver app") {
            if let url = URL(string: "contractorologydriver://delivery/\(d.id)") {
                // Does nothing visible if the driver app isn't installed.
                openURL(url) { _ in }
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        Button("Edit") { showEdit = true }
            .buttonStyle(PrimaryButtonStyle(fill: Brand.steel, text: .white))
        if status == .new || status == .accepted || status == .pickedUp {
            Button("Cancel delivery", role: .destructive) { confirmStatus = .cancelled }
                .buttonStyle(PrimaryButtonStyle(fill: Brand.danger, text: .white))
        }
    }
    #endif

    @ViewBuilder
    private func customerActions(status: DeliveryStatus) -> some View {
        if status == .new {
            Button("Edit") { showEdit = true }
                .buttonStyle(PrimaryButtonStyle())
        }
        if status == .new || status == .accepted {
            Button("Cancel delivery", role: .destructive) { confirmCancel = true }
                .buttonStyle(PrimaryButtonStyle(fill: Brand.danger, text: .white))
        }
        Button {
            Task { await shareLink(reset: false) }
        } label: {
            Label("Share tracking link", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(LimeButtonStyle())
        HStack(spacing: 12) {
            Link(destination: Contact.callURL) {
                Label("Call Brandon", systemImage: "phone.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            Link(destination: Contact.textURL) {
                Label("Text Brandon", systemImage: "message.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
        }
    }

    @ViewBuilder
    private var shareMenu: some View {
        #if ADMIN
        if isAdmin {
            Menu {
                Button {
                    Task { await shareLink(reset: false) }
                } label: {
                    Label("Share tracking link", systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive) {
                    confirmResetLink = true
                } label: {
                    Label("Reset link", systemImage: "arrow.triangle.2.circlepath")
                }
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        } else {
            shareButton
        }
        #else
        shareButton
        #endif
    }

    private var shareButton: some View {
        Button {
            Task { await shareLink(reset: false) }
        } label: {
            Label("Share tracking link", systemImage: "square.and.arrow.up")
        }
    }

    // MARK: Helpers

    #if ADMIN
    private func actionTitle(for status: DeliveryStatus) -> String {
        switch status {
        case .pickedUp: "Mark picked up"
        case .delivered: "Mark delivered"
        case .cancelled: "Cancel delivery"
        case .accepted: "Accept"
        default: "Update"
        }
    }

    private static func sourceLabel(_ source: String) -> String {
        switch source {
        case "portal": "Portal"
        case "app": "App"
        case "website": "Website booking"
        default: source.capitalized
        }
    }

    private static func priceText(_ value: Double?) -> String {
        guard let value else { return "" }
        return value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never))
    }
    #endif

    // MARK: Actions

    private func load(quiet: Bool = false) async {
        do {
            let result = try await session.api.delivery(id: deliveryId)
            #if ADMIN
            // Only refill the Final price box if it still shows the saved price: the 30 second refresh
            // must not wipe out a price the admin is typing.
            let untouched = finalPriceText.trimmed == Self.priceText(detail?.delivery.finalPrice)
            #endif
            detail = result
            loadError = nil
            #if ADMIN
            if !savingPrice && untouched { finalPriceText = Self.priceText(result.delivery.finalPrice) }
            #endif
        } catch {
            guard let message = userMessage(for: error) else { return }
            if detail == nil { loadError = message } else if !quiet { errorMessage = message }
        }
    }

    private func applyUpdate(_ updated: Delivery) {
        if let detail {
            self.detail = DeliveryDetail(delivery: updated, photos: detail.photos, events: detail.events)
        }
        #if ADMIN
        finalPriceText = Self.priceText(updated.finalPrice)
        #endif
        // Reload so the timeline picks up the new history line.
        Task { await load(quiet: true) }
    }

    private func changeStatus(_ status: DeliveryStatus, note: String? = nil, force: Bool = false) async {
        working = true
        defer { working = false }
        do {
            let updated = try await session.api.setStatus(id: deliveryId, status: status.rawValue, note: note, force: force)
            applyUpdate(updated)
        } catch let error as APIError where error.status == 409 {
            #if ADMIN
            if status == .delivered && isAdmin && !force {
                forceReason = ""
                forceDeliverMessage = error.errorDescription
                return
            }
            #endif
            if status == .cancelled && !isAdmin {
                cancelBlockedMessage = error.errorDescription
            } else {
                errorMessage = error.errorDescription
            }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    #if ADMIN
    private func forceDeliver() async {
        let reason = forceReason.trimmed
        forceReason = ""
        guard !reason.isEmpty else {
            errorMessage = "Add a reason it wasn't signed, then try again."
            return
        }
        await changeStatus(.delivered, note: reason, force: true)
    }
    #endif

    private func shareLink(reset: Bool) async {
        working = true
        defer { working = false }
        do {
            let link = try await session.api.shareLink(id: deliveryId, reset: reset)
            if let url = URL(string: link.url) {
                share = ShareItem(url)
            }
            if reset { await load(quiet: true) }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    #if ADMIN
    private func saveFinalPrice() async {
        let text = finalPriceText.trimmed.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "")
        var body: JSONBody = [:]
        if text.isEmpty {
            body["final_price"] = NSNull()
        } else if let value = Double(text), value >= 0 {
            body["final_price"] = value
        } else {
            errorMessage = "Enter the final price as a number, like 185 or 185.50."
            return
        }
        savingPrice = true
        defer { savingPrice = false }
        do {
            let updated = try await session.api.updateDelivery(id: deliveryId, body)
            applyUpdate(updated)
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
    #endif
}
