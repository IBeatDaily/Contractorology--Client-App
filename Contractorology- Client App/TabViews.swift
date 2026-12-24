import SwiftUI

// MARK: - Navigation routes

struct DeliveryRoute: Hashable {
    let id: String
}

#if ADMIN
struct InvoiceRoute: Hashable {
    let id: String
}

struct CompanyRoute: Hashable {
    let company: Company
    /// Opened from a tapped team notification: scroll to People.
    var scrollToPeople = false
}
#endif

extension View {
    /// Registers the detail screens every tab can push.
    func appDestinations(isAdmin: Bool) -> some View {
        self
            .navigationDestination(for: DeliveryRoute.self) { route in
                #if ADMIN
                if isAdmin {
                    AdminDeliveryDestination(id: route.id)
                } else {
                    DeliveryDetailView(deliveryId: route.id, isAdmin: false)
                }
                #else
                DeliveryDetailView(deliveryId: route.id, isAdmin: isAdmin)
                #endif
            }
            #if ADMIN
            .navigationDestination(for: InvoiceRoute.self) { route in
                InvoiceDetailView(invoiceId: route.id)
            }
            .navigationDestination(for: CompanyRoute.self) { route in
                CustomerDetailView(company: route.company, scrollToPeople: route.scrollToPeople)
            }
            #endif
    }
}

// MARK: - Customer tabs

struct CustomerTabView: View {
    let user: User

    private enum Tab: Hashable { case deliveries, newDelivery, liveMap, invoices, account }

    @State private var tab: Tab = .deliveries
    @State private var deliveriesPath = NavigationPath()
    @State private var accountPath = NavigationPath()

    init(user: User) {
        self.user = user
        #if DEBUG
        // Screenshot mode opens straight to the requested screen.
        if DemoMode.isOn {
            switch DemoMode.screen {
            case "newDelivery", "newDeliveryEstimate": _tab = State(initialValue: .newDelivery)
            case "team":
                _tab = State(initialValue: .account)
                _accountPath = State(initialValue: NavigationPath([AccountRoute.team]))
            case "liveMap": _tab = State(initialValue: .liveMap)
            case "tracking": _deliveriesPath = State(initialValue: NavigationPath([DeliveryRoute(id: "d1")]))
            default: break
            }
        }
        #endif
    }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack(path: $deliveriesPath) {
                DeliveriesListView()
                    .appDestinations(isAdmin: false)
            }
            .tabItem { Label("Deliveries", systemImage: "shippingbox") }
            .tag(Tab.deliveries)

            NavigationStack {
                NewDeliveryTab()
                    .appDestinations(isAdmin: false)
            }
            .tabItem { Label("New Delivery", systemImage: "plus.circle") }
            .tag(Tab.newDelivery)

            NavigationStack {
                LiveMapView()
            }
            .tabItem { Label("Live map", systemImage: "map") }
            .tag(Tab.liveMap)

            if user.roleKind == .customerAdmin {
                // Owners only: staff logins never see invoices.
                NavigationStack {
                    CustomerInvoicesView()
                }
                .tabItem { Label("Invoices", systemImage: "doc.text") }
                .tag(Tab.invoices)
            }

            // Owners open Team from a row in Account, so they have five tabs and no More tab.
            NavigationStack(path: $accountPath) {
                AccountView()
            }
            .tabItem { Label("Account", systemImage: "person.crop.circle") }
            .tag(Tab.account)
        }
        #if !ADMIN
        // A tapped notification. Runs once this view is showing, so a tap that launched the app waits
        // through login (and Face ID) first.
        .task(id: PushManager.shared.pendingTap?.id) {
            openTappedNotification()
        }
        // Asked once, before the iOS prompt, so customers know what the notifications are for.
        .alert("Get delivery updates?", isPresented: Binding(
            get: { PushManager.shared.showPermissionExplanation },
            set: { _ in }
        )) {
            Button("Turn on notifications") {
                Task { await PushManager.shared.answerPermissionExplanation(allow: true) }
            }
            Button("Not now", role: .cancel) {
                Task { await PushManager.shared.answerPermissionExplanation(allow: false) }
            }
        } message: {
            Text("We'll let you know when your delivery is picked up and when it's delivered.")
        }
        #endif
    }

    #if !ADMIN
    /// A notification with a `delivery_id` opens that delivery on the Deliveries tab; any other
    /// notification just shows the Deliveries list.
    private func openTappedNotification() {
        let push = PushManager.shared
        guard let tap = push.pendingTap else { return }
        push.pendingTap = nil
        tab = .deliveries
        if let id = tap.target.deliveryID {
            deliveriesPath = NavigationPath([DeliveryRoute(id: id)])
        } else {
            deliveriesPath = NavigationPath()
        }
    }
    #endif
}

