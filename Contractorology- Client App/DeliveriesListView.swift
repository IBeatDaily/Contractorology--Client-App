import SwiftUI

/// The deliveries list. Customers see their company's deliveries; the admin sees every customer's.
struct DeliveriesListView: View {
    let isAdmin: Bool
    /// Admin only: the count of `new` deliveries, for the tab badge.
    var newCount: Binding<Int>?

    #if ADMIN
    /// Admin only: opens a delivery from a tapped notification (nil shows the list itself).
    var onOpenDelivery: ((String?) -> Void)?

    init(isAdmin: Bool, newCount: Binding<Int>? = nil, onOpenDelivery: ((String?) -> Void)? = nil) {
        self.isAdmin = isAdmin
        self.newCount = newCount
        self.onOpenDelivery = onOpenDelivery
        _filter = State(initialValue: .active)
    }
    #else
    init(isAdmin: Bool, newCount: Binding<Int>? = nil) {
        self.isAdmin = isAdmin
        self.newCount = newCount
        _filter = State(initialValue: .active)
    }
    #endif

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
    /// Work day: Start day, Switch, End day and Confirm miles.
    @State private var liveDaySheet: LiveDaySheet?
    /// True once the list has been fetched from the server (or failed) at least once. A tapped
    /// notification waits for this, so a cold launch never opens a delivery too early.
    @State private var listLoaded = false
    /// A short note when a tapped notification's delivery couldn't be opened.
    @State private var tapNotice: String?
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
                    #if ADMIN
                    if isAdmin { adminTopBar }
                    #endif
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
                #if ADMIN
                if phase == .active && isAdmin {
                    LiveDayManager.shared.checkCutoff()
                    Task { await LiveDayManager.shared.refresh() }
                }
                #endif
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
            .sheet(item: $liveDaySheet) { sheet in
                switch sheet {
                case .start:
                    StartDaySheet()
                case .switchCustomer:
                    SwitchDaySheet { ended in showConfirmMiles(ended) }
                case .end:
                    EndDaySheet { ended in showConfirmMiles(ended) }
                case .confirm(let segmentID):
                    ConfirmMilesSheet(segmentID: segmentID)
                }
            }
            .task { if isAdmin { await LiveDayManager.shared.refresh() } }
            .onAppear { openEndDayIfAsked() }
            .onChange(of: LiveDayManager.shared.wantsEndDay) { _, _ in openEndDayIfAsked() }
            .onChange(of: Outbox.shared.completionTick) { _, _ in
                // A change reached the server: show the server's copy.
                if isAdmin { Task { await load(quiet: true) } }
            }
            .onChange(of: PushManager.shared.refreshTick) { _, _ in
                // A notification arrived (new or changed delivery): refresh the list.
                if isAdmin { Task { await load(quiet: true) } }
            }
            // A tapped notification: runs once the list has loaded, and again for each new tap.
            .task(id: NotificationOpenKey(tapID: PushManager.shared.pendingTap?.id, isReady: listLoaded)) {
                await openTappedNotification()
            }
            .task(id: tapNotice) {
                guard tapNotice != nil else { return }
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                withAnimation { tapNotice = nil }
            }
            #endif
    }

    /// Rows as they'll be once queued changes upload (admin), or as the server sent them.
    private func displayed(_ deliveries: [Delivery]) -> [Delivery] {
        #if ADMIN
        if isAdmin { return deliveries.map { Outbox.shared.overlay($0) } }
        #endif
        return deliveries
    }

    @ViewBuilder
    private var content: some View {
        if let deliveries {
            List {
                ForEach(displayed(deliveries)) { delivery in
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
        #if ADMIN
        if isAdmin {
            await loadAdmin(quiet: quiet)
            return
        }
        #endif
        do {
            let result = try await session.api.deliveries(
                status: filter.rawValue,
                search: search.nilIfBlank,
                companyId: nil
            )
            deliveries = result
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if deliveries == nil {
                loadError = message
            } else if !quiet {
                errorMessage = message
            }
        }
    }

    #if ADMIN
    // MARK: Admin: list, offline copy, live location and notifications

    /// The list plus every active delivery (for the New badge and which deliveries are tracked), like the
    /// driver app's jobs list. With no signal, the list saved last time is shown instead.
    private func loadAdmin(quiet: Bool) async {
        // Only the plain filters are saved; a search or a client filter is always live.
        let cacheKey = search.nilIfBlank == nil && companyId == nil ? filter.rawValue : nil
        if deliveries == nil, let cacheKey, let cached = OfflineCache.list(key: cacheKey) {
            deliveries = cached
        }
        do {
            async let list = session.api.deliveries(
                status: filter.rawValue, search: search.nilIfBlank, companyId: companyId)
            async let active = session.api.deliveries(status: "active", limit: 500)
            let (listResult, activeResult) = try await (list, active)
            deliveries = listResult
            loadError = nil
            if let cacheKey { OfflineCache.saveList(listResult, key: cacheKey) }
            OfflineCache.saveList(activeResult, key: "activeAll")
            newCount?.wrappedValue = activeResult.count { $0.statusKind == .new }
            // Resume live location sharing on launch, or stop it when nothing is tracked any more.
            // (Never in screenshot mode: its sample deliveries aren't real, so no GPS.)
            var isDemo = false
            #if DEBUG
            isDemo = DemoMode.isOn
            #endif
            if !isDemo {
                let tracked = activeResult.map { Outbox.shared.overlay($0) }.filter(\.isTracking)
                LocationSharing.shared.update(trackedDeliveryIDs: Set(tracked.map(\.id)))
            }
        } catch {
            if let message = userMessage(for: error) {
                if deliveries == nil {
                    loadError = message
                } else if !quiet, !((error as? APIError)?.isOffline ?? false) {
                    // With no signal the saved list stays up and the offline note says enough.
                    errorMessage = message
                }
            }
        }
        listLoaded = true
    }

    /// Offline note, a tapped notification that couldn't be opened, and the work day bar.
    private var adminTopBar: some View {
        VStack(spacing: 8) {
            if !Connectivity.shared.isOnline {
                Label("Offline. Changes will upload when you have signal.", systemImage: "wifi.slash")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Brand.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let tapNotice {
                Label(tapNotice, systemImage: "exclamationmark.circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Brand.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onTapGesture { self.tapNotice = nil }
            }
            LiveDayBar { liveDaySheet = $0 }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private struct NotificationOpenKey: Equatable {
        let tapID: UUID?
        let isReady: Bool
    }

    /// Opens what a tapped notification asked for, once this list has loaded (this screen only exists while
    /// logged in). A delivery that isn't in the list is fetched; if it still can't be loaded, the list stays
    /// up with a short note.
    private func openTappedNotification() async {
        let push = PushManager.shared
        guard isAdmin, listLoaded, let tap = push.pendingTap else { return }

        switch tap.target {
        case .deliveriesList:
            push.pendingTap = nil
            onOpenDelivery?(nil)

        case .delivery(let id):
            var found = deliveries?.contains { $0.id == id } ?? false
            if !found {
                do {
                    OfflineCache.saveDetail(try await session.api.delivery(id: id))
                    found = true
                } catch {
                    found = OfflineCache.detail(id: id) != nil
                }
                // Cancelled (this view went away) or a newer tap arrived: leave it for the next run.
                guard !Task.isCancelled, push.pendingTap?.id == tap.id else { return }
            }
            push.pendingTap = nil
            if found {
                onOpenDelivery?(id)
            } else {
                onOpenDelivery?(nil)
                withAnimation { tapNotice = "Couldn't open that delivery. It may have been removed, or there's no signal." }
            }
        }
    }

    /// After Switch or End day: close that sheet, then open Confirm miles for the segment that ended.
    private func showConfirmMiles(_ segmentID: String) {
        liveDaySheet = nil
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            liveDaySheet = .confirm(segmentID)
        }
    }

    /// The End day button on the 6:30 PM reminder was tapped.
    private func openEndDayIfAsked() {
        let manager = LiveDayManager.shared
        guard isAdmin, manager.wantsEndDay else { return }
        manager.wantsEndDay = false
        if manager.isDayRunning { liveDaySheet = .end }
    }
    #endif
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
