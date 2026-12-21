import SwiftUI
import AppKit

/// Application delegate: owns activation-policy (dock-icon) behaviour and window
/// lifecycle observation. Kept in its own file (separate from the `@main` entry
/// point in `MacSweepApp.swift`) so it can be compiled into tooling — e.g. the
/// headless snapshot renderer — that supplies its own `@main`.
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("dev.macsweep.main-window")
    /// Opens the SwiftUI main window. Set by `MacSweepApp`, so AppKit callers
    /// don't depend on the menu bar icon, which people can hide.
    static var openMainWindowScene: (() -> Void)?
    private static let sharedAppState = AppState()

    private var windowObserver: Any?

    var appState: AppState { Self.sharedAppState }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationManager.shared.openApplication = { AppDelegate.openMainWindowIfNeeded() }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)

        appState.startMonitoringAgentCleanupRequests { [weak self] plan in
            // Don't pull someone off a page they are using; the sidebar badge
            // and the notification still show the request.
            if !NSApplication.shared.isActive { self?.appState.selectedFeature = .auditQueue }
            NotificationManager.shared.sendAgentCleanupRequest(plan)
        }

        // Observe window visibility changes
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                self?.handleWindowClose(notification)
            }
        }

        openMissingMainWindowAtLaunch()
    }

    /// After a crash or force quit, macOS can report saved windows to restore.
    /// The main window opts out of restoration, so SwiftUI sometimes opens
    /// nothing at all. Ask for the window until it exists; asking for a window
    /// that is already open only focuses it.
    private func openMissingMainWindowAtLaunch() {
        Task { @MainActor in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !NSApplication.shared.windows.contains(where: Self.isMainWindow) else { return }
                Self.openMainWindowScene?()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        appState.refreshFullDiskAccess()
        appState.refreshAgentCleanupRequests()
        appState.loadNewerCachedAudit()
    }

    /// SwiftUI quits the app with its main window by default. MacSweep stays in
    /// the menu bar instead, unless its icon is hidden: then nothing would show
    /// that it is still running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !MenuBarPreferences.isIconVisible()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = windowObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func handleWindowClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow else { return }

        // Check if this is the main app window (not menu bar panel/settings).
        guard Self.isMainWindow(closedWindow) else { return }

        // After a brief delay, check if any main windows remain. Use a MainActor
        // Task (not a bare DispatchQueue closure) so the AppKit reads and the
        // @MainActor hideDockIcon() call stay inside the actor's isolation domain.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            let hasMainWindow = NSApplication.shared.windows.contains { window in
                Self.isMainWindow(window) && window.isVisible
            }

            if !hasMainWindow {
                // Hide dock icon when no main windows are open
                AppDelegate.hideDockIcon()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Dock re-open should recover minimized or hidden windows instead of
        // leaving the app active with no visible surface.
        _ = AppDelegate.focusMainWindow()
        return true
    }

    // MARK: - Dock Icon Management

    static func showDockIcon() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.unhide(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    static func hideDockIcon() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    @discardableResult
    static func focusMainWindow() -> Bool {
        showDockIcon()

        guard let window = NSApplication.shared.windows.first(where: { window in
            isMainWindow(window)
        }) else {
            return false
        }

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApplication.shared.activate(ignoringOtherApps: true)
        return true
    }

    /// Focus the existing main window or ask the SwiftUI scene to create it.
    static func openMainWindowIfNeeded() {
        guard !focusMainWindow() else { return }

        openMainWindowScene?()

        guard !focusMainWindow() else { return }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            guard !focusMainWindow() else { return }

            // SwiftUI may still be creating and tagging the window under load.
            try? await Task.sleep(for: .milliseconds(170))
            _ = focusMainWindow()
        }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {
        window.level == .normal &&
        window.styleMask.contains(.titled) &&
        window.identifier == mainWindowIdentifier
    }
}
