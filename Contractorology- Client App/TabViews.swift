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
                CustomerDetailView(company: route.company)
            }
            #endif
    }
}

// MARK: - Customer tabs

struct CustomerTabView: View {
    let user: User

    private enum Tab: Hashable { case deliveries, newDelivery, liveMap, team, account }

    @State private var tab: Tab = .deliveries
    @State private var deliveriesPath = NavigationPath()

    init(user: User) {
        self.user = user
        #if DEBUG
        // Screenshot mode opens straight to the requested screen.
        if DemoMode.isOn {
            switch DemoMode.screen {
            case "newDelivery", "newDeliveryEstimate": _tab = State(initialValue: .newDelivery)
            case "team": _tab = State(initialValue: .team)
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
                NavigationStack {
                    TeamView()
                }
                .tabItem { Label("Team", systemImage: "person.3") }
                .tag(Tab.team)
            }

            NavigationStack {
                AccountView()
            }
            .tabItem { Label("Account", systemImage: "person.crop.circle") }
            .tag(Tab.account)
        }
    }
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
    /// The jobs list, shared with every delivery screen so changes show in the list right away.
    @State private var jobs = JobsListModel()

    var body: some View {
        layout
        .environment(jobs)
        // Keep the cached client list and invite requests fresh: on launch and whenever the app
        // comes back to the foreground.
        .task { await refreshShared() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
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
        case deliveries, customers, invoices, expenses, mileage, outbox, settings
        var id: String { rawValue }

        var title: String {
            switch self {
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

    @State private var macSection: MacSection? = .deliveries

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
            switch macSection ?? .deliveries {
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
    #endif

    private var deliveriesStack: some View {
        NavigationStack(path: $deliveriesPath) {
            AdminJobsListView { deliveryID in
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
        NavigationStack {
            CustomersView()
                .appDestinations(isAdmin: true)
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
