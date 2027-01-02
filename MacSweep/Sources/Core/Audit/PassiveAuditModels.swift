import Foundation

/// Priority tier for an item surfaced by MacSweep's passive disk auditor.
public enum AuditTier: String, Codable, Sendable, CaseIterable, Hashable {
    /// Verified safe, regenerable caches, trash, or eligible generated artifacts.
    case readyToClean = "ready-to-clean"
    /// High-impact items that need human judgement (AI/ML weights, stale repos,
    /// large files, VMs, duplicates, leftovers, or agent-discovered folders).
    case needsReview = "needs-review"
    /// Non-deletion health & hygiene signals (Environment Doctor, snapshots, updates).
    case environment = "environment"

    public var title: String {
        switch self {
        case .readyToClean: return "Ready to Clean"
        case .needsReview: return "Needs Your Call"
        case .environment: return "Environment & Health"
        }
    }

    public var subtitle: String {
        switch self {
        case .readyToClean:
            return "Safe regenerable caches and verified generated artifacts. Re-checked live before any file changes."
        case .needsReview:
            return "Large folders, local AI models, stale repos, or agent findings that need your confirmation."
        case .environment:
            return "Broken links, orphan launch items, snapshots, and outdated developer tools."
        }
    }
}

/// How an audit candidate was discovered.
public enum AuditOrigin: String, Codable, Sendable, Hashable {
    case deterministic
    case agentDiscovery = "agent-discovery"

    public var badgeTitle: String {
        switch self {
        case .deterministic: return "Verified Scan"
        case .agentDiscovery: return "Agent Audit"
        }
    }
}

/// A single actionable or reviewable finding stored in the passive audit cache.
public struct AuditCandidate: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let path: String?
    public let title: String
    public let detail: String
    public let category: String
    public let sizeBytes: Int64
    public let tier: AuditTier
    public let origin: AuditOrigin
    public let moduleID: String
    /// Scanner-provided module name. Cleanup modules can branch on it (cloud "Local Copy"
    /// items are evicted, not deleted), so it must survive the round trip through the cache.
    public let moduleName: String?
    public let destinationFeature: String?
    public let regeneratesAutomatically: Bool
    public let isDirectory: Bool
    public let lastModified: Date?
    public let protectedReason: String?

    public init(
        id: UUID = UUID(),
        path: String?,
        title: String,
        detail: String,
        category: String,
        sizeBytes: Int64,
        tier: AuditTier,
        origin: AuditOrigin,
        moduleID: String,
        moduleName: String? = nil,
        destinationFeature: String? = nil,
        regeneratesAutomatically: Bool = false,
        isDirectory: Bool = true,
        lastModified: Date? = nil,
        protectedReason: String? = nil
    ) {
        self.id = id
        self.path = path
        self.title = title
        self.detail = detail
        self.category = category
        self.sizeBytes = sizeBytes
        self.tier = tier
        self.origin = origin
        self.moduleID = moduleID
        self.moduleName = moduleName
        self.destinationFeature = destinationFeature
        self.regeneratesAutomatically = regeneratesAutomatically
        self.isDirectory = isDirectory
        self.lastModified = lastModified
        self.protectedReason = protectedReason
    }

    public var formattedSize: String {
        sizeBytes > 0 ? sizeBytes.formattedFileSize : "—"
    }

    /// Whether this candidate can be directly cleaned via `ScanEngine` from the Queue.
    public var isDirectlyCleanable: Bool {
        guard protectedReason == nil, path != nil, tier != .environment else { return false }
        return Self.directlyCleanableModules.contains(moduleID)
    }

    private static let directlyCleanableModules: Set<String> = [
        "system-cache",
        "trash-bins",
        "browser-chrome",
        "browser-safari",
        "browser-firefox",
        "browser-brave",
        "browser-arc",
        "browser-edge",
        "service-workers",
        "mail-attachments",
        "cloud-cleanup",
        "large-files",
        "duplicates",
        "similar-photos",
        "ai-analysis",
        "assistant-watchlist",
    ]
}

