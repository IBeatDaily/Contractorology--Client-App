#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the driver app (Features/Push/AppDelegate.swift).

import UIKit
import UserNotifications

/// Boots everything that must run even when iOS launches the app in the background with no screen
/// (a location relaunch during a work day), receives the APNs device token, and handles notifications.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Set early so a tap that launched the app is delivered to us.
        UNUserNotificationCenter.current().delegate = self
        // Buttons on the 6:30 PM "Still working?" reminder.
        // DEVICE_APPROVAL: a login on a new device is waiting for approval.
        UNUserNotificationCenter.current().setNotificationCategories([
            LiveDayManager.notificationCategory,
            UNNotificationCategory(identifier: Self.deviceApprovalCategory, actions: [],
                                   intentIdentifiers: [], options: []),
        ])
        // Install the 401 handler now, so a 401 during a background launch (no screen) still signs out.
        // (Require Face ID is started in MyApp.init, before this runs.)
        _ = AppSession.shared
        // If iOS relaunched the app while live location sharing was on, restart it immediately.
        LocationSharing.shared.resumeAfterLaunch()
        // Keep sharing and counting miles if a work day is running.
        LiveDayManager.shared.resumeAfterLaunch()
        // Start watching the connection and load the outbox (it sends once the login is confirmed).
        _ = Connectivity.shared
        _ = Outbox.shared
        OfflineCache.prune()
        // Invoice PDFs and exports from earlier days.
        APIClient.pruneOldDownloads()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushManager.shared.didFailToRegister(error)
    }

    static let deviceApprovalCategory = "DEVICE_APPROVAL"

    /// A push about a login waiting for approval (`type` `device_approval`).
    nonisolated private static func isDeviceApproval(_ content: UNNotificationContent) -> Bool {
        content.userInfo["type"] as? String == "device_approval" || content.categoryIdentifier == "DEVICE_APPROVAL"
    }

    // MARK: - UNUserNotificationCenterDelegate

    // iOS may call these on a background thread, and (on a cold launch) before any screen exists.
    // So they are nonisolated, use the completion handler versions (no Swift async bridging),
    // copy plain values out of the payload right away, and hop to the main actor for any app state.

    /// Show the banner with sound even while the app is open, and refresh the deliveries list.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if Self.isDeviceApproval(notification.request.content) {
            Task { @MainActor in
                DeviceApprovalCenter.shared.check(fromNotification: true)
            }
        } else {
            let target = NotificationTarget(userInfo: notification.request.content.userInfo)
            Task { @MainActor in
                PushManager.shared.notificationArrived(deliveryID: target.deliveryID)
            }
        }
        completionHandler([.banner, .list, .sound])
    }

    /// A notification was tapped: open that delivery (or the deliveries list), or handle the work day
    /// reminder's buttons. Opening waits in the Deliveries list until login and the list are loaded.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let action = response.actionIdentifier

        if Self.isDeviceApproval(content) {
            // Also when the tap opened the app from closed: the sheet shows once the app is on screen.
            if action != UNNotificationDismissActionIdentifier {
                Task { @MainActor in
                    DeviceApprovalCenter.shared.check(fromNotification: true)
                }
            }
        } else if content.categoryIdentifier == LiveDayManager.reminderCategory {
            Task { @MainActor in
                LiveDayManager.shared.handleReminderAction(action)
            }
        } else if action != UNNotificationDismissActionIdentifier {
            let target = NotificationTarget(userInfo: content.userInfo)
            Task { @MainActor in
                PushManager.shared.notificationTapped(target)
            }
        }
        completionHandler()
    }
}
#endif
