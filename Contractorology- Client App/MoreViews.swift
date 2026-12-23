#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI

/// Admin "More" tab: Mileage, the Outbox, notifications, location sharing, Require Face ID, backups and
/// account. (Settings brought over from the driver app.)
struct MoreView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    /// Require Face ID, on by default. The same setting the lock (`AppLock`) reads.
    @AppStorage(AppLock.settingKey) private var requireFaceID = true

    @State private var isSendingTest = false
    @State private var testResult: [String]?
    @State private var testError: String?

    private var push: PushManager { .shared }

    var body: some View {
        List {
            #if targetEnvironment(macCatalyst)
            // Mileage and the Outbox are in the Mac sidebar. No push or location sharing on the Mac.
            Section {
                NavigationLink { FinanceSettingsView() } label: {
                    Label("Invoices & Expenses", systemImage: "building.columns")
                }
                .accessibilityIdentifier("financeSettingsLink")
            }
            .brandRow()
            #else
            Section {
                NavigationLink { MileageView() } label: {
                    Label("Mileage", systemImage: "road.lanes")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("mileageLink")
                NavigationLink { FinanceSettingsView() } label: {
                    Label("Invoices & Expenses", systemImage: "building.columns")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("financeSettingsLink")
                NavigationLink { OutboxView() } label: {
                    HStack {
                        Label("Outbox", systemImage: "tray.and.arrow.up")
                        Spacer()
                        if Outbox.shared.count > 0 {
                            CountBadge(count: Outbox.shared.count, isAlert: Outbox.shared.blockedCount > 0)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityIdentifier("outboxLink")
            } footer: {
                if Outbox.shared.blockedCount > 0 {
                    Text("The portal refused a change. Open the Outbox to fix or discard it.")
                        .foregroundStyle(Brand.danger)
                } else {
                    Text("The outbox holds changes made with no signal until they reach the portal.")
                }
            }
            .brandRow()

            notificationsSection

            locationSharingSection
            #endif

            #if targetEnvironment(macCatalyst)
            if AppLock.isAvailable {
                Section {
                    Toggle("Require \(AppLock.macMethodName)", isOn: $requireFaceID)
                        .accessibilityIdentifier("requireFaceIDToggle")
                } footer: {
                    Text("Asks for Touch ID or your Mac password when the app opens and after 5 minutes away. Uploads keep working while it's locked.")
                }
                .brandRow()
            }
            #else
            Section {
                Toggle("Require Face ID", isOn: $requireFaceID)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("requireFaceIDToggle")
            } footer: {
                Text("Asks for Face ID or your passcode when the app opens and after 5 minutes away. It covers everything, including open sheets and alerts. Tracking, uploads and notifications keep working while it's locked.")
            }
            .brandRow()
            #endif

            Section {
                NavigationLink { BackupsView() } label: {
                    Label("Backups", systemImage: "externaldrive")
                }
                NavigationLink { SecurityLogView() } label: {
                    Label("Security log", systemImage: "lock.shield")
                }
                .accessibilityIdentifier("securityLogLink")
                NavigationLink { AccountView() } label: {
                    Label("Account", systemImage: "person.crop.circle")
                }
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle(MacApp.isMac ? "Settings" : "More")
        .brandNavigationBar()
        .task { await push.refreshAuthorization() }
        .onChange(of: scenePhase) { _, phase in
            // Coming back from iOS Settings: show the new permission.
            if phase == .active {
                Task {
                    await push.refreshAuthorization()
                    if push.isAllowed, !push.isRegisteredWithServer {
                        await push.setUpAfterLogin()
                    }
                }
            }
        }
        .alert(
            "Test notification",
            isPresented: Binding(get: { testResult != nil }, set: { if !$0 { testResult = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text((testResult ?? []).joined(separator: "\n"))
        }
        .errorAlert($testError)
    }

    // MARK: Notifications

    private var notificationsSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: statusIcon)
                    .font(.title2)
                    .foregroundStyle(statusColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                        .font(.body.weight(.semibold))
                    Text(statusDetail)
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)

            switch push.authorization {
            case .denied:
                Button {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                } label: {
                    Label("Open iOS Settings", systemImage: "gear")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.vertical, 4)
            case .notDetermined:
                Button {
                    Task { await push.setUpAfterLogin() }
                } label: {
                    Label("Turn On", systemImage: "bell.badge")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.vertical, 4)
                .accessibilityIdentifier("turnOnNotificationsButton")
            default:
                EmptyView()
            }

            Button {
                sendTest()
            } label: {
                HStack {
                    if isSendingTest { ProgressView().tint(Brand.navy) }
                    Label("Send Test Notification", systemImage: "paperplane.fill")
                }
            }
            .buttonStyle(LimeButtonStyle())
            .disabled(isSendingTest)
            .padding(.vertical, 4)
            .accessibilityIdentifier("testNotificationButton")
        } header: {
            Text("Notifications")
        } footer: {
            Text("The test sends a push to each registered device and an email to the business inbox, then shows what each one answered.")
        }
    }

    private var statusTitle: String {
        switch push.authorization {
        case .authorized, .provisional, .ephemeral: "Notifications are on"
        case .denied: "Notifications are off"
        default: "Notifications not set up"
        }
    }

    private var statusDetail: String {
        if push.authorization == .denied {
            return "Turn them on in iOS Settings to hear about new jobs."
        }
        if let error = push.registrationError {
            return error
        }
        if push.isAllowed {
            return push.isRegisteredWithServer
                ? "This device is registered for new job alerts."
                : "Registering this device…"
        }
        return "Tap Turn On to allow notifications."
    }

    private var statusIcon: String {
        if push.authorization == .denied { return "bell.slash.fill" }
        if push.isAllowed { return push.registrationError == nil ? "bell.badge.fill" : "exclamationmark.triangle.fill" }
        return "bell"
    }

    private var statusColor: Color {
        if push.authorization == .denied { return .red }
        if push.isAllowed { return push.registrationError == nil ? .green : .orange }
        return Brand.secondaryText
    }

    private func sendTest() {
        isSendingTest = true
        Task {
            defer { isSendingTest = false }
            do {
                testResult = try await push.sendTestNotification()
            } catch {
                testError = userMessage(for: error)
            }
        }
    }

    // MARK: Location sharing

    private var locationSharingSection: some View {
        let sharing = LocationSharing.shared
        return Section {
            LabeledContent("Location sharing", value: sharing.isSharing ? "On" : "Off")
            LabeledContent("Last sent") {
                if let sent = sharing.lastSentAt {
                    Text(sent.formatted(Calendar.current.isDateInToday(sent)
                        ? .dateTime.hour().minute().second()
                        : .dateTime.month(.abbreviated).day().hour().minute()))
                } else {
                    Text("Never")
                }
            }
            if sharing.isSharing && sharing.isWaitingForSignal {
                Label("No signal. The newest location will be sent when it's back.", systemImage: "wifi.exclamationmark")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            if sharing.isLocationDenied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    Label("Turn On Location in iOS Settings", systemImage: "location.slash")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.vertical, 4)
            }
        } header: {
            Text("Live Location")
        } footer: {
            Text("Customers see the truck on a map for deliveries you've started driving or picked up, and during a work day you started for their company. Sharing stops on its own when those deliveries are done, when you end the day, or at 7:00 PM.")
        }
        .brandRow()
    }
}

// MARK: - Backups

struct BackupsView: View {
    @Environment(AppSession.self) private var session

    @State private var list: BackupList?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var backingUp = false
    @State private var exporting = false
    @State private var share: ShareItem?
    @State private var notice: String?
    /// The backup being downloaded (one at a time, so a second tap does nothing).
    @State private var downloadingDate: String?

    var body: some View {
        Group {
            if let list {
                content(list)
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading backups…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Backups")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .task { await load() }
        .refreshable { await load() }
        .errorAlert($errorMessage)
        .shareSheet($share)
        .alert("Backup saved", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func content(_ list: BackupList) -> some View {
        let backups = list.backups ?? []
        return List {
            Section {
                Button {
                    Task { await backUpNow() }
                } label: {
                    HStack {
                        if backingUp { ProgressView().tint(Brand.navy) }
                        Label("Back up now", systemImage: "externaldrive.badge.plus")
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(backingUp)

                Button {
                    Task { await exportEverything() }
                } label: {
                    HStack {
                        if exporting { ProgressView() }
                        Label("Download everything", systemImage: "square.and.arrow.down")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(exporting)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowSeparator(.hidden)

            Section {
                if backups.isEmpty {
                    Text("No saved backups yet.").foregroundStyle(Brand.secondaryText)
                }
                ForEach(backups) { backup in
                    Button {
                        Task { await download(backup) }
                    } label: {
                        backupRow(backup)
                    }
                    .buttonStyle(.plain)
                    .disabled(downloadingDate != nil)
                    .accessibilityHint("Downloads this backup")
                }
            } header: {
                Text("Saved backups")
            } footer: {
                Text("The server saves one every night and keeps \(list.keepDays ?? 90) days. Tap one to download it.")
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
    }

    private func backupRow(_ backup: Backup) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(Fmt.longDay(backup.date) ?? backup.date)
                        .font(.headline)
                    Spacer()
                    Text(Fmt.bytes(backup.bytes))
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
                let rows = (backup.counts ?? [:]).values.reduce(0, +)
                Text([Fmt.dateTime(backup.savedAt).map { "Saved \($0)" },
                      rows > 0 ? "\(Int(rows)) rows" : nil].compactMap { $0 }.joined(separator: " • "))
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
            Group {
                if downloadingDate == backup.date {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                        .foregroundStyle(Brand.tint)
                }
            }
            .frame(width: 28)
        }
        .foregroundStyle(Brand.ink)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(downloadingDate == backup.date ? "Downloading" : "")
    }

    /// GET /admin/backups/{date}, then the share sheet (like Download everything).
    private func download(_ backup: Backup) async {
        guard downloadingDate == nil else { return }
        downloadingDate = backup.date
        defer { downloadingDate = nil }
        do {
            share = ShareItem(try await session.api.downloadBackup(date: backup.date))
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func load() async {
        do {
            list = try await session.api.backups()
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if list == nil { loadError = message } else { errorMessage = message }
        }
    }

    private func backUpNow() async {
        backingUp = true
        defer { backingUp = false }
        do {
            try await session.api.backupNow()
            notice = "A backup was saved to Cloudflare."
            await load()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func exportEverything() async {
        exporting = true
        defer { exporting = false }
        do {
            share = ShareItem(try await session.api.exportEverything())
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
#endif
