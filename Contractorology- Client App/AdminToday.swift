#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// The Today screen (`GET /admin/today`, see "Today, expirations and PO search" in API.md): the work day
// card, the numbers, what needs attention, open jobs, delivered today and expirations. On iPhone it's the
// first choice in the Deliveries tab; on the Mac it's the top of the sidebar.
//
// Refreshes on open, on pull down, when the app comes back to the front and after an outbox item reaches
// the server. Never on a timer. The last answer is saved for offline use, and waiting outbox changes are
// shown on top of it. The work day card always comes from `LiveDayManager` (it works offline).

import Observation
import SwiftUI

// MARK: - Models

nonisolated struct TodayResponse: Codable, Sendable {
    var date: String?
    var attention: [AttentionItem]?
    /// Every open job due today or earlier, with no date, or already picked up.
    var jobs: [Delivery]?
    /// Open jobs due after today (not in `jobs`).
    var laterJobs: Double?
    var deliveredToday: [Delivery]?
    var numbers: TodayNumbers?
    var expirations: [Expiration]?
}

nonisolated struct TodayNumbers: Codable, Sendable {
    var milesToday: Double?
    var milesWeek: Double?
    var unpaidCount: Double?
    var unpaidTotal: Double?
    var overdueCount: Double?
    var overdueTotal: Double?
    var paidMonth: Double?
}

/// One "Needs attention" row. `title` and `detail` are shown as they are.
nonisolated struct AttentionItem: Codable, Sendable {
    var type: String?
    var urgent: FlexBool?
    var title: String?
    var detail: String?
    var deliveryId: String?
    var invoiceId: String?
    var companyId: String?
    var expirationId: String?
    var tripId: String?

    /// The types this app knows. Anything else (added to the server later) is a plain row.
    enum Kind: String {
        case deviceApproval = "device_approval"
        case dayOpen = "day_open"
        case problem
        case cardFailed = "card_failed"
        case lateJob = "late_job"
        case invoiceOverdue = "invoice_overdue"
        case expiration
        case newJob = "new_job"
        case waiting
        case invoiceDraft = "invoice_draft"
        case miles
        case inviteRequest = "invite_request"
    }

    var kind: Kind? { type.flatMap(Kind.init(rawValue:)) }
    var isUrgent: Bool { urgent?.value == true }
}

// MARK: - Model

/// The Today answer: loaded from the server, saved for offline use, with waiting outbox changes on top.
/// Separate from the jobs list on purpose: either request can fail without holding up the other.
@Observable
final class TodayModel {
    private(set) var response: TodayResponse?
    /// When `response` came from the server.
    private(set) var updatedAt: Date?
    private(set) var isLoading = false
    /// The last refresh failed (the saved answer, if any, is still showing).
    private(set) var errorMessage: String?
    /// The last refresh failed because there was no connection.
    private(set) var isOffline = false

    private let api: APIClient
    /// Bumped per refresh: only the newest refresh shows an error, and an older answer never replaces a newer one.
    private var requests = 0
    private var appliedRequest = 0
    private var pendingRefresh: Task<Void, Never>?

    private nonisolated struct Saved: Codable, Sendable {
        let response: TodayResponse
        let savedAt: Date
    }

    /// Saved with the invoice caches, so logging out forgets it.
    private static let cacheName = "today"

    init(api: APIClient = .shared) {
        self.api = api
        if let saved = OfflineCache.finance(Saved.self, name: Self.cacheName) {
            response = saved.response
            updatedAt = saved.savedAt
        }
    }

    func refresh() async {
        requests += 1
        let request = requests
        isLoading = true
        defer { if request == requests { isLoading = false } }
        do {
            let fresh: TodayResponse = try await api.send("GET", "/admin/today")
            guard request > appliedRequest else { return }
            appliedRequest = request
            let now = Date.now
            response = fresh
            updatedAt = now
            OfflineCache.saveFinance(Saved(response: fresh, savedAt: now), name: Self.cacheName)
            if request == requests {
                errorMessage = nil
                isOffline = false
            }
        } catch {
            guard request == requests else { return }
            // A 401 already went back to login.
            if case .unauthorized? = error as? APIError { return }
            guard let message = userMessage(for: error) else { return }
            isOffline = (error as? APIError)?.isOffline == true
            errorMessage = message
        }
    }

