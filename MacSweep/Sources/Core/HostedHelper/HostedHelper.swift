import Foundation

/// One real item, as the person sees it on their own Mac before approving.
public struct HelperReviewItem: Sendable, Equatable {
    public let path: String
    public let bytes: Int64
    public let action: String
    public let reviewReason: String?
}

public struct HelperReview: Sendable {
    public let items: [HelperReviewItem]
    public let skipped: [HelperReviewItem]
    public var totalBytes: Int64 {
        items.reduce(0) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(max(0, item.bytes))
            return overflow ? .max : sum
        }
    }
}

public enum HelperEvent: Sendable, Equatable {
    case scanning
    case scanSent(findings: Int)
    case scanTooLate
    case cleanupFinished(String)
    case cleanupUnconfirmed
    case offline
}

/// Answers the hosted adviser from this Mac. It can scan on request. It cleans
/// only through `AgentCleanupExecutor`, after `approve` returns true here.
public struct HostedHelper: Sendable {
    public static let defaultServer = URL(string: "https://mcp.macsweep.dev")!

    var credentials: any HelperCredentialStore = KeychainHelperCredentialStore()
    var executor = AgentCleanupExecutor()
    var transport: HelperClient.Transport = HelperClient.session
    var makePlan: @Sendable ([String]?, AgentCleanupPlanStore) async throws -> AgentCleanupPlan = { modules, store in
        try await MacSweepHeadlessService().createAgentCleanupPlan(
            request: HeadlessSelectionRequest(moduleIDs: modules, smartCare: modules == nil), store: store
        )
    }

    public init() {}

    private var journalURL: URL { executor.store.directory.appending(path: "hosted-helper.journal") }

    // MARK: - Pairing

    public var pairedServer: URL? { credentials.load()?.server }

    /// `show` gets the page to open and the code to compare.
    public func pair(server: URL, name: String, show: @Sendable (URL, String) async -> Void) async throws {
        guard credentials.load() == nil else { throw HelperError.alreadyPaired }
        let client = try HelperClient(server: server, transport: transport)
        let code = try await client.startPairing()
        guard let page = URL(string: code.verification_uri_complete) else { throw HelperError.unexpectedResponse }
        await show(page, code.user_code)
        let tokens = try await client.waitForApproval(code)
        let credential = try await client.register(name: name, tokens: tokens)
        do {
            try changingPairing {
                guard credentials.load() == nil else { throw HelperError.alreadyPaired }
                try credentials.save(credential)
            }
        } catch {
            try? await client.unpair(credential)
            throw error
        }
    }

    /// Forgets the pairing here even when the server can't be told. Returns
    /// whether the server confirmed.
    public func unpair() async throws -> Bool {
        guard let stored = credentials.load() else { throw HelperError.notPaired }
        defer {
            try? changingPairing {
                guard credentials.load()?.isSamePairing(as: stored) == true else { return }
                credentials.delete()
                try? FileManager.default.removeItem(at: journalURL)
            }
        }
        do {
            let (client, credential) = try await connect(stored)
            // The last chance to report what already ran. A running helper does its own.
            if let run = try? holdHelper() {
                defer { try? run.close() }
                try? await deliverOpenReceipts(client, credential)
            }
            try await client.unpair(credential)
            return true
        } catch HelperError.revoked {
            return true
        } catch {
            return false
        }
    }

    // MARK: - Running

