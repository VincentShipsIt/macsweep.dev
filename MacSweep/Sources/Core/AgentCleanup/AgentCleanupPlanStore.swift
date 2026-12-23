import Darwin
import Foundation

public enum AgentCleanupPlanError: LocalizedError, Equatable {
    case invalidID
    case notFound
    case notRequestable(AgentCleanupPlan.State)
    case notApprovable(AgentCleanupPlan.State)
    case tooManyRequests(limit: Int)
    case blocked(String)
    case storage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidID:
            return "'plan_id' must be the planId returned by macsweep_dry_run."
        case .notFound:
            return "No cleanup plan has that ID. Run macsweep_dry_run to create one."
        case .notRequestable(let state):
            return "This plan is \(state.rawValue) and can't be requested. Run macsweep_dry_run to create a new one."
        case .notApprovable(let state):
            return "This request is \(state.rawValue) and can't be cleaned. Ask the agent for a new dry run."
        case .tooManyRequests(let limit):
            return "\(limit) cleanup requests are already waiting in MacSweep. Wait until the person at the Mac reviews one."
        case .blocked(let reason):
            return "MacSweep won't clean this plan: \(reason). Run macsweep_dry_run with fewer modules."
        case .storage(let detail):
            return "The cleanup plan could not be saved: \(detail)"
        }
    }
}

