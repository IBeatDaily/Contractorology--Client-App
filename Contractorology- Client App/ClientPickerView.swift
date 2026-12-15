#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI

// MARK: - The "Customer" row on a form

/// A "Customer" row for admin forms. Tapping it opens the searchable client picker.
struct ClientPickerField: View {
    @Binding var selection: Company?
    var title = "Customer"

    @State private var showPicker = false

    var body: some View {
        Button {
            showPicker = true
        } label: {
            HStack(spacing: 12) {
                Text(title)
                    .foregroundStyle(Brand.ink)
                Spacer(minLength: 8)
                if let selection {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(selection.name ?? "Customer")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Brand.ink)
                        if let line = selection.contactLine {
                            Text(line)
                                .font(.caption)
                                .foregroundStyle(Brand.secondaryText)
                        }
                    }
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                } else {
                    Text("Pick a customer")
                        .foregroundStyle(Brand.secondaryText)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Brand.secondaryText)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selection?.name ?? "None picked")
        .accessibilityHint("Opens the client list")
        .sheet(isPresented: $showPicker) {
            ClientPickerSheet(selectedId: selection?.id) { company in
                selection = company
                showPicker = false
            }
        }
    }
}

// MARK: - The picker sheet

/// Searchable list of active clients, most recently used first, with Add new client at the top.
/// Works from the saved list when there's no signal.
struct ClientPickerSheet: View {
    var selectedId: String?
    let onPick: (Company) -> Void

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var search = ""
    @State private var form: ClientFormView.Mode?

    private var store: ClientStore { session.clients }

    var body: some View {
        NavigationStack {
            content
                .background(Brand.background)
                .navigationTitle("Pick a customer")
                .navigationBarTitleDisplayMode(.inline)
                .brandNavigationBar()
                .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Name, contact, email or phone")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    if store.isRefreshing && store.hasLoaded {
                        ToolbarItem(placement: .primaryAction) {
                            ProgressView()
                        }
                    }
                }
                .task { await store.refresh() }
                .refreshable { await store.refresh() }
                .sheet(item: $form) { mode in
                    ClientFormView(mode: mode) { saved in
                        form = nil
                        // A new client (or a duplicate match) is picked right away; an edit just closes the form.
                        if case .add = mode { onPick(saved) }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        let all = store.activeClients
        if all.isEmpty && !store.hasLoaded {
            if store.isRefreshing || store.refreshError == nil {
                LoadingStateView(text: "Loading clients…")
            } else {
                ErrorStateView(message: store.refreshError ?? "") { Task { await store.refresh() } }
            }
        } else if all.isEmpty {
            NoClientsView { form = .add(prefillName: search.trimmed) }
        } else {
            let results = store.matching(search)
            List {
                Section {
                    AddNewClientRow { form = .add(prefillName: search.trimmed) }
                }

                Section {
                    ForEach(results) { company in
                        Button {
                            onPick(company)
                        } label: {
                            ClientRow(company: company, isSelected: company.id == selectedId)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Edit") { form = .edit(company) }
                                .tint(Brand.navy)
                        }
                        .contextMenu {
                            Button("Edit", systemImage: "pencil") { form = .edit(company) }
                        }
                    }
                    if results.isEmpty {
                        Text("No clients match “\(search.trimmed)”. Tap Add new client to add them.")
                            .foregroundStyle(Brand.secondaryText)
                    }
                } footer: {
                    if let error = store.refreshError {
                        Text("Showing your saved list. \(error)")
                    } else {
                        Text("Swipe left on a client to edit.")
                    }
                }
                .brandRow()
            }
            .listStyle(.insetGrouped)
            .brandListBackground()
        }
    }
}

// MARK: - Filter by client (Deliveries and Invoices tabs)

/// Toolbar menu that filters a list to one client, using the cached client list.
struct ClientFilterMenu: View {
    @Binding var companyId: String?

    @Environment(AppSession.self) private var session

    var body: some View {
        let store = session.clients
        Menu {
            Picker("Customer", selection: $companyId) {
                Text("All customers").tag(String?.none)
                // Keep a filtered client in the menu even if it was archived since.
                if let id = companyId, let picked = store.client(id: id), picked.isArchived {
                    Text(picked.name ?? "Customer").tag(Optional(picked.id))
                }
                ForEach(store.activeClients) { company in
                    Text(company.name ?? "Customer").tag(Optional(company.id))
                }
            }
        } label: {
            Label("Customer", systemImage: companyId == nil
                  ? "line.3.horizontal.decrease.circle"
                  : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("Filter by customer")
        .accessibilityValue(store.client(id: companyId)?.name ?? "All customers")
    }
}

/// Shows which client a list is filtered to, with a button to clear it. Hidden when not filtered.
struct ClientFilterChip: View {
    @Binding var companyId: String?

    @Environment(AppSession.self) private var session

    var body: some View {
        if let id = companyId {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .accessibilityHidden(true)
                Text(session.clients.client(id: id)?.name ?? "One customer")
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    companyId = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Brand.secondaryText)
                }
                .accessibilityLabel("Show all customers")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Brand.ink)
            .padding(.horizontal)
            .padding(.bottom, 6)
        }
    }
}

// MARK: - Shared pieces (picker and Customers tab)

/// One client: bold name, gray contact and phone, and a Day rate tag.
struct ClientRow: View {
    let company: Company
    var isSelected = false
    /// Customers tab: also show how many deliveries are active.
    var showsActivity = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(company.name ?? "Customer")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Brand.ink)
                        .lineLimit(1)
                    if company.isDayRate {
                        DayRateTag()
                    }
                }
                if let line = company.contactLine {
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                        .lineLimit(1)
                }
                if showsActivity, let active = company.activeCount, active > 0 {
                    Label("\(active) active", systemImage: "shippingbox")
                        .font(.caption)
                        .foregroundStyle(Brand.limeText)
                }
            }
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Brand.limeText)
                    .accessibilityLabel("Selected")
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct DayRateTag: View {
    var body: some View {
        Text("Day rate")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Brand.steel))
            .foregroundStyle(.white)
    }
}

/// The lime Add new client row at the top of client lists.
struct AddNewClientRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Add new client", systemImage: "plus.circle.fill")
                .font(.headline)
                .foregroundStyle(Brand.navy)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Brand.lime)
    }
}

/// Empty state for client lists.
struct NoClientsView: View {
    let onAdd: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No clients yet", systemImage: "building.2")
        } description: {
            Text("Add a client to book deliveries and send invoices for them.")
        } actions: {
            Button(action: onAdd) {
                Label("Add new client", systemImage: "plus")
            }
            .buttonStyle(LimeButtonStyle(compact: true))
        }
    }
}
#endif
