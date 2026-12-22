#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
//
// "The job, step by step" (API.md): the one big next step button at the top of an active delivery, the
// wait timer at a stop, the drop off checklist, the call buttons and On my way.

import SwiftUI

/// What the big button does next. Follows the server's `stage`:
///
/// | Stage      | Button                    |
/// |------------|---------------------------|
/// | new        | Accept                    |
/// | accepted   | Start driving to pickup   |
/// | to_pickup  | Arrived at pickup         |
/// | at_pickup  | Loading started           |
/// | loading    | Loaded, head to drop off  |
/// | to_dropoff | Arrived at drop off       |
/// | at_dropoff | Unloading started         |
/// | unloading  | Complete delivery         |
///
/// Day rate customers aren't timed, so Loading started and Unloading started are skipped. With an older
/// server (no `stage`), it's the earlier flow: Accept, Start driving, Picked up, Delivered.
enum DeliveryNextStep: Equatable {
    case accept
    case startDriving
    case arrived(WaitStop)
    /// Loading started (pickup) or Unloading started (drop off).
    case started(WaitStop)
    case pickedUp
    case complete

    static func next(for delivery: Delivery) -> DeliveryNextStep? {
        guard delivery.statusKind.isActive else { return nil }
        // Start driving shares the phone's location, so the Mac goes straight to the next step.
        let canShareLocation = !MacApp.isMac

        guard let stage = delivery.serverStage else {
            // Older server: no arrival or waiting steps.
            switch delivery.statusKind {
            case .new: return .accept
            case .accepted: return canShareLocation && !delivery.isTracking ? .startDriving : .pickedUp
            case .pickedUp: return .complete
            case .delivered, .cancelled, .unknown: return nil
            }
        }

        switch stage {
        case .new: return .accept
        case .accepted: return canShareLocation ? .startDriving : .arrived(.pickup)
        case .toPickup: return .arrived(.pickup)
        case .atPickup: return delivery.isDayRate ? .pickedUp : .started(.pickup)
        case .loading: return .pickedUp
        case .toDropoff: return .arrived(.dropoff)
        case .atDropoff: return delivery.isDayRate ? .complete : .started(.dropoff)
        case .unloading: return .complete
        case .delivered, .cancelled: return nil
        }
    }

    var title: String {
        switch self {
        case .accept: "Accept"
        case .startDriving: "Start driving to pickup"
        case .arrived(let stop): "Arrived at \(stop.label)"
        case .started(let stop): stop == .pickup ? "Loading started" : "Unloading started"
        case .pickedUp: "Loaded, head to drop off"
        case .complete: "Complete delivery"
        }
    }

    var systemImage: String {
        switch self {
        case .accept: "hand.thumbsup.fill"
        case .startDriving: "car.fill"
        case .arrived: "mappin.circle.fill"
        case .started: "shippingbox.and.arrow.backward.fill"
        case .pickedUp: "shippingbox.fill"
        case .complete: "checkmark.circle.fill"
        }
    }

    /// The drop off checklist (photos, signature, receiver) shows before these.
    var isAtDropoff: Bool {
        switch self {
        case .started(.dropoff), .complete: true
        default: false
        }
    }
}

/// The top of an active delivery: wait timer and Undo, the drop off checklist, the big next step button,
/// Call client / Call customer, and On my way.
struct DeliveryNextStepCard: View {
    let delivery: Delivery
    let step: DeliveryNextStep?
    let dropoffPhotoCount: Int
    let isBusy: Bool
    let isSendingOnMyWay: Bool
    let onStep: (DeliveryNextStep) -> Void
    let onUndoArrival: (WaitStop) -> Void
    let onTakePhotos: () -> Void
    let onGetSignature: () -> Void
    let onCall: (String) -> Void
    let onOnMyWay: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let stop = arrivalStop {
                waitRow(stop)
            }

            if step?.isAtDropoff == true {
                dropoffChecklist
            }

            if let step {
                Button {
                    onStep(step)
                } label: {
                    if isBusy {
                        ProgressView().tint(Brand.navy)
                    } else {
                        Label(step.title, systemImage: step.systemImage)
                    }
                }
                .buttonStyle(LimeButtonStyle())
                .font(.title3.weight(.bold))
                .disabled(isBusy)
                .accessibilityIdentifier("primaryStatusButton")
            }

            callButtons

