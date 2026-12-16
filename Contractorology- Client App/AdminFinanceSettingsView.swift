#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// More > Invoices & Expenses: Your Business (GET/PATCH /admin/invoice-settings), and Contract Rates and
// Mileage Rates (GET/PATCH /admin/app-settings). Brought over from the invoice app's Settings, with the
// rates now editable. Saving goes through the Outbox, so it works offline.

import SwiftUI

struct FinanceSettingsView: View {
    /// One mileage rate as edited here (a stable id, since the start date can change).
    private struct EditableRate: Identifiable, Equatable {
        let id = UUID()
        var start: Date
        var centsPerMile: Double
    }

    private struct Draft: Equatable {
        var name = ""
        var tagline = ""
        var owner = ""
        var street = ""
        var cityLine = ""
        var phone = ""
        var email = ""
        var daily = 0.0
        var includedMiles = 0
        var extraPerMile = 0.0
        var setupFee = 0.0
        var rates: [EditableRate] = []

        /// Same edits, ignoring the rates' ids.
        func matches(_ other: Draft) -> Bool {
            var a = self, b = other
            a.rates = []; b.rates = []
            return a == b && rateValues == other.rateValues
        }

        var rateValues: [MileageRateSetting] {
            rates.map { MileageRateSetting(start: PortalDay.string($0.start), centsPerMile: $0.centsPerMile) }
                .sorted { $0.start < $1.start }
        }

