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
    /// Book again: a past delivery to copy into a new one (see `copy(from:)`).
    var template: Delivery?

    #if ADMIN
    /// Admin only: the customer to pre-pick.
    var presetCompanyId: String?

    init(mode: Mode, presetCompanyId: String? = nil, template: Delivery? = nil, onSaved: ((Delivery) -> Void)? = nil) {
        self.mode = mode
        self.presetCompanyId = presetCompanyId
        self.template = template
        self.onSaved = onSaved
    }
    #else
    init(mode: Mode, template: Delivery? = nil, onSaved: ((Delivery) -> Void)? = nil) {
        self.mode = mode
        self.template = template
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
    /// False when Book again leaves the date empty (it's left out of the booking until set).
    @State private var hasDate = true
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
    /// Bumped by each miles calculation; only the newest may set the miles or end the spinner.
    @State private var milesGeneration = 0
    /// Sent as `client_id` on every try of this booking, so a retry after a dropped connection returns the
    /// delivery already made instead of a second one. A new one after a booking goes through.
    @State private var bookingClientID = UUID()
    /// Both addresses had pins but no route came back (or it timed out).
    @State private var milesFailed = false
    /// Bumped by "Try again" under Price to work out the miles again.
    @State private var milesRetry = 0
    @State private var loadingRates = false
    /// Bumped each time the app fills in an address, so a slow pin lookup for an older fill is dropped.
    @State private var pickupFill = 0
    @State private var dropoffFill = 0
    /// The text a pin lookup is running for, on each side (nil when none is).
    @State private var pickupLookupText: String?
    @State private var dropoffLookupText: String?
    /// Bumped when a client is picked, to close the pickup address suggestions.
    @State private var closePickupSuggestions = 0
    /// After hours was turned on by the app for a Saturday or Sunday (not by hand), so it may turn it off.
    @State private var afterHoursAuto = false
    /// The person flipped After hours themselves: the date never changes it again on this form.
    @State private var afterHoursByHand = false
    /// Customer app: asking "Book without a price?" before booking.
    @State private var confirmNoPrice = false
    /// Customer app: the server's 402 `needs_card` message, with Add card.
    @State private var needsCardMessage: String?
    @State private var cardPage: CardPage?
    @State private var openingCardPage = false

    private struct CardPage: Identifiable {
        let id = UUID()
        let url: URL
    }

    private enum Side { case pickup, dropoff }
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
    /// Order files picked on the form; they upload right after the delivery is booked.
    @State private var fileQueue = OrderFileQueue()
    @State private var showAddFiles = false
    /// Saved job sites: pick one for the drop off, or save the current drop off.
    @State private var showJobSites = false
    @State private var savingSite = false
    @State private var siteMessage: String?
    /// Book again: miles and where they came from, kept while both addresses are unchanged.
    @State private var copiedMilesSource: String?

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
        // Not while a pin is being looked up or the route worked out: the miles (and price) would be
        // missing or old.
        #if ADMIN
        !dropoff.text.trimmed.isEmpty && !saving && !findingMiles && (!isAdminCreate || client != nil)
        #else
        !dropoff.text.trimmed.isEmpty && !saving && !findingMiles
        #endif
    }

    /// A pin lookup is running for an address as it reads now. Picking a suggestion or editing the text
    /// ends this at once, even while the lookup itself is still finishing.
    private var lookingUpPins: Bool {
        (pickupLookupText != nil && pickupLookupText == pickup.text && !pickup.hasCoordinate)
            || (dropoffLookupText != nil && dropoffLookupText == dropoff.text && !dropoff.hasCoordinate)
    }

    /// Shows the miles spinner and keeps Book off.
    private var findingMiles: Bool { calculatingMiles || lookingUpPins }

    private var routeKey: String { "\(pickup.coordinateKey)|\(dropoff.coordinateKey)|\(milesRetry)" }

    private static let termsURL = URL(string: "https://contractorology.co/terms")!

    /// Customer app, booking: only for customers who see prices (not day rate).
    private var showsCargoCoverage: Bool {
        #if ADMIN
        false
        #else
        if case .create = mode { return showsPrices }
        return false
        #endif
    }

    /// The admin names the customer with `company_id`; customers use their own list.
    private var siteCompanyID: String? {
        #if ADMIN
        client?.id
        #else
        nil
        #endif
    }

    private var canUseJobSites: Bool {
        #if ADMIN
        !isAdminCreate || client != nil
        #else
        true
        #endif
    }

    private var estimate: Double? {
        rates?.estimate(miles: miles, loadType: loadType, rush: rush, afterHours: afterHours, extraStops: extraStops)
    }

    var body: some View {
        Group {
            if let created {
                DeliverySuccessView(delivery: created, sharing: sharing, fileQueue: fileQueue, onShare: {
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
        .navigationTitle(created != nil ? "Booked" : (isEdit ? "Edit delivery" : (template != nil ? "Book again" : "New Delivery")))
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            if isEdit || isAdminCreate || template != nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button(created != nil ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .task { if !prepared { await prepare() } }
        .task(id: routeKey) { await updateMiles() }
        .errorAlert($errorMessage)
        .shareSheet($share)
        .sheet(isPresented: $showAddFiles) {
            AddFilesSheet { fileQueue.add($0) }
        }
        .sheet(isPresented: $showJobSites) {
            JobSitesSheet(companyID: siteCompanyID) { pick(site: $0) }
        }
        .alert("Job site", isPresented: Binding(get: { siteMessage != nil }, set: { if !$0 { siteMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(siteMessage ?? "")
        }
        .alert("Book without a price?", isPresented: $confirmNoPrice) {
            Button("Book") { Task { await submit(priceConfirmed: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Brandon will confirm it with you.")
        }
        .alert("Add a card", isPresented: Binding(get: { needsCardMessage != nil }, set: { if !$0 { needsCardMessage = nil } })) {
            Button("Add card") { Task { await openCardPage() } }
            Button("Not now", role: .cancel) {}
        } message: {
            Text(needsCardMessage ?? "")
        }
        // The card page opens over the form, so everything typed is still there afterwards.
        .sheet(item: $cardPage) { page in
            SafariView(url: page.url)
                .ignoresSafeArea()
        }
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
                AddressField(title: "Pickup address", value: $pickup, onEndEditing: { appFilled(.pickup) },
                             closeSuggestions: closePickupSuggestions)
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
                AddressField(title: "Drop off address (required)", value: $dropoff) { appFilled(.dropoff) }
                TextField("Drop off contact", text: $dropoffContact)
                    .textContentType(.name)
                TextField("Drop off phone", text: $dropoffPhone)
                    .keyboardType(.phonePad)
                if !isEdit {
                    HStack(spacing: 10) {
                        Button {
                            showJobSites = true
                        } label: {
                            Label("Saved job sites", systemImage: "mappin.and.ellipse")
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        Button {
                            Task { await saveJobSite() }
                        } label: {
                            if savingSite {
                                ProgressView().frame(maxWidth: .infinity, minHeight: 36)
                            } else {
                                Label("Save this job site", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                        }
                        .disabled(dropoff.text.trimmed.isEmpty || savingSite)
                    }
                    .buttonStyle(.bordered)
                    .tint(Brand.tint)
                    .font(.subheadline.weight(.semibold))
                    .disabled(!canUseJobSites)
                }
            } header: {
                Text("Drop off")
            } footer: {
                if !isEdit && !canUseJobSites {
                    Text("Pick the customer first to use their saved job sites.")
                } else {
                    Text("Pick addresses from the suggestions so we can work out the miles.")
                }
            }
            .brandRow()

            Section("When") {
                if hasDate {
                    DatePicker("Requested date", selection: $requestedDate, displayedComponents: .date)
                } else {
                    HStack {
                        Text("Requested date")
                        Spacer()
                        Button("Set date") {
                            requestedDate = Date()
                            hasDate = true
                        }
                    }
                }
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
                // Set by hand: the app never changes it again for the date.
                Toggle("After hours, weekend or holiday", isOn: Binding(
                    get: { afterHours },
                    set: { afterHours = $0; afterHoursAuto = false; afterHoursByHand = true }
                ))
                Stepper("Extra stops: \(extraStops)", value: $extraStops, in: 0...10)
            }
            .brandRow()

            if showsPrices {
                Section {
                    HStack {
                        Text("Miles (one way)")
                        Spacer()
                        if findingMiles {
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
                    priceFooter
                }
                .brandRow()
            }

            if !isEdit {
                Section {
                    ForEach(fileQueue.items) { item in
                        QueuedFileRow(item: item) { fileQueue.setKind($0, for: item.id) }
                    }
                    .onDelete { offsets in
                        offsets.map { fileQueue.items[$0].id }.forEach(fileQueue.remove)
                    }
                    Button {
                        showAddFiles = true
                    } label: {
                        Label("Add pick ticket, PO or photos", systemImage: "paperclip")
                    }
                } header: {
                    Text("Order files")
                } footer: {
                    Text("Uploaded right after the delivery is booked.")
                }
                .brandRow()
            }

            if showsCargoCoverage {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cargo is covered up to $100,000 per load. If yours is worth more, tell Brandon in writing before pickup for a quote on higher coverage.")
                            .font(.footnote)
                        Link("Terms", destination: Self.termsURL)
                            .font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(Brand.secondaryText)
                    .accessibilityIdentifier("cargoCoverageLine")
                }
                .listRowBackground(Color.clear)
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
        // On the form only, so filling in an existing delivery's date never counts as a change.
        .onChange(of: requestedDate) { applyWeekendRule() }
        .onChange(of: hasDate) { applyWeekendRule() }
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

    /// The note under Price: what's missing for an estimate, with Try again where that can help.
    @ViewBuilder
    private var priceFooter: some View {
        if estimate != nil {
            Text("Estimate, final price may vary.")
        } else if miles == nil {
            if findingMiles {
                EmptyView()
            } else if !pickup.hasCoordinate && !dropoff.hasCoordinate {
                Text("Pick both addresses from the suggestions to see an estimate.")
            } else if !pickup.hasCoordinate {
                Text("Pick the pickup address from the suggestions to see an estimate.")
            } else if !dropoff.hasCoordinate {
                Text("Pick the drop off address from the suggestions to see an estimate.")
            } else if milesFailed {
                retryNote("Couldn't work out the miles.") { milesRetry += 1 }
                    .accessibilityIdentifier("milesFailedNote")
            }
        } else if rates == nil {
            retryNote("Couldn't load prices.") { Task { await loadRates() } }
                .disabled(loadingRates)
                .accessibilityIdentifier("ratesFailedNote")
        }
    }

    private func retryNote(_ text: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text)
            Button("Try again", action: action)
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
        }
    }

    private func loadRates() async {
        loadingRates = true
        defer { loadingRates = false }
        if let loaded = try? await session.api.rates() { rates = loaded }
    }

    /// A Saturday or Sunday turns After hours on; a weekday turns it back off, but only if the app turned it
    /// on. Never touches it once it was set by hand.
    private func applyWeekendRule() {
        guard !afterHoursByHand else { return }
        let weekend = hasDate && Calendar.current.isDateInWeekend(requestedDate)
        if weekend {
            if !afterHours {
                afterHours = true
                afterHoursAuto = true
            }
        } else if afterHoursAuto {
            afterHours = false
            afterHoursAuto = false
        }
    }

    // MARK: Pins for addresses without one

    /// Looks up the pin for an address that has text but no pin (filled in by the app, or typed by hand),
    /// with the miles spinner showing and Book off meanwhile (up to `AddressLookup.timeout`). The result is
    /// used only if the address is still that text, no newer lookup started, and it has no pin yet, so a
    /// suggestion picked meanwhile always wins.
    private func lookUpPin(_ side: Side) {
        let value = side == .pickup ? pickup : dropoff
        let text = value.text
        guard !value.hasCoordinate, !text.trimmed.isEmpty else { return }
        let fill = side == .pickup ? pickupFill : dropoffFill
        switch side {
        case .pickup: pickupLookupText = text
        case .dropoff: dropoffLookupText = text
        }
        Task {
            let found = await AddressLookup.pinned(text)
            switch side {
            case .pickup:
                guard pickupFill == fill else { return }
                pickupLookupText = nil
                guard let found, pickup.text == text, !pickup.hasCoordinate else { return }
                pickup = found
            case .dropoff:
                guard dropoffFill == fill else { return }
                dropoffLookupText = nil
                guard let found, dropoff.text == text, !dropoff.hasCoordinate else { return }
                dropoff = found
            }
        }
    }

    /// The app filled in the pickup (or drop off), or the person left the field with typed text and no pin:
    /// newer than any lookup still running, then look it up.
    private func appFilled(_ side: Side) {
        switch side {
        case .pickup: pickupFill += 1
        case .dropoff: dropoffFill += 1
        }
        lookUpPin(side)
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
            if let template, !isEdit { copy(from: template) }
            // Addresses filled in as text only get their pins quietly (miles already there are kept).
            appFilled(.pickup)
            appFilled(.dropoff)
            // A new booking dated a Saturday or Sunday starts with After hours on (an existing one is left
            // as saved).
            if !isEdit { applyWeekendRule() }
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
        // Suggestions left open under the pickup address would cover the form; close them either way.
        closePickupSuggestions += 1
        let nameUntouched = pickupName.trimmed.isEmpty || pickupName == autoFilledPickup?.name
        let addressUntouched = pickup.text.trimmed.isEmpty || pickup.text == autoFilledPickup?.address
        if nameUntouched { pickupName = client.name ?? "" }
        if addressUntouched {
            pickup = AddressValue(text: client.address ?? "")
            appFilled(.pickup)
        }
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
        // No requested date stays empty (with Set date), instead of being saved as today.
        let savedDate = Fmt.parseYMD(d.requestedDate)
        hasDate = savedDate != nil
        requestedDate = savedDate ?? Date()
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

    /// Book again. Copies pickup and drop off (name, address, contact, phone, pin), load type, miles and
    /// their source, extra stops, items, notes and signature required. Leaves the date, window and PO empty
    /// (no files, no final price), turns rush and after hours off, and drops notes lines that start with
    /// "Booked on contractorology.co by".
    private func copy(from d: Delivery) {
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
        loadType = LoadType(rawValue: d.loadType ?? "") ?? .bed
        extraStops = d.extraStops ?? 0
        items = d.items ?? ""
        notes = (d.notes ?? "")
            .components(separatedBy: "\n")
            .filter { !$0.trimmed.hasPrefix("Booked on contractorology.co by") }
            .joined(separator: "\n")
            .trimmed
        signatureRequired = d.signatureRequired ?? false
        poNumber = ""
        hasDate = false
        requestedWindow = ""
        rush = false
        afterHours = false
        miles = d.miles
        copiedMilesSource = d.miles == nil ? nil : (d.milesSource ?? "route")
        original = (d.pickupAddress ?? "", d.dropoffAddress ?? "", d.miles)
        fileQueue.clear()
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

    /// How long to wait for the route before giving up (no miles, no estimate; Book works again).
    private static let milesTimeout: Duration = .seconds(8)

    private func updateMiles() async {
        #if DEBUG
        if DemoMode.isOn { return }
        #endif
        // Any calculation still running is out of date now: it may no longer touch the miles or spinner.
        milesGeneration += 1
        let generation = milesGeneration
        milesFailed = false
        // When editing or booking again, both addresses as saved means the saved miles, also after picking
        // another address and then the original one again (or when a pin was just found for one).
        if let original, original.pickup == pickup.text, original.dropoff == dropoff.text,
           let savedMiles = original.miles {
            miles = savedMiles
            calculatingMiles = false
            return
        }
        guard pickup.hasCoordinate, dropoff.hasCoordinate else {
            miles = nil
            calculatingMiles = false
            return
        }
        // The old route's miles would price the wrong trip, so they go right away.
        miles = nil
        calculatingMiles = true
        let result = await RouteMiles.drivingMiles(from: pickup, to: dropoff, timeout: Self.milesTimeout)
        guard generation == milesGeneration else { return }
        calculatingMiles = false
        guard !Task.isCancelled else { return }
        miles = result
        milesFailed = result == nil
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
            "requested_window": requestedWindow.trimmed,
            "items": items.trimmed,
            "notes": notes.trimmed,
            "signature_required": signatureRequired,
            "load_type": loadType.rawValue,
            "rush": rush,
            "after_hours": afterHours,
            "extra_stops": extraStops,
        ]

        if hasDate { body["requested_date"] = Fmt.ymd(requestedDate) }

        let pickupChanged = original.map { $0.pickup != pickup.text } ?? true
        let dropoffChanged = original.map { $0.dropoff != dropoff.text } ?? true
        let addressesChanged = pickupChanged || dropoffChanged

        // Coordinates: whichever pair each address has, even when the other has none or the route failed.
        // An edited address without a pin clears its old coordinates, so the old place isn't kept.
        for (value, prefix, changed) in [(pickup, "pickup", pickupChanged), (dropoff, "dropoff", dropoffChanged)] {
            if let lat = value.latitude, let lng = value.longitude {
                body["\(prefix)_lat"] = lat
                body["\(prefix)_lng"] = lng
            } else if isEdit && changed {
                body["\(prefix)_lat"] = NSNull()
                body["\(prefix)_lng"] = NSNull()
            }
        }

        if !isEdit, !addressesChanged, let source = copiedMilesSource, let copied = original?.miles {
            // Book again with the same addresses: the old delivery's miles and where they came from.
            body["miles"] = copied
            body["miles_source"] = source
        } else if isEdit && !addressesChanged && original?.miles != nil {
            // Same addresses and the delivery already has miles (route or typed in by the admin):
            // leave them alone rather than replacing them with a fresh route.
        } else if let miles, pickup.hasCoordinate, dropoff.hasCoordinate {
            // Both pinned: send the route miles.
            body["miles"] = miles
            body["miles_source"] = "route"
        } else if isEdit && addressesChanged {
            // An address changed and there are no new miles: clear the old ones so the server doesn't
            // price the old route.
            body["miles"] = NSNull()
        }

        #if ADMIN
        if isAdminCreate, let client { body["company_id"] = client.id }
        #endif
        // The same id on every try of this booking: a retry returns the delivery already made.
        if !isEdit { body["client_id"] = bookingClientID.uuidString.lowercased() }
        return body
    }

    /// Customer app: booking now would go without a price (no estimate), for a customer who sees prices.
    private var wouldBookWithoutPrice: Bool {
        #if ADMIN
        false
        #else
        if case .create = mode { return showsPrices && estimate == nil }
        return false
        #endif
    }

    private func submit(priceConfirmed: Bool = false) async {
        guard canSubmit else { return }
        if wouldBookWithoutPrice && !priceConfirmed {
            confirmNoPrice = true
            return
        }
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
        } catch APIError.needsCard(let message) {
            #if ADMIN
            errorMessage = message
            #else
            // The form stays as typed; after adding the card, Book delivery sends it again.
            needsCardMessage = message
            #endif
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    /// `POST /company/card`, then the card page in Safari over the form.
    private func openCardPage() async {
        guard !openingCardPage else { return }
        openingCardPage = true
        defer { openingCardPage = false }
        do {
            cardPage = CardPage(url: try await session.api.companyCardPage())
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    /// POST /deliveries for a new booking (customer, or the admin booking for a client).
    private func create() async throws {
        let delivery = try await session.api.createDelivery(buildBody())
        // Booked (or found as already booked): the next booking on this form is a new one.
        bookingClientID = UUID()
        if case .create = mode {
            RememberedPickup(name: pickupName.trimmed, address: pickup.text.trimmed,
                             contact: pickupContact.trimmed, phone: pickupPhone.trimmed,
                             latitude: pickup.latitude, longitude: pickup.longitude).save()
        }
        created = delivery
        onSaved?(delivery)
        // The delivery is booked whatever happens to the files; failed ones can be retried one by one.
        await fileQueue.uploadAll(deliveryID: delivery.id)
    }

    /// Fills the drop off from a saved job site.
    private func pick(site: JobSite) {
        dropoffName = site.name ?? ""
        dropoff = AddressValue(text: site.address ?? "", latitude: site.lat, longitude: site.lng,
                               pickedText: site.lat != nil ? site.address : nil)
        dropoffContact = site.contact ?? ""
        dropoffPhone = site.phone ?? ""
        // A site saved without a pin gets one quietly.
        appFilled(.dropoff)
    }

    /// `POST /sites` with the current drop off (the same name and address updates the saved one).
    private func saveJobSite() async {
        savingSite = true
        defer { savingSite = false }
        let body = JobSiteBody(
            name: dropoffName.trimmed.nilIfBlank ?? dropoff.text.trimmed, address: dropoff.text.trimmed,
            lat: dropoff.latitude, lng: dropoff.longitude,
            contact: dropoffContact.trimmed, phone: dropoffPhone.trimmed, notes: "", companyId: siteCompanyID)
        do {
            let result = try await JobSitesAPI.save(body)
            siteMessage = result.updated ? "The saved job site was updated." : "Saved to your job sites."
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
        bookingClientID = UUID()
        poNumber = ""
        dropoffName = ""
        dropoff = AddressValue()
        dropoffContact = ""
        dropoffPhone = ""
        requestedDate = Date()
        hasDate = true
        requestedWindow = ""
        items = ""
        notes = ""
        signatureRequired = false
        fileQueue.clear()
        copiedMilesSource = nil
        original = nil
        loadType = .bed
        rush = false
        afterHours = false
        afterHoursAuto = false
        afterHoursByHand = false
        extraStops = 0
        miles = nil
        milesFailed = false
        dropoffFill += 1
        dropoffLookupText = nil
        // Today may be a Saturday or Sunday (the date change above runs this too, but not if it's the same day).
        applyWeekendRule()
        #if ADMIN
        if isAdminCreate { client = nil }
        #endif
    }
}

struct DeliverySuccessView: View {
    let delivery: Delivery
    let sharing: Bool
    /// Order files picked on the form, uploading or failed.
    var fileQueue: OrderFileQueue?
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
                if let fileQueue, !fileQueue.items.isEmpty {
                    filesStatus(fileQueue)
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

    /// "Uploading files…", or the delivery is booked but a file didn't upload, with Retry for each.
    private func filesStatus(_ queue: OrderFileQueue) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if queue.failedCount > 0 {
                Label(queue.failedCount == 1
                      ? "Your delivery is booked, but 1 file didn't upload."
                      : "Your delivery is booked, but \(queue.failedCount) files didn't upload.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Brand.danger)
            } else {
                ProgressView("Uploading files…")
            }
            ForEach(queue.items) { item in
                HStack {
                    Text(item.name)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    switch item.state {
                    case .uploading, .waiting:
                        ProgressView()
                    case .failed:
                        Button("Retry") {
                            Task { await queue.upload(item.id, deliveryID: delivery.id) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .font(.subheadline)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 12))
    }
}
