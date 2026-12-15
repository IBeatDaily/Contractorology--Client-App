import SwiftUI

/// The deliveries list. Customers see their company's deliveries; the admin sees every customer's.
struct DeliveriesListView: View {
    let isAdmin: Bool
    /// Admin only: the count of `new` deliveries, for the tab badge.
    var newCount: Binding<Int>?

    init(isAdmin: Bool, newCount: Binding<Int>? = nil) {
        self.isAdmin = isAdmin
        self.newCount = newCount
        _filter = State(initialValue: .active)
    }

    enum Filter: String, CaseIterable, Identifiable {
        case active, new, delivered, cancelled, all
        var id: String { rawValue }

        var title: String {
            switch self {
            case .active: "Active"
            case .new: "New"
            case .delivered: "Delivered"
            case .cancelled: "Cancelled"
            case .all: "All"
            }
        }

        static let customer: [Filter] = [.active, .delivered, .all]
        static let admin: [Filter] = [.active, .new, .delivered, .cancelled, .all]
    }

    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    @State private var filter: Filter
    @State private var search = ""
    @State private var companyId: String?
    @State private var deliveries: [Delivery]?
    @State private var loadError: String?
    @State private var errorMessage: String?
    #if ADMIN
    @State private var showNewDelivery = false
    #endif

    private var filters: [Filter] { isAdmin ? Filter.admin : Filter.customer }

    /// Changing any of these reloads the list.
    private var reloadKey: String { "\(filter.rawValue)|\(search)|\(companyId ?? "")" }

    private var hasPickedUp: Bool {
        deliveries?.contains { $0.statusKind == .pickedUp } ?? false
    }

    var body: some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Picker("Show", selection: $filter) {
                        ForEach(filters) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    #if ADMIN
                    if isAdmin {
                        ClientFilterChip(companyId: $companyId)
                    }
                    #endif
                }
                .background(Brand.background)
            }
            .background(Brand.background)
            .navigationTitle("Deliveries")
            // Large titles vanish on the navy bar after the list updates; the inline title is reliable.
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Number, PO, job site, address")
            #if ADMIN
            .toolbar { toolbarContent }
            #endif
            .task(id: reloadKey) {
                // Short pause so typing in search doesn't send a request per letter.
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
                guard !Task.isCancelled else { return }
                await load()
            }
            .task(id: hasPickedUp) {
                // Every 30 seconds while a delivery in the list is Picked up.
                guard hasPickedUp else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled else { return }
                    await load(quiet: true)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await load(quiet: true) } }
            }
            // Coming back from a delivery (or another tab) after changing something: show it right away.
            .onAppear {
                if deliveries != nil { Task { await load(quiet: true) } }
            }
            .refreshable { await load() }
            .errorAlert($errorMessage)
            #if ADMIN
            .sheet(isPresented: $showNewDelivery, onDismiss: { Task { await load(quiet: true) } }) {
                NavigationStack {
                    DeliveryFormView(mode: .adminCreate)
                        .appDestinations(isAdmin: true)
                }
            }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        if let deliveries {
            List {
                ForEach(deliveries) { delivery in
                    NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                        DeliveryRow(delivery: delivery, showCompany: isAdmin)
                    }
                    .brandRow()
                }
            }
            .listStyle(.insetGrouped)
            .brandListBackground()
            .overlay {
                if deliveries.isEmpty { emptyState }
            }
        } else if let loadError {
            ErrorStateView(message: loadError) {
                Task { await load() }
            }
        } else {
            LoadingStateView(text: "Loading deliveries…")
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            switch filter {
            case .active:
                EmptyStateView(
                    title: "No active deliveries",
                    systemImage: "shippingbox",
                    message: isAdmin ? "New and in-progress deliveries show here." : "Book one in the New Delivery tab."
                )
            case .new:
                EmptyStateView(title: "No new deliveries", systemImage: "tray")
            case .delivered:
                EmptyStateView(title: "Nothing delivered yet", systemImage: "checkmark.seal")
            case .cancelled:
                EmptyStateView(title: "No cancelled deliveries", systemImage: "xmark.circle")
            case .all:
                EmptyStateView(title: "No deliveries yet", systemImage: "shippingbox")
            }
        }
    }

    #if ADMIN
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isAdmin {
            ToolbarItem(placement: .topBarLeading) {
                ClientFilterMenu(companyId: $companyId)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showNewDelivery = true
                } label: {
                    Label("New delivery", systemImage: "plus")
                }
            }
        }
    }
    #endif

    private func load(quiet: Bool = false) async {
        do {
            let result = try await session.api.deliveries(
                status: filter.rawValue,
                search: search.nilIfBlank,
                companyId: isAdmin ? companyId : nil
            )
            deliveries = result
            loadError = nil
            if isAdmin {
                // The unfiltered New list already is the count; only ask separately otherwise.
                if filter == .new && search.nilIfBlank == nil && companyId == nil {
                    newCount?.wrappedValue = result.count
                } else {
                    await refreshNewCount()
                }
            }
        } catch {
            guard let message = userMessage(for: error) else { return }
            if deliveries == nil {
                loadError = message
            } else if !quiet {
                errorMessage = message
            }
        }
    }

    private func refreshNewCount() async {
        guard let newCount else { return }
        if let list = try? await session.api.deliveries(status: "new", limit: 500) {
            newCount.wrappedValue = list.count
        }
    }
}

struct DeliveryRow: View {
    let delivery: Delivery
    var showCompany = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(delivery.numberText)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(Brand.ink)
                if showCompany, let company = delivery.companyName {
                    Text(company)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Brand.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                StatusPill(delivery: delivery)
            }
            Text(delivery.displayTitle)
                .font(.body)
                .lineLimit(2)
            HStack(spacing: 12) {
                if let date = Fmt.day(delivery.requestedDate) {
                    Label(
                        [date, delivery.requestedWindow].compactMap { $0?.nilIfBlank }.joined(separator: ", "),
                        systemImage: "calendar"
                    )
                }
                if let po = delivery.poNumber?.nilIfBlank {
                    Label(po, systemImage: "number")
                }
            }
            .font(.footnote)
            .foregroundStyle(Brand.secondaryText)
            .lineLimit(1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
