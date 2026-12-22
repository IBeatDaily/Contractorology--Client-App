// Both apps show damage and shortage reports (API.md "Damage and shortage reports") with their photos and
// whether they're resolved. The admin app also reports them (queued offline through the outbox, one
// `client_id` per report) and marks them resolved or reopens them.

import PhotosUI
import SwiftUI

/// `reason` of a problem report.
nonisolated enum IssueReason: String, CaseIterable, Identifiable, Codable, Sendable {
    case damaged
    case short
    case wrongItem = "wrong_item"
    case refused
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .damaged: "Damaged"
        case .short: "Short (missing items)"
        case .wrongItem: "Wrong item"
        case .refused: "Refused"
        case .other: "Other"
        }
    }
}

// MARK: - On a delivery

/// The delivery's problem reports. Put it directly in a `List`.
struct ProblemReportsSection: View {
    let issues: [DeliveryIssue]
    /// Reports still waiting in the outbox (admin), by title.
    var pending: [String] = []
    var onReport: (() -> Void)?
    var onResolve: ((DeliveryIssue) -> Void)?
    var onReopen: ((DeliveryIssue) -> Void)?

    @State private var viewer: ViewerSelection?

    private struct ViewerSelection: Identifiable {
        let id: String
        let photos: [DeliveryPhoto]
    }

    var body: some View {
        Section("Problem reports") {
            if issues.isEmpty && pending.isEmpty {
                Text("No problems reported")
                    .foregroundStyle(Brand.secondaryText)
            }
            ForEach(issues) { issue in
                issueRow(issue)
            }
            ForEach(Array(pending.enumerated()), id: \.offset) { _, title in
                Label("\(title), waiting to upload", systemImage: "icloud.and.arrow.up")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
            if let onReport {
                Button(action: onReport) {
                    Label("Report a problem", systemImage: "exclamationmark.bubble")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Brand.danger)
                .accessibilityIdentifier("reportProblemButton")
            }
        }
        .brandRow()
        .fullScreenCover(item: $viewer) { selection in
            PhotoViewer(photos: selection.photos, selection: selection.id)
        }
    }

    @ViewBuilder
    private func issueRow(_ issue: DeliveryIssue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(issue.reasonLabel?.nilIfBlank
                     ?? issue.reason.flatMap { IssueReason(rawValue: $0)?.label } ?? "Problem")
                    .font(.headline)
                Spacer(minLength: 8)
                if issue.isResolved {
                    IssueStateTag(text: "Resolved", color: .green, systemImage: "checkmark.circle.fill")
                } else {
                    IssueStateTag(text: "Open", color: Color(hex: 0xC26A00), systemImage: "exclamationmark.triangle.fill")
                }
            }
            let meta = [issue.stageLabel?.nilIfBlank ?? issue.stage.map { $0 == "pickup" ? "At pickup" : "At drop off" },
                        Fmt.dateTime(issue.createdAt)].compactMap { $0 }
            if !meta.isEmpty {
                Text(meta.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(Brand.secondaryText)
            }
            if let note = issue.note?.nilIfBlank {
                Text(note)
                    .textSelection(.enabled)
            }
            let photos = (issue.photos ?? []).filter { $0.url?.nilIfBlank != nil }
            if !photos.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 8)], spacing: 8) {
                    ForEach(photos) { photo in
                        Button {
                            viewer = ViewerSelection(id: photo.id, photos: photos.map(Self.viewerPhoto))
                        } label: {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { AuthImage(path: photo.url ?? "") }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Problem photo")
                    }
                }
            }
            if issue.isResolved {
                let when = Fmt.dateTime(issue.resolvedAt).map { "Resolved \($0)" } ?? "Resolved"
                Text(issue.resolution?.nilIfBlank.map { "\(when): \($0)" } ?? when)
                    .font(.subheadline)
                    .foregroundStyle(.green)
            }
            if issue.isResolved, let onReopen {
                Button("Reopen") { onReopen(issue) }
                    .buttonStyle(.bordered)
                    .tint(Brand.tint)
            } else if !issue.isResolved, let onResolve {
                Button("Mark resolved") { onResolve(issue) }
                    .buttonStyle(.bordered)
                    .tint(Brand.tint)
            }
        }
        .padding(.vertical, 4)
    }

    nonisolated private static func viewerPhoto(_ photo: DeliveryIssue.Photo) -> DeliveryPhoto {
        DeliveryPhoto(id: photo.id, kind: "issue", caption: nil, takenAt: nil, createdAt: nil,
                      contentType: nil, url: photo.url)
    }
}

