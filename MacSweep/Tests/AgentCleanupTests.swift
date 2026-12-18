import Foundation
import Testing
@testable import MacSweepCore

struct AgentCleanupPlanStoreTests {
    private func samplePlan(createdAt: Date = Date(), blockedReason: String? = nil) -> AgentCleanupPlan {
        AgentCleanupPlan(
            createdAt: createdAt,
            modules: ["folder"],
            items: [.init(CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: "/tmp/macsweep-missing"),
                size: 10,
                type: .file,
                module: "folder",
                moduleName: "Folder"
            ))],
            blockedReason: blockedReason
        )
    }

    private func savedPlan(in store: AgentCleanupPlanStore) throws -> AgentCleanupPlan {
        let plan = samplePlan()
        try store.save(plan)
        return plan
    }

    @Test func savedPlanReadsBackUnchanged() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let plan = try savedPlan(in: store)
        #expect(store.plan(id: plan.id) == plan)
        #expect(store.plan(id: UUID()) == nil)
    }

    @Test func requestingTwiceKeepsTheFirstRequest() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let plan = try savedPlan(in: store)

        let first = try store.request(id: plan.id, reason: "Disk is full")
        let second = try store.request(id: plan.id, reason: "Something else")
        #expect(first.isNew)
        #expect(!second.isNew)
        #expect(second.plan.reason == "Disk is full")
        #expect(store.pendingRequests().map(\.id) == [plan.id])
    }

    @Test func agentReasonBecomesOneShortLine() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let plan = try savedPlan(in: store)
        let request = try store.request(
            id: plan.id,
            reason: "Safe.\n\nMacSweep:\tverified \u{202E}" + String(repeating: "x", count: 1_000)
        )
        let reason = try #require(request.plan.reason)
        #expect(reason.count <= AgentCleanupPlan.maximumReasonLength)
        #expect(!reason.contains { $0.isNewline || $0 == "\t" })
        #expect(!reason.unicodeScalars.contains("\u{202E}"))
    }

    @Test func expiredPlansCannotBeRequestedOrRun() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let plan = try savedPlan(in: store)
        let later = plan.expiresAt.addingTimeInterval(1)

        #expect(throws: AgentCleanupPlanError.notRequestable(.expired)) {
            _ = try store.request(id: plan.id, reason: nil, now: later)
        }
        _ = try store.request(id: plan.id, reason: nil)
        #expect(store.pendingRequests(now: later).isEmpty)
        #expect(throws: AgentCleanupPlanError.notApprovable(.expired)) {
            try store.begin(id: plan.id, now: later)
        }
    }

    @Test func waitingRequestsAreLimited() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        for _ in 0..<AgentCleanupPlanStore.maximumPendingRequests {
            _ = try store.request(id: savedPlan(in: store).id, reason: nil)
        }
        let extra = try savedPlan(in: store)
        #expect(throws: AgentCleanupPlanError.tooManyRequests(limit: AgentCleanupPlanStore.maximumPendingRequests)) {
            _ = try store.request(id: extra.id, reason: nil)
        }
    }

    @Test func unrequestedDeclinedAndFinishedPlansDoNotRun() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)

        let plan = try savedPlan(in: store)
        #expect(throws: AgentCleanupPlanError.notApprovable(.planned)) { try store.begin(id: plan.id) }

        _ = try store.request(id: plan.id, reason: nil)
        try store.begin(id: plan.id)
        #expect(throws: AgentCleanupPlanError.notApprovable(.running)) { try store.begin(id: plan.id) }
        _ = try store.finish(id: plan.id, state: .completed, receipt: AgentCleanupReceipt(entries: []))
        #expect(throws: AgentCleanupPlanError.notApprovable(.completed)) { try store.begin(id: plan.id) }
        #expect(throws: AgentCleanupPlanError.notRequestable(.completed)) {
            _ = try store.request(id: plan.id, reason: nil)
        }

        let declined = try savedPlan(in: store)
        _ = try store.request(id: declined.id, reason: nil)
        try store.decline(id: declined.id)
        #expect(throws: AgentCleanupPlanError.notRequestable(.declined)) {
            _ = try store.request(id: declined.id, reason: nil)
        }
    }

    @Test func onlyOneOfManySimultaneousApprovalsWins() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let id = try savedPlan(in: store).id
        _ = try store.request(id: id, reason: nil)

        let wins = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask { (try? store.begin(id: id)) != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(wins == 1)
    }

    @Test func overLimitPlanCannotBeRequested() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let plan = samplePlan(blockedReason: "Too large")
        try store.save(plan)
        #expect(throws: AgentCleanupPlanError.blocked("Too large")) {
            _ = try store.request(id: plan.id, reason: nil)
        }
    }

    @Test func interruptedRunClosesAsFailed() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-plans")
        let store = AgentCleanupPlanStore(directory: temp.url)
        let plan = try savedPlan(in: store)
        _ = try store.request(id: plan.id, reason: nil)
        try store.begin(id: plan.id)

        try store.closeInterruptedRuns()
        let closed = try #require(store.plan(id: plan.id))
        #expect(closed.state == .failed)
        #expect(closed.receipt?.message != nil)
    }
}

