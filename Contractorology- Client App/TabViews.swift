import SwiftUI

// MARK: - Navigation routes

struct DeliveryRoute: Hashable {
    let id: String
}

struct InvoiceRoute: Hashable {
    let id: String
}

struct CompanyRoute: Hashable {
    let company: Company
}

extension View {
    /// Registers the detail screens every tab can push.
    func appDestinations(isAdmin: Bool) -> some View {
        self
            .navigationDestination(for: DeliveryRoute.self) { route in
                DeliveryDetailView(deliveryId: route.id, isAdmin: isAdmin)
            }
            .navigationDestination(for: InvoiceRoute.self) { route in
                InvoiceDetailView(invoiceId: route.id)
            }
            .navigationDestination(for: CompanyRoute.self) { route in
                CustomerDetailView(company: route.company)
            }
    }
}

// MARK: - Customer tabs

struct CustomerTabView: View {
    let user: User

    var body: some View {
        TabView {
            NavigationStack {
                DeliveriesListView(isAdmin: false)
                    .appDestinations(isAdmin: false)
            }
            .tabItem { Label("Deliveries", systemImage: "shippingbox") }

            NavigationStack {
                NewDeliveryTab()
                    .appDestinations(isAdmin: false)
            }
            .tabItem { Label("New Delivery", systemImage: "plus.circle") }

            if user.roleKind == .customerAdmin {
                NavigationStack {
                    TeamView()
                }
                .tabItem { Label("Team", systemImage: "person.3") }
            }

            NavigationStack {
                AccountView()
            }
            .tabItem { Label("Account", systemImage: "person.crop.circle") }
        }
    }
}

// MARK: - Admin tabs

struct AdminTabView: View {
    @State private var newCount = 0

    var body: some View {
        TabView {
            NavigationStack {
                DeliveriesListView(isAdmin: true, newCount: $newCount)
                    .appDestinations(isAdmin: true)
            }
            .tabItem { Label("Deliveries", systemImage: "shippingbox") }
            .badge(newCount)

            NavigationStack {
                CustomersView()
                    .appDestinations(isAdmin: true)
            }
            .tabItem { Label("Customers", systemImage: "building.2") }

            NavigationStack {
                InvoicesView()
                    .appDestinations(isAdmin: true)
            }
            .tabItem { Label("Invoices", systemImage: "doc.text") }

            NavigationStack {
                MoreView()
            }
            .tabItem { Label("More", systemImage: "ellipsis.circle") }
        }
    }
}
