import Foundation
import Testing
@testable import MacSweepCLIKit
@testable import MacSweepCore

/// Answers like the adviser and records every byte the Mac sends.
private final class FakeAdviser: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [String] = []
    private var failNextResult = false
    private var nextResultStatus = 200
    private(set) var secrets: Set<String> = []
    private(set) var sent: [(path: String, body: String)] = []

    func enqueue(_ json: String) { lock.withLock { queue.append(json) } }
    func dropNextResult() { lock.withLock { failNextResult = true } }
    func answerNextResult(_ status: Int) { lock.withLock { nextResultStatus = status } }
    var results: [String] { lock.withLock { sent.filter { $0.path.hasSuffix("/result") }.map(\.body) } }

    var transport: HelperClient.Transport {
        { [self] request in
            let path = request.url!.path()
            let answer: (Int, String) = try lock.withLock {
                sent.append((path, String(decoding: request.httpBody ?? Data(), as: UTF8.self)))
                if let secret = request.value(forHTTPHeaderField: "X-MacSweep-Secret") { secrets.insert(secret) }
                if path.hasSuffix("/result") {
                    defer { (failNextResult, nextResultStatus) = (false, 200) }
                    if failNextResult { throw URLError(.networkConnectionLost) }
                    if nextResultStatus != 200 { return (nextResultStatus, "{}") }
                }
                switch path {
                case "/api/helper/jobs/next": return queue.isEmpty ? (204, "") : (200, queue.removeFirst())
                case "/api/auth/oauth2/token":
                    return (200, #"{"access_token":"new","refresh_token":"rotated","expires_in":900}"#)
                default: return (200, "{}")
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: answer.0, httpVersion: nil, headerFields: nil)!
            return (Data(answer.1.utf8), response)
        }
    }
}

private final class MemoryCredentials: HelperCredentialStore, @unchecked Sendable {
    var value: HelperCredential?
    /// Runs once, between the decision to save and the save.
    var beforeSave: (@Sendable () -> Void)?
    func load() -> HelperCredential? { value }
    func save(_ credential: HelperCredential) {
        let hook = beforeSave
        beforeSave = nil
        hook?()
        value = credential
    }
    func delete() { value = nil }
}

private final class Fixture {
    let root: TempTestDirectory
    let folder: URL
    let adviser = FakeAdviser()
    let credentials = MemoryCredentials()
    var helper = HostedHelper()

    init(beforeRemoval: @escaping @Sendable (URL) -> Void = { _ in }) throws {
        root = try TempTestDirectory(prefix: "SECRET-helper")
        folder = root.url.appendingPathComponent("SECRET-files")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, name) in ["SECRET-a", "SECRET-b", "SECRET-c"].enumerated() {
            try Data(count: 100 * (index + 1)).write(to: folder.appendingPathComponent(name))
        }
        let plans = root.url.appendingPathComponent("plans")
        var module = FolderCleanupModule(folder: folder)
        module.beforeRemoving = { _ in beforeRemoval(plans) }
        let engine = ScanEngine(
            modules: [module], cleanupHistoryStore: CleanupHistoryStore(inMemory: true)
        )
        credentials.value = HelperCredential(
            server: URL(string: "https://adviser.test")!, macID: "mac", secret: "s",
            accessToken: "t", refreshToken: "r", expiresAt: .distantFuture
        )
        helper.credentials = credentials
        helper.transport = adviser.transport
        helper.executor = AgentCleanupExecutor(
            store: AgentCleanupPlanStore(directory: plans), engine: engine
        )
        helper.makePlan = { _, store in
            try await MacSweepHeadlessService(engine: engine).createAgentCleanupPlan(
                request: HeadlessSelectionRequest(moduleIDs: ["folder"], smartCare: false), store: store
            )
        }
    }

    var remaining: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func scan() async throws -> (job: UUID, report: HelperScanReport) {
        let job = UUID()
        adviser.enqueue(#"{"id":"\#(job)","kind":"scan","params":{}}"#)
        #expect(try await helper.runOnce(approve: { _ in Issue.record("a scan must not ask"); return nil }))
        let body = try #require(adviser.results.last)
        return (job, try JSONDecoder().decode(HelperScanReport.self, from: Data(body.utf8)))
    }

    func requestCleanup(scan: UUID, _ findings: [String]) {
        let ids = findings.map { "\"\($0)\"" }.joined(separator: ",")
        adviser.enqueue(#"{"id":"\#(UUID())","kind":"cleanup","params":{"scanId":"\#(scan)","findingIds":[\#(ids)]}}"#)
    }

    func lastReceipt() throws -> HelperCleanupReceipt {
        try JSONDecoder().decode(HelperCleanupReceipt.self, from: Data(try #require(adviser.results.last).utf8))
    }
}

struct HostedHelperTests {
    @Test func nothingSentNamesAFileOrFolder() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        #expect(report.findings.map(\.bytes) == [300, 200, 100])
        fixture.requestCleanup(scan: job, report.findings.map(\.id))
        _ = try await fixture.helper.runOnce(approve: { _ in true })
        #expect(fixture.remaining.isEmpty)
        for message in fixture.adviser.sent {
            #expect(!message.body.contains("SECRET"))
            #expect(!message.body.contains("/"))
        }
    }

    @Test func approvalCleansOnlyTheChosenItemAndShowsItsRealPath() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[1].id])
        _ = try await fixture.helper.runOnce(approve: { review in
            #expect(review.items.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["SECRET-b"])
            return true
        })
        #expect(fixture.remaining == ["SECRET-a", "SECRET-c"])
        let receipt = try fixture.lastReceipt()
        #expect(receipt.outcome == .completed && receipt.removed == 1 && receipt.removedBytes == 200)
    }

    @Test(arguments: [(Optional(false), "declined"), (nil, "refused")])
    func withoutAYesNothingIsRemoved(answer: Bool?, outcome: String) async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, report.findings.map(\.id))
        _ = try await fixture.helper.runOnce(approve: { _ in answer })
        #expect(try fixture.lastReceipt().outcome.rawValue == outcome)
        #expect(fixture.remaining.count == 3)
    }

    @Test func unknownFindingsAndScansAreRefusedWithoutAsking() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        let asked: @Sendable (HelperReview) async -> Bool? = { _ in Issue.record("must not ask"); return true }
        fixture.requestCleanup(scan: job, [report.findings[0].id, "f_" + String(repeating: "0", count: 32)])
        _ = try await fixture.helper.runOnce(approve: asked)
        #expect(try fixture.lastReceipt().outcome == .refused)
        fixture.requestCleanup(scan: job, [])
        _ = try await fixture.helper.runOnce(approve: asked)
        #expect(try fixture.lastReceipt().outcome == .refused)
        fixture.requestCleanup(scan: UUID(), [report.findings[0].id])
        _ = try await fixture.helper.runOnce(approve: asked)
        #expect(try fixture.lastReceipt().outcome == .stale)
        #expect(fixture.remaining.count == 3)
    }

    @Test func aFileChangedSinceTheScanIsKept() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        try Data(count: 999).write(to: fixture.folder.appendingPathComponent("SECRET-b"))
        fixture.requestCleanup(scan: job, report.findings.map(\.id))
        _ = try await fixture.helper.runOnce(approve: { $0.items.count == 2 && $0.skipped.count == 1 })
        #expect(fixture.remaining == ["SECRET-b"])
        #expect(try fixture.lastReceipt().skipped == 1)
    }

    @Test func aReceiptLostOnTheWayIsSentAgainWithoutCleaningAgain() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[0].id])
        fixture.adviser.dropNextResult()
        await #expect(throws: HelperError.unavailable) {
            _ = try await fixture.helper.runOnce(approve: { _ in true })
        }
        #expect(fixture.remaining == ["SECRET-a", "SECRET-b"])
        let more = try await fixture.helper.runOnce(approve: { _ in Issue.record("must not ask again"); return true })
        #expect(!more)
        #expect(try fixture.lastReceipt().removed == 1)
        let count = fixture.adviser.results.count
        _ = try await fixture.helper.runOnce(approve: { _ in nil })
        #expect(fixture.adviser.results.count == count)
    }

    @Test func aReceiptThatSaidNobodyWasAskedIsSentAgainUnchanged() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[0].id])
        fixture.adviser.dropNextResult()
        await #expect(throws: HelperError.unavailable) {
            _ = try await fixture.helper.runOnce(approve: { _ in nil })
        }
        _ = try await fixture.helper.runOnce(approve: { _ in nil })
        #expect(fixture.adviser.results.count == 3)
        #expect(try fixture.lastReceipt().outcome == .refused)
    }

    @Test func aJobTheAdviserForgotDoesNotStopLaterWork() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[0].id])
        fixture.adviser.dropNextResult()
        _ = try? await fixture.helper.runOnce(approve: { _ in false })
        fixture.adviser.answerNextResult(404)
        _ = try await fixture.scan()
        let count = fixture.adviser.results.count
        #expect(try await !fixture.helper.runOnce(approve: { _ in nil }))
        #expect(fixture.adviser.results.count == count)
    }

    @Test func anUnknownModuleIsReportedAndTheHelperKeepsWorking() async throws {
        let fixture = try Fixture()
        let makePlan = fixture.helper.makePlan
        fixture.helper.makePlan = { _, _ in throw HeadlessServiceError.invalidModules(["not-a-module"]) }
        let (_, report) = try await fixture.scan()
        #expect(report.modulesFailed == ["not-a-module"] && report.findings.isEmpty)
        fixture.helper.makePlan = makePlan
        #expect(try await fixture.scan().report.findings.count == 3)
    }

    @Test func aSecondHelperCannotAnswerForThePersonReviewingInTheFirst() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[0].id])
        let second = fixture.helper
        _ = try await fixture.helper.runOnce(approve: { _ in
            await #expect(throws: HelperError.alreadyRunning) { _ = try await second.runOnce(approve: { _ in false }) }
            return true
        })
        #expect(fixture.remaining == ["SECRET-a", "SECRET-b"])
        #expect(try fixture.lastReceipt().outcome == .completed)
    }

    @Test func aNewPairingIsNeverUsedForTheOldServer() async throws {
        let fixture = try Fixture()
        let (credentials, makePlan) = (fixture.credentials, fixture.helper.makePlan)
        let replacement = HelperCredential(
            server: URL(string: "https://other.test")!, macID: "mac-2", secret: "other",
            accessToken: "t2", refreshToken: "r2", expiresAt: .distantFuture
        )
        for next in [replacement, nil] {
            fixture.helper.makePlan = { modules, store in
                credentials.value = next
                return try await makePlan(modules, store)
            }
            await #expect(throws: HelperError.revoked) { _ = try await fixture.scan() }
            #expect(credentials.value == next)
            credentials.value = HelperCredential(
                server: URL(string: "https://adviser.test")!, macID: "mac", secret: "s",
                accessToken: "t", refreshToken: "r", expiresAt: .distantFuture
            )
        }
        #expect(fixture.adviser.secrets == ["s"])
        #expect(fixture.adviser.results.isEmpty)
    }

    @Test func aCleanupWhoseReceiptCouldNotBeSavedIsNeverCalledRefused() async throws {
        func setMode(_ mode: Int, _ folder: URL) {
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        let fixture = try Fixture(beforeRemoval: { setMode(0o500, $0) })
        let plans = fixture.helper.executor.store.directory
        defer { setMode(0o700, plans) }
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[0].id])
        _ = try? await fixture.helper.runOnce(approve: { _ in true })
        #expect(fixture.remaining == ["SECRET-a", "SECRET-b"])
        #expect(fixture.adviser.results.count == 1)
        setMode(0o700, plans)
        _ = try await fixture.helper.runOnce(approve: { _ in Issue.record("must not ask again"); return true })
        #expect(try fixture.lastReceipt().outcome == .interrupted)
    }

    @Test func openingTheAppDoesNotCloseARunInAnotherProcess() async throws {
        let fixture = try Fixture()
        let (job, report) = try await fixture.scan()
        fixture.requestCleanup(scan: job, [report.findings[0].id])
        let store = fixture.helper.executor.store
        _ = try await fixture.helper.runOnce(approve: { _ in false })
        let plan = try await fixture.helper.makePlan(nil, store)
        _ = try store.request(id: plan.id, reason: nil)
        let run = try store.holdRun(id: plan.id)
        try store.begin(id: plan.id)
        try store.closeInterruptedRuns()
        #expect(store.plan(id: plan.id)?.state == .running)
        store.releaseRun(id: plan.id, run)
        try store.closeInterruptedRuns()
        #expect(store.plan(id: plan.id)?.state == .failed)
    }

    @Test func anExpiredTokenIsRefreshedAndTheNewOneKept() async throws {
        let fixture = try Fixture()
        fixture.credentials.value?.expiresAt = .distantPast
        #expect(try await !fixture.helper.runOnce(approve: { _ in nil }))
        #expect(fixture.credentials.value?.refreshToken == "rotated")
        #expect(fixture.credentials.value?.accessToken == "new")
    }

    @Test func unpairingWhileATokenIsSavedStaysUnpaired() async throws {
        let fixture = try Fixture()
        let (helper, credentials) = (fixture.helper, fixture.credentials)
        credentials.value?.expiresAt = .distantPast
        let (unpaired, finished) = AsyncStream<Bool>.makeStream()
        credentials.beforeSave = {
            Task.detached {
                finished.yield((try? await helper.unpair()) ?? false)
                finished.finish()
            }
            Thread.sleep(forTimeInterval: 0.5) // time for the unpair to get in between
        }
        _ = try? await helper.runOnce(approve: { _ in nil })
        for await confirmed in unpaired { #expect(confirmed) }
        #expect(credentials.value == nil)
    }

    @Test func onlySecureServersAndTheirOwnPairingPageAreAccepted() async throws {
        for address in ["http://adviser.test", "ftp://adviser.test", "https://user@adviser.test", "file:///tmp"] {
            #expect(throws: HelperError.invalidServer) { _ = try HelperClient(server: URL(string: address)!) }
        }
        _ = try HelperClient(server: URL(string: "http://localhost:3040")!)
        let body = #"{"device_code":"d","user_code":"U","verification_uri_complete":"https://evil.test/device","expires_in":60}"#
        let client = try HelperClient(server: URL(string: "https://adviser.test")!) { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: HelperError.unexpectedResponse) { _ = try await client.startPairing() }
    }

    @Test func helperCommandsParseAndHaveNoWayToSkipReview() throws {
        #expect(try CLICommandParser.parse(["helper", "pair"]) == .helper(.pair(server: HostedHelper.defaultServer)))
        #expect(try CLICommandParser.parse(["helper", "run", "--once"]) == .helper(.run(once: true)))
        for arguments in [["helper"], ["helper", "run", "--yes"], ["helper", "pair", "--server"], ["helper", "x"]] {
            #expect(throws: CLIParseError.self) { _ = try CLICommandParser.parse(arguments) }
        }
    }

    @Test func fileNamesCannotSendTerminalCodes() {
        #expect(!HelperCommand.printable("a\u{1B}[2Kb\nc\r").contains { $0 == "\u{1B}" || $0.isNewline })
    }
}

