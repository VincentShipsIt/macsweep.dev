import Foundation

extension AppState {
    /// Loads the persisted passive audit cache immediately and refreshes it in
    /// the background when empty or stale. Never wipes existing cached findings
    /// while a refresh is in flight.
    func ensureFreshPassiveAudit(
        maxAge: TimeInterval = 6 * 3600,
        includeAgent: Bool = false
    ) async {
        if auditSnapshot == nil {
            auditSnapshot = PassiveAuditCacheStore.shared.load()
        }
        if let snapshot = auditSnapshot, !snapshot.isStale(maxAge: maxAge) {
            return
        }
        await refreshPassiveAudit(includeAgent: includeAgent)
    }

    /// Runs a passive disk audit and updates the persisted cleanup cache.
    func refreshPassiveAudit(includeAgent: Bool = false) async {
        guard !isAuditing else { return }
        isAuditing = true
        auditStatusMessage = includeAgent
            ? "Agent is auditing disk bloat and caches…"
            : "Auditing caches, developer storage, and AI weights…"
        defer {
            isAuditing = false
            auditStatusMessage = nil
        }

        let service = PassiveAuditService()
        let snapshot = await service.runAudit(includeAgent: includeAgent)
        auditSnapshot = snapshot
        await refreshDiskUsage()
    }

    /// Cleans reviewed `AuditCandidate`s via `ScanEngine` (live `SafetyChecker`
    /// + `DeletionGuard` + Trash-first) and removes cleaned entries from cache.
    func cleanAuditCandidates(
        _ candidates: [AuditCandidate],
        confirmedLargeDeletion: Bool = true
    ) async -> CleanupResult? {
        lastDeletionError = nil
        do {
            let service = PassiveAuditService()
            let result = try await service.cleanCandidates(
                candidates,
                dryRun: false,
                confirmedLargeDeletion: confirmedLargeDeletion
            )
            lastCleanup = result
            recordCleanupPerformance(result)
            auditSnapshot = PassiveAuditCacheStore.shared.load() ?? auditSnapshot
            await refreshDiskUsage()
            if let summary = result.failureSummaryMessage {
                lastDeletionError = summary
            }
            return result
        } catch {
            lastDeletionError = error.localizedDescription
            return nil
        }
    }

    /// Appends `candidate.path` to `~/.macsweepprotect` and immediately removes
    /// it from the cached Queue so it won't be suggested again.
    func protectAuditCandidate(_ candidate: AuditCandidate) {
        guard let path = candidate.path else { return }
        do {
            let updated = try PassiveAuditService().protectPathForever(path)
            if let updated {
                auditSnapshot = updated
            } else if let current = auditSnapshot {
                auditSnapshot = current.removing(paths: [path])
            }
        } catch {
            lastDeletionError = "Couldn't save protection rule: \(error.localizedDescription)"
        }
    }

    /// Executes an assistant scan plan inline and returns `AuditCandidate`s so
    /// the Agent view can render actionable cleanup cards right in the thread.
    func executeAssistantPlanInline(_ plan: AssistantScanPlan) async -> [AuditCandidate] {
        var candidates: [AuditCandidate] = []
        var seen = Set<String>()

        func appendItem(_ item: CleanupItem) {
            let key = item.path.standardizedFileURL.path
            guard seen.insert(key).inserted else { return }
            let isReady = item.cleanupReviewReason == nil
                && ["system-cache", "trash-bins", "service-workers", "browser-chrome",
                    "browser-safari", "browser-firefox", "browser-brave", "browser-arc",
                    "browser-edge", "package-managers", "developer-cli-logs"].contains(item.module)
            candidates.append(AuditCandidate(
                id: item.id,
                path: item.path.path,
                title: item.displayName,
                detail: item.cleanupReviewReason ?? "\(item.moduleName) (\(item.size.formattedFileSize))",
                category: item.moduleName,
                sizeBytes: item.size,
                tier: isReady ? .readyToClean : .needsReview,
                origin: .agentDiscovery,
                moduleID: item.module,
                regeneratesAutomatically: isReady,
                isDirectory: item.type == .directory,
                lastModified: item.lastModified,
                protectedReason: item.cleanupReviewReason
            ))
        }

        if !plan.modules.isEmpty {
            let result = await scanEngine.scanWithDiagnostics(modules: plan.modules)
            for item in result.items.sorted(by: { $0.size > $1.size }).prefix(25) {
                appendItem(item)
            }
        }

        if !plan.customTargets.isEmpty {
            if let items = try? await scanEngine.scanAssistantTargets(plan.customTargets) {
                for item in items.sorted(by: { $0.size > $1.size }).prefix(25) {
                    appendItem(item)
                }
            }
        }

        return candidates.sorted { $0.sizeBytes > $1.sizeBytes }
    }
}