// MARK: - Admin tabs

#if ADMIN
struct AdminTabView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    private enum Tab: Hashable { case deliveries, customers, invoices, expenses, more }

    @State private var tab: Tab = .deliveries
    /// The Deliveries stack, so a tapped notification can open its delivery.
    @State private var deliveriesPath = NavigationPath()
    /// The Customers stack, so a tapped team notification can open that customer.
    @State private var customersPath = NavigationPath()
    /// The jobs list, shared with every delivery screen so changes show in the list right away.
    @State private var jobs = JobsListModel()
    /// The Today screen's answer (the Deliveries tab on iPhone, the top of the sidebar on the Mac).
    @State private var today = TodayModel()

    var body: some View {
        layout
        .environment(jobs)
        .environment(today)
        // Keep the cached client list and invite requests fresh: on launch and whenever the app
        // comes back to the foreground.
        .task {
            DeviceApprovalCenter.shared.check()
            await refreshShared()
        }
        // A tapped team or invite request notification, once the client list has loaded (or failed to).
        .task(id: CustomersTapKey(tapID: PushManager.shared.pendingTap?.id,
                                  isReady: session.clients.hasLoaded || session.clients.refreshError != nil)) {
            await openCustomersTap()
        }
        // A tapped expiration push: Today.
        .task(id: PushManager.shared.pendingTap?.id) {
            openTodayTap()
        }
        .sheet(isPresented: Bindable(DeviceApprovalCenter.shared).isSheetShowing) {
            DeviceApprovalSheet()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // A login on a new device may be waiting for approval.
                DeviceApprovalCenter.shared.check()
                Task { await refreshShared() }
                // Send waiting changes and re-read the notification permission (it may have changed).
                Outbox.shared.resume()
                Task { await PushManager.shared.refreshAuthorization() }
            }
            if phase == .background {
                // Save the work day's GPS count now, and use the background time to finish any uploads.
                LiveDayManager.shared.saveNow()
                Outbox.shared.process()
            }
        }
    }

    // MARK: Layout

    #if targetEnvironment(macCatalyst)
    /// The Mac: a sidebar instead of the bottom tabs. Mileage and the Outbox get their own rows there.
    private enum MacSection: String, CaseIterable, Identifiable {
        case today, deliveries, customers, invoices, expenses, mileage, outbox, settings
        var id: String { rawValue }

        var title: String {
            switch self {
            case .today: "Today"
            case .deliveries: "Deliveries"
            case .customers: "Customers"
            case .invoices: "Invoices"
            case .expenses: "Expenses"
            case .mileage: "Mileage"
            case .outbox: "Outbox"
            case .settings: "Settings"
            }
        }

        var symbol: String {
            switch self {
            case .today: "sun.max"
            case .deliveries: "shippingbox"
            case .customers: "building.2"
            case .invoices: "doc.text"
            case .expenses: "creditcard"
            case .mileage: "road.lanes"
            case .outbox: "tray.and.arrow.up"
            case .settings: "gearshape"
            }
        }
    }

    @State private var macSection: MacSection? = .today
    /// The Today section's stack (a delivery, invoice, Mileage or Expirations opened from it).
    @State private var todayPath = NavigationPath()

    private var layout: some View {
        NavigationSplitView {
            List(selection: $macSection) {
                ForEach(MacSection.allCases) { section in
                    Label(section.title, systemImage: section.symbol)
                        .badge(macBadge(section))
                        .tag(section)
                }
            }
            .navigationTitle("Contractorology")
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            switch macSection ?? .today {
            case .today: todayStack
            case .deliveries: deliveriesStack
            case .customers: customersStack
            case .invoices: invoicesStack
            case .expenses: ExpensesView()
            case .mileage: NavigationStack { MileageView() }
            case .outbox: NavigationStack { OutboxView() }
            case .settings: NavigationStack { MoreView() }
            }
        }
    }

    private func macBadge(_ section: MacSection) -> Int {
        switch section {
        case .deliveries: jobs.newCount
        case .customers: session.inviteRequests.requests.count
        case .outbox: Outbox.shared.count
        default: 0
        }
    }

    /// A tapped notification (or the Deliveries list) asks for the Deliveries section.
    private func showDeliveries() { macSection = .deliveries }
    private func showCustomers() { macSection = .customers }

    private func showToday() {
        macSection = .today
        todayPath = NavigationPath()
    }

    /// "N more later" on Today: the Deliveries section on Active.
    private func showActive() {
        jobs.filter = .active
        macSection = .deliveries
    }

    /// The Mac's Today: its own screen at the top of the sidebar.
    private var todayStack: some View {
        NavigationStack(path: $todayPath) {
            TodayList(openWorkDay: nil, showActive: showActive, showCustomers: showCustomers, isStandalone: true)
                .navigationTitle("Today")
                .navigationBarTitleDisplayMode(.inline)
                .brandNavigationBar()
                .macCommands(refresh: { Task { await today.refresh() } })
                .appDestinations(isAdmin: true)
        }
    }
    #else
    private var layout: some View {
        TabView(selection: $tab) {
            deliveriesStack
                .tabItem { Label("Deliveries", systemImage: "shippingbox") }
                .badge(jobs.newCount)
                .tag(Tab.deliveries)

            customersStack
                .tabItem { Label("Customers", systemImage: "building.2") }
                .badge(session.inviteRequests.requests.count)
                .tag(Tab.customers)

            invoicesStack
                .tabItem { Label("Invoices", systemImage: "doc.text") }
                .tag(Tab.invoices)

            ExpensesView()
                .tabItem { Label("Expenses", systemImage: "creditcard") }
                .tag(Tab.expenses)

            NavigationStack {
                MoreView()
            }
            .tabItem { Label("More", systemImage: "ellipsis.circle") }
            .badge(Outbox.shared.blockedCount)
            .tag(Tab.more)
        }
    }

    private func showDeliveries() { tab = .deliveries }
    private func showCustomers() { tab = .customers }

    /// The Deliveries tab on Today, with no search and nothing pushed.
    private func showToday() {
        tab = .deliveries
        deliveriesPath = NavigationPath()
        jobs.query = ""
        jobs.filter = .today
    }
    #endif

    /// A tapped `expiration` push opens Today.
    private func openTodayTap() {
        let push = PushManager.shared
        guard let tap = push.pendingTap, tap.target == .today else { return }
        push.pendingTap = nil
        showToday()
        today.refreshSoon()
    }

    private var deliveriesStack: some View {
        NavigationStack(path: $deliveriesPath) {
            AdminJobsListView(onOpenCustomers: showCustomers) { deliveryID in
                // A tapped notification: show the Deliveries tab with that delivery (or just the list).
                showDeliveries()
                var path = NavigationPath()
                if let deliveryID { path.append(DeliveryRoute(id: deliveryID)) }
                deliveriesPath = path
            }
            .appDestinations(isAdmin: true)
        }
    }

    private var customersStack: some View {
        NavigationStack(path: $customersPath) {
            CustomersView()
                .appDestinations(isAdmin: true)
        }
    }

    // MARK: Team and invite request notifications

    private struct CustomersTapKey: Equatable {
        let tapID: UUID?
        let isReady: Bool
    }

    /// A tapped `team` push opens that customer scrolled to People; an `invite_request` push opens the
    /// Customers list with the request's approve sheet. Either falls back to the Customers list with a note.
    private func openCustomersTap() async {
        let push = PushManager.shared
        guard let tap = push.pendingTap else { return }
        let router = AdminNoticeRouter.shared
        switch tap.target {
        case .team(let companyID):
            guard session.clients.hasLoaded || session.clients.refreshError != nil else { return }
            var company = session.clients.client(id: companyID)
            if company == nil, let companyID {
                company = try? await session.api.adminCompany(id: companyID)
                guard !Task.isCancelled, push.pendingTap?.id == tap.id else { return }
            }
            push.pendingTap = nil
            showCustomers()
            if let company {
                customersPath = NavigationPath([CompanyRoute(company: company, scrollToPeople: true)])
            } else {
                customersPath = NavigationPath()
                router.customersNotice = "Couldn't open that customer. They may have been removed, or there's no signal."
            }

        case .inviteRequest(let requestID):
            guard session.clients.hasLoaded || session.clients.refreshError != nil else { return }
            await session.inviteRequests.refresh()
            guard !Task.isCancelled, push.pendingTap?.id == tap.id else { return }
            push.pendingTap = nil
            showCustomers()
            customersPath = NavigationPath()
            if let requestID, session.inviteRequests.requests.contains(where: { $0.id == requestID }) {
                router.openInviteRequestID = requestID
            } else if session.inviteRequests.loadError != nil {
                router.customersNotice = "Couldn't load that request. There may be no signal."
            } else {
                router.customersNotice = "That request was already handled."
            }

        case .delivery, .deliveriesList, .today:
            // The Deliveries list opens these (and Today, above).
            return
        }
    }

    private var invoicesStack: some View {
        NavigationStack {
            InvoicesView()
                .appDestinations(isAdmin: true)
        }
    }

    private func refreshShared() async {
        async let requests: Void = session.inviteRequests.refresh()
        await session.clients.refresh()
        await requests
    }
}
#endif
