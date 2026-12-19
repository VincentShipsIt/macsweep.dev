import Foundation

/// Outcome of running an assistant plan inline: what was found and what could not be scanned.
struct AssistantInlineInspection: Sendable {
    var candidates: [AuditCandidate] = []
    var failures: [ModuleScanFailure] = []

    var failureSummary: String? {
        guard !failures.isEmpty else { return nil }
        let details = failures.map { "\($0.moduleName): \($0.conciseMessage)" }.joined(separator: "\n")
        return "Some checks did not finish, so these results are incomplete:\n\(details)"
    }
}

extension AppState {
    /// Loads the persisted passive audit cache immediately and refreshes it in
    /// the background when empty or stale. Never wipes existing cached findings
    /// while a refresh is in flight.
    func ensureFreshPassiveAudit(
        maxAge: TimeInterval = 6 * 3600,
        includeAgent: Bool = false
    ) async {
        auditSnapshot = auditSnapshot.map(passiveAuditService.applyingCurrentRules)
            ?? passiveAuditService.cachedSnapshot()
        if let snapshot = auditSnapshot {
            // A plain refresh would replace what the last scheduled agent pass found.
            let limit = snapshot.agentProvider == nil ? maxAge : max(maxAge, BackgroundAudit.agentInterval)
            if !snapshot.isStale(maxAge: limit) { return }
        }
        await refreshPassiveAudit(includeAgent: includeAgent)
    }

    /// Picks up an audit that a background run or the CLI finished since this one was shown.
    func loadNewerCachedAudit() {
        guard !isAuditing, let cached = passiveAuditService.cachedSnapshot() else { return }
        if let shown = auditSnapshot, shown.generatedAt >= cached.generatedAt { return }
        // The user may have removed some of these while that audit ran.
        let missing = cached.candidates.compactMap(\.path).filter { !FileManager.default.fileExists(atPath: $0) }
        auditSnapshot = cached.removing(paths: Set(missing))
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

        let snapshot = await passiveAuditService.runAudit(includeAgent: includeAgent)
        guard !Task.isCancelled else {
            pathsRemovedDuringAudit = []
            return
        }
        publishAudit(snapshot)
        await refreshDiskUsage()
    }

    /// Publishes a finished audit without the paths the user cleaned or protected while it ran.
    func publishAudit(_ snapshot: PassiveAuditSnapshot) {
        let removed = pathsRemovedDuringAudit
        pathsRemovedDuringAudit = []
        auditSnapshot = passiveAuditService.applyingCurrentRules(snapshot.removing(paths: removed))
        removeFromAuditCache(removed)
    }

    /// Keeps removed items from coming back when the saved audit is next loaded.
    func removeFromAuditCache(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        do {
            try passiveAuditService.cacheStore.removePaths(paths)
        } catch {
            Log.scanError("Failed to update audit cache: \(error.localizedDescription)")
        }
    }

    func dropFromAudit(_ paths: Set<String>) {
        if isAuditing { pathsRemovedDuringAudit.formUnion(paths) }
        // Memory first: after a failed cache write the file still lists paths already removed here.
        auditSnapshot = (auditSnapshot ?? passiveAuditService.cachedSnapshot())?.removing(paths: paths)
    }

    /// Cleans reviewed `AuditCandidate`s via `ScanEngine` (live `SafetyChecker`
    /// + `DeletionGuard`) and removes cleaned entries from cache.
    func cleanAuditCandidates(
        _ candidates: [AuditCandidate],
        confirmedLargeDeletion: Bool = true
    ) async -> CleanupResult? {
        lastDeletionError = nil
        do {
            let result = try await passiveAuditService.cleanCandidates(
                candidates,
                dryRun: false,
                confirmedLargeDeletion: confirmedLargeDeletion
            )
            lastCleanup = result
            recordCleanupPerformance(result)
            dropFromAudit(PassiveAuditService.cleanedPaths(
                items: candidates.compactMap { $0.toCleanupItem() }, result: result))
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
    /// it from the cached Queue so it won't be suggested again. Returns whether the rule was saved.
    @discardableResult
    func protectAuditCandidate(_ candidate: AuditCandidate) -> Bool {
        guard let path = candidate.path else { return false }
        lastDeletionError = nil
        do {
            _ = try passiveAuditService.protectPathForever(path)
        } catch let error as PassiveAuditCacheError {
            lastDeletionError = error.localizedDescription
        } catch {
            lastDeletionError = "Couldn't save protection rule: \(error.localizedDescription)"
            return false
        }
        dropFromAudit([path])
        return true
    }

    /// Executes an assistant scan plan inline and returns `AuditCandidate`s so
    /// the Agent view can render actionable cleanup cards right in the thread,
    /// together with any module or target that could not be scanned.
    func executeAssistantPlanInline(_ plan: AssistantScanPlan) async -> AssistantInlineInspection {
        var candidates: [AuditCandidate] = []
        var failures: [ModuleScanFailure] = []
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
                moduleName: item.moduleName,
                regeneratesAutomatically: isReady,
                isDirectory: item.type == .directory,
                lastModified: item.lastModified,
                protectedReason: item.cleanupReviewReason
            ))
        }

        if !plan.modules.isEmpty {
            let result = await scanEngine.scanWithDiagnostics(modules: plan.modules)
            failures.append(contentsOf: result.failures)
            for item in result.items.sorted(by: { $0.size > $1.size }).prefix(25) {
                appendItem(item)
            }
        }

        if !plan.customTargets.isEmpty {
            let (items, targetFailures) = await assistantResults(plan.customTargets)
            failures.append(contentsOf: targetFailures)
            for item in items.sorted(by: { $0.size > $1.size }).prefix(25) {
                appendItem(item)
            }
        }

        return AssistantInlineInspection(
            candidates: candidates.sorted { $0.sizeBytes > $1.sizeBytes }, failures: failures)
    }
}
