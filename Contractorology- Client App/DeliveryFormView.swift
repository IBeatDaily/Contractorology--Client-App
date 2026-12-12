import SwiftUI

/// The New Delivery tab: the form, then a success screen.
struct NewDeliveryTab: View {
    var body: some View {
        DeliveryFormView(mode: .create)
    }
}

/// The last pickup used, remembered between bookings.
private struct RememberedPickup: Codable {
    var name: String
    var address: String
    var contact: String
    var phone: String
    var latitude: Double?
    var longitude: Double?

    static let key = "lastPickup"

    static func load() -> RememberedPickup? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(RememberedPickup.self, from: data)
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

struct DeliveryFormView: View {
    enum Mode {
        /// A customer booking for their company.
        case create
        /// The admin booking for a customer (requires a customer).
        case adminCreate
        /// Editing an existing delivery.
        case edit(Delivery, isAdmin: Bool)
    }

    let mode: Mode
    /// Admin only: the customer to pre-pick.
    var presetCompanyId: String?
    var onSaved: ((Delivery) -> Void)?

    init(mode: Mode, presetCompanyId: String? = nil, onSaved: ((Delivery) -> Void)? = nil) {
        self.mode = mode
        self.presetCompanyId = presetCompanyId
        self.onSaved = onSaved
    }

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    // Form fields
    @State private var poNumber = ""
    @State private var pickupName = ""
    @State private var pickup = AddressValue()
    @State private var pickupContact = ""
    @State private var pickupPhone = ""
    @State private var dropoffName = ""
    @State private var dropoff = AddressValue()
    @State private var dropoffContact = ""
    @State private var dropoffPhone = ""
    @State private var requestedDate = Date()
    @State private var requestedWindow = ""
    @State private var items = ""
    @State private var notes = ""
    @State private var signatureRequired = false
    @State private var loadType: LoadType = .bed
    @State private var rush = false
    @State private var afterHours = false
    @State private var extraStops = 0
    @State private var companyId: String?

    // Supporting state
    @State private var miles: Double?
    @State private var calculatingMiles = false
    @State private var rates: Rates?
    @State private var showsPrices = false
    @State private var companies: [Company] = []
    @State private var prepared = false
    @State private var prepareError: String?
    @State private var original: (pickup: String, dropoff: String)?
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var created: Delivery?
    @State private var share: ShareItem?
    @State private var sharing = false

    private static let windowPicks = ["Before 10am", "Morning", "Afternoon", "Anytime"]

    private var isEdit: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var isAdminCreate: Bool {
        if case .adminCreate = mode { return true }
        return false
    }

    private var canSubmit: Bool {
        !dropoff.text.trimmed.isEmpty && !saving && (!isAdminCreate || companyId != nil)
    }

    private var routeKey: String { "\(pickup.coordinateKey)|\(dropoff.coordinateKey)" }

    private var estimate: Double? {
        rates?.estimate(miles: miles, loadType: loadType, rush: rush, afterHours: afterHours, extraStops: extraStops)
    }