    /// Handles waiting work once. Returns false when there was none. Only one
    /// helper works at a time, or a second one could answer a request that a
    /// person is still reviewing in the first.
    public func runOnce(
        approve: @Sendable (HelperReview) async -> Bool?,
        report: @Sendable (HelperEvent) -> Void = { _ in }
    ) async throws -> Bool {
        guard let stored = credentials.load() else { throw HelperError.notPaired }
        let run = try holdHelper()
        defer { try? run.close() }
        let (client, credential) = try await connect(stored)
        try await deliverOpenReceipts(client, credential)
        guard let job = try await client.nextJob(credential) else { return false }

        switch job.kind {
        case "scan":
            report(.scanning)
            let body = try await scan(job)
            // A long scan can outlive the token.
            let (client, credential) = try await connect(credential)
            do {
                try await client.send(body, for: job.id, as: credential)
                report(.scanSent(findings: body.totalFindings))
            } catch HelperError.jobClosed {
                report(.scanTooLate)
            }
        case "cleanup":
            guard let receipt = try await cleanUp(job, approve: approve) else {
                report(.cleanupUnconfirmed)
                return true
            }
            try updateJournal { $0.receipts[job.id] = receipt }
            let (client, credential) = try await connect(credential)
            try await deliver(receipt, for: job.id, client, credential)
            report(.cleanupFinished(receipt.outcome.rawValue))
        default:
            throw HelperError.unexpectedResponse
        }
        return true
    }

    private func scan(_ job: HelperJob) async throws -> HelperScanReport {
        let usage = await MacSweepHeadlessService().diskUsage()
        let disk = HelperScanReport.Disk(totalBytes: usage.totalBytes, freeBytes: usage.freeBytes)
        let plan: AgentCleanupPlan
        do {
            plan = try await makePlan(job.params.modules, executor.store)
        } catch HeadlessServiceError.invalidModules(let unknown) {
            return HelperScanReport(unknownModules: unknown, disk: disk, fullDiskAccess: FullDiskAccess.hasAccess)
        }
        try updateJournal { journal in
            journal.scans = journal.scans.filter { executor.store.plan(id: $0.value)?.state() == .planned }
            if !plan.items.isEmpty { journal.scans[job.id] = plan.id }
        }
        return HelperScanReport(plan: plan, disk: disk, fullDiskAccess: FullDiskAccess.hasAccess)
    }

    /// Nil when the app is cleaning the same request right now, or when a cleanup
    /// ran but its result could not be saved. A later round reports the outcome.
    private func cleanUp(
        _ job: HelperJob, approve: @Sendable (HelperReview) async -> Bool?
    ) async throws -> HelperCleanupReceipt? {
        let store = executor.store
        guard let scan = job.params.scanId.flatMap(UUID.init(uuidString:)),
              let planID = HelperJournal.load(from: journalURL).scans[scan],
              let scanned = store.plan(id: planID), scanned.state() != .expired else {
            return HelperCleanupReceipt(.stale)
        }
        guard let chosen = scanned.selecting(findingIDs: job.params.findingIds ?? []) else {
            return HelperCleanupReceipt(.refused)
        }
        // Written before anything can be removed, so a crash still gets reported.
        try updateJournal { $0.openCleanups[job.id] = chosen.id }
        do {
            try store.save(chosen)
            _ = try store.request(id: chosen.id, reason: "Requested through your paired MacSweep adviser.")
            let review = try await executor.prepareReview(planID: chosen.id)
            guard !review.items.isEmpty else {
                try store.decline(id: chosen.id)
                return HelperCleanupReceipt(.stale)
            }
            // Nil means nobody could be asked. That is a refusal, never a yes.
            switch await approve(HelperReview(review)) {
            case true?:
                let (plan, _) = try await executor.execute(review)
                return HelperCleanupReceipt(plan: plan) ?? HelperCleanupReceipt(.interrupted)
            case false?:
                try store.decline(id: chosen.id)
                return HelperCleanupReceipt(.declined)
            case nil:
                try store.decline(id: chosen.id)
                return HelperCleanupReceipt(.refused)
            }
        } catch let error as AgentCleanupPlanError {
            // The app may have answered the same request first. Report what it did.
            if let plan = store.plan(id: chosen.id), let receipt = HelperCleanupReceipt(plan: plan) { return receipt }
            if case .notApprovable(.running) = error { return nil }
            // It started, so files may be gone. Calling that refused would be false.
            if store.plan(id: chosen.id)?.state() == .running { return nil }
            try? store.decline(id: chosen.id)
            return HelperCleanupReceipt(.refused)
        }
    }

