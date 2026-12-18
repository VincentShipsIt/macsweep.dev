import AppKit
import Foundation
import ServiceManagement

/// The audit launchd runs on a schedule, whether or not MacSweep is open. It only reads, and it
/// refreshes the same saved audit the app, the CLI and MCP show.
struct BackgroundAudit {
    static let launchArgument = "--background-audit"
    static let plistName = "dev.macsweep.app.background-audit.plist"
    static let includeAgentKey = "backgroundAuditIncludesAgent"
    static let lastAgentAttemptKey = "backgroundAuditLastAgentAttempt"
    static let lastNotificationKey = "backgroundAuditLastNotification"
    /// The agent pass uses the person's own Claude or Codex plan, so it runs at most daily.
    static let agentInterval: TimeInterval = 23 * 3600
    /// launchd starts a run every 6 hours. A little less here keeps a late start from skipping one.
    static let refreshInterval: TimeInterval = 5 * 3600
    static let minimumNotificationBytes: Int64 = 100_000_000
    private static let timeLimit: TimeInterval = 3600

    /// On or off is whatever macOS says, because the person can also change it in System Settings.
    static var service: SMAppService { .agent(plistName: plistName) }

    enum Outcome: Equatable {
        case needsFullDiskAccess
        case stillFresh
        case audited(includedAgent: Bool, notified: Bool)
    }

    var defaults: UserDefaults = .standard
    var now: () -> Date = { Date() }
    /// Without it the scan would make macOS ask for folder access with nobody there to answer.
    var hasFullDiskAccess: () -> Bool = { FullDiskAccess.hasAccess }
    var cachedSnapshot: () -> PassiveAuditSnapshot? = { PassiveAuditService().cachedSnapshot() }
    var runAudit: (_ includeAgent: Bool) async -> PassiveAuditSnapshot = {
        await PassiveAuditService().runAudit(includeAgent: $0)
    }
    var isAppOpen: () -> Bool = {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains { $0.processIdentifier != getpid() }
    }
    var notificationInterval: () -> TimeInterval = { SchedulerConfig().intervalSeconds }
    var notify: (Int64) async -> Bool = { await NotificationManager.shared.sendBackgroundAuditReady(bytes: $0) }

    func run() async -> Outcome {
        guard hasFullDiskAccess() else { return .needsFullDiskAccess }

        let wantsAgent = defaults.bool(forKey: Self.includeAgentKey)
        let agentDue = wantsAgent && hasPassed(Self.agentInterval, since: Self.lastAgentAttemptKey)
        if !agentDue, let cached = cachedSnapshot() {
            // A plain audit would replace what the last agent pass found.
            let keepsAgentFindings = wantsAgent && cached.agentProvider != nil
            let maxAge = keepsAgentFindings ? Self.agentInterval : Self.refreshInterval
            let age = now().timeIntervalSince(cached.generatedAt)
            if age >= 0, age < maxAge { return .stillFresh }
        }

        // Saved before the run, so an agent that hangs or fails isn't started again every 6 hours.
        if agentDue { defaults.set(now(), forKey: Self.lastAgentAttemptKey) }
        let snapshot = await runAudit(agentDue)
        return .audited(includedAgent: agentDue, notified: await notifyIfUseful(snapshot))
    }

    private func notifyIfUseful(_ snapshot: PassiveAuditSnapshot) async -> Bool {
        guard snapshot.readyBytes > Self.minimumNotificationBytes, !isAppOpen(),
              hasPassed(notificationInterval(), since: Self.lastNotificationKey),
              await notify(snapshot.readyBytes) else { return false }
        defaults.set(now(), forKey: Self.lastNotificationKey)
        return true
    }

    /// A date in the future means the clock was changed, so it counts as passed.
    private func hasPassed(_ interval: TimeInterval, since key: String) -> Bool {
        guard let date = defaults.object(forKey: key) as? Date else { return true }
        let elapsed = now().timeIntervalSince(date)
        return elapsed < 0 || elapsed >= interval
    }

    static func runAndExit() -> Never {
        Task.detached(priority: .background) {
            let outcome = await BackgroundAudit().run()
            print("MacSweep background audit: \(outcome)")
            exit(0)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit) {
            Log.scanError("The background audit took over an hour and was stopped.")
            exit(1)
        }
        dispatchMain()
    }
}
