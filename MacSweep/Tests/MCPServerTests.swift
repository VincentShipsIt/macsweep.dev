import Foundation
import Testing
@testable import MacSweepCLIKit
@testable import MacSweepCore

struct MCPServerTests {
    @Test func parserAcceptsAuditAndMCPCommands() throws {
        #expect(try CLICommandParser.parse(["audit"]) == .audit(refresh: false, includeAgent: false, format: .text))
        #expect(try CLICommandParser.parse(["audit", "--refresh", "--format", "json"]) == .audit(refresh: true, includeAgent: false, format: .json))
        #expect(try CLICommandParser.parse(["audit", "--agent", "--format", "json"]) == .audit(refresh: true, includeAgent: true, format: .json))
        #expect(try CLICommandParser.parse(["mcp"]) == .mcp)
        #expect(throws: CLIParseError.unexpectedArgument("--bogus")) {
            _ = try CLICommandParser.parse(["mcp", "--bogus"])
        }
    }

    @Test func initializeToolsListAndCachedAuditWorkOverJSONRPC() async throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-mcp")
        let cacheStore = PassiveAuditCacheStore(fileURL: tempDir.url.appending(path: "audit-cache.json"))
        let cachedTarget = tempDir.url.appending(path: "Downloads/old-export").path
        try cacheStore.save(PassiveAuditSnapshot(
            machineName: "Studio-Fixture",
            agentSummary: "1.2 GB cached for review.",
            candidates: [
                AuditCandidate(
                    path: cachedTarget,
                    title: "old-export",
                    detail: "Unused export folder",
                    category: "Large & Old Files",
                    sizeBytes: 1_200_000_000,
                    tier: .needsReview,
                    origin: .deterministic,
                    moduleID: "large-files"
                )
            ]
        ))

        let server = MCPServer(auditService: PassiveAuditService(cacheStore: cacheStore, homeDirectory: tempDir.url))

        // 1. initialize
        let initReply = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
        let initJSON = try #require(try JSONSerialization.jsonObject(with: Data(initReply.utf8)) as? [String: Any])
        let initResult = try #require(initJSON["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == MCPServer.protocolVersion)

        // 2. notification returns nil
        #expect(await server.handleLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)

        // 3. tools/list exposes read-only + protect tools
        let listReply = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let listJSON = try #require(try JSONSerialization.jsonObject(with: Data(listReply.utf8)) as? [String: Any])
        let listResult = try #require(listJSON["result"] as? [String: Any])
        let tools = try #require(listResult["tools"] as? [[String: Any]])
        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        #expect(toolNames.contains("macsweep_audit_brief"))
        #expect(toolNames.contains("macsweep_protect_path"))
        #expect(toolNames.contains("macsweep_doctor"))

        // 4. tools/call macsweep_audit_brief returns cached snapshot instantly
        let briefReply = try #require(await server.handleLine(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"macsweep_audit_brief","arguments":{"refresh":false}}}"#
        ))
        #expect(briefReply.contains("Studio-Fixture"))
        #expect(briefReply.contains("old-export"))

        // 5. tools/call macsweep_protect_path persists ~/.macsweepprotect and clears cache entry
        let protectLine = """
        {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"macsweep_protect_path","arguments":{"path":"\(cachedTarget)"}}}
        """
        let protectReply = try #require(await server.handleLine(protectLine))
        #expect(protectReply.contains("~/.macsweepprotect"))
        #expect(cacheStore.load()?.candidates.isEmpty == true)

        // 6. unknown method returns -32601
        let unknownReply = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":5,"method":"tools/delete_everything"}"#))
        #expect(unknownReply.contains("-32601"))
    }

    private func call(_ tool: String, _ arguments: String) async throws -> String {
        let tempDir = try TempTestDirectory(prefix: "macsweep-mcp-call")
        let store = PassiveAuditCacheStore(fileURL: tempDir.url.appending(path: "audit-cache.json"))
        let server = MCPServer(auditService: PassiveAuditService(cacheStore: store, homeDirectory: tempDir.url))
        return try #require(await server.handleLine(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#))
    }

    @Test func oversizedMinimumIsRejectedInsteadOfTrapping() async throws {
        let reply = try await call("macsweep_space_lens", #"{"min_size_mb":9223372036854775807}"#)
        #expect(reply.contains("is too large"))
    }

    @Test func explicitModulesDoNotNeedSmartCareTurnedOff() async throws {
        let reply = try await call("macsweep_dry_run", #"{"modules":["no-such-module"]}"#)
        #expect(reply.contains("no-such-module"))
    }

    // MARK: - Cleanup requests

    /// Calls a tool and returns its JSON payload, or the error text.
    private func payload(
        _ server: MCPServer,
        _ tool: String,
        _ arguments: [String: Any]
    ) async throws -> (json: [String: Any], text: String, isError: Bool) {
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": tool, "arguments": arguments]
        ]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let reply = try #require(await server.handleLine(line))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        let result = try #require(object["result"] as? [String: Any])
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        return (json ?? [:], text, result["isError"] as? Bool ?? false)
    }

    private actor OpenCounter {
        private(set) var count = 0
        func open() { count += 1 }
    }

    private func cleanupServer(
        in root: URL,
        files: Int = 3,
        appOpens: Bool = true,
        counter: OpenCounter = OpenCounter()
    ) throws -> (server: MCPServer, store: AgentCleanupPlanStore, executor: AgentCleanupExecutor, folder: URL) {
        let folder = root.appending(path: "files")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<files {
            try Data(count: 10 + index).write(to: folder.appending(path: "file-\(index)"))
        }
        let engine = ScanEngine(
            modules: [FolderCleanupModule(folder: folder)],
            cleanupHistoryStore: CleanupHistoryStore(inMemory: true)
        )
        let store = AgentCleanupPlanStore(directory: root.appending(path: "plans"))
        let cache = PassiveAuditCacheStore(fileURL: root.appending(path: "audit-cache.json"))
        let server = MCPServer(
            auditService: PassiveAuditService(cacheStore: cache, homeDirectory: root),
            headlessService: MacSweepHeadlessService(engine: engine),
            planStore: store,
            openApp: {
                await counter.open()
                return appOpens
            }
        )
        return (server, store, AgentCleanupExecutor(store: store, engine: engine), folder)
    }

    @Test func agentCanPlanRequestAndReadTheReceiptButNotDelete() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-mcp-cleanup")
        let counter = OpenCounter()
        let (server, store, executor, folder) = try cleanupServer(in: temp.url, counter: counter)

        let dryRun = try await payload(server, "macsweep_dry_run", ["modules": ["folder"]])
        let planID = try #require(dryRun.json["planId"] as? String)
        #expect(dryRun.json["totalItems"] as? Int == 3)
        #expect((dryRun.json["items"] as? [[String: Any]])?.count == 3)

        for _ in 0..<2 {
            let request = try await payload(server, "macsweep_request_cleanup", ["plan_id": planID, "reason": "Old files"])
            #expect(request.json["state"] as? String == "requested")
        }
        #expect(await counter.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 3)

        // The person approves in the app.
        let id = try #require(UUID(uuidString: planID))
        #expect(store.plan(id: id)?.reason == "Old files")
        _ = try await executor.execute(executor.prepareReview(planID: id))

        let status = try await payload(server, "macsweep_cleanup_status", ["plan_id": planID])
        #expect(status.json["state"] as? String == "completed")
        #expect((status.json["receipt"] as? [String: Any])?["removed"] as? Int == 3)
        #expect((status.json["items"] as? [[String: Any]])?.allSatisfy { $0["outcome"] as? String == "removed" } == true)

        let again = try await payload(server, "macsweep_request_cleanup", ["plan_id": planID])
        #expect(again.isError)
    }

    @Test func cleanupRequestsTakeOnlyAPlanID() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-mcp-cleanup")
        let (server, store, _, folder) = try cleanupServer(in: temp.url)
        let dryRun = try await payload(server, "macsweep_dry_run", ["modules": ["folder"]])
        let planID = try #require(dryRun.json["planId"] as? String)

        for arguments: [String: Any] in [
            [:],
            ["plan_id": "../../etc"],
            ["plan_id": UUID().uuidString],
            ["plan_id": planID, "paths": [folder.path]],
            ["plan_id": planID, "approved": true]
        ] {
            #expect(try await payload(server, "macsweep_request_cleanup", arguments).isError)
        }
        #expect(store.pendingRequests().isEmpty)
    }

    /// A misspelled scope must not turn into a plan for everything.
    @Test func dryRunRefusesArgumentsItWouldIgnore() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-mcp-cleanup")
        let (server, _, _, _) = try cleanupServer(in: temp.url)
        for arguments: [String: Any] in [
            ["module_ids": ["folder"]], ["modules": "folder"], ["smart_care": "false"]
        ] {
            #expect(try await payload(server, "macsweep_dry_run", arguments).isError)
        }
    }

    @Test func missingAppIsReportedAndTheRequestKept() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-mcp-cleanup")
        let (server, store, _, _) = try cleanupServer(in: temp.url, appOpens: false)
        let dryRun = try await payload(server, "macsweep_dry_run", ["modules": ["folder"]])
        let planID = try #require(dryRun.json["planId"] as? String)
        let request = try await payload(server, "macsweep_request_cleanup", ["plan_id": planID])
        #expect((request.json["nextStep"] as? String)?.contains("could not be opened") == true)
        #expect(store.pendingRequests().count == 1)
    }

    @Test func emptyDryRunHasNoPlan() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-mcp-cleanup")
        let (server, _, _, _) = try cleanupServer(in: temp.url, files: 0)
        let dryRun = try await payload(server, "macsweep_dry_run", ["modules": ["folder"]])
        #expect(!dryRun.isError)
        #expect(dryRun.json["planId"] == nil)
        #expect(dryRun.json["totalItems"] as? Int == 0)
    }

    @Test func longPlansAreCutInTheDryRunAndPagedInStatus() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-mcp-cleanup")
        let (server, _, _, _) = try cleanupServer(in: temp.url, files: 205)
        let dryRun = try await payload(server, "macsweep_dry_run", ["modules": ["folder"]])
        let planID = try #require(dryRun.json["planId"] as? String)
        #expect((dryRun.json["items"] as? [Any])?.count == 200)
        #expect(dryRun.json["itemsTruncated"] as? Bool == true)

        var offset: Int? = 0
        var paths: Set<String> = []
        while let current = offset {
            let page = try await payload(server, "macsweep_cleanup_status", ["plan_id": planID, "offset": current, "limit": 100])
            paths.formUnion((page.json["items"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String })
            offset = page.json["nextOffset"] as? Int
        }
        #expect(paths.count == 205)
    }
}
