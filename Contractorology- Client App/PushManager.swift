// Used by both builds. The admin build asks for permission right after login; the customer build first
// explains what the alerts are for (once), then asks. Brought over from the driver app (Features/Push/PushManager.swift).

import Observation
import UIKit
import UserNotifications

/// Push notification state: permission, the APNs device token, and registering it with the server.
@Observable
final class PushManager {
    static let shared = PushManager()

    /// The running app's real bundle id (`com.brandonkoch.Contractorology.admin` in the admin build,
    /// `com.brandonkoch.Contractorology` in the customer build), which the server uses as the APNs topic.
    /// The fallback is only for the impossible case of no bundle id.
    #if ADMIN
    static let bundleID = Bundle.main.bundleIdentifier ?? "com.brandonkoch.Contractorology.admin"
    #else
    static let bundleID = Bundle.main.bundleIdentifier ?? "com.brandonkoch.Contractorology"
    /// UserDefaults key: the customer was already shown the notification explanation on this device.
    static let askedPermissionKey = "customerPushExplained"
    #endif
    /// UserDefaults key for the APNs token (hex) last registered with the server, needed to unregister on logout.
    static let deviceTokenKey = "apnsDeviceToken"

    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    /// This phone's APNs token as lowercase hex.
    private(set) var deviceToken: String?
    private(set) var isRegisteredWithServer = false
    private(set) var registrationError: String?

    /// Bumped whenever a notification arrives or is tapped, so open screens refresh.
    private(set) var refreshTick = 0
    /// The delivery named in the most recent notification, if any.
    private(set) var lastNotifiedDeliveryID: String?
    /// What a tapped notification asked to open. The admin Deliveries list handles it once it's showing and
    /// its list has loaded, so a cold launch from a notification waits through login and the first load.
    var pendingTap: PendingNotificationTap?
    #if !ADMIN
    /// Customer build: show the short explanation before the iOS permission prompt (only ever once).
    private(set) var showPermissionExplanation = false
    #endif