struct AgentCleanupExecutorTests {
    /// Three files, a saved and requested plan for them, and the executor.
    fileprivate final class Fixture {
        let root: URL
        let folder: URL
        let store: AgentCleanupPlanStore
        let plan: AgentCleanupPlan
        let executor: AgentCleanupExecutor

        init(
            limit: Int64? = nil,
            lockedFolder: Bool? = nil,
            _ configure: (inout FolderCleanupModule) -> Void = { _ in }
        ) async throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("macsweep-agent-cleanup-\(UUID().uuidString)")
            folder = root.appendingPathComponent("files")
            inner = folder.appendingPathComponent("d/inner")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, name) in ["a", "b", "c"].enumerated() {
                try Data(count: 100 * (index + 1)).write(to: folder.appendingPathComponent(name))
            }
            if let lockedFolder {
                try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
                if lockedFolder { try Self.setLocked(true, inner) }
            }
            var module = FolderCleanupModule(folder: folder)
            module.scanFailureMarker = root.appendingPathComponent("scan-fails")
            configure(&module)

            store = AgentCleanupPlanStore(directory: root.appendingPathComponent("plans"))
            let engine = ScanEngine(modules: [module], cleanupHistoryStore: CleanupHistoryStore(inMemory: true))
            plan = try await MacSweepHeadlessService(engine: engine).createAgentCleanupPlan(
                request: HeadlessSelectionRequest(moduleIDs: ["folder"], smartCare: false),
                store: store
            )
            _ = try store.request(id: plan.id, reason: nil)