/// The real client against a running adviser. `adviser/e2e/helper.ts` starts it.
struct HostedHelperLiveTests {
    static let server = ProcessInfo.processInfo.environment["MACSWEEP_ADVISER_URL"]

    @Test(.enabled(if: server != nil), .timeLimit(.minutes(1)))
    func pairsScansCleansAndUnpairs() async throws {
        let server = try #require(Self.server.flatMap(URL.init(string:)))
        let cookie = try #require(ProcessInfo.processInfo.environment["MACSWEEP_ADVISER_COOKIE"])
        let fixture = try Fixture()
        fixture.credentials.value = nil
        fixture.helper.transport = HelperClient.session

        try await fixture.helper.pair(server: server, name: "Live test") { _, code in
            for (method, path, body) in [
                ("GET", "api/auth/device?user_code=\(code)", nil),
                ("POST", "api/auth/device/approve", #"{"userCode":"\#(code)"}"#)
            ] {
                var request = URLRequest(url: URL(string: "\(server.absoluteString)/\(path)")!)
                request.httpMethod = method
                request.httpBody = body.map { Data($0.utf8) }
                request.httpShouldHandleCookies = false
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
                request.setValue(server.absoluteString, forHTTPHeaderField: "Origin")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let status = try? await (URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
                #expect(status == 200)
            }
        }
        fixture.credentials.value?.expiresAt = .distantPast // makes the first round refresh
        var handled = 0
        for _ in 0..<100 where handled < 2 {
            if try await fixture.helper.runOnce(approve: { $0.items.count == 1 }) { handled += 1 }
            try await Task.sleep(for: .milliseconds(150))
        }
        #expect(fixture.remaining == ["SECRET-a", "SECRET-b"])
        #expect(try await fixture.helper.unpair())
        #expect(fixture.credentials.value == nil)
    }
}
