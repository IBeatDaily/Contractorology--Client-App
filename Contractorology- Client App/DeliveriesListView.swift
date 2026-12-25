import SwiftUI

/// The customer deliveries list: their company's deliveries. (The admin build's Deliveries tab is
/// `AdminJobsListView`.)
struct DeliveriesListView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case active, delivered, all
        var id: String { rawValue }

        var title: String {
            switch self {
            case .active: "Active"
            case .delivered: "Delivered"
            case .all: "All"
            }
        }
    }

    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    @State private var filter: Filter = .active
    @State private var search = ""
    @State private var deliveries: [Delivery]?
    @State private var loadError: String?
    @State private var errorMessage: String?

    /// Changing any of these reloads the list.
    private var reloadKey: String { "\(filter.rawValue)|\(search)" }

    private var hasPickedUp: Bool {
        deliveries?.contains { $0.statusKind == .pickedUp } ?? false
    }

    var body: some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Brand.background)
            }
            .background(Brand.background)
            .navigationTitle("Deliveries")
            // Large titles vanish on the navy bar after the list updates; the inline title is reliable.
            .navigationBarTitleDisplayMode(.inline)
            .brandNavigationBar()
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: DeliverySearch.prompt)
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
    }

    @ViewBuilder
    private var content: some View {
        if let deliveries {
            List {
                ForEach(deliveries) { delivery in
                    NavigationLink(value: DeliveryRoute(id: delivery.id)) {
                        DeliveryRow(delivery: delivery)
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
            NoSearchResultsView(query: search)
        } else {
            switch filter {
            case .active:
                EmptyStateView(
                    title: "No active deliveries",
                    systemImage: "shippingbox",
                    message: "Book one in the New Delivery tab."
                )
            case .delivered:
                EmptyStateView(title: "Nothing delivered yet", systemImage: "checkmark.seal")
            case .all:
                EmptyStateView(title: "No deliveries yet", systemImage: "shippingbox")
            }
        }
    }

    private func load(quiet: Bool = false) async {
        // The filter and search this answer is for. If either changed while it loaded, it's out of date:
        // the load for the new ones shows its own answer.
        let key = reloadKey
        do {
            let result = try await session.api.deliveries(
                status: DeliverySearch.status(for: filter.rawValue, search: search),
                search: search.nilIfBlank,
                companyId: nil
            )
            guard key == reloadKey else { return }
            deliveries = result
            loadError = nil
        } catch {
            guard key == reloadKey, let message = userMessage(for: error) else { return }
            if deliveries == nil {
                loadError = message
            } else if !quiet {
                errorMessage = message
            }
        }
    }
}

// MARK: - Search

/// Search rules shared by the customer list and the admin jobs list.
enum DeliverySearch {
    static let prompt = "PO, delivery ID, job site or items"

    /// A search typed while on Active looks through every delivery, since the PO someone is looking for
    /// is usually already delivered. Other filters search only themselves.
    static func status(for filter: String, search: String) -> String {
        filter == "active" && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "all" : filter
    }
}

/// Nothing matched the search: say so, and suggest typing part of the PO.
struct NoSearchResultsView: View {
    let query: String

    var body: some View {
        ContentUnavailableView {
            Label("No deliveries match \u{201C}\(query.trimmingCharacters(in: .whitespacesAndNewlines))\u{201D}",
                  systemImage: "magnifyingglass")
        } description: {
            Text("Try part of the PO, like the last 4 digits.")
        }
        .accessibilityIdentifier("noSearchResults")
    }
}

struct DeliveryRow: View {
    let delivery: Delivery
    var showCompany = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(delivery.name)
                    .font(.headline)
                    .foregroundStyle(Brand.ink)
                    .lineLimit(2)
                if showCompany, let company = delivery.companyName {
                    Text(company)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Brand.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                StatusPill(delivery: delivery)
            }
            if let place = delivery.placeSubtitle {
                Text(place)
                    .font(.body)
                    .lineLimit(2)
            }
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
