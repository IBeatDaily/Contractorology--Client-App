#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Approving a new device's admin login from the app (GET /me/device-approvals, POST .../approve and
// .../deny). Checked when a "device_approval" push arrives or is tapped and whenever the app comes to the
// front. Answers are never queued in the Outbox: they need a connection.

import Observation
import SwiftUI

@Observable
final class DeviceApprovalCenter {
    static let shared = DeviceApprovalCenter()

    /// Logins waiting for an answer, oldest first.
    private(set) var approvals: [DeviceApproval] = []
    /// Only a login on an already approved device can answer.
    private(set) var canApprove = false
    /// The "Approve this login?" sheet is showing.
    var isSheetShowing = false

    /// Waiting requests this device can't answer that were already shown once (so coming back to the app
    /// doesn't keep showing "use the link in the email").
    @ObservationIgnored private var shownUnanswerable: Set<String> = []
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    private let api: APIClient

    init(api: APIClient = .shared) {
        self.api = api
    }

    /// GET /me/device-approvals, then shows the sheet when something is waiting. `fromNotification` always
    /// shows it (the admin just tapped or got the push).
    func check(fromNotification: Bool = false) {
        checkTask?.cancel()
        checkTask = Task {
            await load()
            guard !Task.isCancelled, !approvals.isEmpty else { return }
            if canApprove || fromNotification {
                isSheetShowing = true
            } else {
                let ids = Set(approvals.map(\.id))
                if !ids.isSubset(of: shownUnanswerable) {
                    shownUnanswerable.formUnion(ids)
                    isSheetShowing = true
                }
            }
        }
    }

    /// Reloads the waiting list without showing anything. Errors leave the last list as it is.
    func load() async {
        guard api.token != nil else { return }
        guard let response = try? await api.deviceApprovals() else { return }
        approvals = (response.approvals ?? []).sorted { ($0.createdAt ?? "") < ($1.createdAt ?? "") }
        canApprove = response.canApprove?.value ?? false
        if approvals.isEmpty { isSheetShowing = false }
    }

    /// Approves or denies one waiting login. Returns the message to show (the server's, or why it failed).
    func answer(_ approval: DeviceApproval, approve: Bool) async -> String {
        let message: String
        do {
            let result = try await api.answerDeviceApproval(id: approval.id, approve: approve)
            message = result.message?.nilIfBlank
                ?? (approve ? "The login was approved." : "The login was denied.")
            approvals.removeAll { $0.id == approval.id }
        } catch let error as APIError where error.isOffline {
            return "No connection. Approving a login needs a connection, so try again when you're back online."
        } catch {
            message = userMessage(for: error) ?? "That didn't go through. Try again."
        }
        // Already answered (409) or expired (410) somewhere else: show what's still waiting.
        await load()
        return message
    }

    /// Logout.
    func clear() {
        checkTask?.cancel()
        approvals = []
        canApprove = false
        isSheetShowing = false
        shownUnanswerable = []
    }
}

// MARK: - Shared pieces

/// Device name, place, time and IP of one waiting login.
struct DeviceApprovalDetails: View {
    let approval: DeviceApproval

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(approval.deviceName?.nilIfBlank ?? "Unknown device")
                .font(.headline)
            if let place = approval.place?.nilIfBlank {
                Label("Near \(place)", systemImage: "mappin.and.ellipse")
                    .font(.subheadline)
            }
            if let when = Fmt.dateTime(approval.createdAt) {
                Label(when, systemImage: "clock")
                    .font(.subheadline)
            }
            if let ip = approval.ip?.nilIfBlank {
                Text("IP address \(ip)")
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Approve and This wasn't me (which asks first). `onAnswer` runs with the result message.
struct DeviceApprovalButtons: View {
    let approval: DeviceApproval
    let onAnswer: (String) -> Void

    @State private var working = false
    @State private var confirmDeny = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                Task { await answer(approve: true) }
            } label: {
                Text("Approve").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("approveDeviceButton")

            Button(role: .destructive) {
                confirmDeny = true
            } label: {
                Text("This wasn't me").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("denyDeviceButton")
        }
        .controlSize(.large)
        .disabled(working)
        .overlay { if working { ProgressView() } }
        .confirmationDialog(
            "Block this login?",
            isPresented: $confirmDeny,
            titleVisibility: .visible
        ) {
            Button("This wasn't me", role: .destructive) {
                Task { await answer(approve: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(approval.deviceName?.nilIfBlank ?? "That device") won't be able to log in to the admin account. If it was you after all, log in again on that device to get a new request.")
        }
    }

    private func answer(approve: Bool) async {
        working = true
        defer { working = false }
        let message = await DeviceApprovalCenter.shared.answer(approval, approve: approve)
        onAnswer(message)
    }
}

// MARK: - The sheet

/// "Approve this login?": the oldest waiting request, then the server's message, then the next one.
struct DeviceApprovalSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var resultMessage: String?

    private var center: DeviceApprovalCenter { .shared }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                if let resultMessage {
                    Label(resultMessage, systemImage: "checkmark.shield")
                        .font(.body)
                    if !center.approvals.isEmpty {
                        Button("Next request") { self.resultMessage = nil }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                } else if let approval = center.approvals.first {
                    Text("A new device is trying to log in to the admin account.")
                        .foregroundStyle(Brand.secondaryText)
                    DeviceApprovalDetails(approval: approval)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14))
                    if center.canApprove {
                        DeviceApprovalButtons(approval: approval) { resultMessage = $0 }
                        if center.approvals.count > 1 {
                            Text("\(center.approvals.count - 1) more waiting")
                                .font(.footnote)
                                .foregroundStyle(Brand.secondaryText)
                        }
                    } else {
                        Label("Use the link in the email to approve it.", systemImage: "envelope")
                            .font(.body.weight(.semibold))
                    }
                } else {
                    Text("Nothing is waiting for approval.")
                        .foregroundStyle(Brand.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.background)
            .navigationTitle("Approve this login?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(resultMessage != nil || !center.canApprove || center.approvals.isEmpty ? "Done" : "Later") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Waiting requests in Approved devices

/// The waiting requests listed at the top of the Approved devices section.
struct WaitingDeviceApprovalRows: View {
    @State private var resultMessage: String?

    private var center: DeviceApprovalCenter { .shared }

    var body: some View {
        ForEach(center.approvals) { approval in
            VStack(alignment: .leading, spacing: 10) {
                Label("Waiting for approval", systemImage: "exclamationmark.shield.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.danger)
                DeviceApprovalDetails(approval: approval)
                if center.canApprove {
                    DeviceApprovalButtons(approval: approval) { resultMessage = $0 }
                } else {
                    Text("Use the link in the email to approve it.")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .padding(.vertical, 4)
        }
        .alert(
            "Device approval",
            isPresented: Binding(get: { resultMessage != nil }, set: { if !$0 { resultMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(resultMessage ?? "")
        }
    }
}
#endif
