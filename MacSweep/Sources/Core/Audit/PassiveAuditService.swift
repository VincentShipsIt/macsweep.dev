import Foundation

/// Orchestrates MacSweep's passive disk audit and maintains the persisted
/// cleanup cache (`audit-cache.json`) shared by the GUI Queue, Agent console,
/// Menu Bar, CLI (`macsweep audit`), and local MCP server (`macsweep mcp`).
public struct PassiveAuditService: Sendable {
    public static let defaultModules: [String] = [
        "system-cache",
        "trash-bins",
        "browser-chrome",
        "browser-safari",
        "browser-firefox",
        "browser-brave",
        "browser-arc",
        "browser-edge",
        "service-workers",
        "dev-tools",
        "package-managers",
        "developer-cli-logs",
        "docker",
        "mail-attachments",
        "cloud-cleanup",
        "large-files",
        "duplicates",
    ]

    private static let readyModuleIDs: Set<String> = [
        "system-cache",
        "trash-bins",
        "browser-chrome",
        "browser-safari",
        "browser-firefox",
        "browser-brave",
        "browser-arc",
        "browser-edge",
        "service-workers",
        "developer-cli-logs",
        "package-managers",
    ]

    public let cacheStore: PassiveAuditCacheStore
    private let homeDirectory: URL
    var cleanupHistory = CleanupHistoryStore.shared

    public init(
        cacheStore: PassiveAuditCacheStore = .shared,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.cacheStore = cacheStore
        self.homeDirectory = homeDirectory
    }

    /// Returns the cached snapshot when fresh (unless `forceRefresh` is true, or an agent
    /// audit is requested and the cached one ran without an agent), otherwise runs a passive audit and persists the new snapshot.
    public func loadOrAudit(
        forceRefresh: Bool = false,
        includeAgent: Bool = false,
        maxAge: TimeInterval = 6 * 3600
    ) async -> PassiveAuditSnapshot {
        if !forceRefresh,
           let cached = cachedSnapshot(),
           Self.canServe(cached, includeAgent: includeAgent, maxAge: maxAge) {
            return cached
        }
        return await runAudit(includeAgent: includeAgent)
    }

    /// The persisted snapshot as the user's current rules allow it to be shown.
    func cachedSnapshot() -> PassiveAuditSnapshot? {
        cacheStore.load().map(applyingCurrentRules)
    }

    /// Drops findings the rule files now cover, and warns when those files cannot be read.
    /// Every snapshot goes through this before it is shown, because rules can change after an audit.
    func applyingCurrentRules(_ snapshot: PassiveAuditSnapshot) -> PassiveAuditSnapshot {
        let rules = UserProtectionRules.load(homeURL: homeDirectory)
        var warnings = snapshot.warnings.filter { !$0.hasPrefix(Self.unreadableRulesWarning) }
        if let reason = rules.loadFailureReason {
            warnings.append("\(Self.unreadableRulesWarning) \(reason)")
        }
        return snapshot.replacing(
            candidates: Self.excludingUserRuled(snapshot.candidates, rules: rules), warnings: warnings)
    }

    private static let unreadableRulesWarning = "Protection rules could not be read, so protected paths may be listed:"

    static func canServe(
        _ cached: PassiveAuditSnapshot, includeAgent: Bool, maxAge: TimeInterval
    ) -> Bool {
        !cached.isStale(maxAge: maxAge) && (!includeAgent || cached.agentProvider != nil)
    }