extension AuditCandidate {
    /// "Ready" promises that the Queue can clean this now, so it has to pass the checks cleanup runs.
    /// Anything else moves to review with the reason.
    func verifyingReadiness(with checker: SafetyChecker) -> AuditCandidate {
        guard tier == .readyToClean else { return self }
        guard let item = toCleanupItem() else {
            return needingReview(detail: protectedReason ?? "\(detail) Clean it from its own screen.")
        }
        if PackageManagerModule.overlapsCache(item.path) {
            return needingReview(
                detail: "Clean this from Package Managers, which first checks that no install is using it.",
                feature: .devTools)
        }
        let validation = checker.validateForCleanup(item)
        return validation.isSafe ? self : needingReview(detail: validation.reason ?? "MacSweep keeps this item.")
    }

    private func needingReview(detail: String, feature: Feature? = nil) -> AuditCandidate {
        AuditCandidate(
            id: id, path: path, title: title, detail: detail, category: category, sizeBytes: sizeBytes,
            tier: .needsReview, origin: origin, moduleID: moduleID, moduleName: moduleName,
            destinationFeature: feature?.rawValue ?? destinationFeature,
            regeneratesAutomatically: regeneratesAutomatically, isDirectory: isDirectory,
            lastModified: lastModified, protectedReason: detail)
    }

    /// Converts a cleanable candidate into a `CleanupItem` routed through `ScanEngine`.
    /// Agent-discovered or watchlist-targeted items route through `assistant-watchlist`
    /// so they move to Trash and pass live `SafetyChecker` + `DeletionGuard` checks.
    func toCleanupItem() -> CleanupItem? {
        guard isDirectlyCleanable, let path else { return nil }
        let targetModule: String
        switch moduleID {
        case "ai-analysis":
            targetModule = AIAnalysisModule.moduleID
        case "agent-discovery", "ai-ml-storage":
            targetModule = AssistantWatchlistModule.moduleID
        default:
            targetModule = moduleID
        }
        return CleanupItem(
            id: id,
            path: URL(fileURLWithPath: path),
            size: sizeBytes,
            type: isDirectory ? .directory : .file,
            module: targetModule,
            moduleName: moduleName ?? title,
            lastModified: lastModified,
            cleanupReviewReason: protectedReason
        )
    }
}

/// Findings of one kind, shown as a single row when there are many of them.
struct AuditCandidateGroup: Identifiable {
    static let minimumCount = 6

    let title: String
    let candidates: [AuditCandidate]

    var id: String { title }
    var bytes: Int64 { candidates.reduce(0) { $0 + $1.sizeBytes } }
    var isCollapsed: Bool { candidates.count >= Self.minimumCount }

    /// Biggest group first. Small groups are split, so each of their findings keeps its own row.
    static func groups(of candidates: [AuditCandidate]) -> [AuditCandidateGroup] {
        Dictionary(grouping: candidates) { $0.moduleName ?? $0.category }
            .flatMap { title, members -> [AuditCandidateGroup] in
                let group = AuditCandidateGroup(title: title, candidates: members)
                return group.isCollapsed
                    ? [group]
                    : members.map { AuditCandidateGroup(title: $0.id.uuidString, candidates: [$0]) }
            }
            .sorted { $0.bytes == $1.bytes ? $0.title < $1.title : $0.bytes > $1.bytes }
    }
}

/// Persisted snapshot of MacSweep's latest passive disk audit.
/// Loaded immediately on app open and served by `macsweep audit` / `macsweep mcp`.
public struct PassiveAuditSnapshot: Codable, Sendable, Equatable {
    /// 2: candidates carry `moduleName`. Version 1 caches are discarded because without it a
    /// cloud "Local Copy" item could be deleted instead of evicted.
    /// 3: temporary files and findings that cleanup refuses are no longer ready. Older caches
    /// still list them as ready, so they are discarded.
    public static let currentSchemaVersion = 3

    public let schemaVersion: Int
    public let generatedAt: Date
    public let machineName: String
    public let diskTotalBytes: Int64?
    public let diskFreeBytes: Int64?
    public let agentProvider: String?
    public let agentSummary: String?
    public let candidates: [AuditCandidate]
    public let warnings: [String]
    public let durationSeconds: Double