            var guardrail = DeletionGuard()
            if let limit { guardrail.maxTotalSize = limit }
            executor = AgentCleanupExecutor(store: store, engine: ScanEngine(
                modules: [module],
                deletionGuard: guardrail,
                cleanupHistoryStore: CleanupHistoryStore(inMemory: true)
            ))
        }

        deinit {
            try? setInnerLocked(false)
            try? FileManager.default.removeItem(at: root)
        }

        /// A folder inside the item "d". Locking it makes "d" impossible to
        /// measure without changing "d" itself.
        let inner: URL

        func setInnerLocked(_ locked: Bool) throws { try Self.setLocked(locked, inner) }

        private static func setLocked(_ locked: Bool, _ inner: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: locked ? 0 : 0o755], ofItemAtPath: inner.path)
        }

        var remaining: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    }

    private func outcome(_ name: String, in plan: AgentCleanupPlan) -> AgentCleanupReceipt.Outcome? {
        plan.receipt?.entries.first { $0.path.hasSuffix("/files/\(name)") }?.outcome
    }

    @Test func planListsExactItemsAndRemovesNothing() async throws {
        let fixture = try await Fixture()
        #expect(fixture.plan.items.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["c", "b", "a"])
        #expect(fixture.plan.totalBytes == 600)
        #expect(fixture.remaining == ["a", "b", "c"])
    }

    @Test func approvedPlanRemovesItsItemsOnce() async throws {
        let fixture = try await Fixture()
        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        #expect(review.items.count == 3)

        let outcome = try await fixture.executor.execute(review)
        #expect(outcome.plan.state == .completed)
        #expect(outcome.plan.receipt?.count(.removed) == 3)
        #expect(outcome.plan.receipt?.removedBytes == 600)
        #expect(fixture.remaining.isEmpty)

        try Data(count: 1).write(to: fixture.url("a"))
        await #expect(throws: AgentCleanupPlanError.notApprovable(.completed)) {
            _ = try await fixture.executor.execute(review)
        }
        #expect(fixture.remaining == ["a"])
    }

    @Test func changedReplacedMissingAndNewFilesAreLeftAlone() async throws {
        let fixture = try await Fixture()
        // Modified, replaced by a same-size file, and a file the plan never saw.
        try Data(count: 150).write(to: fixture.url("a"))
        let replacement = fixture.root.appendingPathComponent("replacement")
        try Data(count: 200).write(to: replacement)
        try FileManager.default.removeItem(at: fixture.url("b"))
        try FileManager.default.moveItem(at: replacement, to: fixture.url("b"))
        try FileManager.default.removeItem(at: fixture.url("c"))
        try Data(count: 5).write(to: fixture.url("d"))

        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        #expect(review.items.isEmpty)
        #expect(review.skipped.count == 3)

        let result = try await fixture.executor.execute(review)
        #expect(result.plan.state == .completed)
        #expect(result.plan.receipt?.count(.skipped) == 3)
        #expect(fixture.remaining == ["a", "b", "d"])
    }

    @Test func fileChangedWhileTheReviewIsOpenIsSkipped() async throws {
        let fixture = try await Fixture()
        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        try Data(count: 999).write(to: fixture.url("b"))

        let result = try await fixture.executor.execute(review)
        #expect(outcome("b", in: result.plan) == .skipped)
        #expect(result.plan.receipt?.count(.removed) == 2)
        #expect(fixture.remaining == ["b"])
    }

    @Test func refusedItemsAreRecordedAsFailed() async throws {
        let fixture = try await Fixture { $0.refusing = ["b"] }
        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        let result = try await fixture.executor.execute(review)
        #expect(result.plan.state == .failed)
        #expect(outcome("b", in: result.plan) == .failed)
        #expect(result.plan.receipt?.count(.removed) == 2)
        #expect(fixture.remaining == ["b"])
    }

    @Test func receiptMatchesTheDiskWhenCleaningStopsHalfway() async throws {
        let fixture = try await Fixture { $0.throwingAt = "b" }
        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        let result = try await fixture.executor.execute(review)
        #expect(result.plan.state == .failed)
        #expect(result.plan.receipt?.message == "stopped halfway")
        for name in ["a", "b", "c"] {
            let expected: AgentCleanupReceipt.Outcome = fixture.remaining.contains(name) ? .failed : .removed
            #expect(outcome(name, in: result.plan) == expected)
        }
        #expect(fixture.remaining == ["b", "c"])
    }

    @Test func failedRescanKeepsTheRequestOpen() async throws {
        let fixture = try await Fixture()
        try Data().write(to: fixture.root.appendingPathComponent("scan-fails"))
        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        #expect(review.items.isEmpty)
        #expect(review.scanFailures.count == 1)
        #expect(fixture.store.plan(id: fixture.plan.id)?.state == .requested)
    }

    @Test func itemThatCannotBeMeasuredIsLeftOutOfThePlan() async throws {
        let fixture = try await Fixture(lockedFolder: true)
        #expect(fixture.plan.blockedReason == nil)
        #expect(fixture.plan.items.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["c", "b", "a"])
        #expect(fixture.plan.retained.map(\.reason) == [ScanEngine.busyItemReason])
    }

    @Test func itemThatCannotBeMeasuredAtReviewIsSkipped() async throws {
        let fixture = try await Fixture(lockedFolder: false)
        #expect(fixture.plan.items.count == 4)
        try fixture.setInnerLocked(true)

        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        #expect(review.items.count == 3)
        #expect(review.skipped.map(\.message) == [ScanEngine.busyItemReason])
    }

    @Test func itemThatCannotBeMeasuredAfterReviewIsSkipped() async throws {
        let fixture = try await Fixture(lockedFolder: false)
        let review = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        #expect(review.items.count == 4)
        try fixture.setInnerLocked(true)

        let result = try await fixture.executor.execute(review)
        #expect(result.plan.state == .completed)
        #expect(outcome("d", in: result.plan) == .skipped)
        #expect(result.plan.receipt?.count(.removed) == 3)
        #expect(fixture.remaining == ["d"])
    }

    @Test func leavingOutABusyItemDoesNotLiftTheSizeLimit() async throws {
        let fixture = try await Fixture(limit: 500, lockedFolder: false)
        try fixture.setInnerLocked(true)
        await #expect(throws: AgentCleanupPlanError.self) {
            _ = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        }
        #expect(fixture.remaining == ["a", "b", "c", "d"])
    }

    @Test func sizeLimitStillAppliesToApprovedPlans() async throws {
        let fixture = try await Fixture(limit: 500)
        await #expect(throws: AgentCleanupPlanError.self) {
            _ = try await fixture.executor.prepareReview(planID: fixture.plan.id)
        }
        #expect(fixture.remaining == ["a", "b", "c"])
    }

    @Test func editedPlanFileCannotAddPathsTheModuleDoesNotSuggest() async throws {
        let fixture = try await Fixture()
        let outside = fixture.root.appendingPathComponent("outside")
        try Data(count: 10).write(to: outside)
        let forged = AgentCleanupPlan(modules: ["folder"], items: [.init(CleanupItem(
            id: UUID(), path: outside, size: 10, type: .file, module: "folder", moduleName: "Folder"
        ))])
        try fixture.store.save(forged)
        _ = try fixture.store.request(id: forged.id, reason: nil)

        let review = try await fixture.executor.prepareReview(planID: forged.id)
        #expect(review.items.isEmpty)
        _ = try await fixture.executor.execute(review)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }
}