    /// Runs a full bounded passive disk audit and persists it atomically.
    public func runAudit(
        includeAgent: Bool = false,
        modules: [String]? = nil
    ) async -> PassiveAuditSnapshot {
        let startTime = Date()
        let selectedModules = modules ?? Self.defaultModules

        async let diskUsage = DiskUsage.current()
        async let scanResult = ScanEngine().scanWithDiagnostics(modules: selectedModules)
        async let fastCache = CacheAnalyzer().analyze(deep: false)
        async let doctorReport = EnvironmentDoctorService().scan()
        async let snapshotInventory = LocalSnapshotService().scan()

        let resolvedDisk = await diskUsage
        let resolvedScan = await scanResult
        let resolvedCache = await fastCache
        let resolvedDoctor = await doctorReport
        let resolvedSnapshots = await snapshotInventory

        var warnings: [String] = []
        warnings.append(contentsOf: resolvedScan.failures.map { "\($0.moduleName): \($0.conciseMessage)" })
        warnings.append(contentsOf: resolvedCache.errors)
        warnings.append(contentsOf: resolvedDoctor.issues)
        warnings.append(contentsOf: resolvedSnapshots.issues)

        var candidates: [AuditCandidate] = []
        var seenPaths = Set<String>()

        func appendIfUnique(_ candidate: AuditCandidate) {
            if let path = candidate.path {
                let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
                guard seenPaths.insert(normalized).inserted else { return }
            }
            candidates.append(candidate)
        }

        // 1. ScanEngine items -> Ready vs Needs Review
        for item in resolvedScan.items.sorted(by: { $0.size > $1.size }) {
            let isEligibleReady = Self.readyModuleIDs.contains(item.module)
                && item.cleanupReviewReason == nil
                && item.managedCleanupReceipt == nil
            let tier: AuditTier = isEligibleReady ? .readyToClean : .needsReview
            let detail = item.cleanupReviewReason
                ?? item.managedCleanupReceipt?.preview
                ?? "\(item.moduleName) (\(item.size.formattedFileSize))"
            appendIfUnique(AuditCandidate(
                id: item.id,
                path: item.path.path,
                title: item.displayName,
                detail: detail,
                category: Self.categoryName(for: item.module),
                sizeBytes: item.size,
                tier: tier,
                origin: .deterministic,
                moduleID: item.module,
                moduleName: item.moduleName,
                destinationFeature: Self.destinationFeature(for: item.module),
                regeneratesAutomatically: Self.readyModuleIDs.contains(item.module),
                isDirectory: item.type == .directory,
                lastModified: item.lastModified,
                protectedReason: item.cleanupReviewReason
            ))
        }

        // 2. Deterministic CacheAnalyzer fast-scan findings (Electron/AI/Package caches)
        for finding in resolvedCache.findings {
            let size = finding.sizeBytes ?? 0
            guard size > 1_048_576 else { continue }
            let url = URL(fileURLWithPath: finding.path.expandingTilde)
            appendIfUnique(AuditCandidate(
                path: url.path,
                title: url.lastPathComponent,
                detail: finding.reason ?? "\(finding.category.rawValue) cache — regenerates automatically.",
                category: finding.category.rawValue,
                sizeBytes: size,
                tier: finding.regeneratesAutomatically ? .readyToClean : .needsReview,
                origin: .deterministic,
                moduleID: AIAnalysisModule.moduleID,
                destinationFeature: Feature.aiAnalysis.rawValue,
                regeneratesAutomatically: finding.regeneratesAutomatically,
                isDirectory: true
            ))
        }

        // 3. Autonomous Disk Auditor (AI/ML weights + unknown heavy folders + optional local agent)
        let auditor = AutonomousDiskAuditor(homeDirectory: homeDirectory)
        let autonomous = await auditor.audit(knownPaths: seenPaths, includeAgent: includeAgent)
        warnings.append(contentsOf: autonomous.warnings)
        for candidate in autonomous.candidates {
            appendIfUnique(candidate)
        }

        // 4. Environment & Health findings (Doctor + Local Time Machine Snapshots)
        for finding in resolvedDoctor.findings.prefix(10) {
            candidates.append(AuditCandidate(
                path: finding.path?.path,
                title: "\(finding.category.rawValue) issue",
                detail: finding.evidence,
                category: "Environment Doctor",
                sizeBytes: 0,
                tier: .environment,
                origin: .deterministic,
                moduleID: "environment-doctor",
                destinationFeature: Feature.environmentDoctor.rawValue,
                regeneratesAutomatically: false,
                isDirectory: false
            ))
        }

        if !resolvedSnapshots.snapshots.isEmpty {
            let count = resolvedSnapshots.snapshots.count
            candidates.append(AuditCandidate(
                path: nil,
                title: "\(count) local Time Machine snapshot\(count == 1 ? "" : "s")",
                detail: "Review local APFS snapshots and backup-history tradeoffs before thinning.",
                category: "Local Snapshots",
                sizeBytes: 0,
                tier: .environment,
                origin: .deterministic,
                moduleID: "local-snapshots",
                destinationFeature: Feature.localSnapshots.rawValue,
                regeneratesAutomatically: false,
                isDirectory: false
            ))
        }

        // Loaded after the scans so a rule added while they ran still applies.
        let userRules = UserProtectionRules.load(homeURL: homeDirectory)
        let sortedCandidates = Self.excludingUserRuled(candidates, rules: userRules).sorted { lhs, rhs in
            if lhs.tier != rhs.tier {
                let order: [AuditTier] = [.readyToClean, .needsReview, .environment]
                return (order.firstIndex(of: lhs.tier) ?? 9) < (order.firstIndex(of: rhs.tier) ?? 9)
            }
            if lhs.sizeBytes != rhs.sizeBytes {
                return lhs.sizeBytes > rhs.sizeBytes
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }

        let duration = max(0, Date().timeIntervalSince(startTime))
        let readyTotal = sortedCandidates.filter { $0.tier == .readyToClean && $0.protectedReason == nil }.reduce(0) { $0 + $1.sizeBytes }
        let reviewTotal = sortedCandidates.filter { $0.tier == .needsReview }.reduce(0) { $0 + $1.sizeBytes }
        let summary = autonomous.agentSummary ?? Self.deterministicSummary(
            readyBytes: readyTotal,
            reviewBytes: reviewTotal,
            environmentCount: sortedCandidates.filter { $0.tier == .environment }.count
        )

        let snapshot = PassiveAuditSnapshot(
            generatedAt: Date(),
            machineName: Host.current().localizedName ?? "Mac",
            diskTotalBytes: resolvedDisk?.total,
            diskFreeBytes: resolvedDisk?.free,
            agentProvider: autonomous.agentProvider,
            agentSummary: summary,
            candidates: sortedCandidates,
            warnings: Array(NSOrderedSet(array: warnings)).compactMap { $0 as? String },
            durationSeconds: duration
        )

        return commit(snapshot, startedAt: startTime)
    }

    /// Persists a finished audit. A cancelled audit is incomplete, so it never replaces the saved one.
    /// Leaves out what was cleaned since `startedAt`: the app can clean files while a background audit runs.
    func commit(
        _ audited: PassiveAuditSnapshot, startedAt: Date? = nil, lastScanStore: LastScanStore = .shared
    ) -> PassiveAuditSnapshot {
        let cleaned = startedAt.map(cleanupHistory.completedPaths(since:)) ?? []
        let snapshot = applyingCurrentRules(audited.removing(paths: cleaned))
        guard !Task.isCancelled else {
            return snapshot.replacing(
                candidates: snapshot.candidates,
                warnings: snapshot.warnings + ["The audit was cancelled, so these results are incomplete."])
        }
        var warnings = snapshot.warnings
        do {
            try cacheStore.save(snapshot)
        } catch {
            Log.scanError("Failed to save passive audit cache: \(error.localizedDescription)")
            warnings.append("The audit could not be saved: \(error.localizedDescription)")
        }
        lastScanStore.lastScan = ScanSummary(
            date: snapshot.generatedAt,
            bytesFound: snapshot.totalReclaimableBytes,
            itemCount: snapshot.readyCandidates.count + snapshot.reviewCandidates.count
        )
        return snapshot.replacing(candidates: snapshot.candidates, warnings: warnings)
    }

    /// Adds a path to `~/.macsweepprotect` atomically and removes it from the
    /// cached audit queue so the user is never asked about it again.
    public func protectPathForever(_ path: String) throws -> PassiveAuditSnapshot? {
        let store = UserProtectionRuleStore(homeURL: homeDirectory)
        let resolvedPath = Self.expandingHome(path, home: homeDirectory)
        let pattern = Self.normalizedRulePattern(for: resolvedPath, home: homeDirectory)
        // A missing file loads as empty. An unreadable one must throw: rewriting it would drop its rules.
        try store.update(.protect) { document in
            let rules = UserProtectionRules(
                ignoreContents: "", protectContents: document.renderedContents, homeURL: homeDirectory)
            // The last matching rule wins, so a rule cancelled by a later exception is added again after it.
            if document.entries.contains(where: { !$0.isException && $0.pattern == pattern }),
               case .protected = rules.decision(for: resolvedPath) { return }
            try document.replaceEntries(document.entries + [.init(pattern: pattern)])
        }
        do {
            return try cacheStore.removePaths([resolvedPath])
        } catch {
            throw PassiveAuditCacheError.protectedPathStillCached(underlying: error.localizedDescription)
        }
    }

    /// Cleans a reviewed selection of `AuditCandidate`s through `ScanEngine`,
    /// preserving live `SafetyChecker`, `DeletionGuard`, and history accounting.
    func cleanCandidates(
        _ candidates: [AuditCandidate],
        dryRun: Bool = false,
        confirmedLargeDeletion: Bool = false
    ) async throws -> CleanupResult {
        let items = candidates.compactMap { $0.toCleanupItem() }
        guard !items.isEmpty else {
            return CleanupResult(itemsProcessed: 0, bytesFreed: 0, errors: [])
        }
        let result = try await ScanEngine().clean(
            items: items,
            dryRun: dryRun,
            confirmedLargeDeletion: confirmedLargeDeletion
        )
        if !dryRun {
            do {
                try cacheStore.removePaths(Self.cleanedPaths(items: items, result: result))
            } catch {
                // The files are already cleaned, so a cache failure must not read as a cleanup failure.
                Log.scanError("Failed to drop cleaned paths from audit cache: \(error.localizedDescription)")
            }
        }
        return result
    }

    /// Paths from `items` that `result` did not report a failure for.
    static func cleanedPaths(items: [CleanupItem], result: CleanupResult) -> Set<String> {
        Set(items.filter { result.errors.failure(affecting: $0) == nil }.map { $0.path.path })
    }

    /// Drops findings the user already protected or ignored.
    static func excludingUserRuled(
        _ candidates: [AuditCandidate], rules: UserProtectionRules
    ) -> [AuditCandidate] {
        candidates.filter { candidate in
            guard let path = candidate.path else { return true }
            switch rules.decision(for: path) {
            case .ignored, .protected: return false
            case .none, .loadFailed: return true
            }
        }
    }

    private static func expandingHome(_ path: String, home: URL) -> String {
        if path == "~" { return home.path }
        guard path.hasPrefix("~/") else { return path }
        return home.appending(path: String(path.dropFirst(2))).path
    }

    private static func normalizedRulePattern(for path: String, home: URL) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        if standardized.hasPrefix(homePath + "/") {
            return "~/" + standardized.dropFirst(homePath.count + 1)
        }
        return standardized
    }

