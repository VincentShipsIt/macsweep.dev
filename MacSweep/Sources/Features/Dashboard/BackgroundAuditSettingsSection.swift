import ServiceManagement
import SwiftUI

/// Settings for the audit launchd runs while MacSweep is closed.
struct BackgroundAuditSettingsSection: View {
    @State private var status = BackgroundAudit.service.status
    @State private var hasFullDiskAccess = FullDiskAccess.hasAccess
    @State private var errorMessage: String?
    @AppStorage(BackgroundAudit.includeAgentKey) private var includesAgent = false

    var body: some View {
        Section {
            Toggle("Audit while MacSweep is closed", isOn: isOn)

            if status == .requiresApproval {
                LabeledContent("Allow MacSweep in Login Items to finish turning this on.") {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if isOn.wrappedValue, !hasFullDiskAccess {
                LabeledContent("Audits are skipped until MacSweep has Full Disk Access.") {
                    Button("Open Full Disk Access") { FullDiskAccess.openSystemPreferences() }
                }
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }

            Toggle("Include a daily agent pass", isOn: $includesAgent)
                .disabled(!isOn.wrappedValue)
        } footer: {
            Text(
                "Checks about every 6 hours and never removes anything. The agent pass asks your installed "
                    + "Claude or Codex command line tool to sort the results. It sends folder paths and sizes, "
                    + "never file contents, and uses your own plan."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private var isOn: Binding<Bool> {
        Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { enabled in
                errorMessage = nil
                do {
                    if enabled {
                        try BackgroundAudit.service.register()
                    } else {
                        try BackgroundAudit.service.unregister()
                    }
                } catch {
                    // Registering also throws when macOS only wants approval, which the status shows.
                    if BackgroundAudit.service.status != .requiresApproval {
                        errorMessage = "Couldn't change background audits: \(error.localizedDescription)"
                    }
                }
                refresh()
            })
    }

    private func refresh() {
        status = BackgroundAudit.service.status
        hasFullDiskAccess = FullDiskAccess.hasAccess
    }
}
