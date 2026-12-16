#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/LiveDay/LiveDayViews.swift).

import SwiftUI

/// Which work day sheet is open on the home screen.
enum LiveDaySheet: Identifiable, Hashable {
    case start
    case switchCustomer
    case end
    /// Confirm miles for this segment.
    case confirm(String)

    var id: String {
        switch self {
        case .start: "start"
        case .switchCustomer: "switch"
        case .end: "end"
        case .confirm(let segmentID): "confirm-\(segmentID)"
        }
    }
}

// MARK: - Home screen banner

/// Top of the home screen: Start day, or who the day is for with Switch and End day, plus a
/// "Confirm miles" row for each segment that still needs its miles confirmed.
struct LiveDayBar: View {
    let open: (LiveDaySheet) -> Void

    private var manager: LiveDayManager { .shared }

    var body: some View {
        VStack(spacing: 8) {
            if let segment = manager.openSegment {
                if manager.isSharingLocation {
                    runningBanner(segment)
                    if LocationSharing.shared.isLocationDenied {
                        Label("Location is off for this app, so nobody can see your truck and GPS miles aren't counted. Turn it on in iOS Settings.",
                              systemImage: "location.slash")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    finishBanner
                }
            } else {
                Button { open(.start) } label: {
                    Label("Start day", systemImage: "road.lanes")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("startDayButton")
            }

            ForEach(manager.unconfirmedSegments) { segment in
                Button { open(.confirm(segment.id)) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gauge.with.needle")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Confirm miles")
                                .font(.subheadline.weight(.semibold))
                            Text(segment.title)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 48)
                    .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("confirmMilesRow")
            }
        }
    }

    private func runningBanner(_ segment: LiveDayManager.Segment) -> some View {
        HStack(spacing: 8) {
            Image(systemName: segment.companyID == nil ? "location.slash" : "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(segment.companyID == nil ? Color.secondary : Color.green)
                .accessibilityHidden(true)
            Text(segment.companyID == nil
                 ? "Just you. Nobody can see your location."
                 : "Sharing your location with \(segment.companyName)")
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            BarButton(title: "Switch", filled: false) { open(.switchCustomer) }
                .accessibilityIdentifier("switchDayButton")
            BarButton(title: "End day", filled: true) { open(.end) }
                .accessibilityIdentifier("endDayButton")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
    }

    /// After the 7 PM cutoff: location is off, the day waits for the ending odometer.
    private var finishBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "gauge.with.needle")
                .font(.title3)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("Enter your ending odometer to finish today")
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            BarButton(title: "End day", filled: true) { open(.end) }
                .accessibilityIdentifier("endDayButton")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct BarButton: View {
    let title: String
    let filled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(filled ? Brand.navy : Brand.tint)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(filled ? Brand.lime : Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Who is today for?

/// The customer list shared by Start day and Switch. Contractorology (just me) is always first.
private struct CustomerChoices: View {
    @Binding var selection: LiveDayOption

    var body: some View {
        Section {
            ForEach(LiveDayManager.shared.options) { option in
                Button { selection = option } label: {
                    HStack {
                        Text(option.name)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        if option == selection {
                            Image(systemName: "checkmark")
                                .font(.headline)
                                .foregroundStyle(Brand.tint)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        } footer: {
            Text(selection.id == nil
                 ? "Nobody can see your location."
                 : "Everyone at \(selection.name) can see your truck on a map until you switch or end the day.")
        }
    }
}

/// Odometer text field with the big monospaced look used by every work day sheet.
private struct OdometerField: View {
    let title: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        TextField(title, text: $text)
            .keyboardType(.decimalPad)
            .font(.title2.monospacedDigit())
            .focused(focused)
            .frame(minHeight: 44)
    }
}

// MARK: - Start day

struct StartDaySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selection = LiveDayManager.shared.options.first ?? .justMe
    @State private var odometer = Fmt.editable(LiveDayManager.shared.lastEndOdometer)
    @State private var error: String?
    @State private var isWorking = false
    @FocusState private var odometerFocused: Bool

    private var manager: LiveDayManager { .shared }

    var body: some View {
        NavigationStack {
            Form {
                CustomerChoices(selection: $selection)

                Section {
                    OdometerField(title: "Odometer", text: $odometer, focused: $odometerFocused)
                        .accessibilityIdentifier("startOdometerField")
                } header: {
                    Text("Starting odometer")
                } footer: {
                    if let last = manager.lastEndOdometer {
                        Text("Last ending odometer: \(Fmt.editable(last))")
                    }
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }

                Section {
                    Button(action: start) {
                        if isWorking {
                            ProgressView()
                        } else {
                            Label("Start day", systemImage: "road.lanes")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(isWorking)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("confirmStartDayButton")
                }
            }
            .navigationTitle("Who is today for?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                await manager.refresh()
                // Keep the choice if it's still listed (the list may have just loaded).
                if !manager.options.contains(selection), let first = manager.options.first {
                    selection = first
                }
            }
        }
    }

    private func start() {
        error = nil
        guard let reading = Fmt.number(from: odometer), reading >= 0 else {
            error = "Enter the odometer like 365010."
            return
        }
        isWorking = true
        Task {
            let refused = await manager.startDay(selection, odometer: reading)
            isWorking = false
            if let refused {
                error = refused
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - Switch

struct SwitchDaySheet: View {
    /// Called with the segment that just ended, for Confirm miles.
    let onSwitched: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: LiveDayOption
    @State private var odometer: String
    @State private var error: String?
    @State private var isWorking = false
    @FocusState private var odometerFocused: Bool

    private var manager: LiveDayManager { .shared }

    init(onSwitched: @escaping (String) -> Void) {
        self.onSwitched = onSwitched
        let manager = LiveDayManager.shared
        let current = manager.openSegment?.companyID
        // Preselect the first customer that isn't the current one.
        _selection = State(initialValue: manager.options.first { $0.id != current } ?? .justMe)
        _odometer = State(initialValue: Fmt.editable(manager.openSegment?.startOdometer))
    }

    var body: some View {
        NavigationStack {
            Form {
                CustomerChoices(selection: $selection)

                Section {
                    OdometerField(title: "Odometer", text: $odometer, focused: $odometerFocused)
                        .accessibilityIdentifier("switchOdometerField")
                } header: {
                    Text("Odometer now")
                } footer: {
                    if let segment = manager.openSegment {
                        Text("\(segment.shortName) started at \(Fmt.editable(segment.startOdometer)).")
                    }
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }

                Section {
                    Button(action: save) {
                        if isWorking {
                            ProgressView()
                        } else {
                            Label("Switch", systemImage: "arrow.left.arrow.right")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(isWorking)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("confirmSwitchButton")
                }
            }
            .navigationTitle("Who is today for?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await manager.refresh() }
        }
    }

    private func save() {
        error = nil
        guard let reading = Fmt.number(from: odometer), reading >= 0 else {
            error = "Enter the odometer like 365080."
            return
        }
        isWorking = true
        Task {
            let result = await manager.switchTo(selection, odometer: reading)
            isWorking = false
            switch result {
            case .success(let endedSegmentID):
                onSwitched(endedSegmentID)
            case .failure(let refused):
                error = refused.message
            }
        }
    }
}

// MARK: - End day

struct EndDaySheet: View {
    /// Called with the last segment, for Confirm miles.
    let onEnded: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var odometer: String
    @State private var error: String?
    @State private var isWorking = false
    @FocusState private var odometerFocused: Bool

    private var manager: LiveDayManager { .shared }

    init(onEnded: @escaping (String) -> Void) {
        self.onEnded = onEnded
        _odometer = State(initialValue: Fmt.editable(LiveDayManager.shared.openSegment?.startOdometer))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    OdometerField(title: "Odometer", text: $odometer, focused: $odometerFocused)
                        .accessibilityIdentifier("endOdometerField")
                } header: {
                    Text("Ending odometer")
                } footer: {
                    if let segment = manager.openSegment {
                        Text("\(segment.shortName) started at \(Fmt.editable(segment.startOdometer)).")
                    }
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }

                Section {
                    Button(action: end) {
                        if isWorking {
                            ProgressView()
                        } else {
                            Label("End day", systemImage: "flag.checkered")
                        }
                    }
                    .buttonStyle(LimeButtonStyle())
                    .disabled(isWorking)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("confirmEndDayButton")
                } footer: {
                    Text("Stops sharing your location. If there's no signal it's sent later.")
                }
            }
            .navigationTitle("End day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { odometerFocused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func end() {
        error = nil
        guard let reading = Fmt.number(from: odometer), reading >= 0 else {
            error = "Enter the odometer like 365161.5."
            return
        }
        isWorking = true
        Task {
            let result = await manager.endDay(odometer: reading)
            isWorking = false
            switch result {
            case .success(let endedSegmentID):
                onEnded(endedSegmentID)
            case .failure(let refused):
                // For example "Ending odometer is lower than the starting odometer (365010)": fix and retry.
                error = refused.message
                odometerFocused = true
            }
        }
    }
}

// MARK: - Confirm miles

/// Confirm miles for a finished work day segment (from the work day bar), or for a day in the mileage log
/// that came from the work day but was never confirmed. Shows both odometer readings, the odometer miles
/// and the GPS miles; saving goes through the outbox.
struct ConfirmMilesSheet: View {
    /// What's being confirmed: a segment still on this phone, or a trip from the mileage log.
    private enum Source {
        case segment(String)
        case trip(MileageTrip)
    }

    /// The numbers shown on the sheet, from either source.
    private struct Values {
        let id: String
        let title: String
        let startOdometer: Double?
        let endOdometer: Double?
        let odometerMiles: Double?
        let gpsMiles: Double
    }

    private let source: Source
    /// The trip's title (customer and date). Segments have their own.
    private var title: String?
    private let onSaved: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var choice = Choice.odometer
    @State private var typed = ""
    @State private var error: String?
    @FocusState private var typedFocused: Bool

    private enum Choice { case odometer, gps, typed }

    private var manager: LiveDayManager { .shared }

    init(segmentID: String) {
        source = .segment(segmentID)
        onSaved = nil
    }

    /// From the Mileage screen. `title` names the day (customer and date).
    init(trip: MileageTrip, title: String, onSaved: @escaping () -> Void) {
        source = .trip(trip)
        self.title = title
        self.onSaved = onSaved
    }

    private var values: Values? {
        switch source {
        case .segment(let id):
            guard let segment = manager.segment(id: id) else { return nil }
            return Values(
                id: segment.id, title: segment.title,
                startOdometer: segment.startOdometer, endOdometer: segment.endOdometer,
                odometerMiles: segment.odometerMiles, gpsMiles: segment.gpsMiles)
        case .trip(let trip):
            return Values(
                id: trip.id, title: title ?? "Confirm miles",
                startOdometer: trip.startOdometer, endOdometer: trip.endOdometer,
                odometerMiles: trip.odometerMiles, gpsMiles: trip.gpsMiles ?? 0)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let values {
                    form(values)
                } else {
                    ContentUnavailableView("Miles already confirmed", systemImage: "checkmark.circle")
                }
            }
            .navigationTitle(values?.title ?? "Confirm miles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Later") { dismiss() }
                }
            }
            .onAppear {
                // No odometer miles to pick (a reading is missing): start on GPS.
                if values?.odometerMiles == nil { choice = .gps }
            }
        }
    }

    private func form(_ values: Values) -> some View {
        Form {
            Section("Odometer") {
                LabeledContent("Start", value: odometerText(values.startOdometer))
                LabeledContent("End", value: odometerText(values.endOdometer))
            }

            Section {
                HStack(spacing: 12) {
                    if let odometerMiles = values.odometerMiles {
                        ChoiceCard(label: "Odometer", miles: odometerMiles, isSelected: choice == .odometer) {
                            choice = .odometer
                            typedFocused = false
                        }
                        .accessibilityIdentifier("odometerMilesChoice")
                    }
                    ChoiceCard(label: "GPS", miles: values.gpsMiles, isSelected: choice == .gps) {
                        choice = .gps
                        typedFocused = false
                    }
                    .accessibilityIdentifier("gpsMilesChoice")
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } footer: {
                if let start = values.startOdometer, let end = values.endOdometer {
                    Text("Odometer \(Fmt.editable(start)) to \(Fmt.editable(end)).")
                }
            }

            Section {
                HStack {
                    Image(systemName: choice == .typed ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(choice == .typed ? Brand.tint : Color.secondary)
                        .accessibilityHidden(true)
                    TextField("Type a different number", text: $typed)
                        .keyboardType(.decimalPad)
                        .font(.title3.monospacedDigit())
                        .focused($typedFocused)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("typedMilesField")
                    if choice == .typed {
                        Text("miles").foregroundStyle(.secondary)
                    }
                }
            }
            .onChange(of: typedFocused) { _, focused in
                if focused { choice = .typed }
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }

            Section {
                Button {
                    save(values)
                } label: {
                    Label("Save miles", systemImage: "checkmark")
                }
                .buttonStyle(LimeButtonStyle())
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("saveMilesButton")
            } footer: {
                Text("Saved to the mileage log. If there's no signal it uploads later.")
            }
        }
    }

    private func odometerText(_ value: Double?) -> String {
        guard let value else { return "Not entered" }
        return value.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
    }

    private func save(_ values: Values) {
        error = nil
        let miles: Double
        switch choice {
        case .odometer:
            miles = values.odometerMiles ?? 0
        case .gps:
            miles = values.gpsMiles
        case .typed:
            guard let value = Fmt.number(from: typed), value >= 0 else {
                error = "Type the miles like 140."
                return
            }
            miles = value
        }
        // The server refuses more than 2,000 miles for one trip; catch a typo here instead of in the outbox.
        guard miles <= 2000 else {
            error = "\(Fmt.editable(miles)) miles is more than one trip can have. Check the odometer readings or type the miles."
            return
        }
        switch source {
        case .segment(let id):
            manager.confirm(segmentID: id, miles: miles)
        case .trip(let trip):
            if let clientID = trip.clientId, manager.segment(id: clientID) != nil {
                // Still on this phone as a segment: confirm it there so the work day bar clears too.
                manager.confirm(segmentID: clientID, miles: miles)
            } else {
                let action = MileageConfirmAction(
                    segmentID: trip.clientId ?? trip.id, tripID: trip.id, date: trip.date,
                    miles: LiveDayManager.roundTenth(miles), gpsMiles: trip.gpsMiles ?? 0)
                Outbox.shared.enqueue(.mileageConfirm(action), deliveryID: nil, deliveryNumber: nil)
            }
        }
        onSaved?()
        dismiss()
    }
}

/// One big tappable choice: "Odometer" over "142 miles".
private struct ChoiceCard: View {
    let label: String
    let miles: Double
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Text(label)
                    .font(.headline)
                Text("\(Fmt.editable(miles)) miles")
                    .font(.title.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .foregroundStyle(isSelected ? Brand.navy : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 110)
            .background(
                isSelected ? Brand.lime : Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(isSelected ? Brand.navy : Color(.separator), lineWidth: isSelected ? 2 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label): \(Fmt.editable(miles)) miles")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
