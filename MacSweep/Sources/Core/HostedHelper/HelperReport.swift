import CryptoKit
import Foundation

/// What a paired Mac sends to the hosted adviser. No type here has a field for a
/// path, file name or error text, so those can't be sent by mistake.
struct HelperScanReport: Codable, Equatable {
    struct Finding: Codable, Equatable {
        let id: String
        let module: String
        let kind: String
        /// Nil when the size is unknown.
        let bytes: Int64?
        let action: String
        let needsReview: Bool

        private enum CodingKeys: CodingKey { case id, module, kind, bytes, action, needsReview }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(module, forKey: .module)
            try container.encode(kind, forKey: .kind)
            try container.encode(bytes, forKey: .bytes) // null, not left out
            try container.encode(action, forKey: .action)
            try container.encode(needsReview, forKey: .needsReview)
        }
    }

    struct Disk: Codable, Equatable {
        let totalBytes: Int64
        let freeBytes: Int64
    }

    static let maximumFindings = 500

    var kind = "scan"
    let modulesScanned: [String]
    let modulesFailed: [String]
    let fullDiskAccess: Bool
    let totalFindings: Int
    let totalBytes: Int64
    let retained: Int
    let findings: [Finding]
    let disk: Disk

    init(plan: AgentCleanupPlan, disk: Disk, fullDiskAccess: Bool) {
        let failed = Set(plan.moduleErrors.map(\.path))
        modulesScanned = plan.modules.filter { !failed.contains($0) }
        modulesFailed = plan.modules.filter(failed.contains)
        self.fullDiskAccess = fullDiskAccess
        totalFindings = plan.items.count
        totalBytes = plan.totalBytes
        retained = plan.retained.count
        findings = plan.items.prefix(Self.maximumFindings).map { item in
            let isTool = item.type == CleanupItem.ItemType.action.rawValue
            return Finding(
                id: plan.findingID(for: item),
                module: item.module,
                kind: isTool ? "tool" : item.type == CleanupItem.ItemType.directory.rawValue ? "directory" : "file",
                bytes: isTool && item.size == 0 ? nil : max(0, item.size),
                action: Self.action(item.disposition),
                needsReview: item.reviewReason != nil
            )
        }
        self.disk = disk
    }

    /// For a request that names modules this Mac doesn't have.
    init(unknownModules: [String], disk: Disk, fullDiskAccess: Bool) {
        modulesScanned = []
        modulesFailed = unknownModules
        self.fullDiskAccess = fullDiskAccess
        totalFindings = 0
        totalBytes = 0
        retained = 0
        findings = []
        self.disk = disk
    }

    private static func action(_ disposition: String) -> String {
        switch CleanupHistoryAction(rawValue: disposition) {
        case .moveToTrash: return "trash"
        case .removeLocalDownload: return "removeDownload"
        case .runToolCleanup: return "tool"
        case .deletePermanently, nil: return "delete"
        }
    }
}

struct HelperCleanupReceipt: Codable, Equatable {
    enum Outcome: String, Codable { case completed, failed, declined, stale, refused, interrupted }

    var kind = "cleanup"
    let outcome: Outcome
    var removed = 0
    var skipped = 0
    var failed = 0
    var removedBytes: Int64 = 0

    init(_ outcome: Outcome) { self.outcome = outcome }

    /// Nil while the plan can still change.
    init?(plan: AgentCleanupPlan) {
        switch plan.state() {
        case .planned, .requested, .running: return nil
        case .declined: outcome = .declined
        case .expired: outcome = .stale
        case .completed: outcome = .completed
        // A failed plan with no entries is one that was cut off.
        case .failed: outcome = plan.receipt?.entries.isEmpty == false ? .failed : .interrupted
        }
        guard let receipt = plan.receipt else { return }
        removed = receipt.count(.removed)
        skipped = receipt.count(.skipped)
        failed = receipt.count(.failed)
        removedBytes = receipt.removedBytes
    }
}

extension AgentCleanupPlan {
    /// An opaque ID. It is salted with the plan's random ID, which never leaves
    /// this Mac, so nobody can test a guessed path against it.
    func findingID(for item: Item) -> String {
        let digest = SHA256.hash(data: Data("\(id.uuidString)\u{0}\(item.key)".utf8))
        return "f_" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// A plan for exactly the named findings, or nil if any of them isn't in this
    /// one. It keeps the original age, so choosing items never extends a scan.
    func selecting(findingIDs: [String]) -> AgentCleanupPlan? {
        let wanted = Set(findingIDs)
        let chosen = items.prefix(HelperScanReport.maximumFindings).filter { wanted.contains(findingID(for: $0)) }
        guard !wanted.isEmpty, chosen.count == wanted.count else { return nil }
        return AgentCleanupPlan(
            createdAt: createdAt,
            modules: Array(Set(chosen.map(\.module))).sorted(),
            items: Array(chosen)
        )
    }
}
