#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Jobs: JobsListView, JobsListModel, JobFilterBar, DeliveryRow).

import Observation
import SwiftUI

// MARK: - Model

/// Loads and sorts the admin jobs list for the selected filter and search text. One per login, shared by
/// the list and the delivery screens (so a change on a delivery shows in the list right away).
@Observable
final class JobsListModel {
    enum Filter: String, CaseIterable, Identifiable {
        /// The Today screen (`TodayModel`). This list then only loads every active job.
        case today, active, delivered, all

        var id: String { rawValue }

        var title: String {
            switch self {
            case .today: "Today"
            case .active: "Active"
            case .delivered: "Delivered"
            case .all: "All"
            }
        }

        /// The choices in the filter bar. The Mac has Today at the top of its sidebar instead.
        static var barCases: [Filter] { MacApp.isMac ? [.active, .delivered, .all] : allCases }
    }

    /// iPhone opens on Today; the Mac's Deliveries section opens on Active.
    var filter: Filter = MacApp.isMac ? .active : .today {
        didSet {
            guard filter != oldValue else { return }
            // Don't show delivered jobs under Active (or the other way round) while the new list loads.
            deliveries = []
            shownQuery = ""
            hasLoaded = false
        }
    }
    var query = ""

    private(set) var deliveries: [Delivery] = []
    /// The search whose results are in `deliveries` ("" when it's the plain list).
    private(set) var shownQuery = ""
    /// Every active job from the last answer (or the saved copy): the New count and which jobs are tracked.
    private(set) var activeJobs: [Delivery] = []
    /// Jobs in New status, for the badge on Active and on the tab.
    private(set) var newCount = 0
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var errorMessage: String?

    private let api: APIClient
    /// Bumped per refresh so a slow, older answer can't replace a newer one.
    private var generation = 0
    /// The active jobs request is counted on its own, so its answer is used even when the list beside it
    /// failed or a newer refresh started (only an older answer arriving late is ignored).
    private var activeRequests = 0
    private var appliedActiveRequest = 0
    private var pendingRefresh: Task<Void, Never>?

    init(api: APIClient = .shared) {
        self.api = api
    }

    /// True once the first load finished, with jobs (live or saved) or with an error.
    var isReady: Bool { hasLoaded || errorMessage != nil }

    /// Today with no search: the Today screen shows instead of this list.
    var showsToday: Bool { filter == .today && query.trimmed.isEmpty }

    func delivery(withID id: String) -> Delivery? {
        deliveries.first { $0.id == id } ?? activeJobs.first { $0.id == id }
    }

    /// What the list holds for a filter and search: a search typed on Today or Active looks through every
    /// delivery, since the PO being looked for is usually already delivered.
    static func scope(filter: Filter, search: String) -> Filter {
        guard !search.isEmpty, filter == .today || filter == .active else { return filter }
        return .all
    }