    /// `sandbox` or `production`, read from the app's embedded provisioning profile: a profile with
    /// `aps-environment = development` (builds installed from Xcode) gets sandbox tokens; App Store and
    /// TestFlight builds (production, or no embedded profile) get production tokens. Not tied to
    /// Debug/Release, so a Release build run from Xcode still reports the right environment.
    nonisolated static let environment: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return "production" }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String
        else { return "production" }
        return aps == "development" ? "sandbox" : "production"
    }()

    var isAllowed: Bool {
        switch authorization {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    private let api: APIClient

    init(api: APIClient = .shared) {
        self.api = api
    }

    // MARK: - Permission and registration

    #if ADMIN
    /// After login (and on every launch while logged in): ask permission if needed, then register with APNs.
    /// iOS answers with a device token in the app delegate, which is then sent to the server.
    func setUpAfterLogin() async {
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            status = await center.notificationSettings().authorizationStatus
        }
        authorization = status
        #if !targetEnvironment(macCatalyst)
        // The Mac app has no push (only local reminders, like overdue invoices).
        if isAllowed {
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif
    }
    #else
    /// Customer build, after login (and on every launch while logged in). Never shows the iOS prompt
    /// without warning: if permission was never asked, the explanation is flagged (shown by
    /// `CustomerTabView`, once per device); if it's already allowed, register with APNs so the token
    /// stays current. iOS answers with a device token in the app delegate, which is then sent to the server.
    func setUpAfterLogin() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        authorization = status
        if status == .notDetermined {
            showPermissionExplanation = !UserDefaults.standard.bool(forKey: Self.askedPermissionKey)
        } else if isAllowed {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    /// The customer answered the explanation. Either way it isn't shown again; "Turn on" shows the iOS prompt.
    func answerPermissionExplanation(allow: Bool) async {
        showPermissionExplanation = false
        UserDefaults.standard.set(true, forKey: Self.askedPermissionKey)
        guard allow else { return }
        await requestPermission()
    }

    /// Shows the iOS prompt if it was never shown (for example after "Not now", when the customer turns
    /// on Pickup and delivery alerts), then registers with APNs if allowed.
    func requestPermission() async {
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            UserDefaults.standard.set(true, forKey: Self.askedPermissionKey)
            showPermissionExplanation = false
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        authorization = await center.notificationSettings().authorizationStatus
        if isAllowed {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }
    #endif

    /// Re-reads the permission (it may have been changed in iOS Settings).
    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func didRegister(deviceToken data: Data) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        deviceToken = hex
        Task { await sendTokenToServer(hex) }
    }

    func didFailToRegister(_ error: Error) {
        isRegisteredWithServer = false
        registrationError = "iOS couldn't register for notifications: \(error.localizedDescription)"
    }

    /// `POST /devices`. Also remembers the token so logout can unregister it.
    private func sendTokenToServer(_ token: String) async {
        guard api.token != nil else { return }
        do {
            #if ADMIN
            let body = DeviceRegistration(token: token, bundleId: Self.bundleID, environment: Self.environment)
            let _: EmptyResponse = try await api.send(.post, "/devices", body: body)
            #else
            // Same body as the admin build's `DeviceRegistration` (the typed helpers are admin only).
            _ = try await api.data("POST", "/devices", body: [
                "token": token,
                "bundle_id": Self.bundleID,
                "environment": Self.environment,
            ])
            #endif
            UserDefaults.standard.set(token, forKey: Self.deviceTokenKey)
            isRegisteredWithServer = true
            registrationError = nil
        } catch {
            isRegisteredWithServer = false
            registrationError = "Couldn't register this iPhone with the server: \(userMessage(for: error) ?? "")"
        }
    }

    /// Logout: `DELETE /devices/{token}` while the login token still works. Errors are ignored.
    func unregister() async {
        guard let token = UserDefaults.standard.string(forKey: Self.deviceTokenKey), api.token != nil else { return }
        let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? token
        #if ADMIN
        _ = try? await api.send(.delete, "/devices/\(encoded)", as: EmptyResponse.self)
        #else
        _ = try? await api.data("DELETE", "/devices/\(encoded)")
        #endif
    }

    /// Called when signed out (by logout or a 401). A tapped notification stays saved through a 401, so it
    /// still opens once the admin logs back in; Log out clears it.
    func didLogOut() {
        UserDefaults.standard.removeObject(forKey: Self.deviceTokenKey)
        isRegisteredWithServer = false
        registrationError = nil
    }

    #if ADMIN
    /// `POST /admin/test-notification`: a test push to every registered device and a test email. Returns
    /// one readable line per device (Apple's answer) plus the email result.
    func sendTestNotification() async throws -> [String] {
        let (data, _) = try await api.data("POST", "/admin/test-notification")
        guard let result = try? APIClient.typedDecoder.decode(TestNotificationResult.self, from: data) else {
            return [String(decoding: data, as: UTF8.self)]
        }
        return result.summary(thisDevicePrefix: deviceToken.map { String($0.prefix(8)) })
    }
    #endif

    // MARK: - Incoming notifications

    /// A notification arrived while the app was open.
    func notificationArrived(deliveryID: String?) {
        lastNotifiedDeliveryID = deliveryID
        refreshTick += 1
    }

    /// A notification was tapped: refresh, and open its delivery (or just the deliveries list).
    func notificationTapped(_ target: NotificationTarget) {
        lastNotifiedDeliveryID = target.deliveryID
        refreshTick += 1
        pendingTap = PendingNotificationTap(target: target)
    }
}

/// Where a tapped notification should go.
nonisolated enum NotificationTarget: Equatable, Sendable {
    /// One delivery, by id.
    case delivery(id: String)
    /// No delivery named (for example a portal path like `/#/admin` or `/#/invoices`): the deliveries list.
    case deliveriesList
    /// `type` `team`: that customer's People (nil if the push named no customer).
    case team(companyID: String?)
    /// `type` `invite_request`: that request's approve sheet.
    case inviteRequest(id: String?)
    /// Admin build, `type` `expiration` (a license or insurance about to run out): the Today screen.
    case today

    var deliveryID: String? {
        if case .delivery(let id) = self { id } else { nil }
    }

    /// Reads a notification payload without trusting it: every value is optional and type-checked,
    /// so a missing, null, numeric, or malformed field falls back to the deliveries list instead of crashing.
    init(userInfo: [AnyHashable: Any]) {
        // Team and invite request pushes never open a delivery.
        switch userInfo["type"] as? String {
        case "team":
            self = .team(companyID: Self.id(userInfo["company_id"]))
            return
        case "invite_request":
            self = .inviteRequest(id: Self.id(userInfo["request_id"]))
            return
        #if ADMIN
        case "expiration":
            self = .today
            return
        #endif
        default:
            break
        }
        if let id = Self.deliveryID(fromPayload: userInfo) {
            self = .delivery(id: id)
        } else if let path = userInfo["path"] as? String, let id = Self.deliveryID(fromPath: path) {
            self = .delivery(id: id)
        } else {
            self = .deliveriesList
        }
    }

    /// `delivery_id` (also accepts `deliveryId`), as text or a number.
    private static func deliveryID(fromPayload userInfo: [AnyHashable: Any]) -> String? {
        for key in ["delivery_id", "deliveryId", "deliveryID"] {
            switch userInfo[key] {
            case let text as String:
                if let id = validID(text) { return id }
            case let number as NSNumber:
                if let id = validID(number.stringValue) { return id }
            default:
                continue
            }
        }
        return nil
    }

    /// A plain id from a payload value given as text or a number.
    private static func id(_ value: Any?) -> String? {
        switch value {
        case let text as String: validID(text)
        case let number as NSNumber: validID(number.stringValue)
        default: nil
        }
    }

    /// A portal delivery link path, `/#/d/{id}`. Any other path names no delivery.
    private static func deliveryID(fromPath path: String) -> String? {
        guard let range = path.range(of: "#/d/") else { return nil }
        let rest = path[range.upperBound...]
        let id = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        return validID(String(id))
    }

    /// Only plain ids (letters, digits, `-`, `_`), since the id goes into the `/deliveries/{id}` URL.
    private static func validID(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.count <= 100, id.lowercased() != "null", id.lowercased() != "undefined" else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard id.unicodeScalars.allSatisfy({ allowed.contains($0) && $0.isASCII }) else { return nil }
        return id
    }
}

/// One tap waiting to be handled. Has its own id so tapping the same delivery twice still opens it.
struct PendingNotificationTap: Equatable {
    let id = UUID()
    let target: NotificationTarget
}

#if ADMIN
/// Body for `POST /devices`.
nonisolated struct DeviceRegistration: Encodable, Sendable {
    let token: String
    let bundleId: String
    let environment: String
}
#endif