        var address: String {
            [street.trimmed, cityLine.trimmed].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    @State private var draft = Draft()
    @State private var saved = Draft()
    @State private var loaded = false
    @State private var savedNotice = false

    private var settings: FinanceSettingsStore { .shared }
    private var hasChanges: Bool { loaded && !draft.matches(saved) }

    var body: some View {
        Form {
            if let error = settings.lastError {
                Section {
                    Label(error, systemImage: Connectivity.shared.isOnline ? "exclamationmark.icloud" : "icloud.slash")
                        .font(.footnote)
                        .foregroundStyle(Brand.secondaryText)
                }
            }

            Section {
                TextField("Business name", text: $draft.name)
                TextField("Tagline", text: $draft.tagline)
                TextField("Your name", text: $draft.owner)
                    .textContentType(.name)
                TextField("Street address", text: $draft.street)
                    .textContentType(.fullStreetAddress)
                TextField("City, state, ZIP", text: $draft.cityLine)
                TextField("Phone", text: $draft.phone)
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
                TextField("Email", text: $draft.email)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Your Business")
            } footer: {
                Text("Shown at the top of every invoice and in the email signature. Blank lines are left off.")
            }

            Section {
                moneyRow("Daily rate", value: $draft.daily)
                LabeledContent("Miles included per day") {
                    TextField("Miles", value: $draft.includedMiles, format: .number)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                }
                moneyRow("Each extra mile", value: $draft.extraPerMile)
                moneyRow("Setup fee", value: $draft.setupFee)
            } header: {
                Text("Contract Rates")
            } footer: {
                Text("Rates from your service agreement, used for new weekly invoices. Each invoice keeps the amounts it was made with, so a rate change won't alter invoices you've already sent.")
            }

            Section {
                ForEach($draft.rates) { $rate in
                    HStack(spacing: 10) {
                        DatePicker("Start date", selection: $rate.start, displayedComponents: .date)
                            .labelsHidden()
                        Spacer()
                        TextField("Cents", value: $rate.centsPerMile, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 80)
                            .keyboardType(.decimalPad)
                        Text("¢ per mile")
                            .foregroundStyle(.secondary)
                        Button("Remove rate", systemImage: "minus.circle.fill", role: .destructive) {
                            draft.rates.removeAll { $0.id == rate.id }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                    }
                }
                Button("Add Rate", systemImage: "plus") {
                    // Starts the next year after the newest rate, at the same cents to edit.
                    let newest = draft.rates.max { $0.start < $1.start }
                    let year = newest.map { Calendar.current.component(.year, from: $0.start) + 1 }
                        ?? Calendar.current.component(.year, from: .now)
                    let start = Calendar.current.date(from: DateComponents(year: year, month: 1, day: 1)) ?? .now
                    draft.rates.append(EditableRate(start: start, centsPerMile: newest?.centsPerMile ?? 0))
                }
            } header: {
                Text("Mileage Rates")
            } footer: {
                Text("IRS business rates for the standard mileage estimate in Expenses. A trip uses the newest rate whose start date is on or before the trip date. The estimate is information only and doesn't change any totals.")
            }
        }
        .navigationTitle("Invoices & Expenses")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(!hasChanges)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task {
            load()
            await settings.refresh()
            // Show what the portal has, unless editing already started.
            if !hasChanges { load() }
        }
        .alert("Saved", isPresented: $savedNotice) {
            Button("OK") {}
        } message: {
            Text(Connectivity.shared.isOnline
                 ? "The changes are on their way to the portal."
                 : "The changes are saved on this iPhone and will reach the portal when you're back online.")
        }
    }

    private func moneyRow(_ title: String, value: Binding<Double>) -> some View {
        LabeledContent(title) {
            TextField(title, value: value, format: .currency(code: "USD"))
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
        }
    }

    private func load() {
        let business = settings.business
        let lines = (business.address ?? "").components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
        let rate = settings.dayRate
        var fresh = Draft(
            name: business.name ?? "",
            tagline: business.tagline ?? "",
            owner: business.owner ?? "",
            street: lines.first ?? "",
            cityLine: lines.dropFirst().joined(separator: ", "),
            phone: business.phone ?? "",
            email: business.email ?? "",
            daily: rate.daily,
            includedMiles: rate.includedMiles,
            extraPerMile: rate.extraPerMile,
            setupFee: rate.setupFee
        )
        fresh.rates = settings.mileageRates.map {
            EditableRate(start: PortalDay.date($0.start) ?? .now, centsPerMile: $0.centsPerMile)
        }
        draft = fresh
        saved = fresh
        loaded = true
    }

    /// Sends only what changed: business fields to invoice settings, rates to app settings.
    private func save() {
        var business: JSONBody = [:]
        func field(_ key: String, _ new: String, _ old: String) {
            if new.trimmed != old.trimmed { business[key] = new.trimmed }
        }
        field("name", draft.name, saved.name)
        field("tagline", draft.tagline, saved.tagline)
        field("owner", draft.owner, saved.owner)
        field("phone", draft.phone, saved.phone)
        field("email", draft.email, saved.email)
        if draft.address != saved.address { business["address"] = draft.address }
        if !business.isEmpty { settings.updateBusiness(business) }

        var app: JSONBody = [:]
        var dayRate: JSONBody = [:]
        if draft.daily != saved.daily { dayRate["daily"] = max(0, draft.daily) }
        if draft.includedMiles != saved.includedMiles { dayRate["included_miles"] = max(0, draft.includedMiles) }
        if draft.extraPerMile != saved.extraPerMile { dayRate["extra_per_mile"] = max(0, draft.extraPerMile) }
        if draft.setupFee != saved.setupFee { dayRate["setup_fee"] = max(0, draft.setupFee) }
        if !dayRate.isEmpty { app["day_rate"] = dayRate }
        let rates = draft.rateValues
        if rates != saved.rateValues {
            // One rate per start date (the later edit wins), the whole list each time.
            var byStart: [String: Double] = [:]
            for rate in rates { byStart[rate.start] = max(0, rate.centsPerMile) }
            app["mileage_rates"] = byStart.sorted { $0.key < $1.key }
                .map { ["start": $0.key, "cents_per_mile": $0.value] as JSONBody }
        }
        if !app.isEmpty { settings.updateApp(app) }

        saved = draft
        savedNotice = true
    }
}
#endif