    /// Refreshes once things settle (several outbox items finishing in a row become one refresh).
    func refreshSoon() {
        pendingRefresh?.cancel()
        pendingRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.pendingRefresh = nil
            await self.refresh()
        }
    }

    // MARK: With waiting outbox changes

    /// Open jobs, with waiting changes applied. A job the outbox has delivered or cancelled leaves the list.
    var openJobs: [Delivery] {
        (response?.jobs ?? []).map { Outbox.shared.overlay($0) }.filter { $0.statusKind.isActive }
    }

    /// Delivered today, plus open jobs the outbox has marked delivered (newest first).
    var deliveredToday: [Delivery] {
        let justDelivered = (response?.jobs ?? []).map { Outbox.shared.overlay($0) }.filter { $0.statusKind == .delivered }
        let ids = Set(justDelivered.map(\.id))
        let server = (response?.deliveredToday ?? []).map { Outbox.shared.overlay($0) }.filter { !ids.contains($0.id) }
        return justDelivered + server
    }

    var laterJobs: Int { Int(response?.laterJobs ?? 0) }

    /// Needs attention, without rows a waiting change has made untrue (a new job now accepted, a late job
    /// now delivered or cancelled), and without miles rows the iPhone's work day card already shows as
    /// Confirm miles.
    func visibleAttention(cardShowsConfirmMiles: Bool) -> [AttentionItem] {
        (response?.attention ?? []).filter { item in
            switch item.kind {
            case .newJob?:
                if let id = item.deliveryId, let status = Self.queuedStatus(deliveryID: id), status != .new { return false }
            case .lateJob?:
                if let id = item.deliveryId, let status = Self.queuedStatus(deliveryID: id),
                   status == .delivered || status == .cancelled { return false }
            case .miles?:
                if cardShowsConfirmMiles, Self.unconfirmedSegment(forTrip: item.tripId) != nil { return false }
            default:
                break
            }
            return true
        }
    }

    /// The newest status change waiting in the outbox for this delivery, if any.
    static func queuedStatus(deliveryID: String) -> DeliveryStatus? {
        for item in Outbox.shared.items(for: deliveryID).reversed() {
            if case .status(let action) = item.action { return action.status }
        }
        return nil
    }

    /// A work day segment on this phone whose miles still need confirming, for a mileage trip id.
    static func unconfirmedSegment(forTrip tripID: String?) -> LiveDayManager.Segment? {
        guard let tripID = tripID?.nilIfBlank else { return nil }
        let manager = LiveDayManager.shared
        return manager.unconfirmedSegments.first { manager.tripID(forSegment: $0.id) == tripID || $0.id == tripID }
    }
}

// MARK: - Screen

/// Screens Today opens that aren't a delivery or an invoice.
enum TodayRoute: Hashable {
    case mileage
    case expirations
}

/// The Today list. On iPhone it sits inside the Deliveries tab (which owns the work day sheets and keeps
/// the jobs list fresh); on the Mac it's its own screen.
struct TodayList: View {
    /// iPhone: opens a work day sheet (Start, Switch, End, Confirm miles). Nil on the Mac, which only shows
    /// the day running on the iPhone.
    let openWorkDay: ((LiveDaySheet) -> Void)?
    /// "N more later": the Active list.
    let showActive: () -> Void
    /// An invite request row: the Customers list.
    let showCustomers: () -> Void
    /// The Mac's Today screen loads the jobs list and the work day itself (on iPhone the Deliveries
    /// list around it does).
    var isStandalone = false

    @Environment(TodayModel.self) private var today
    @Environment(JobsListModel.self) private var jobs
    @Environment(\.scenePhase) private var scenePhase

    @State private var editing: ExpirationEditor.Mode?

