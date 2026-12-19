import Foundation

/// The last thing that happened to an agent's cleanup request, shown in the Queue.
struct AgentCleanupNotice: Equatable {
    let isError: Bool
    let message: String
}

/// The person's side of an agent cleanup: see the request, review a fresh scan
/// of it, then clean or decline.
@MainActor
extension AppState {
    /// Call once at launch. `onNewRequest` runs for each request that arrives
    /// or is already waiting.
    func startMonitoringAgentCleanupRequests(onNewRequest: @escaping (AgentCleanupPlan) -> Void) {
        guard agentCleanupMonitor == nil else { return }
        onNewAgentCleanupRequest = onNewRequest
        do {
            try agentCleanupExecutor.store.closeInterruptedRuns()
        } catch {
            agentCleanupNotice = .init(isError: true, message: error.localizedDescription)
        }
        agentCleanupMonitor = AgentCleanupRequestMonitor(directory: agentCleanupExecutor.store.directory) { [weak self] in
            Task { @MainActor in self?.refreshAgentCleanupRequests() }
        }
        refreshAgentCleanupRequests()
    }

    func refreshAgentCleanupRequests() {
        // Reads nothing until launch has started monitoring, so tooling and
        // tests that only build an AppState never touch the real folder.
        guard onNewAgentCleanupRequest != nil else { return }
        let known = Set(agentCleanupRequests.map(\.id))
        let pending = agentCleanupExecutor.store.pendingRequests()
        if pending != agentCleanupRequests { agentCleanupRequests = pending }
        for plan in pending where !known.contains(plan.id) {
            agentCleanupNotice = nil
            onNewAgentCleanupRequest?(plan)
        }
    }

    /// Scans again for the plan's items. Returns nil when there is nothing to
    /// confirm, with `agentCleanupNotice` saying why.
    func prepareAgentCleanup(_ plan: AgentCleanupPlan) async -> AgentCleanupReview? {
        guard preparingAgentCleanupID == nil else { return nil }
        preparingAgentCleanupID = plan.id
        agentCleanupNotice = nil
        defer {
            preparingAgentCleanupID = nil
            refreshAgentCleanupRequests()
        }
        do {
            let review = try await agentCleanupExecutor.prepareReview(planID: plan.id)
            guard review.items.isEmpty else { return review }
            if let failure = review.scanFailures.first {
                agentCleanupNotice = .init(
                    isError: true,
                    message: "\(failure.moduleName) could not be scanned: \(failure.message). Try again, or decline the request."
                )
            } else {
                // Close it, so the agent learns that its plan is out of date.
                _ = try await agentCleanupExecutor.execute(review)
                agentCleanupNotice = .init(
                    isError: false,
                    message: "Nothing to clean. \(review.skippedReasons)"
                )
            }
        } catch {
            agentCleanupNotice = .init(isError: true, message: error.localizedDescription)
        }
        return nil
    }

    /// Cleans what the person just confirmed.
    func approveAgentCleanup(_ review: AgentCleanupReview) async -> CleanupResult? {
        agentCleanupNotice = nil
        defer { refreshAgentCleanupRequests() }
        do {
            let (plan, result) = try await agentCleanupExecutor.execute(review)
            if let result {
                lastCleanup = result
                recordCleanupPerformance(result)
            }
            if let receipt = plan.receipt {
                let removed = Set(receipt.entries.filter { $0.outcome == .removed }.map(\.path))
                dropFromAudit(removed)
                removeFromAuditCache(removed)
                agentCleanupNotice = .init(isError: plan.state == .failed, message: receipt.summary)
            }
            await refreshDiskUsage()
            return result
        } catch {
            agentCleanupNotice = .init(isError: true, message: error.localizedDescription)
            return nil
        }
    }

    func declineAgentCleanup(_ plan: AgentCleanupPlan) {
        agentCleanupNotice = nil
        do {
            try agentCleanupExecutor.store.decline(id: plan.id)
        } catch {
            agentCleanupNotice = .init(isError: true, message: error.localizedDescription)
        }
        refreshAgentCleanupRequests()
    }
}

extension AgentCleanupReview {
    /// Why items were left out: up to three different reasons, most common first.
    var skippedReasons: String {
        Dictionary(grouping: skipped.compactMap(\.message), by: { $0 })
            .sorted { ($1.value.count, $0.key) < ($0.value.count, $1.key) }
            .prefix(3).map(\.key).joined(separator: " ")
    }
}

extension AgentCleanupReceipt {
    /// One line for the person, for example "Removed 3 items (2 MB), skipped 1."
    var summary: String {
        let removed = count(.removed)
        var text = "Removed \(removed) \(removed == 1 ? "item" : "items") (\(removedBytes.formattedFileSize))"
        if count(.skipped) > 0 { text += ", skipped \(count(.skipped))" }
        if count(.failed) > 0 { text += ", failed \(count(.failed))" }
        text += "."
        let firstError = message ?? entries.first { $0.outcome == .failed }?.message
        if let firstError { text += " \(firstError)" }
        return text
    }
}

/// Calls back when the plan folder changes, so a request made over MCP shows up
/// in an app that is already open.
final class AgentCleanupRequestMonitor {
    private let source: any DispatchSourceFileSystemObject

    /// Returns nil when the folder can't be created or opened. Requests are then
    /// still picked up each time the app becomes active.
    init?(directory: URL, onChange: @escaping @Sendable () -> Void) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: .write,
            queue: .global(qos: .utility)
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }
}
