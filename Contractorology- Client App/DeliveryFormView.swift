import SwiftUI

/// The New Delivery tab: the form, then a success screen.
struct NewDeliveryTab: View {
    var body: some View {
        DeliveryFormView(mode: .create)
    }
}

/// The last pickup used, remembered between bookings. Cleared on sign out so the next login on this
/// phone doesn't get another company's pickup.
struct RememberedPickup: Codable {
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

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

struct DeliveryFormView: View {
    enum Mode {
        /// A customer booking for their company.
        case create
        #if ADMIN
        /// The admin booking for a customer (requires a customer).
        case adminCreate
        #endif
        /// Editing an existing delivery.
        case edit(Delivery, isAdmin: Bool)
    }

    let mode: Mode
    var onSaved: ((Delivery) -> Void)?

    #if ADMIN
    /// Admin only: the customer to pre-pick.
    var presetCompanyId: String?

    init(mode: Mode, presetCompanyId: String? = nil, onSaved: ((Delivery) -> Void)? = nil) {
        self.mode = mode
        self.presetCompanyId = presetCompanyId
        self.onSaved = onSaved
    }
    #else
    init(mode: Mode, onSaved: ((Delivery) -> Void)? = nil) {
        self.mode = mode
        self.onSaved = onSaved
    }
    #endif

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
    #if ADMIN
    /// Admin create: the client this delivery is for.
    @State private var client: Company?
    /// What the last picked client put in the pickup, so picking another client can replace it.
    @State private var autoFilledPickup: (name: String, address: String)?
    #endif

    // Supporting state
    @State private var miles: Double?
    @State private var calculatingMiles = false
    @State private var rates: Rates?
    @State private var showsPrices = false
    @State private var prepared = false
    @State private var prepareError: String?
    /// Editing: the saved addresses and miles, to tell what the user changed.
    @State private var original: (pickup: String, dropoff: String, miles: Double?)?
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
        #if ADMIN
        if case .adminCreate = mode { return true }
        #endif
        return false
    }

    private var canSubmit: Bool {
        #if ADMIN
        !dropoff.text.trimmed.isEmpty && !saving && (!isAdminCreate || client != nil)
        #else
        !dropoff.text.trimmed.isEmpty && !saving
        #endif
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
        ScrollViewReader { proxy in
        Form {
            #if ADMIN
            if isAdminCreate {
                Section("Customer") {
                    ClientPickerField(selection: $client)
                        .onChange(of: client?.id) { _, _ in
                            guard let client else { return }
                            fillPickup(from: client)
                        }
                }
                .brandRow()
            }
            #endif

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
                        .id("price")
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
        .task {
            #if DEBUG
            // Screenshot mode: show the price estimate.
            if DemoMode.isOn && DemoMode.screen == "newDeliveryEstimate" {
                try? await Task.sleep(for: .milliseconds(400))
                proxy.scrollTo("price", anchor: .center)
            }
            #endif
        }
        }
    }

    // MARK: Loading

    private func prepare() async {
        prepareError = nil
        // The rate sheet loads alongside the rest; the form still works without it (no estimate).
        async let loadedRates = try? session.api.rates()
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
                #if DEBUG
                if DemoMode.isOn { fillDemoBooking() }
                #endif
            #if ADMIN
            case .adminCreate:
                showsPrices = true
                if let presetCompanyId {
                    // From a customer's detail screen: use the cached client, or fetch that one client.
                    var preset = session.clients.client(id: presetCompanyId)
                    if preset == nil { preset = try? await session.api.adminCompany(id: presetCompanyId) }
                    client = preset
                    if let preset { fillPickup(from: preset) }
                }
            #endif
            case .edit(let d, let isAdmin):
                fill(from: d)
                showsPrices = isAdmin || d.pricesVisible
            }
            rates = await loadedRates
            prepared = true
        } catch {
            if let message = userMessage(for: error) { prepareError = message }
        }
    }

    #if ADMIN
    /// Picking a client fills the pickup name and address from the client. Each field is only replaced
    /// if it's empty or still holds what the last picked client put there, so anything the admin typed stays.
    private func fillPickup(from client: Company) {
        let nameUntouched = pickupName.trimmed.isEmpty || pickupName == autoFilledPickup?.name
        let addressUntouched = pickup.text.trimmed.isEmpty || pickup.text == autoFilledPickup?.address
        if nameUntouched { pickupName = client.name ?? "" }
        if addressUntouched { pickup = AddressValue(text: client.address ?? "") }
        autoFilledPickup = (nameUntouched ? pickupName : autoFilledPickup?.name ?? "",
                            addressUntouched ? pickup.text : autoFilledPickup?.address ?? "")
    }
    #endif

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
        // Show the saved miles whatever their source, so miles the admin typed in aren't hidden.
        miles = d.miles
        original = (d.pickupAddress ?? "", d.dropoffAddress ?? "", d.miles)
    }

    #if DEBUG
    /// Screenshot mode: a realistic booking with both addresses picked and route miles filled in.
    private func fillDemoBooking() {
        let pickupText = "2400 NW Front Ave, Portland, OR 97209"
        let dropoffText = "7200 SW Hunziker St, Tigard, OR 97223"
        pickupName = "Cascade Supply Co."
        pickup = AddressValue(text: pickupText, latitude: 45.5401, longitude: -122.6964, pickedText: pickupText)
        pickupContact = "Will at the counter"
        pickupPhone = "(503) 555-0100"
        poNumber = "PO 7744"
        dropoffName = "Tigard warehouse expansion"
        dropoff = AddressValue(text: dropoffText, latitude: 45.4220, longitude: -122.7633, pickedText: dropoffText)
        dropoffContact = "Joe (foreman)"
        dropoffPhone = "(503) 555-0187"
        requestedDate = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        requestedWindow = "Before 10am"
        items = "12 sticks 4 in ABS, 2 boxes fittings"
        notes = "Gate code 4512"
        signatureRequired = true
        loadType = .pipeRack
        miles = 11.6
    }
    #endif

    private func updateMiles() async {
        #if DEBUG
        if DemoMode.isOn { return }
        #endif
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
        if isEdit && !addressesChanged && original?.miles != nil {
            // Same addresses and the delivery already has miles (route or typed in by the admin):
            // leave them alone rather than replacing them with a fresh route.
        } else if let miles,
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

        #if ADMIN
        if isAdminCreate, let client { body["company_id"] = client.id }
        #endif
        return body
    }

    private func submit() async {
        guard canSubmit else { return }
        saving = true
        defer { saving = false }
        do {
            switch mode {
            #if ADMIN
            case .create, .adminCreate:
                try await create()
            #else
            case .create:
                try await create()
            #endif
            case .edit(let d, _):
                let delivery = try await session.api.updateDelivery(id: d.id, buildBody())
                onSaved?(delivery)
            }
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    /// POST /deliveries for a new booking (customer, or the admin booking for a client).
    private func create() async throws {
        let delivery = try await session.api.createDelivery(buildBody())
        if case .create = mode {
            RememberedPickup(name: pickupName.trimmed, address: pickup.text.trimmed,
                             contact: pickupContact.trimmed, phone: pickupPhone.trimmed,
                             latitude: pickup.latitude, longitude: pickup.longitude).save()
        }
        created = delivery
        onSaved?(delivery)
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
        #if ADMIN
        if isAdminCreate { client = nil }
        #endif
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
                Text("\(delivery.name) booked")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                if let place = delivery.placeSubtitle {
                    Text(place)
                        .font(.headline)
                        .foregroundStyle(Brand.secondaryText)
                        .multilineTextAlignment(.center)
                }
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
