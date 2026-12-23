import Foundation

/// A plan matched against a scan made just now, ready for the person to confirm.
struct AgentCleanupReview: Sendable {
    let plan: AgentCleanupPlan
    let items: [CleanupItem]
    let skipped: [AgentCleanupReceipt.Entry]
    let scanFailures: [ModuleScanFailure]
}

/// Turns an agent's request into a cleanup of freshly scanned items. Only app
/// UI calls this; no agent-facing surface does.
struct AgentCleanupExecutor: Sendable {
    var store = AgentCleanupPlanStore.shared
    var engine = ScanEngine()

    /// Scans the plan's modules again and keeps only items that are still what
    /// the dry run saw.
    func prepareReview(planID: UUID, now: Date = Date()) async throws -> AgentCleanupReview {
        guard let plan = store.plan(id: planID) else { throw AgentCleanupPlanError.notFound }
        let state = plan.state(at: now)
        guard state == .requested else { throw AgentCleanupPlanError.notApprovable(state) }

        let scan = await engine.scanWithDiagnostics(modules: Array(Set(plan.items.map(\.module))).sorted())
        let freshItems = Dictionary(
            scan.items.map { (AgentCleanupPlan.Item.key(module: $0.module, path: $0.planPath), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let failures = Dictionary(
            scan.failures.map { ($0.moduleID, $0.message) },
            uniquingKeysWith: { first, _ in first }
        )

        var items: [CleanupItem] = []
        var skipped: [AgentCleanupReceipt.Entry] = []
        for planned in plan.items {
            if let fresh = freshItems[planned.key] {
                if let reason = planned.changeReason(comparedTo: fresh) {
                    skipped.append(.init(planned, outcome: .skipped, message: reason))
                } else {
                    items.append(fresh)
                }
            } else if let failure = failures[planned.module] {
                skipped.append(.init(planned, outcome: .skipped, message: "\(planned.moduleName) could not be scanned: \(failure)"))
            } else {
                skipped.append(.init(
                    planned,
                    outcome: .skipped,
                    message: planned.identityChangeReason() ?? "MacSweep no longer suggests cleaning it."
                ))
            }
        }
        let preflight = await engine.preflight(items: items)
        if let reason = preflight.blockedReason { throw AgentCleanupPlanError.blocked(reason) }
        let planned = Dictionary(plan.items.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        skipped += preflight.busy.compactMap { item in
            planned[AgentCleanupPlan.Item.key(module: item.module, path: item.planPath)]
                .map { .init($0, outcome: .skipped, message: ScanEngine.busyItemReason) }
        }
        return AgentCleanupReview(plan: plan, items: preflight.ready, skipped: skipped, scanFailures: scan.failures)
    }

    /// Runs the reviewed cleanup once and records what happened to each item.
    /// Throws only when nothing was cleaned because the plan was no longer open,
    /// or when the receipt could not be saved.
    func execute(_ review: AgentCleanupReview) async throws -> (plan: AgentCleanupPlan, result: CleanupResult?) {
        let run = try store.holdRun(id: review.plan.id)
        defer { store.releaseRun(id: review.plan.id, run) }
        try store.begin(id: review.plan.id)

        let planned = Dictionary(review.plan.items.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var entries = review.skipped
        var ready: [(planned: AgentCleanupPlan.Item, fresh: CleanupItem)] = []
        for fresh in review.items {
            guard let item = planned[AgentCleanupPlan.Item.key(module: fresh.module, path: fresh.planPath)] else { continue }
            if let reason = item.identityChangeReason() {
                entries.append(.init(item, outcome: .skipped, message: reason))
            } else {
                ready.append((item, fresh))
            }
        }

        // The review can stay open for a while. Leave out whatever became busy
        // since; `clean` still measures the rest and refuses them all if unsure.
        let busy = Set(await engine.preflight(items: ready.map(\.fresh)).busy.map(\.id))
        entries += ready.filter { busy.contains($0.fresh.id) }
            .map { .init($0.planned, outcome: .skipped, message: ScanEngine.busyItemReason) }
        ready.removeAll { busy.contains($0.fresh.id) }

        guard !ready.isEmpty else {
            let plan = try store.finish(
                id: review.plan.id,
                state: .completed,
                receipt: AgentCleanupReceipt(entries: entries, message: "Nothing was removed.")
            )
            return (plan, nil)
        }

        do {
            let check = Self.approvalCheck(for: ready.map(\.planned))
            let result = try await CleanupFileRemover.$approvalCheck.withValue(check) {
                try await engine.cleanKeepingPartialResult(
                    items: ready.map(\.fresh),
                    dryRun: false,
                    confirmedLargeDeletion: true
                )
            }
            entries += ready.map { Self.entry(for: $0.planned, $0.fresh, in: result) }
            let plan = try store.finish(
                id: review.plan.id,
                state: entries.contains { $0.outcome == .failed } ? .failed : .completed,
                receipt: AgentCleanupReceipt(entries: entries)
            )
            return (plan, result)
        } catch let error as AgentCleanupPlanError {
            throw error
        } catch {
            // Modules that finished reported on their items. For the rest, look
            // at the disk to see what the module that stopped got to.
            let partial = error as? ScanEngine.PartialCleanupFailure
            let message = (partial?.underlyingError ?? error).localizedDescription
            let finalized = Set(partial?.finalizedItems.map(\.id) ?? [])
            for (item, fresh) in ready {
                if let partial, finalized.contains(fresh.id) {
                    entries.append(Self.entry(for: item, fresh, in: partial.partialResult))
                } else if Self.wasCleaned(fresh) {
                    entries.append(.init(item, outcome: .removed, action: item.disposition))
                } else {
                    entries.append(.init(item, outcome: .failed, message: message))
                }
            }
            let plan = try store.finish(
                id: review.plan.id,
                state: .failed,
                receipt: AgentCleanupReceipt(entries: entries, message: message)
            )
            return (plan, nil)
        }
    }

    /// Refuses to remove an approved item, or anything inside one, once it is no
    /// longer the file the person approved.
    private static func approvalCheck(for items: [AgentCleanupPlan.Item]) -> @Sendable (URL) throws -> Void {
        let approved = Dictionary(items.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        return { url in
            var path = url.path
            while path.count > 1 {
                if let item = approved[path] {
                    if let reason = item.identityChangeReason() { throw ApprovedItemChanged(reason: reason) }
                    return
                }
                path = (path as NSString).deletingLastPathComponent
            }
        }
    }

    private static func entry(
        for item: AgentCleanupPlan.Item, _ fresh: CleanupItem, in result: CleanupResult
    ) -> AgentCleanupReceipt.Entry {
        guard let error = result.errors.failure(affecting: fresh) else {
            let action = result.historyActions[fresh.id] ?? CleanupHistoryAction.action(for: fresh)
            return .init(item, outcome: .removed, action: action.rawValue)
        }
        if let changed = error.underlyingError as? ApprovedItemChanged {
            return .init(item, outcome: .skipped, message: changed.reason)
        }
        return .init(item, outcome: .failed, message: error.message)
    }

    private static func wasCleaned(_ item: CleanupItem) -> Bool {
        switch CleanupHistoryAction.action(for: item) {
        case .moveToTrash, .deletePermanently:
            return AgentCleanupPlan.Fingerprint.capture(path: item.path.path) == nil
        case .removeLocalDownload:
            return item.path.isDatalessFile
        case .runToolCleanup:
            return false
        }
    }
}

private extension AgentCleanupReceipt.Entry {
    init(
        _ item: AgentCleanupPlan.Item,
        outcome: AgentCleanupReceipt.Outcome,
        action: String? = nil,
        message: String? = nil
    ) {
        self.init(
            module: item.module,
            path: item.path,
            size: item.size,
            outcome: outcome,
            action: action,
            message: message
        )
    }
}

// MARK: - Plan creation

public extension MacSweepHeadlessService {
    /// Runs the normal dry run and saves it as a plan an agent can ask to clean.
    /// Returns an unsaved plan when there is nothing to clean.
    func createAgentCleanupPlan(
        request: HeadlessSelectionRequest,
        store: AgentCleanupPlanStore = .shared
    ) async throws -> AgentCleanupPlan {
        let prepared = try await prepareCleanup(request: request)
        let refusals = Dictionary(
            prepared.cleanupPreview.errors.map { ($0.path, $0.message) },
            uniquingKeysWith: { first, _ in first }
        )
        let allowed = prepared.selectedItems.filter { refusals[$0.path.path] == nil }
        let preflight = await cleanupPreflight(items: allowed.withoutOverlappingTargets())
        let items = preflight.ready.sorted { $0.size > $1.size }
        let busyIDs = Set(preflight.busy.map(\.id.uuidString))
        let plannedIDs = Set(items.map(\.id.uuidString))
        let allowedIDs = Set(allowed.map(\.id.uuidString))

        let retained = prepared.scan.findings.compactMap { finding -> AgentCleanupPlan.RetainedItem? in
            guard !plannedIDs.contains(finding.id) else { return nil }
            let reason: String
            if busyIDs.contains(finding.id) {
                reason = ScanEngine.busyItemReason
            } else if allowedIDs.contains(finding.id) {
                reason = "Already covered by another item in this plan."
            } else {
                reason = refusals[finding.path] ?? finding.reviewReason ?? "Not part of the Smart Care recommendation."
            }
            return .init(module: finding.module, path: finding.path, size: finding.size, reason: reason)
        }

        let plan = AgentCleanupPlan(
            modules: prepared.scan.executedModules,
            items: items.map(AgentCleanupPlan.Item.init),
            retained: retained,
            moduleErrors: prepared.scan.summary.errors,
            blockedReason: preflight.blockedReason
        )
        if !plan.items.isEmpty { try store.save(plan) }
        return plan
    }
}