/// One JSON file per plan, shared by `macsweep mcp` and the app.
///
/// Every transition runs under an exclusive file lock and checks the current
/// state first, which is what makes a plan single-use across processes.
public struct AgentCleanupPlanStore: Sendable {
    public static let shared = AgentCleanupPlanStore()
    public static let maximumPendingRequests = 3
    private static let retention: TimeInterval = 30 * 24 * 60 * 60

    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? PassiveAuditCacheStore.shared.fileURL
            .deletingLastPathComponent()
            .appending(path: "agent-cleanup", directoryHint: .isDirectory)
    }

    // MARK: - Reading

    public func plan(id: UUID) -> AgentCleanupPlan? {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let plan = try decoder.decode(AgentCleanupPlan.self, from: Data(contentsOf: url))
            guard plan.schemaVersion == AgentCleanupPlan.currentSchemaVersion, plan.id == id else { return nil }
            return plan
        } catch {
            Log.scanError("Failed to read agent cleanup plan \(id.uuidString): \(error.localizedDescription)")
            return nil
        }
    }

    /// Requests waiting for the person at the Mac, oldest first.
    public func pendingRequests(now: Date = Date()) -> [AgentCleanupPlan] {
        plans().filter { $0.state(at: now) == .requested }
            .sorted { ($0.requestedAt ?? $0.createdAt) < ($1.requestedAt ?? $1.createdAt) }
    }

    // MARK: - Agent side

    func save(_ plan: AgentCleanupPlan, now: Date = Date()) throws {
        try withLock {
            for stale in plans() where now.timeIntervalSince(stale.createdAt) > Self.retention {
                try? FileManager.default.removeItem(at: fileURL(for: stale.id))
            }
            try write(plan)
        }
    }

    /// Puts a plan in front of the person at the Mac. Asking again for a plan
    /// that is already waiting changes nothing and returns `isNew == false`.
    public func request(
        id: UUID,
        reason: String?,
        now: Date = Date()
    ) throws -> (plan: AgentCleanupPlan, isNew: Bool) {
        try withLock {
            guard var plan = plan(id: id) else { throw AgentCleanupPlanError.notFound }
            switch plan.state(at: now) {
            case .requested:
                return (plan, false)
            case .planned:
                if let reason = plan.blockedReason { throw AgentCleanupPlanError.blocked(reason) }
                guard pendingRequests(now: now).count < Self.maximumPendingRequests else {
                    throw AgentCleanupPlanError.tooManyRequests(limit: Self.maximumPendingRequests)
                }
                plan.state = .requested
                plan.requestedAt = now
                plan.reason = Self.sanitized(reason)
                try write(plan)
                return (plan, true)
            case let state:
                throw AgentCleanupPlanError.notRequestable(state)
            }
        }
    }

    // MARK: - App side

    func decline(id: UUID, now: Date = Date()) throws {
        try withLock {
            var plan = try approvable(id: id, now: now)
            plan.state = .declined
            plan.finishedAt = now
            try write(plan)
        }
    }

    /// Claims the plan for its only run.
    func begin(id: UUID, now: Date = Date()) throws {
        try withLock {
            var plan = try approvable(id: id, now: now)
            plan.state = .running
            try write(plan)
        }
    }

    @discardableResult
    func finish(
        id: UUID,
        state: AgentCleanupPlan.State,
        receipt: AgentCleanupReceipt,
        now: Date = Date()
    ) throws -> AgentCleanupPlan {
        try withLock {
            guard var plan = plan(id: id) else { throw AgentCleanupPlanError.notFound }
            guard plan.state == .running else { throw AgentCleanupPlanError.notApprovable(plan.state) }
            plan.state = state
            plan.finishedAt = now
            plan.receipt = receipt
            try write(plan)
            return plan
        }
    }

    /// Held for as long as a cleanup runs. The system drops it if the process
    /// dies, which is how a cut-off run is told from one in another process.
    func holdRun(id: UUID) throws -> FileHandle {
        let descriptor = open(runLockURL(for: id).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AgentCleanupPlanError.storage(String(cString: strerror(errno))) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw AgentCleanupPlanError.notApprovable(.running)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func releaseRun(id: UUID, _ handle: FileHandle) {
        try? FileManager.default.removeItem(at: runLockURL(for: id))
        try? handle.close()
    }

    private func isRunning(_ id: UUID) -> Bool {
        let descriptor = open(runLockURL(for: id).path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    private func runLockURL(for id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).run", directoryHint: .notDirectory)
    }

    /// A plan marked running that no process is working on was cut off by a quit
    /// or crash. It must not run again, so it is closed as failed.
    func closeInterruptedRuns(now: Date = Date()) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try withLock {
            for var plan in plans() where plan.state == .running && !isRunning(plan.id) {
                plan.state = .failed
                plan.finishedAt = now
                plan.receipt = AgentCleanupReceipt(
                    entries: [],
                    message: "MacSweep closed before the cleanup finished, so some items may already be gone. "
                        + "Cleanup History lists what was removed."
                )
                try write(plan)
            }
        }
    }

    // MARK: - Files

    private func approvable(id: UUID, now: Date) throws -> AgentCleanupPlan {
        guard let plan = plan(id: id) else { throw AgentCleanupPlanError.notFound }
        let state = plan.state(at: now)
        guard state == .requested else { throw AgentCleanupPlanError.notApprovable(state) }
        return plan
    }

    private func plans() -> [AgentCleanupPlan] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) else { return nil }
            return plan(id: id)
        }
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).json", directoryHint: .notDirectory)
    }

    private func write(_ plan: AgentCleanupPlan) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try encoder.encode(plan).write(to: fileURL(for: plan.id), options: .atomic)
        } catch {
            throw AgentCleanupPlanError.storage(error.localizedDescription)
        }
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw AgentCleanupPlanError.storage(error.localizedDescription)
        }
        let descriptor = open(directory.appending(path: ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw AgentCleanupPlanError.storage(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw AgentCleanupPlanError.storage(String(cString: strerror(errno)))
            }
        }
        return try body()
    }

    /// Keeps agent text to one short line, so it can't imitate MacSweep's own UI.
    private static func sanitized(_ reason: String?) -> String? {
        guard let reason else { return nil }
        let invisible = CharacterSet.controlCharacters.union(.newlines).union(.illegalCharacters)
        let line = String(String.UnicodeScalarView(reason.unicodeScalars.map {
            invisible.contains($0) ? " " : $0
        }))
        .split(separator: " ", omittingEmptySubsequences: true)
        .joined(separator: " ")
        return line.isEmpty ? nil : String(line.prefix(AgentCleanupPlan.maximumReasonLength))
    }
}