            if showsOnMyWay {
                onMyWayButton
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: Waiting at a stop

    /// The stop Brandon has arrived at and not started loading or unloading yet.
    private var arrivalStop: WaitStop? {
        switch delivery.serverStage {
        case .atPickup?: .pickup
        case .atDropoff?: .dropoff
        default: nil
        }
    }

    @ViewBuilder
    private func waitRow(_ stop: WaitStop) -> some View {
        HStack(alignment: .center, spacing: 12) {
            // Day rate customers aren't timed, so there's no timer for them.
            if !delivery.isDayRate, let arrival = delivery.currentArrival {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Waiting at \(stop.label)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Brand.secondaryText)
                    Text(timerInterval: arrival...arrival.addingTimeInterval(7 * 24 * 3600), countsDown: false)
                        .font(.title2.weight(.bold).monospacedDigit())
                        .foregroundStyle(Brand.ink)
                    Text("Since \(Fmt.pacificTime(arrival))")
                        .font(.caption)
                        .foregroundStyle(Brand.secondaryText)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("waitTimer")
            } else {
                Label("Arrived at \(stop.label)", systemImage: "mappin.circle.fill")
                    .font(.headline)
                    .foregroundStyle(Brand.ink)
            }
            Spacer(minLength: 8)
            Button {
                onUndoArrival(stop)
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(Brand.tint)
            .disabled(isBusy)
            .accessibilityLabel("Undo arrival at \(stop.label)")
            .accessibilityIdentifier("undoArrivalButton")
        }
    }

    // MARK: Drop off checklist

    @ViewBuilder
    private var dropoffChecklist: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Before you complete it")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Brand.secondaryText)

            // Photos
            HStack(spacing: 10) {
                if dropoffPhotoCount > 0 {
                    checkLabel(
                        dropoffPhotoCount == 1 ? "1 drop off photo" : "\(dropoffPhotoCount) drop off photos",
                        ok: true)
                } else {
                    checkLabel("No drop off photos yet", ok: false)
                }
                Spacer(minLength: 8)
                Button(action: onTakePhotos) {
                    Label(dropoffPhotoCount > 0 ? "Add" : "Take photos", systemImage: "camera.fill")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Brand.tint)
                .accessibilityIdentifier("dropoffPhotosButton")
            }

            // Signature
            HStack(spacing: 10) {
                if delivery.isSigned {
                    checkLabel("Signed by \(delivery.receivedBy?.nilIfBlank ?? "unknown")", ok: true)
                } else if delivery.isSignatureRequired {
                    checkLabel("Signature needed", ok: false)
                } else {
                    checkLabel("Signature not required", ok: true)
                }
                Spacer(minLength: 8)
                #if !targetEnvironment(macCatalyst)
                // The signature pad is iPhone only.
                if !delivery.isSigned {
                    Button(action: onGetSignature) {
                        Label("Get signature", systemImage: "signature")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(Brand.tint)
                    .accessibilityIdentifier("checklistSignatureButton")
                }
                #endif
            }

            // Receiver
            if let receiver = delivery.receivedBy?.nilIfBlank {
                checkLabel("Received by \(receiver)", ok: true)
            } else {
                Label("Receiver's name: asked when you complete it", systemImage: "person.fill.questionmark")
                    .font(.subheadline)
                    .foregroundStyle(Brand.secondaryText)
            }
        }
    }

    private func checkLabel(_ text: String, ok: Bool) -> some View {
        Label {
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ok ? Brand.ink : Color(hex: 0xC26A00))
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? Color.green : Color(hex: 0xC26A00))
        }
    }

    // MARK: Calls and On my way

    private var callButtons: some View {
        HStack(alignment: .top, spacing: 10) {
            callButton(
                title: "Call client",
                name: delivery.clientCall?.name?.nilIfBlank,
                phone: delivery.clientCall?.phone?.nilIfBlank,
                identifier: "callClientButton"
            )
            callButton(
                title: "Call customer",
                name: delivery.dropoffContact?.nilIfBlank,
                phone: delivery.dropoffPhone?.nilIfBlank,
                identifier: "callCustomerButton"
            )
        }
    }

    private func callButton(title: String, name: String?, phone: String?, identifier: String) -> some View {
        Button {
            if let phone { onCall(phone) }
        } label: {
            VStack(spacing: 2) {
                Label(title, systemImage: "phone.fill")
                    .font(.subheadline.weight(.bold))
                Text(phone == nil ? "No phone number given" : (name ?? phone ?? ""))
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .tint(Brand.tint)
        .disabled(phone == nil)
        .accessibilityLabel(phone == nil ? "\(title), no phone number given" : "\(title), \(name ?? phone ?? "")")
        .accessibilityIdentifier(identifier)
    }

    /// Before Brandon is at the drop off.
    private var showsOnMyWay: Bool {
        guard delivery.statusKind == .accepted || delivery.statusKind == .pickedUp else { return false }
        switch delivery.serverStage {
        case .atDropoff?, .unloading?: return false
        default: return true
        }
    }

    private var onMyWayButton: some View {
        let hasPhone = delivery.dropoffPhone?.nilIfBlank != nil
        return Button(action: onOnMyWay) {
            VStack(spacing: 2) {
                if isSendingOnMyWay {
                    ProgressView()
                } else {
                    Label("On my way", systemImage: "message.fill")
                        .font(.subheadline.weight(.bold))
                }
                Text(hasPhone ? "Text the customer the tracking link" : "No phone number given")
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .tint(Brand.tint)
        .disabled(!hasPhone || isSendingOnMyWay)
        .accessibilityIdentifier("onMyWayButton")
    }
}

extension DeliveryNextStepCard {
    /// "Hi Joe, this is Brandon with Contractorology. I'm on my way with your delivery. Track it live: <link>"
    static func onMyWayText(contact: String?, link: String) -> String {
        let first = contact?
            .split(whereSeparator: { $0 == " " || $0 == "(" || $0 == "," })
            .first
            .map(String.init)?
            .trimmingCharacters(in: .punctuationCharacters)
            .nilIfBlank
        let greeting = first.map { "Hi \($0)," } ?? "Hi,"
        return "\(greeting) this is Brandon with Contractorology. I'm on my way with your delivery. Track it live: \(link)"
    }

    /// "You look about 2.3 miles away."
    static func distanceText(miles: Double) -> String {
        let shown = max(0.1, (miles * 10).rounded() / 10)
        let text = shown.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
        return shown == 1 ? "about 1 mile" : "about \(text) miles"
    }
}
#endif