    public init(
        schemaVersion: Int = PassiveAuditSnapshot.currentSchemaVersion,
        generatedAt: Date = Date(),
        machineName: String = Host.current().localizedName ?? "Mac",
        diskTotalBytes: Int64? = nil,
        diskFreeBytes: Int64? = nil,
        agentProvider: String? = nil,
        agentSummary: String? = nil,
        candidates: [AuditCandidate] = [],
        warnings: [String] = [],
        durationSeconds: Double = 0
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.machineName = machineName
        self.diskTotalBytes = diskTotalBytes
        self.diskFreeBytes = diskFreeBytes
        self.agentProvider = agentProvider
        self.agentSummary = agentSummary
        self.candidates = candidates
        self.warnings = warnings
        self.durationSeconds = durationSeconds
    }

    public var readyCandidates: [AuditCandidate] {
        candidates.filter { $0.tier == .readyToClean && $0.protectedReason == nil }
    }

    public var reviewCandidates: [AuditCandidate] {
        candidates.filter { $0.tier == .needsReview || ($0.tier == .readyToClean && $0.protectedReason != nil) }
    }

    public var environmentCandidates: [AuditCandidate] {
        candidates.filter { $0.tier == .environment }
    }

    public var readyBytes: Int64 {
        readyCandidates.reduce(0) { $0 + $1.sizeBytes }
    }

    public var reviewBytes: Int64 {
        reviewCandidates.reduce(0) { $0 + $1.sizeBytes }
    }

    public var totalReclaimableBytes: Int64 {
        readyBytes + reviewBytes
    }

    public var isPartial: Bool {
        !warnings.isEmpty
    }

    public func isStale(maxAge: TimeInterval = 6 * 3600, now: Date = Date()) -> Bool {
        now.timeIntervalSince(generatedAt) > maxAge
    }

    /// Returns a copy without the candidates at or below any of `paths` (used after
    /// cleanup or "Protect Forever" so the cached queue reflects changes immediately).
    public func removing(paths: Set<String>) -> PassiveAuditSnapshot {
        guard !paths.isEmpty else { return self }
        let normalized = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let remaining = candidates.filter { candidate in
            guard let path = candidate.path else { return true }
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            return !normalized.contains { standardized == $0 || standardized.hasPrefix($0 + "/") }
        }
        return replacing(candidates: remaining, warnings: warnings)
    }

    /// MacSweep's own summary holds totals, so it is written again for the new
    /// candidates. An agent's summary describes its own audit and stays as is.
    func replacing(candidates: [AuditCandidate], warnings: [String]) -> PassiveAuditSnapshot {
        return PassiveAuditSnapshot(
            schemaVersion: schemaVersion,
            generatedAt: generatedAt,
            machineName: machineName,
            diskTotalBytes: diskTotalBytes,
            diskFreeBytes: diskFreeBytes,
            agentProvider: agentProvider,
            agentSummary: agentProvider == nil ? Self.deterministicSummary(for: candidates) : agentSummary,
            candidates: candidates,
            warnings: warnings,
            durationSeconds: durationSeconds
        )
    }

    static func deterministicSummary(for candidates: [AuditCandidate]) -> String {
        let totals = PassiveAuditSnapshot(machineName: "", candidates: candidates)
        let environmentCount = totals.environmentCandidates.count
        var parts: [String] = []
        if totals.readyBytes > 0 {
            parts.append("\(totals.readyBytes.formattedFileSize) ready to clean safely")
        }
        if totals.reviewBytes > 0 {
            parts.append("\(totals.reviewBytes.formattedFileSize) queued for your review")
        }
        if environmentCount > 0 {
            parts.append("\(environmentCount) environment check\(environmentCount == 1 ? "" : "s")")
        }
        guard !parts.isEmpty else {
            return "Your Mac looks clean — no major caches, bloat, or environment warnings found."
        }
        return parts.joined(separator: " · ") + "."
    }
}