    /// Refreshes once things settle, so a burst of triggers (several photos uploading, a status change and
    /// its outbox confirmation, a push) becomes one refresh.
    func refreshSoon() {
        pendingRefresh?.cancel()
        pendingRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.pendingRefresh = nil
            await self.refresh()
        }
    }

    /// `GET /deliveries/{id}` for a delivery that isn't in the list (opened from a notification). Saves it so
    /// the delivery screen shows it right away. False if it can't be loaded and there's no saved copy.
    func fetchDelivery(id: String) async -> Bool {
        do {
            OfflineCache.saveDetail(try await api.delivery(id: id))
            return true
        } catch {
            return OfflineCache.detail(id: id) != nil
        }
    }

    /// The current filter and search, plus every active job (for the New count and which jobs are tracked).
    /// With no signal, the list saved last time is shown, with changes waiting in the outbox on top.
    /// The list and the active jobs are separate requests: either can fail without stopping the other.
    func refresh() async {
        generation += 1
        let current = generation
        let currentFilter = filter
        let search = query.trimmed
        let scope = Self.scope(filter: currentFilter, search: search)
        isLoading = true
        defer { if current == generation { isLoading = false } }

        if activeJobs.isEmpty, let cached = OfflineCache.list(key: Self.activeCacheKey) {
            activeJobs = cached
            countNew()
        }

        if scope == .today {
            // Today's content comes from `TodayModel`; only the active jobs are loaded here.
            await refreshActive()
            if current == generation {
                hasLoaded = true
                errorMessage = nil
            }
            return
        }

        if deliveries.isEmpty, search.isEmpty, let cached = OfflineCache.list(key: currentFilter.rawValue) {
            show(cached, scope: scope, search: search)
            hasLoaded = true
        }

        async let activeDone: Void = refreshActive()
        do {
            let list = try await api.deliveries(status: scope.rawValue, search: search.nilIfBlank, limit: 200)
            if current == generation {
                if search.isEmpty { OfflineCache.saveList(list, key: currentFilter.rawValue) }
                show(list, scope: scope, search: search)
                hasLoaded = true
                errorMessage = nil
            }
        } catch {
            if current == generation { showListError(error, search: search) }
        }
        // Always waits for the active jobs (never cancels them because the list failed).
        await activeDone
    }

    /// `GET /deliveries?status=active`: the New count and which deliveries LocationSharing tracks. A failed
    /// request changes nothing (it never means "nothing is tracked").
    private func refreshActive() async {
        activeRequests += 1
        let request = activeRequests
        do {
            let active = try await api.deliveries(status: "active", limit: 500)
            guard request > appliedActiveRequest else { return }
            appliedActiveRequest = request
            OfflineCache.saveList(active, key: Self.activeCacheKey)
            activeJobs = active
            countNew()
            updateTracking(active)
        } catch {
            // LocationSharing keeps what it has; the next refresh (or its own launch check) tries again.
        }
    }

    private func showListError(_ error: Error, search: String) {
        // A 401 already went back to login; nothing to show.
        if case .unauthorized? = error as? APIError { return }
        guard let message = userMessage(for: error) else { return }
        // No signal but the saved list is on screen: the offline note says enough.
        if (error as? APIError)?.isOffline == true, hasLoaded, search.isEmpty {
            errorMessage = nil
            return
        }
        errorMessage = message
    }

    /// Resumes live location on launch, or stops it once nothing is tracked. Never in screenshot mode
    /// (its sample deliveries aren't real, so no GPS).
    private func updateTracking(_ active: [Delivery]) {
        #if DEBUG
        if DemoMode.isOn { return }
        #endif
        let tracked = active.map { Outbox.shared.overlay($0) }.filter(\.isTracking)
        LocationSharing.shared.update(trackedDeliveryIDs: Set(tracked.map(\.id)))
    }

    private static let activeCacheKey = "activeAll"

    /// Re-applies waiting outbox changes without a network call (after one is queued or discarded).
    func reapplyOutbox() {
        countNew()
        let search = query.trimmed
        let scope = Self.scope(filter: filter, search: search)
        guard search.isEmpty, scope != .today, let cached = OfflineCache.list(key: filter.rawValue) else {
            deliveries = deliveries.map { Outbox.shared.overlay($0) }
            return
        }
        show(cached, scope: scope, search: search)
    }

    /// Updates one delivery in place after it changes on its screen.
    func apply(_ updated: Delivery) {
        if let index = activeJobs.firstIndex(where: { $0.id == updated.id }) {
            activeJobs[index] = updated
        }
        guard let index = deliveries.firstIndex(where: { $0.id == updated.id }) else { return }
        if Self.belongs(updated, to: Self.scope(filter: filter, search: query.trimmed)) {
            deliveries[index] = updated
        } else {
            deliveries.remove(at: index)
        }
    }

    private func show(_ list: [Delivery], scope: Filter, search: String) {
        let overlaid = list.map { Outbox.shared.overlay($0) }.filter { Self.belongs($0, to: scope) }
        deliveries = scope == .active ? overlaid.sorted { Self.activeOrder($0, $1) } : overlaid
        shownQuery = search
    }

    private func countNew() {
        newCount = activeJobs.map { Outbox.shared.overlay($0) }.count { $0.statusKind == .new }
    }

    private static func belongs(_ delivery: Delivery, to filter: Filter) -> Bool {
        switch filter {
        case .today, .active: delivery.statusKind.isActive
        case .delivered: delivery.statusKind == .delivered
        case .all: true
        }
    }

    /// Active order: rush first, then requested date (no date last), then oldest created first.
    static func activeOrder(_ a: Delivery, _ b: Delivery) -> Bool {
        if a.isRush != b.isRush { return a.isRush }
        switch (a.requestedDate?.nilIfBlank, b.requestedDate?.nilIfBlank) {
        case let (x?, y?) where x != y:
            return x < y // YYYY-MM-DD sorts correctly as text
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        default:
            break
        }
        let createdA = Fmt.parseISO(a.createdAt) ?? .distantPast
        let createdB = Fmt.parseISO(b.createdAt) ?? .distantPast
        return createdA < createdB
    }
}