    private static let workDayID = "todayWorkDay"

    var body: some View {
        ScrollViewReader { proxy in
            List {
                workDaySection

                if let error = today.errorMessage, today.response != nil, !today.isOffline {
                    Section {
                        ErrorBanner(message: error) { Task { await today.refresh() } }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if let response = today.response {
                    numbersSection(response.numbers ?? TodayNumbers())
                    attentionSection(proxy: proxy)
                    jobsSection
                    deliveredSection
                    expirationsSection(response.expirations ?? [])
                } else if let error = today.errorMessage {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(today.isOffline ? "No connection, and nothing saved yet." : "Couldn't load Today.",
                                  systemImage: today.isOffline ? "wifi.slash" : "exclamationmark.triangle")
                                .font(.headline)
                            Text(error)
                                .font(.subheadline)
                                .foregroundStyle(Brand.secondaryText)
                            Button("Try again") { Task { await today.refresh() } }
                                .buttonStyle(PrimaryButtonStyle(compact: true))
                        }
                        .padding(.vertical, 6)
                    }
                    .brandRow()
                } else {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading today…")
                                .foregroundStyle(Brand.secondaryText)
                        }
                        .frame(minHeight: 44)
                    }
                    .brandRow()
                }
            }
            .listStyle(.insetGrouped)
            .brandListBackground()
        }
        .navigationDestination(for: TodayRoute.self) { route in
            switch route {
            case .mileage: MileageView()
            case .expirations: ExpirationsView()
            }
        }
        .sheet(item: $editing) { mode in
            ExpirationEditor(mode: mode) { today.refreshSoon() }
        }
        // On open (and back from a screen it opened).
        .task {
            if isStandalone {
                async let todayDone: Void = today.refresh()
                async let jobsDone: Void = jobs.refresh()
                async let dayDone: Void = LiveDayManager.shared.refresh()
                _ = await (todayDone, jobsDone, dayDone)
            } else {
                await today.refresh()
            }
        }
        // Pull down: Today and the jobs list (which decides what's tracked), each on its own.
        .refreshable {
            async let todayDone: Void = today.refresh()
            async let jobsDone: Void = jobs.refresh()
            _ = await (todayDone, jobsDone)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await today.refresh() }
            if isStandalone {
                Task { await jobs.refresh() }
                Task { await LiveDayManager.shared.refresh() }
            }
        }
        .onChange(of: Outbox.shared.completionTick) { _, _ in
            // A change reached the server: show the server's copy.
            today.refreshSoon()
        }
    }

    // MARK: Work day

    /// The existing work day card, as a row. Each of its buttons does only its own action: they all have
    /// their own button style, so the row itself never takes the tap, and the row can't be selected.
    @ViewBuilder
    private var workDaySection: some View {
        if let openWorkDay {
            Section {
                LiveDayBar(open: openWorkDay)
                    .id(Self.workDayID)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
        } else if LiveDayManager.shared.serverDay?.active == true {
            Section {
                LiveDayMacInfo()
                    .id(Self.workDayID)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }

    // MARK: Numbers

    private func numbersSection(_ numbers: TodayNumbers) -> some View {
        Section {
            TodayNumbersGrid(numbers: numbers)
        } footer: {
            if let updatedAt = today.updatedAt {
                Text(today.isOffline
                     ? "No connection. Showing what was saved \(Self.updatedText(updatedAt))."
                     : "Updated \(Self.updatedText(updatedAt))")
                    .accessibilityIdentifier("todayUpdatedText")
            }
        }
        .brandRow()
    }

    /// "2:14 PM", or "Dec 23, 2:14 PM" when it isn't from today.
    private static func updatedText(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    // MARK: Needs attention

    private enum AttentionAction {
        case delivery(String)
        case invoice(String)
        case mileage
        case expirations
        case perform(() -> Void)
    }

    @ViewBuilder
    private func attentionSection(proxy: ScrollViewProxy) -> some View {
        // The Mac's work day card never shows Confirm miles, so it keeps its miles rows.
        let items = today.visibleAttention(cardShowsConfirmMiles: openWorkDay != nil)
        Section("Needs attention") {
            if items.isEmpty {
                Label("Nothing needs attention.", systemImage: "checkmark.circle")
                    .foregroundStyle(Brand.secondaryText)
                    .frame(minHeight: 44)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                attentionRow(item, proxy: proxy)
                    .accessibilityIdentifier("attentionRow-\(item.type ?? "unknown")")
            }
        }
        .brandRow()
    }

    @ViewBuilder
    private func attentionRow(_ item: AttentionItem, proxy: ScrollViewProxy) -> some View {
        switch action(for: item, proxy: proxy) {
        case .delivery(let id)?:
            NavigationLink(value: DeliveryRoute(id: id)) { AttentionRowLabel(item: item) }
        case .invoice(let id)?:
            NavigationLink(value: InvoiceRoute(id: id)) { AttentionRowLabel(item: item) }
        case .mileage?:
            NavigationLink(value: TodayRoute.mileage) { AttentionRowLabel(item: item) }
        case .expirations?:
            NavigationLink(value: TodayRoute.expirations) { AttentionRowLabel(item: item) }
        case .perform(let perform)?:
            Button(action: perform) {
                HStack {
                    AttentionRowLabel(item: item)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case nil:
            AttentionRowLabel(item: item)
        }
    }

    /// What a tap opens: the delivery first, then the invoice, then by type. Types this app doesn't know,
    /// and rows with nothing to open, are plain rows.
    private func action(for item: AttentionItem, proxy: ScrollViewProxy) -> AttentionAction? {
        guard let kind = item.kind else { return nil }
        if let id = item.deliveryId?.nilIfBlank { return .delivery(id) }
        if let id = item.invoiceId?.nilIfBlank { return .invoice(id) }
        switch kind {
        case .deviceApproval:
            return .perform { DeviceApprovalCenter.shared.check(fromNotification: true) }
        case .dayOpen:
            // The Mac only shows the day, so the row is plain text there.
            guard let openWorkDay else { return nil }
            let manager = LiveDayManager.shared
            if manager.isDayRunning && !manager.isDayOnOtherPhone {
                return .perform { openWorkDay(.end) }
            }
            // On another phone (or not caught up yet): open nothing, show the card, which has Move the day
            // here and End day.
            return .perform {
                withAnimation { proxy.scrollTo(Self.workDayID, anchor: .top) }
            }
        case .miles:
            if let openWorkDay, let segment = TodayModel.unconfirmedSegment(forTrip: item.tripId) {
                return .perform { openWorkDay(.confirm(segment.id)) }
            }
            return .mileage
        case .inviteRequest:
            return .perform(showCustomers)
        case .expiration:
            if let id = item.expirationId,
               let expiration = today.response?.expirations?.first(where: { $0.id == id }) {
                return .perform { editing = .edit(expiration) }
            }
            return .expirations
        case .problem, .cardFailed, .lateJob, .invoiceOverdue, .newJob, .waiting, .invoiceDraft:
            return nil
        }
    }

    // MARK: Jobs

    private var jobsSection: some View {
        let open = today.openJobs
        return Section {
            if open.isEmpty {
                Text("No open jobs for today.")
                    .foregroundStyle(Brand.secondaryText)
                    .frame(minHeight: 44)
            }
            ForEach(open) { delivery in
                NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                    JobRow(delivery: delivery)
                }
                .accessibilityIdentifier("todayJobRow-\(delivery.number ?? 0)")
            }
        } header: {
            Text("Open jobs")
        } footer: {
            if today.laterJobs > 0 {
                Button(today.laterJobs == 1 ? "1 more job later. Show Active" : "\(today.laterJobs) more jobs later. Show Active",
                       action: showActive)
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("laterJobsButton")
            }
        }
        .brandRow()
    }

    @ViewBuilder
    private var deliveredSection: some View {
        let delivered = today.deliveredToday
        if !delivered.isEmpty {
            Section("Delivered today") {
                ForEach(delivered) { delivery in
                    NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                        JobRow(delivery: delivery)
                    }
                }
            }
            .brandRow()
        }
    }

    // MARK: Expirations

    private func expirationsSection(_ list: [Expiration]) -> some View {
        Section("Expirations") {
            if list.isEmpty {
                Text("Nothing added yet. Add your insurance, DOT medical card and registration to get warnings.")
                    .foregroundStyle(Brand.secondaryText)
                    .frame(minHeight: 44)
            }
            ForEach(list) { expiration in
                Button {
                    editing = .edit(expiration)
                } label: {
                    ExpirationRow(expiration: expiration, showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            Button {
                editing = .add
            } label: {
                Label("Add expiration", systemImage: "plus.circle")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("todayAddExpiration")
            NavigationLink(value: TodayRoute.expirations) {
                Label("All expirations", systemImage: "list.bullet")
                    .frame(minHeight: 44)
            }
        }
        .brandRow()
    }
}

// MARK: - Rows

/// Icon, title and detail as the server wrote them. Urgent rows get a red warning icon and say "Urgent"
/// to VoiceOver, so it's never color alone.
private struct AttentionRowLabel: View {
    let item: AttentionItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: item.isUrgent ? "exclamationmark.triangle.fill" : symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(item.isUrgent ? Brand.danger : Brand.secondaryText)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title?.nilIfBlank ?? "Needs a look")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Brand.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = item.detail?.nilIfBlank {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(Brand.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(item.isUrgent ? "Urgent: " : "") + Text(item.title ?? "")
                            + Text(item.detail.map { ", \($0)" } ?? ""))
    }

    private var symbol: String {
        switch item.kind {
        case .deviceApproval?: "lock.shield"
        case .dayOpen?: "road.lanes"
        case .problem?: "exclamationmark.bubble"
        case .cardFailed?: "creditcard"
        case .lateJob?: "clock.badge.exclamationmark"
        case .invoiceOverdue?, .invoiceDraft?: "doc.text"
        case .expiration?: "calendar.badge.exclamationmark"
        case .newJob?: "shippingbox"
        case .waiting?: "hourglass"
        case .miles?: "gauge.with.needle"
        case .inviteRequest?: "person.badge.plus"
        case nil: "bell"
        }
    }
}

/// Miles today and this week, unpaid (past due in red, with an icon and words), paid this month.
/// Two columns, or one at the largest text sizes.
private struct TodayNumbersGrid: View {
    let numbers: TodayNumbers

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible(), alignment: .topLeading)]
            : [GridItem(.flexible(), spacing: 12, alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            tile("Miles today", Fmt.miles(numbers.milesToday ?? 0))
            tile("Miles this week", Fmt.miles(numbers.milesWeek ?? 0))
            unpaidTile
            tile("Paid this month", Fmt.money(numbers.paidMonth ?? 0))
        }
        .padding(.vertical, 6)
        .accessibilityIdentifier("todayNumbers")
    }

    private func tile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
            Text(value)
                .font(.title2.weight(.bold).monospacedDigit())
                .foregroundStyle(Brand.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var unpaidTile: some View {
        let count = Int(numbers.unpaidCount ?? 0)
        let overdueCount = Int(numbers.overdueCount ?? 0)
        return VStack(alignment: .leading, spacing: 2) {
            Text("Unpaid")
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
            Text(Fmt.money(numbers.unpaidTotal ?? 0))
                .font(.title2.weight(.bold).monospacedDigit())
                .foregroundStyle(Brand.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if count > 0 {
                Text(count == 1 ? "1 invoice" : "\(count) invoices")
                    .font(.footnote)
                    .foregroundStyle(Brand.secondaryText)
            }
            if overdueCount > 0 {
                Label("\(Fmt.money(numbers.overdueTotal ?? 0)) past due", systemImage: "exclamationmark.circle.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Brand.danger)
                    .accessibilityIdentifier("pastDueText")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
#endif
