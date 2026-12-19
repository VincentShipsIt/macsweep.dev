import Foundation
import UserNotifications

protocol ScanNotificationCenter: AnyObject {
    var delegate: UNUserNotificationCenterDelegate? { get set }
    func requestAuthorization(options: UNAuthorizationOptions, completion: @escaping (Bool, Error?) -> Void)
    func add(_ request: UNNotificationRequest, completion: ((Error?) -> Void)?)
}

extension ScanNotificationCenter {
    func add(_ request: UNNotificationRequest) { add(request, completion: nil) }
}

final class SystemScanNotificationCenter: ScanNotificationCenter {
    private let center: UNUserNotificationCenter
    init(center: UNUserNotificationCenter = .current()) { self.center = center }
    var delegate: UNUserNotificationCenterDelegate? {
        get { center.delegate }
        set { center.delegate = newValue }
    }
    func requestAuthorization(options: UNAuthorizationOptions, completion: @escaping (Bool, Error?) -> Void) {
        center.requestAuthorization(options: options, completionHandler: completion)
    }
    func add(_ request: UNNotificationRequest, completion: ((Error?) -> Void)?) {
        center.add(request, withCompletionHandler: completion)
    }
}

@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager(center: SystemScanNotificationCenter())
    var openApplication: () -> Void
    private let center: any ScanNotificationCenter
    private let now: () -> Date

    init(
        center: any ScanNotificationCenter, now: @escaping () -> Date = { Date() },
        openApplication: @escaping () -> Void = {}
    ) {
        self.center = center
        self.now = now
        self.openApplication = openApplication
        super.init()
        center.delegate = self
    }

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func sendScanComplete(bytesFound: Int64) {
        let content = UNMutableNotificationContent()
        content.title = ScanNotificationContent.title
        content.body = ScanNotificationContent.formattedBody(for: bytesFound)
        content.sound = .default
        content.categoryIdentifier = ScanNotificationContent.categoryIdentifier
        let request = UNNotificationRequest(
            identifier: "weekly-scan-\(now().timeIntervalSince1970)",
            content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false))
        center.add(request)
    }

    /// Returns once the system has taken the notification, so a background process can exit safely.
    /// False when notifications are turned off.
    func sendBackgroundAuditReady(bytes: Int64) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = "MacSweep Background Audit"
        content.body = "\(bytes.formattedFileSize) is ready to clean. Nothing is removed until you review it in the Queue."
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "background-audit-\(now().timeIntervalSince1970)", content: content, trigger: nil)
        return await withCheckedContinuation { continuation in
            center.add(request) { error in continuation.resume(returning: error == nil) }
        }
    }

    /// Leaves out the agent's own words, so a notification never carries text
    /// MacSweep didn't write.
    func sendAgentCleanupRequest(_ plan: AgentCleanupPlan) {
        let content = UNMutableNotificationContent()
        content.title = "An agent wants to clean up"
        content.body = "\(plan.items.count) \(plan.items.count == 1 ? "item" : "items"), "
            + "\(plan.totalBytes.formattedFileSize). Nothing is removed until you review it in the Queue."
        content.sound = .default
        center.add(UNNotificationRequest(
            identifier: "agent-cleanup-\(plan.id.uuidString)", content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        handleOpen(completionHandler: completionHandler)
    }

    nonisolated func handleOpen(completionHandler: @escaping () -> Void) {
        Task { @MainActor in self.openApplication() }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) { completionHandler(Self.foregroundPresentation) }

    nonisolated static var foregroundPresentation: UNNotificationPresentationOptions { [.banner, .sound] }
}