// MARK: - List

/// The admin Deliveries tab: Today / Active / Delivered / All with a New count, search, a client filter, and
/// the work day bar on top (inside the list on Today). Changes waiting in the outbox show right away.
struct AdminJobsListView: View {
    /// An invite request row on Today: the Customers tab.
    let onOpenCustomers: () -> Void
    /// Opens a delivery from a tapped notification (nil shows the list itself).
    let onOpenDelivery: (String?) -> Void

    @Environment(JobsListModel.self) private var model
    @Environment(TodayModel.self) private var today
    @Environment(\.scenePhase) private var scenePhase

    @State private var showNewDelivery = false
    /// Work day: Start day, Switch, End day and Confirm miles.
    @State private var liveDaySheet: LiveDaySheet?
    /// The last search that was fetched, so only typing (not filter changes) waits before loading.
    @State private var lastFetchedQuery = ""
    /// Only this client's jobs (nil is All clients).
    @State private var clientFilterID: String?
    /// A short note when a tapped notification's delivery couldn't be opened.
    @State private var tapNotice: String?
    /// The search field is active (Find, ⌘F, on the Mac).
    @State private var isSearching = false

    private struct FetchKey: Equatable {
        let filter: JobsListModel.Filter
        let query: String
    }

    init(onOpenCustomers: @escaping () -> Void, onOpenDelivery: @escaping (String?) -> Void) {
        self.onOpenCustomers = onOpenCustomers
        self.onOpenDelivery = onOpenDelivery
    }