    var body: some View {
        Group {
            if let created {
                DeliverySuccessView(delivery: created, sharing: sharing, onShare: {
                    Task { await shareTracking(created) }
                }, onBookAnother: {
                    resetForm()
                })
            } else if prepared {
                form
            } else if let prepareError {
                ErrorStateView(message: prepareError) { Task { await prepare() } }
            } else {
                LoadingStateView()
            }
        }
        .background(Brand.background)
        .navigationTitle(created != nil ? "Booked" : (isEdit ? "Edit delivery" : "New Delivery"))
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            if isEdit || isAdminCreate {
                ToolbarItem(placement: .cancellationAction) {
                    Button(created != nil ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .task { if !prepared { await prepare() } }
        .task(id: routeKey) { await updateMiles() }
        .errorAlert($errorMessage)
        .shareSheet($share)
    }

    // MARK: Form

    private var form: some View {
        Form {
            if isAdminCreate {
                Section("Customer") {
                    Picker("Customer", selection: $companyId) {
                        Text("Pick a customer").tag(String?.none)
                        ForEach(companies) { company in
                            Text(company.name ?? "Customer").tag(Optional(company.id))
                        }
                    }
                    .onChange(of: companyId) { _, id in
                        guard let company = companies.first(where: { $0.id == id }) else { return }
                        showsPrices = true
                        if pickup.text.trimmed.isEmpty {
                            pickupName = company.name ?? ""
                            pickup = AddressValue(text: company.address ?? "")
                        }
                    }
                }
                .brandRow()
            }

            Section("PO") {
                TextField("PO number", text: $poNumber)
            }
            .brandRow()

            Section {
                TextField("Pickup name", text: $pickupName)
                AddressField(title: "Pickup address", value: $pickup)
                TextField("Pickup contact", text: $pickupContact)
                    .textContentType(.name)
                TextField("Pickup phone", text: $pickupPhone)
                    .keyboardType(.phonePad)
            } header: {
                Text("Pickup")
            }
            .brandRow()

            Section {
                TextField("Drop off name or job site", text: $dropoffName)
                AddressField(title: "Drop off address (required)", value: $dropoff)
                TextField("Drop off contact", text: $dropoffContact)
                    .textContentType(.name)
                TextField("Drop off phone", text: $dropoffPhone)
                    .keyboardType(.phonePad)
            } header: {
                Text("Drop off")
            } footer: {
                Text("Pick addresses from the suggestions so we can work out the miles.")
            }
            .brandRow()

            Section("When") {
                DatePicker("Requested date", selection: $requestedDate, displayedComponents: .date)
                TextField("Requested window", text: $requestedWindow)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Self.windowPicks, id: \.self) { pick in
                            Button(pick) { requestedWindow = pick }
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .foregroundStyle(requestedWindow == pick ? Brand.navy : Brand.ink)
                                .background(Capsule().fill(requestedWindow == pick ? Brand.lime : Brand.steel.opacity(0.2)))
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .brandRow()

            Section("Load") {
                Picker("Load type", selection: $loadType) {
                    ForEach(LoadType.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                TextField("Items", text: $items, axis: .vertical)
                    .lineLimit(2...6)
                TextField("Notes (gate code, where to drop, etc.)", text: $notes, axis: .vertical)
                    .lineLimit(2...6)
                Toggle("Signature required", isOn: $signatureRequired)
            }
            .brandRow()

            Section("Options") {
                Toggle("Rush (pickup within 1 hour)", isOn: $rush)
                Toggle("After hours, weekend or holiday", isOn: $afterHours)
                Stepper("Extra stops: \(extraStops)", value: $extraStops, in: 0...10)
            }
            .brandRow()

            if showsPrices {
                Section {
                    HStack {
                        Text("Miles (one way)")
                        Spacer()
                        if calculatingMiles {
                            ProgressView()
                        } else {
                            Text(miles.map { Fmt.miles($0) } ?? "—")
                                .foregroundStyle(Brand.secondaryText)
                        }
                    }
                    HStack {
                        Text("Estimate")
                            .font(.headline)
                        Spacer()
                        Text(estimate.map { Fmt.money($0) } ?? "—")
                            .font(.headline)
                    }
                } header: {
                    Text("Price")
                } footer: {
                    if estimate != nil {
                        Text("Estimate, final price may vary.")
                    } else {
                        Text("Pick both addresses from the suggestions to see an estimate.")
                    }
                }
                .brandRow()
            }

            Section {
                Button {
                    Task { await submit() }
                } label: {
                    HStack {
                        if saving { ProgressView().tint(Brand.navy) }
                        Text(isEdit ? "Save changes" : "Book delivery")
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(!canSubmit)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
        .brandListBackground()
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: Loading

    private func prepare() async {
        prepareError = nil
        rates = try? await session.api.rates()
        do {
            switch mode {
            case .create:
                let response = try await session.api.company()
                showsPrices = response.company?.isDayRate == false
                if let remembered = RememberedPickup.load() {
                    pickupName = remembered.name
                    pickup = AddressValue(text: remembered.address, latitude: remembered.latitude,
                                          longitude: remembered.longitude,
                                          pickedText: remembered.latitude != nil ? remembered.address : nil)
                    pickupContact = remembered.contact
                    pickupPhone = remembered.phone
                } else if let company = response.company {
                    pickupName = company.name ?? ""
                    pickup = AddressValue(text: company.address ?? "")
                }
            case .adminCreate:
                companies = try await session.api.adminCompanies()
                showsPrices = true
                if let preset = companies.first(where: { $0.id == presetCompanyId }) {
                    companyId = preset.id
                    pickupName = preset.name ?? ""
                    pickup = AddressValue(text: preset.address ?? "")
                }
            case .edit(let d, let isAdmin):
                fill(from: d)
                showsPrices = isAdmin || d.pricesVisible
            }
            prepared = true
        } catch {
            if let message = userMessage(for: error) { prepareError = message }
        }
    }

    private func fill(from d: Delivery) {
        poNumber = d.poNumber ?? ""
        pickupName = d.pickupName ?? ""
        pickup = AddressValue(text: d.pickupAddress ?? "", latitude: d.pickupLat, longitude: d.pickupLng,
                              pickedText: d.pickupLat != nil ? d.pickupAddress : nil)
        pickupContact = d.pickupContact ?? ""
        pickupPhone = d.pickupPhone ?? ""
        dropoffName = d.dropoffName ?? ""
        dropoff = AddressValue(text: d.dropoffAddress ?? "", latitude: d.dropoffLat, longitude: d.dropoffLng,
                               pickedText: d.dropoffLat != nil ? d.dropoffAddress : nil)
        dropoffContact = d.dropoffContact ?? ""
        dropoffPhone = d.dropoffPhone ?? ""
        requestedDate = Fmt.parseYMD(d.requestedDate) ?? Date()
        requestedWindow = d.requestedWindow ?? ""
        items = d.items ?? ""
        notes = d.notes ?? ""
        signatureRequired = d.signatureRequired ?? false
        loadType = LoadType(rawValue: d.loadType ?? "") ?? .bed
        rush = d.rush ?? false
        afterHours = d.afterHours ?? false
        extraStops = d.extraStops ?? 0
        miles = d.milesSource == "route" ? d.miles : nil
        original = (d.pickupAddress ?? "", d.dropoffAddress ?? "")
    }

    private func updateMiles() async {
        guard pickup.hasCoordinate, dropoff.hasCoordinate else {
            miles = nil
            return
        }
        // When editing, keep the saved miles until an address changes.
        if let original, original.pickup == pickup.text, original.dropoff == dropoff.text, miles != nil { return }
        calculatingMiles = true
        defer { calculatingMiles = false }
        let result = await RouteMiles.drivingMiles(from: pickup, to: dropoff)
        guard !Task.isCancelled else { return }
        miles = result
    }

    // MARK: Submit

    private func buildBody() -> JSONBody {
        var body: JSONBody = [
            "po_number": poNumber.trimmed,
            "pickup_name": pickupName.trimmed,
            "pickup_address": pickup.text.trimmed,
            "pickup_contact": pickupContact.trimmed,
            "pickup_phone": pickupPhone.trimmed,
            "dropoff_name": dropoffName.trimmed,
            "dropoff_address": dropoff.text.trimmed,
            "dropoff_contact": dropoffContact.trimmed,
            "dropoff_phone": dropoffPhone.trimmed,
            "requested_date": Fmt.ymd(requestedDate),
            "requested_window": requestedWindow.trimmed,
            "items": items.trimmed,
            "notes": notes.trimmed,
            "signature_required": signatureRequired,
            "load_type": loadType.rawValue,
            "rush": rush,
            "after_hours": afterHours,
            "extra_stops": extraStops,
        ]

        let addressesChanged = original.map { $0.pickup != pickup.text || $0.dropoff != dropoff.text } ?? true
        if let miles,
           let pickupLat = pickup.latitude, let pickupLng = pickup.longitude,
           let dropoffLat = dropoff.latitude, let dropoffLng = dropoff.longitude {
            // Both picked from suggestions: send the route miles and coordinates.
            body["miles"] = miles
            body["miles_source"] = "route"
            body["pickup_lat"] = pickupLat
            body["pickup_lng"] = pickupLng
            body["dropoff_lat"] = dropoffLat
            body["dropoff_lng"] = dropoffLng
        } else if isEdit && addressesChanged {
            // Typed by hand: clear old miles so the server doesn't price the old route.
            for key in ["miles", "pickup_lat", "pickup_lng", "dropoff_lat", "dropoff_lng"] {
                body[key] = NSNull()
            }
        }

        if isAdminCreate, let companyId { body["company_id"] = companyId }
        return body
    }

    private func submit() async {
        guard canSubmit else { return }
        saving = true
        defer { saving = false }
        do {
            switch mode {
            case .create, .adminCreate:
                let delivery = try await session.api.createDelivery(buildBody())
                if case .create = mode {
                    RememberedPickup(name: pickupName.trimmed, address: pickup.text.trimmed,
                                     contact: pickupContact.trimmed, phone: pickupPhone.trimmed,
                                     latitude: pickup.latitude, longitude: pickup.longitude).save()
                }
                created = delivery
                onSaved?(delivery)
            case .edit(let d, _):
                let delivery = try await session.api.updateDelivery(id: d.id, buildBody())
                onSaved?(delivery)
            }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func shareTracking(_ delivery: Delivery) async {
        sharing = true
        defer { sharing = false }
        do {
            let link = try await session.api.shareLink(id: delivery.id)
            if let url = URL(string: link.url) { share = ShareItem(url) }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    /// Clears the form for another booking, keeping the pickup.
    private func resetForm() {
        created = nil
        poNumber = ""
        dropoffName = ""
        dropoff = AddressValue()
        dropoffContact = ""
        dropoffPhone = ""
        requestedDate = Date()
        requestedWindow = ""
        items = ""
        notes = ""
        signatureRequired = false
        loadType = .bed
        rush = false
        afterHours = false
        extraStops = 0
        miles = nil
        if isAdminCreate { companyId = nil }
    }
}

struct DeliverySuccessView: View {
    let delivery: Delivery
    let sharing: Bool
    let onShare: () -> Void
    let onBookAnother: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(Brand.lime)
                    .padding(.top, 40)
                    .accessibilityHidden(true)
                Text("Delivery \(delivery.numberText) booked")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                Text(delivery.displayTitle)
                    .font(.headline)
                    .foregroundStyle(Brand.secondaryText)
                    .multilineTextAlignment(.center)
                if delivery.pricesVisible, let price = delivery.finalPrice ?? delivery.priceEstimate {
                    VStack(spacing: 4) {
                        Text(Fmt.money(price))
                            .font(.title.weight(.bold))
                        Text(delivery.finalPrice != nil ? "Price" : "Estimate, final price may vary")
                            .font(.footnote)
                            .foregroundStyle(Brand.secondaryText)
                    }
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(Brand.card, in: RoundedRectangle(cornerRadius: 12))
                }
                Text("Brandon gets a notification right away. You'll see updates in Deliveries.")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
                    .multilineTextAlignment(.center)

                VStack(spacing: 12) {
                    NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                        Text("View delivery")
                    }
                    .buttonStyle(PrimaryButtonStyle())

                    Button(action: onShare) {
                        HStack {
                            if sharing { ProgressView().tint(Brand.navy) }
                            Label("Share tracking link", systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(sharing)

                    Button("Book another delivery", action: onBookAnother)
                        .padding(.top, 4)
                }
                .padding(.top, 8)
            }
            .padding(24)
        }
        .background(Brand.background)
    }
}
