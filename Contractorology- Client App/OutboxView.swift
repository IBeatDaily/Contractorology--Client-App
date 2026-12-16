#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Outbox/OutboxView.swift).

import SwiftUI

/// More → Outbox: every change still waiting to upload, with Try now, and fixes for refused items.
struct OutboxView: View {
    @State private var itemToDiscard: OutboxItem?
    @State private var itemToFix: OutboxItem?
    @State private var reason = ""

    private var outbox: Outbox { .shared }

    var body: some View {
        List {
            Section {
                Button {
                    outbox.resume()
                } label: {
                    if outbox.sendingID != nil {
                        Label("Uploading…", systemImage: "icloud.and.arrow.up")
                    } else {
                        Label("Try now", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .disabled(outbox.items.isEmpty)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("outboxTryNowButton")
            } footer: {
                if !Connectivity.shared.isOnline {
                    Text("Offline. Changes will upload when you have signal.")
                } else if !outbox.items.isEmpty {
                    Text("Sends on its own when there's signal, and every 30 seconds while anything is waiting.")
                }
            }

            if outbox.items.isEmpty {
                ContentUnavailableView(
                    "Everything is uploaded",
                    systemImage: "checkmark.icloud",
                    description: Text("Changes made with no signal wait here until they reach the portal.")
                )
                .listRowBackground(Color.clear)
            } else {
                Section("Waiting (\(outbox.count))") {
                    ForEach(outbox.items) { item in
                        OutboxRow(item: item, isSending: outbox.sendingID == item.id)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if item.id != outbox.sendingID {
                                    Button("Discard", role: .destructive) { itemToDiscard = item }
                                }
                            }
                            .contextMenu { actions(for: item) }
                        if item.isBlocked {
                            blockedActions(for: item)
                        }
                    }
                }
            }
        }
        .navigationTitle("Outbox")
        // ⌘R on the Mac: try sending everything waiting now.
        .macCommands(refresh: { Outbox.shared.resume() })
        .brandNavigationBar()
        .confirmationDialog(
            "Discard this change?",
            isPresented: Binding(get: { itemToDiscard != nil }, set: { if !$0 { itemToDiscard = nil } }),
            titleVisibility: .visible,
            presenting: itemToDiscard
        ) { item in
            Button("Discard \(item.title)", role: .destructive) {
                outbox.discard(item.id)
            }
            Button("Keep", role: .cancel) {}
        } message: { item in
            Text("\(item.subject): \(item.title) will never reach the portal. This can't be undone.")
        }
        .alert("Why wasn't it signed?", isPresented: Binding(get: { itemToFix != nil }, set: { if !$0 { itemToFix = nil } })) {
            TextField("Reason, e.g. nobody on site", text: $reason)
            Button("Mark Delivered") {
                if let item = itemToFix {
                    outbox.resendWithoutSignature(item.id, reason: reason)
                }
            }
            .disabled(reason.trimmed.isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Adds a \"Not signed\" note and sends it again. The reason is shown to the customer.")
        }
    }

    /// Buttons under a refused item: the fix for a missing signature, Try again, and Discard.
    @ViewBuilder
    private func blockedActions(for item: OutboxItem) -> some View {
        HStack(spacing: 10) {
            if item.needsUnsignedReason {
                Button {
                    reason = ""
                    itemToFix = item
                } label: {
                    Text("Add \"Not signed\" note")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Brand.lime)
                .foregroundStyle(Brand.navy)
            } else {
                Button {
                    outbox.retry(item.id)
                } label: {
                    Text("Try again")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Brand.tint)
            }
            Button(role: .destructive) {
                itemToDiscard = item
            } label: {
                Text("Discard")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func actions(for item: OutboxItem) -> some View {
        if item.isBlocked {
            Button {
                outbox.retry(item.id)
            } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
            }
        }
        if item.id != outbox.sendingID {
            Button(role: .destructive) {
                itemToDiscard = item
            } label: {
                Label("Discard", systemImage: "trash")
            }
        }
    }
}

/// "#1012 · Delivered", when it was made, and the last error.
private struct OutboxRow: View {
    let item: OutboxItem
    let isSending: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon
                .font(.title3)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(item.subject) · \(item.title)")
                    .font(.body.weight(.semibold))
                Text(Fmt.pacificTimestamp(item.createdAt))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if isSending {
                    Text("Uploading…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if let error = item.lastError {
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(item.isBlocked ? .red : .secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var icon: some View {
        if item.isBlocked {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .accessibilityLabel("Refused by the server")
        } else if isSending {
            ProgressView()
        } else {
            Image(systemName: "icloud.and.arrow.up")
                .foregroundStyle(Brand.steel)
                .accessibilityLabel("Waiting to upload")
        }
    }
}
#endif
