import SwiftUI

extension AppState {
    var hasAgentCleanupActivity: Bool {
        !agentCleanupRequests.isEmpty || agentCleanupNotice != nil
    }
}

/// Cleanups an agent asked for over MCP. Nothing runs until the person reviews
/// and confirms one here.
struct AgentCleanupRequestsSection: View {
    @EnvironmentObject private var appState: AppState
    let onReview: (AgentCleanupPlan) -> Void

    var body: some View {
        Section {
            if let notice = appState.agentCleanupNotice {
                HStack {
                    StatusMessageRow(
                        icon: notice.isError ? "exclamationmark.triangle" : "checkmark.circle.fill",
                        tint: notice.isError ? .red : .green,
                        title: notice.isError ? "Agent Cleanup Problem" : "Agent Cleanup Finished",
                        detail: notice.message
                    )
                    Spacer()
                    Button("Dismiss") { appState.agentCleanupNotice = nil }
                        .buttonStyle(.borderless)
                }
            }
            ForEach(appState.agentCleanupRequests) { plan in
                row(for: plan)
            }
        } header: {
            Text("Requested by an Agent")
        }
    }

    private func row(for plan: AgentCleanupPlan) -> some View {
        let isPreparing = appState.preparingAgentCleanupID == plan.id
        let modules = Array(Set(plan.items.map(\.moduleName))).sorted().joined(separator: ", ")
        // To the second, so identical requests can be told apart.
        let requested = "Requested \((plan.requestedAt ?? plan.createdAt).formatted(date: .abbreviated, time: .standard))"
        return HStack(spacing: 12) {
            DashboardRowIcon(systemName: "bubble.left.and.text.bubble.right", tint: MacSweepTheme.accent)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(plan.items.count) \(plan.items.count == 1 ? "item" : "items") · \(plan.totalBytes.formattedFileSize)")
                    .font(.headline)
                Text(modules)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(requested)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let reason = plan.reason {
                    Text(verbatim: "The agent says: “\(reason)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            Spacer()

            if isPreparing {
                ProgressView().controlSize(.small)
                Text("Scanning again…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("Decline") { appState.declineAgentCleanup(plan) }
                    .accessibilityHint(requested)
                Button("Review…") { onReview(plan) }
                    .accessibilityHint(requested)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 4)
        .disabled(appState.preparingAgentCleanupID != nil)
    }
}
