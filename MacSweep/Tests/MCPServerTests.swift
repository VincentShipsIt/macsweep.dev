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
}