    private func deliverOpenReceipts(_ client: HelperClient, _ credential: HelperCredential) async throws {
        let journal = HelperJournal.load(from: journalURL)
        for (job, receipt) in journal.receipts { try await deliver(receipt, for: job, client, credential) }
        let open = journal.openCleanups.filter { journal.receipts[$0.key] == nil }
        guard !open.isEmpty else { return }
        try executor.store.closeInterruptedRuns()
        for (job, planID) in open {
            let plan = executor.store.plan(id: planID)
            if plan?.state() == .requested { try? executor.store.decline(id: planID) }
            let latest = executor.store.plan(id: planID)
            if latest?.state() == .running { continue }
            let receipt = latest.map { HelperCleanupReceipt(plan: $0) ?? .init(.interrupted) } ?? .init(.stale)
            try await deliver(receipt, for: job, client, credential)
        }
    }

    private func deliver(
        _ receipt: HelperCleanupReceipt, for job: UUID, _ client: HelperClient, _ credential: HelperCredential
    ) async throws {
        do {
            try await client.send(receipt, for: job, as: credential)
        } catch HelperError.jobClosed, HelperError.unexpectedResponse {
            // The adviser won't take it. The result stays in Cleanup History.
        }
        try updateJournal {
            $0.openCleanups[job] = nil
            $0.receipts[job] = nil
        }
    }

    /// Held while this process handles work. The system drops it if the process dies.
    func holdHelper() throws -> FileHandle {
        try lock("hosted-helper.lock", LOCK_EX | LOCK_NB)
    }

    /// Checks and changes the pairing in one step across processes, so saving a
    /// refreshed token can't bring back a pairing that was just removed.
    private func changingPairing(_ change: () throws -> Void) throws {
        let held = try lock("hosted-helper-pairing.lock", LOCK_EX)
        defer { try? held.close() }
        try change()
    }

    private func lock(_ name: String, _ operation: Int32) throws -> FileHandle {
        let directory = executor.store.directory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(directory.appending(path: name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AgentCleanupPlanError.storage(String(cString: strerror(errno))) }
        guard flock(descriptor, operation) == 0 else {
            close(descriptor)
            throw HelperError.alreadyRunning
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Uses the newest token, but only of the same pairing. If this Mac was
    /// unpaired or paired elsewhere meanwhile, the old work stops here, so one
    /// server never gets another's credentials.
    private func connect(_ credential: HelperCredential) async throws -> (HelperClient, HelperCredential) {
        let client = try HelperClient(server: credential.server, transport: transport)
        guard let current = credentials.load(), current.isSamePairing(as: credential) else { throw HelperError.revoked }
        guard current.expiresAt.timeIntervalSinceNow < 60 else { return (client, current) }
        let updated = try await client.refresh(current)
        try changingPairing {
            guard credentials.load()?.isSamePairing(as: credential) == true else { throw HelperError.revoked }
            try credentials.save(updated)
        }
        return (client, updated)
    }

    private func updateJournal(_ change: (inout HelperJournal) -> Void) throws {
        var journal = HelperJournal.load(from: journalURL)
        change(&journal)
        try journal.save(to: journalURL)
    }
}

private extension HelperReview {
    init(_ review: AgentCleanupReview) {
        items = review.items.map {
            HelperReviewItem(
                path: $0.planPath, bytes: $0.size,
                action: CleanupHistoryAction.action(for: $0).rawValue, reviewReason: $0.cleanupReviewReason
            )
        }
        skipped = review.skipped.map {
            HelperReviewItem(path: $0.path, bytes: $0.size, action: "skip", reviewReason: $0.message)
        }
    }
}
