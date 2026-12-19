import Darwin
import Foundation

/// A cleanup an agent may ask for but can never run.
///
/// `macsweep mcp` writes plans and moves them to `.requested`. Only the app,
/// after the person at the Mac confirms, scans again and cleans. The plan is
/// therefore a request, not a capability: editing the file on disk cannot make
/// MacSweep remove anything its own modules do not find again at review time.
public struct AgentCleanupPlan: Codable, Equatable, Identifiable, Sendable {
    public static let currentSchemaVersion = 1
    public static let lifetime: TimeInterval = 24 * 60 * 60
    public static let maximumReasonLength = 280

    public enum State: String, Codable, Sendable {
        case planned
        case requested
        case running
        case completed
        case failed
        case declined
        case expired

        public var isFinished: Bool {
            switch self {
            case .planned, .requested, .running: return false
            case .completed, .failed, .declined, .expired: return true
            }
        }
    }

    /// Enough of `lstat` to notice that a path now holds something else.
    public struct Fingerprint: Codable, Equatable, Sendable {
        public let device: Int64
        public let inode: UInt64
        public let byteSize: Int64
        public let modifiedNanoseconds: Int64

        static func capture(path: String) -> Fingerprint? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Fingerprint(
                device: Int64(info.st_dev),
                inode: UInt64(info.st_ino),
                byteSize: Int64(info.st_size),
                modifiedNanoseconds: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000
                    + Int64(info.st_mtimespec.tv_nsec)
            )
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        public let module: String
        public let moduleName: String
        /// A filesystem path, or a `macsweep-action://` URL for tool cleanups.
        public let path: String
        public let type: String
        public let size: Int64
        public let reviewReason: String?
        /// What cleaning does to the item, e.g. `moveToTrash`.
        public let disposition: String
        public let fingerprint: Fingerprint?
    }

    public struct RetainedItem: Codable, Equatable, Sendable {
        public let module: String
        public let path: String
        public let size: Int64
        public let reason: String
    }

    public let schemaVersion: Int
    public let id: UUID
    public let createdAt: Date
    public let expiresAt: Date
    public let modules: [String]
    public let items: [Item]
    public let retained: [RetainedItem]
    /// Modules that failed to scan. `path` carries the module ID.
    public let moduleErrors: [HeadlessCleanupError]
    /// Why MacSweep would refuse to clean this plan, e.g. it is over the size limit.
    public let blockedReason: String?
    public internal(set) var state: State
    /// Free text from the agent. Untrusted: always shown as the agent's claim.
    public internal(set) var reason: String?
    public internal(set) var requestedAt: Date?
    public internal(set) var finishedAt: Date?
    public internal(set) var receipt: AgentCleanupReceipt?

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        modules: [String],
        items: [Item],
        retained: [RetainedItem] = [],
        moduleErrors: [HeadlessCleanupError] = [],
        blockedReason: String? = nil
    ) {
        // Dates are stored as whole seconds, so round here to keep a saved plan
        // equal to the one in memory.
        let createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.createdAt = createdAt
        self.expiresAt = createdAt.addingTimeInterval(Self.lifetime)
        self.modules = modules
        self.items = items
        self.retained = retained
        self.moduleErrors = moduleErrors
        self.blockedReason = blockedReason
        self.state = .planned
    }

    public var totalBytes: Int64 {
        items.reduce(0) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(max(0, item.size))
            return overflow ? .max : sum
        }
    }

    /// Expiry is derived, so a plan nobody touches still stops being usable.
    public func state(at date: Date = Date()) -> State {
        switch state {
        case .planned, .requested: return date >= expiresAt ? .expired : state
        case .running, .completed, .failed, .declined, .expired: return state
        }
    }
}

/// What happened to every item in a plan.
public struct AgentCleanupReceipt: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case removed
        case skipped
        case failed
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let module: String
        public let path: String
        public let size: Int64
        public let outcome: Outcome
        /// How a removed item was cleaned, e.g. `moveToTrash`.
        public let action: String?
        public let message: String?
    }

    public let entries: [Entry]
    public let message: String?

    init(entries: [Entry], message: String? = nil) {
        self.entries = entries
        self.message = message
    }

    public func count(_ outcome: Outcome) -> Int {
        entries.lazy.filter { $0.outcome == outcome }.count
    }

    /// Scanned size of the removed items. Items in the Trash still use disk space.
    public var removedBytes: Int64 {
        entries.reduce(0) { total, entry in
            guard entry.outcome == .removed else { return total }
            let (sum, overflow) = total.addingReportingOverflow(max(0, entry.size))
            return overflow ? .max : sum
        }
    }
}

extension AgentCleanupPlan.Item {
    /// Growth a folder may show between the dry run and the review.
    private static let growthAllowance: Int64 = 16 * 1_048_576

    var key: String { Self.key(module: module, path: path) }

    static func key(module: String, path: String) -> String { module + "\u{0}" + path }

    init(_ item: CleanupItem) {
        self.init(
            module: item.module,
            moduleName: item.moduleName,
            path: item.planPath,
            type: item.type.rawValue,
            size: item.size,
            reviewReason: item.cleanupReviewReason,
            disposition: CleanupHistoryAction.action(for: item).rawValue,
            fingerprint: item.type == .action ? nil : .capture(path: item.path.path)
        )
    }

    /// Why `fresh` is no longer what the agent planned, or nil when it still is.
    func changeReason(comparedTo fresh: CleanupItem) -> String? {
        guard fresh.type.rawValue == type else { return "It is now a different kind of item." }
        guard CleanupHistoryAction.action(for: fresh).rawValue == disposition else {
            return "It would now be cleaned in a different way."
        }
        if reviewReason == nil, let newReason = fresh.cleanupReviewReason {
            return "It now needs a closer look: \(newReason)"
        }
        if fresh.type == .directory || fresh.type == .action {
            let allowance = max(size / 10, Self.growthAllowance)
            let (limit, overflow) = size.addingReportingOverflow(allowance)
            if !overflow, fresh.size > limit { return "It has grown since the dry run." }
        }
        return identityChangeReason()
    }

    /// The cheap half of the check, repeated right before removal.
    func identityChangeReason() -> String? {
        guard type != CleanupItem.ItemType.action.rawValue else { return nil }
        guard let current = AgentCleanupPlan.Fingerprint.capture(path: path) else {
            return "It no longer exists."
        }
        guard let fingerprint else { return "The dry run could not identify it." }
        guard current.device == fingerprint.device, current.inode == fingerprint.inode else {
            return "It was replaced since the dry run."
        }
        // A folder's own size and date change with routine cache writes.
        if type != CleanupItem.ItemType.directory.rawValue, current != fingerprint {
            return "It was modified since the dry run."
        }
        return nil
    }
}

extension CleanupItem {
    /// `path` for files, and the full action URL for tool cleanups, whose
    /// `URL.path` alone drops the tool name.
    var planPath: String {
        type == .action ? path.absoluteString : path.path
    }
}