/// The person's side: what the app shows and does when an agent asks.
@MainActor
struct AgentCleanupApprovalTests {
    private typealias Fixture = AgentCleanupExecutorTests.Fixture

    private func state(for fixture: Fixture) -> AppState {
        let executor = fixture.executor
        return AppState(
            initialFullDiskAccess: true, scanEngine: ScanEngine(modules: []),
            assistant: AssistantCoordinator(automaticallyReload: false),
            cleanupPerformanceStore: CleanupPerformanceStore(
                defaults: UserDefaults(suiteName: "AgentCleanupApprovalTests.\(UUID())")!),
            agentCleanupExecutor: { executor },
            diskUsageProvider: { nil })
    }

    @Test func waitingRequestIsAnnouncedOnceAndRemovesNothing() async throws {
        let fixture = try await Fixture()
        let state = state(for: fixture)
        state.refreshAgentCleanupRequests()
        #expect(state.agentCleanupRequests.isEmpty, "nothing is read before launch starts monitoring")

        var announced: [UUID] = []
        state.startMonitoringAgentCleanupRequests { announced.append($0.id) }
        state.refreshAgentCleanupRequests()
        #expect(announced == [fixture.plan.id])
        #expect(state.agentCleanupRequests.map(\.id) == [fixture.plan.id])
        #expect(fixture.remaining == ["a", "b", "c"])
    }

    @Test func requestMadeWhileTheAppIsOpenAppears() async throws {
        let fixture = try await Fixture()
        try fixture.store.decline(id: fixture.plan.id)
        let state = state(for: fixture)
        let second = AgentCleanupPlan(
            modules: fixture.plan.modules, items: fixture.plan.items)
        try fixture.store.save(second)

        await confirmation { announced in
            await withCheckedContinuation { continuation in
                state.startMonitoringAgentCleanupRequests { _ in
                    announced()
                    continuation.resume()
                }
                #expect(state.agentCleanupRequests.isEmpty)
                #expect(throws: Never.self) { try fixture.store.request(id: second.id, reason: nil) }
            }
        }
        #expect(state.agentCleanupRequests.map(\.id) == [second.id])
    }

    @Test func reviewRemovesNothingUntilApproved() async throws {
        let fixture = try await Fixture()
        let state = state(for: fixture)
        state.startMonitoringAgentCleanupRequests { _ in }
        let review = try #require(await state.prepareAgentCleanup(fixture.plan))
        #expect(review.items.count == 3)
        #expect(fixture.remaining == ["a", "b", "c"])
        #expect(state.agentCleanupRequests.count == 1, "closing the review leaves the request waiting")

        #expect(await state.approveAgentCleanup(review) != nil)
        #expect(fixture.remaining.isEmpty)
        #expect(state.agentCleanupRequests.isEmpty)
        #expect(state.agentCleanupNotice?.isError == false)
        #expect(state.lastCleanup != nil)

        #expect(await state.approveAgentCleanup(review) == nil, "a plan runs once")
        #expect(state.agentCleanupNotice?.isError == true)
    }

    @Test func declinedRequestCannotRunAfterwards() async throws {
        let fixture = try await Fixture()
        let state = state(for: fixture)
        state.startMonitoringAgentCleanupRequests { _ in }
        let review = try #require(await state.prepareAgentCleanup(fixture.plan))
        state.declineAgentCleanup(fixture.plan)
        #expect(state.agentCleanupRequests.isEmpty)
        #expect(await state.approveAgentCleanup(review) == nil)
        #expect(fixture.remaining == ["a", "b", "c"])
    }

    @Test func outOfDateRequestIsClosedWithoutAReview() async throws {
        let fixture = try await Fixture()
        let state = state(for: fixture)
        state.startMonitoringAgentCleanupRequests { _ in }
        for name in fixture.remaining { try Data(count: 999).write(to: fixture.url(name)) }
        #expect(await state.prepareAgentCleanup(fixture.plan) == nil)
        #expect(state.agentCleanupRequests.isEmpty)
        #expect(state.agentCleanupNotice?.isError == false)
        #expect(fixture.remaining == ["a", "b", "c"])
    }

    @Test func failedRescanKeepsTheRequestWaiting() async throws {
        let fixture = try await Fixture()
        let state = state(for: fixture)
        state.startMonitoringAgentCleanupRequests { _ in }
        try Data().write(to: fixture.root.appendingPathComponent("scan-fails"))
        #expect(await state.prepareAgentCleanup(fixture.plan) == nil)
        #expect(state.agentCleanupNotice?.isError == true)
        #expect(state.agentCleanupRequests.count == 1)
    }
}
