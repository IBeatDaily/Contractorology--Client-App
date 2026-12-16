#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.

import SwiftUI

/// Admin "More" tab: mileage, backups, test notification, the outbox and account.
struct MoreView: View {
    var body: some View {
        List {
            Section {
                NavigationLink { MileageView() } label: {
                    Label("Mileage", systemImage: "road.lanes")
                }
                NavigationLink { BackupsView() } label: {
                    Label("Backups", systemImage: "externaldrive")
                }
                NavigationLink { TestNotificationView() } label: {
                    Label("Send test notification", systemImage: "bell.badge")
                }
            }
            .brandRow()

            Section {
                NavigationLink { OutboxView() } label: {
                    Label("Outbox", systemImage: "icloud.and.arrow.up")
                        .badge(Outbox.shared.count)
                }
            } footer: {
                if Outbox.shared.blockedCount > 0 {
                    Text("The portal refused a change. Open the Outbox to fix or discard it.")
                        .foregroundStyle(Brand.danger)
                }
            }
            .brandRow()

            Section {
                NavigationLink { AccountView() } label: {
                    Label("Account", systemImage: "person.crop.circle")
                }
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle("More")
        .brandNavigationBar()
    }
}

// MARK: - Mileage

struct MileageView: View {
    @Environment(AppSession.self) private var session

    @State private var summary: MileageSummary?
    @State private var loadError: String?
    @State private var errorMessage: String?
    @State private var exporting = false
    @State private var share: ShareItem?

    var body: some View {
        Group {
            if let summary {
                list(summary)
            } else if let loadError {
                ErrorStateView(message: loadError) { Task { await load() } }
            } else {
                LoadingStateView(text: "Loading mileage…")
            }
        }
        .background(Brand.background)
        .navigationTitle("Mileage")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await exportCSV() }
                } label: {
                    if exporting { ProgressView() } else { Label("Export CSV", systemImage: "square.and.arrow.up") }
                }
                .disabled(exporting)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .errorAlert($errorMessage)
        .shareSheet($share)
    }

    private func list(_ summary: MileageSummary) -> some View {
        let months = (summary.byMonth ?? [:]).sorted { $0.key > $1.key }
        return List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Fmt.miles(summary.totalMiles ?? 0))
                        .font(.largeTitle.weight(.bold).monospacedDigit())
                        .foregroundStyle(Brand.ink)
                    Text("\(summary.days ?? 0) days logged \(Self.rangeText(summary))")
                        .font(.subheadline)
                        .foregroundStyle(Brand.secondaryText)
                }
                .padding(.vertical, 6)
            }
            .brandRow()

            Section("By month") {
                if months.isEmpty {
                    Text("No trips logged yet this year.").foregroundStyle(Brand.secondaryText)
                }
                ForEach(months, id: \.key) { month in
                    LabeledContent(Fmt.month(month.key), value: Fmt.miles(month.value))
                }
            }
            .brandRow()

            Section {
                Button {
                    Task { await exportCSV() }
                } label: {
                    HStack {
                        if exporting { ProgressView().tint(Brand.navy) }
                        Label("Export CSV", systemImage: "tablecells")
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(exporting)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
    }

    private static func rangeText(_ summary: MileageSummary) -> String {
        guard let from = Fmt.longDay(summary.from), let to = Fmt.longDay(summary.to) else { return "this year" }
        return "from \(from) to \(to)"
    }

    private func load() async {
        do {
            summary = try await session.api.mileage()
            loadError = nil
        } catch {
            guard let message = userMessage(for: error) else { return }
            if summary == nil { loadError = message } else { errorMessage = message }
        }
    }

    private func exportCSV() async {
        exporting = true
        defer { exporting = false }
        do {
            share = ShareItem(try await session.api.mileageCSV())
        } catch {
            errorMessage = userMessage(for: error)
        }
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
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Saved backups")
            } footer: {
                Text("The server saves one every night and keeps \(list.keepDays ?? 90) days.")
            }
            .brandRow()
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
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

// MARK: - Test notification

struct TestNotificationView: View {
    @Environment(AppSession.self) private var session

    @State private var sending = false
    @State private var result: String?
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                Button {
                    Task { await send() }
                } label: {
                    HStack {
                        if sending { ProgressView().tint(Brand.navy) }
                        Label("Send test notification", systemImage: "bell.badge")
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(sending)
            } footer: {
                Text("Sends a test push to the driver app and a test email.")
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())

            if let result {
                Section("Result") {
                    Text(result)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                .brandRow()
            }
        }
        .listStyle(.insetGrouped)
        .brandListBackground()
        .navigationTitle("Test notification")
        .navigationBarTitleDisplayMode(.inline)
        .brandNavigationBar()
        .errorAlert($errorMessage)
    }

    private func send() async {
        sending = true
        defer { sending = false }
        do {
            result = try await session.api.sendTestNotification()
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}
#endif