/// "Open" or "Resolved" capsule.
private struct IssueStateTag: View {
    let text: String
    let color: Color
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }
}

#if ADMIN
// MARK: - Report a problem (admin)

/// One problem report waiting in the outbox. The photos stay on disk until the server confirms it.
nonisolated struct OutboxIssueAction: Codable, Sendable {
    /// Made when the report is saved and sent as `client_id` on every retry, so it's never saved twice.
    let clientID: UUID
    let stage: WaitStop
    let reason: IssueReason
    let note: String?
    let at: Date
    let fileNames: [String]

    var title: String { "Problem report (\(reason.label))" }
}

/// Stage, reason, note and photos. Saving queues it, so it works with no signal.
struct ReportProblemSheet: View {
    let defaultStage: WaitStop
    /// Saves the report with its photos (JPEG). Returns nil when saved or queued, or the error to show.
    let onSave: (WaitStop, IssueReason, String?, [Data]) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var stage: WaitStop
    @State private var reason: IssueReason = .damaged
    @State private var note = ""
    @State private var photos: [Data] = []
    @State private var libraryItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(defaultStage: WaitStop, onSave: @escaping (WaitStop, IssueReason, String?, [Data]) async -> String?) {
        self.defaultStage = defaultStage
        self.onSave = onSave
        _stage = State(initialValue: defaultStage)
    }

    private var isValid: Bool { reason != .other || !note.trimmed.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Where", selection: $stage) {
                        Text("Pickup").tag(WaitStop.pickup)
                        Text("Drop off").tag(WaitStop.dropoff)
                    }
                    .pickerStyle(.segmented)
                    Picker("Problem", selection: $reason) {
                        ForEach(IssueReason.allCases) { Text($0.label).tag($0) }
                    }
                    TextField(reason == .other ? "What happened (required)" : "Note (optional)",
                              text: $note, axis: .vertical)
                        .lineLimit(2...6)
                }

                Section {
                    if !photos.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Array(photos.enumerated()), id: \.offset) { index, data in
                                    if let image = UIImage(data: data) {
                                        Image(uiImage: image)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 72, height: 72)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                            .overlay(alignment: .topTrailing) {
                                                Button {
                                                    photos.remove(at: index)
                                                } label: {
                                                    Image(systemName: "xmark.circle.fill")
                                                        .foregroundStyle(.white, .black.opacity(0.6))
                                                }
                                                .accessibilityLabel("Remove photo")
                                            }
                                    }
                                }
                            }
                        }
                    }
                    if CameraPicker.isAvailable {
                        Button {
                            showCamera = true
                        } label: {
                            Label("Take a photo", systemImage: "camera.fill")
                        }
                    }
                    PhotosPicker(selection: $libraryItems, maxSelectionCount: 10, matching: .images) {
                        Label("Photo library", systemImage: "photo.on.rectangle")
                    }
                } header: {
                    Text("Photos")
                } footer: {
                    Text("The customer's team is notified. With no signal, it's saved and sent later.")
                }
            }
            .navigationTitle("Report a problem")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Send") { save() }
                            .fontWeight(.bold)
                            .disabled(!isValid)
                    }
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker(onImage: { image in
                    showCamera = false
                    if let jpeg = try? OrderFilePrep.prepare(image).data { photos.append(jpeg) }
                }, onCancel: { showCamera = false })
                .ignoresSafeArea()
            }
            .onChange(of: libraryItems) { _, items in
                guard !items.isEmpty else { return }
                libraryItems = []
                Task {
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let jpeg = try? OrderFilePrep.prepare(data), jpeg.type != .pdf {
                            photos.append(jpeg.data)
                        }
                    }
                }
            }
            .errorAlert($errorMessage)
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func save() {
        isSaving = true
        Task {
            let error = await onSave(stage, reason, note.trimmed.nilIfBlank, photos)
            isSaving = false
            if let error { errorMessage = error } else { dismiss() }
        }
    }
}

/// `PATCH /issues/{id}` with `{ "resolved": true, "resolution": "..." }` or `{ "resolved": false }`.
nonisolated struct IssueResolveRequest: Encodable, Sendable {
    let resolved: Bool
    var resolution: String?
}
#endif