    private static func deterministicSummary(readyBytes: Int64, reviewBytes: Int64, environmentCount: Int) -> String {
        if readyBytes == 0 && reviewBytes == 0 && environmentCount == 0 {
            return "Your Mac looks clean — no major caches, bloat, or environment warnings found."
        }
        var parts: [String] = []
        if readyBytes > 0 {
            parts.append("\(readyBytes.formattedFileSize) ready to clean safely")
        }
        if reviewBytes > 0 {
            parts.append("\(reviewBytes.formattedFileSize) queued for your review")
        }
        if environmentCount > 0 {
            parts.append("\(environmentCount) environment check\(environmentCount == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ") + "."
    }

    private static func categoryName(for moduleID: String) -> String {
        switch moduleID {
        case "system-cache": return "System Caches"
        case "trash-bins": return "Trash"
        case "browser-chrome", "browser-safari", "browser-firefox", "browser-brave", "browser-arc", "browser-edge", "service-workers":
            return "Browser & Web Caches"
        case "dev-tools", "package-managers", "developer-cli-logs":
            return "Developer Artifacts"
        case "docker": return "Docker & Containers"
        case "mail-attachments": return "Mail Attachments"
        case "cloud-cleanup": return "Cloud Local Copies"
        case "large-files": return "Large & Old Files"
        case "duplicates": return "Duplicate Files"
        case "similar-photos": return "Similar Photos"
        default: return moduleID.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    private static func destinationFeature(for moduleID: String) -> String? {
        switch moduleID {
        case "system-cache": return Feature.systemJunk.rawValue
        case "trash-bins": return Feature.trashBins.rawValue
        case "browser-chrome", "browser-safari", "browser-firefox", "browser-brave", "browser-arc", "browser-edge", "service-workers":
            return Feature.browserCleanup.rawValue
        case "dev-tools", "package-managers", "developer-cli-logs", "docker":
            return Feature.devTools.rawValue
        case "mail-attachments": return Feature.mailAttachments.rawValue
        case "cloud-cleanup": return Feature.cloudCleanup.rawValue
        case "large-files": return Feature.largeOldFiles.rawValue
        case "duplicates": return Feature.duplicateFiles.rawValue
        case "similar-photos": return Feature.similarPhotos.rawValue
        default: return nil
        }
    }
}