    var body: some View {
        @Bindable var model = model

        content
        .safeAreaInset(edge: .top, spacing: 0) { topBar }
        .navigationTitle(model.showsToday ? "Today" : "Deliveries")
        // Large titles vanish on the navy bar after the list updates; the inline title is reliable.
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .searchable(text: $model.query, isPresented: $isSearching,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: DeliverySearch.prompt)
        // The jobs list. Today has its own pull down (Today and the active jobs).
        .refreshable { await model.refresh() }
        .macCommands(new: { showNewDelivery = true },
                     refresh: { Task { await refreshShown() } },
                     find: $isSearching)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showNewDelivery = true
                } label: {
                    Label("New delivery", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showNewDelivery, onDismiss: { model.refreshSoon() }) {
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
        // First load, filter changes, and search (waits while typing).
        .task(id: FetchKey(filter: model.filter, query: model.query)) {
            if model.query != lastFetchedQuery {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
            lastFetchedQuery = model.query
            await model.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await model.refresh() }
            LiveDayManager.shared.checkCutoff()
            Task { await LiveDayManager.shared.refresh() }
        }
        .task { await LiveDayManager.shared.refresh() }
        .onAppear { openEndDayIfAsked() }
        .onChange(of: LiveDayManager.shared.wantsEndDay) { _, _ in openEndDayIfAsked() }
        .onChange(of: Outbox.shared.count) { _, _ in
            // A change was queued or discarded: show it in the list right away.
            model.reapplyOutbox()
        }
        .onChange(of: Outbox.shared.completionTick) { _, _ in
            // A change reached the server: show the server's copy.
            model.refreshSoon()
        }
        .onChange(of: PushManager.shared.refreshTick) { _, _ in
            // A notification arrived (new or changed delivery).
            model.refreshSoon()
        }
        // A tapped notification: runs once the list is ready, and again for each new tap.
        .task(id: NotificationOpenKey(tapID: PushManager.shared.pendingTap?.id, isReady: model.isReady)) {
            await openTappedNotification()
        }
        .task(id: tapNotice) {
            guard tapNotice != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            withAnimation { tapNotice = nil }
        }
    }

    /// Today (no search typed), or the jobs list (a filter, or search results).
    @ViewBuilder
    private var content: some View {
        if model.showsToday {
            TodayList(
                openWorkDay: MacApp.isMac ? nil : { liveDaySheet = $0 },
                showActive: { model.filter = .active },
                showCustomers: onOpenCustomers
            )
        } else {
            jobsList
        }
    }

    private func refreshShown() async {
        if model.showsToday {
            async let todayDone: Void = today.refresh()
            async let jobsDone: Void = model.refresh()
            _ = await (todayDone, jobsDone)
        } else {
            await model.refresh()
        }
    }

    private var jobsList: some View {
        List {
            if let error = model.errorMessage, !visibleDeliveries.isEmpty {
                ErrorBanner(message: error) { Task { await model.refresh() } }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            ForEach(visibleDeliveries) { delivery in
                NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                    JobRow(delivery: delivery)
                }
                .brandRow()
                .accessibilityIdentifier("deliveryRow-\(delivery.number ?? 0)")
            }
        }
        .listStyle(.plain)
        .brandListBackground()
        .overlay { emptyState }
    }

    /// Offline note, a tapped notification that couldn't open, the work day bar, the filter and the client menu.
    private var topBar: some View {
        @Bindable var model = model
        return VStack(spacing: 8) {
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
            #if targetEnvironment(macCatalyst)
            // The Mac never holds the work day (no GPS): it only shows the day running on the iPhone.
            LiveDayMacInfo()
            #else
            // On Today the work day card is the first row of the Today list instead, and a search typed
            // there shows only its results.
            if model.filter != .today {
                LiveDayBar { liveDaySheet = $0 }
            }
            #endif
            JobFilterBar(selection: $model.filter, newCount: model.newCount)
            // Not on Today (or a search typed there): the client filter is ignored there, so it isn't shown.
            if model.filter != .today, clientFilterID != nil || clientOptions.count > 1 {
                clientFilterMenu
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Brand.background)
    }

    // MARK: Tapped notification

    private struct NotificationOpenKey: Equatable {
        let tapID: UUID?
        let isReady: Bool
    }

    /// Opens what a tapped notification asked for, once this list has loaded (this screen only exists while
    /// logged in). A delivery that isn't in the list is fetched; if it still can't be loaded, the list stays
    /// up with a short note.
    private func openTappedNotification() async {
        let push = PushManager.shared
        guard model.isReady, let tap = push.pendingTap else { return }

        switch tap.target {
        case .deliveriesList:
            push.pendingTap = nil
            onOpenDelivery(nil)

        case .delivery(let id):
            var found = model.delivery(withID: id) != nil
            if !found {
                found = await model.fetchDelivery(id: id)
                // Cancelled (this view went away) or a newer tap arrived: leave it for the next run.
                guard !Task.isCancelled, push.pendingTap?.id == tap.id else { return }
            }
            push.pendingTap = nil
            if found {
                onOpenDelivery(id)
            } else {
                onOpenDelivery(nil)
                withAnimation { tapNotice = "Couldn't open that delivery. It may have been removed, or there's no signal." }
            }

        case .team, .inviteRequest, .today:
            // Opened by the admin tabs (a customer's People, the invite request, or Today), never a delivery.
            return
        }
    }

    // MARK: Work day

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
        guard manager.wantsEndDay else { return }
        manager.wantsEndDay = false
        if manager.isDayRunning { liveDaySheet = .end }
    }

    // MARK: Client filter

    private struct ClientOption: Identifiable {
        let id: String
        let name: String
    }

    /// Each client with jobs in the current list, A to Z. The picked client stays listed even when none of
    /// their jobs are in this list, so the filter can be seen and cleared.
    private var clientOptions: [ClientOption] {
        let clients = AppSession.shared.clients
        var names: [String: String] = [:]
        for delivery in model.deliveries {
            guard let id = delivery.companyId else { continue }
            names[id] = delivery.companyName?.nilIfBlank ?? clients.client(id: id)?.name ?? "Unnamed client"
        }
        if let clientFilterID, names[clientFilterID] == nil {
            names[clientFilterID] = clients.client(id: clientFilterID)?.name ?? "Selected client"
        }
        return names.map { ClientOption(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// A search typed on Today whose results haven't come back yet: nothing to show until they do.
    private var isWaitingForTodaySearch: Bool {
        model.filter == .today && model.query.trimmed != model.shownQuery
    }

    private var visibleDeliveries: [Delivery] {
        if isWaitingForTodaySearch { return [] }
        // Today's search results ignore the client filter (its menu isn't showing there).
        guard model.filter != .today, let clientFilterID else { return model.deliveries }
        return model.deliveries.filter { $0.companyId == clientFilterID }
    }

    private var clientFilterMenu: some View {
        let selectedName = clientOptions.first { $0.id == clientFilterID }?.name
        return Menu {
            Picker("Client", selection: $clientFilterID) {
                Text("All clients").tag(String?.none)
                ForEach(clientOptions) { option in
                    Text(option.name).tag(Optional(option.id))
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "building.2")
                Text(selectedName ?? "All clients")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
            }
            .foregroundStyle(clientFilterID == nil ? Color.primary : Brand.primaryText)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                clientFilterID == nil ? Brand.card : Brand.primaryFill,
                in: RoundedRectangle(cornerRadius: 12)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Client filter: \(selectedName ?? "All clients")")
        .accessibilityIdentifier("clientFilter")
    }

    // MARK: Empty and error states

    @ViewBuilder
    private var emptyState: some View {
        if isWaitingForTodaySearch {
            if let error = model.errorMessage {
                ErrorStateView(message: error) { Task { await model.refresh() } }
            } else {
                LoadingStateView(text: "Searching…")
            }
        } else if !model.deliveries.isEmpty, visibleDeliveries.isEmpty {
            ContentUnavailableView {
                Label("No jobs for this client", systemImage: "building.2")
            } description: {
                Text("Nothing for them in \(model.filter.title).")
            } actions: {
                Button("Show All Clients") { clientFilterID = nil }
                    .buttonStyle(PrimaryButtonStyle(compact: true))
            }
        } else if model.deliveries.isEmpty {
            if !model.hasLoaded, model.errorMessage == nil {
                LoadingStateView(text: "Loading deliveries…")
            } else if let error = model.errorMessage {
                ErrorStateView(message: error) { Task { await model.refresh() } }
            } else if !model.query.trimmed.isEmpty {
                NoSearchResultsView(query: model.query)
            } else {
                EmptyStateView(
                    title: model.filter == .active ? "No active deliveries" : "No deliveries",
                    systemImage: "shippingbox",
                    message: model.filter == .active ? "New deliveries from customers show up here." : "Nothing to show yet."
                )
            }
        }
    }
}

/// Warning above the list when a refresh fails but older results are still showing (also on Today).
struct ErrorBanner: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry", action: retry)
                .font(.subheadline.weight(.bold))
                .frame(minHeight: 44)
        }
        .padding(12)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Filter bar

/// Big Today / Active / Delivered / All segments (no Today on the Mac) with a count of New jobs on Active. Custom rather than a segmented
/// picker so the segments are glove sized and can show a badge.
struct JobFilterBar: View {
    @Binding var selection: JobsListModel.Filter
    let newCount: Int

    var body: some View {
        HStack(spacing: 4) {
            ForEach(JobsListModel.Filter.barCases) { filter in
                let isSelected = filter == selection
                Button {
                    selection = filter
                } label: {
                    HStack(spacing: 6) {
                        Text(filter.title)
                            .font(.headline)
                        if filter == .active, newCount > 0 {
                            Text("\(newCount)")
                                .font(.caption.weight(.heavy))
                                .monospacedDigit()
                                .foregroundStyle(Brand.navy)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Brand.lime, in: Capsule())
                                .accessibilityLabel("\(newCount) new")
                        }
                    }
                    .foregroundStyle(isSelected ? Brand.primaryText : Color.primary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 10).fill(Brand.primaryFill)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 13))
        .animation(.snappy(duration: 0.2), value: selection)
    }
}

// MARK: - Row

/// One job: name, stage, price, company, drop off, date and window, load and miles, and tags
/// (waiting to upload, live location, rush, after hours, signature needed).
struct JobRow: View {
    let delivery: Delivery

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(delivery.name)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Brand.ink)
                    .lineLimit(2)
                StatusPill(delivery: delivery)
                Spacer(minLength: 8)
                if let price = Fmt.price(delivery.displayPrice) {
                    Text(price)
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                }
            }

            if let company = delivery.companyName?.nilIfBlank {
                Text(company)
                    .font(.headline)
                    .lineLimit(1)
            }

            if let dropoff = delivery.dropoffName?.nilIfBlank ?? delivery.dropoffAddress?.nilIfBlank {
                Label(dropoff, systemImage: "mappin.and.ellipse")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
                    .lineLimit(2)
            }

            HStack(spacing: 14) {
                if let requested = Fmt.requested(delivery) {
                    Label(requested, systemImage: "calendar")
                }
                if let load = Fmt.load(delivery) {
                    Label(load, systemImage: "truck.box")
                }
            }
            .font(.subheadline)
            .foregroundStyle(Brand.secondaryText)
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            let hasPending = Outbox.shared.hasPending(deliveryID: delivery.id)
            if hasPending || delivery.isTracking || delivery.isRush || delivery.isAfterHours || delivery.needsSignature {
                // Wraps onto a second line on a narrow phone instead of squeezing the tags.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { tags(hasPending: hasPending) }
                    VStack(alignment: .leading, spacing: 6) { tags(hasPending: hasPending) }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func tags(hasPending: Bool) -> some View {
        if hasPending {
            PendingUploadTag(isBlocked: Outbox.shared.hasBlocked(deliveryID: delivery.id))
        }
        if delivery.isTracking {
            InfoTag(text: "● LIVE", color: .red)
                .accessibilityLabel("Live location sharing on")
        }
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

/// Small rectangular tag such as RUSH or "Signature needed".
struct InfoTag: View {
    let text: String
    let color: Color
    var systemImage: String?

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.caption.weight(.heavy))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color, in: RoundedRectangle(cornerRadius: 6))
    }
}

/// "Waiting to upload", or "Upload problem" in red when the server refused a change.
struct PendingUploadTag: View {
    let isBlocked: Bool

    var body: some View {
        if isBlocked {
            InfoTag(text: "Upload problem", color: .red, systemImage: "exclamationmark.circle.fill")
        } else {
            InfoTag(text: "Waiting to upload", color: Color(hex: 0x5A6472), systemImage: "icloud.and.arrow.up")
        }
    }
}

/// Small count capsule: gray for waiting uploads, red when something needs attention.
struct CountBadge: View {
    let count: Int
    var isAlert = false

    var body: some View {
        Text("\(count)")
            .font(.caption.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .frame(minWidth: 20)
            .background(isAlert ? Color.red : Color(hex: 0x5A6472), in: Capsule())
            .accessibilityLabel("\(count) waiting")
    }
}
#endif
