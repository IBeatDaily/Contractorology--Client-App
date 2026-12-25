#if !ADMIN
// Customer build only. The admin build uses `AppDelegate` (work day GPS, device approvals, reminders).

import UIKit
import UserNotifications

/// Receives the APNs device token and handles pickup and delivery notifications in the customer app.
final class CustomerAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Set early so a tap that launched the app is delivered to us.
        UNUserNotificationCenter.current().delegate = self
        // Invoice PDFs from earlier days.
        APIClient.pruneOldDownloads()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushManager.shared.didFailToRegister(error)
    }

    // MARK: - UNUserNotificationCenterDelegate

    // iOS may call these on a background thread, and (on a cold launch) before any screen exists.
    // So they are nonisolated, use the completion handler versions, copy plain values out of the
    // payload right away, and hop to the main actor for any app state.

    /// Show the banner with sound even while the app is open.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let target = NotificationTarget(userInfo: notification.request.content.userInfo)
        Task { @MainActor in
            PushManager.shared.notificationArrived(deliveryID: target.deliveryID)
        }
        completionHandler([.banner, .list, .sound])
    }

    /// A notification was tapped: `CustomerTabView` opens its delivery once the customer is logged in.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier != UNNotificationDismissActionIdentifier {
            let target = NotificationTarget(userInfo: response.notification.request.content.userInfo)
            Task { @MainActor in
                PushManager.shared.notificationTapped(target)
            }
        }
        completionHandler()
    }
}
#endif
