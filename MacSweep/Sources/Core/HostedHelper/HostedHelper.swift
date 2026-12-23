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
    case cleanupFinished(String)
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
            try credentials.save(credential)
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
            credentials.delete()
            try? FileManager.default.removeItem(at: journalURL)
        }
        do {
            let (client, credential) = try await connect(stored)
            try await client.unpair(credential)
            return true
        } catch HelperError.revoked {
            return true
        } catch {
            return false
        }
    }

    // MARK: - Running

    /// Handles waiting work once. Returns false when there was none.
    public func runOnce(
        approve: @Sendable (HelperReview) async -> Bool?,
        report: @Sendable (HelperEvent) -> Void = { _ in }
    ) async throws -> Bool {
        guard let stored = credentials.load() else { throw HelperError.notPaired }
        let (client, credential) = try await connect(stored)
        try await deliverOpenReceipts(client, credential)
        guard let job = try await client.nextJob(credential) else { return false }

        switch job.kind {
        case "scan":
            report(.scanning)
            let plan = try await makePlan(job.params.modules, executor.store)
            // A long scan can outlive the token.
            let (client, credential) = try await connect(credential)
            let body = await scanReport(for: plan)
            try updateJournal { journal in
                journal.scans = journal.scans.filter { executor.store.plan(id: $0.value)?.state() == .planned }
                if !plan.items.isEmpty { journal.scans[job.id] = plan.id }
            }
            try await client.send(body, for: job.id, as: credential)
            report(.scanSent(findings: body.totalFindings))
        case "cleanup":
            guard let receipt = try await cleanUp(job, approve: approve) else {
                report(.cleanupFinished("running in the MacSweep app"))
                return true
            }
            let (client, credential) = try await connect(credential)
            try await client.send(receipt, for: job.id, as: credential)
            try updateJournal { $0.openCleanups[job.id] = nil }
            report(.cleanupFinished(receipt.outcome.rawValue))
        default:
            throw HelperError.unexpectedResponse
        }
        return true
    }

    /// Nil when the app is cleaning the same request right now. Its receipt is
    /// delivered on a later round.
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
            try? store.decline(id: chosen.id)
            return HelperCleanupReceipt(.refused)
        }
    }

    private func deliverOpenReceipts(_ client: HelperClient, _ credential: HelperCredential) async throws {
        let open = HelperJournal.load(from: journalURL).openCleanups
        guard !open.isEmpty else { return }
        try executor.store.closeInterruptedRuns()
        for (job, planID) in open {
            let plan = executor.store.plan(id: planID)
            if plan?.state() == .requested { try? executor.store.decline(id: planID) }
            let latest = executor.store.plan(id: planID)
            if latest?.state() == .running { continue }
            let receipt = latest.map { HelperCleanupReceipt(plan: $0) ?? .init(.interrupted) } ?? .init(.stale)
            do {
                try await client.send(receipt, for: job, as: credential)
            } catch HelperError.unexpectedResponse {
                // The adviser closed the job. The result stays in Cleanup History.
            }
            try updateJournal { $0.openCleanups[job] = nil }
        }
    }

    private func connect(_ credential: HelperCredential) async throws -> (HelperClient, HelperCredential) {
        let client = try HelperClient(server: credential.server, transport: transport)
        let current = credentials.load() ?? credential
        guard current.expiresAt.timeIntervalSinceNow < 60 else { return (client, current) }
        let updated = try await client.refresh(current)
        try credentials.save(updated)
        return (client, updated)
    }

    private func scanReport(for plan: AgentCleanupPlan) async -> HelperScanReport {
        let disk = await MacSweepHeadlessService().diskUsage()
        return HelperScanReport(
            plan: plan,
            disk: .init(totalBytes: disk.totalBytes, freeBytes: disk.freeBytes),
            fullDiskAccess: FullDiskAccess.hasAccess
        )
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
