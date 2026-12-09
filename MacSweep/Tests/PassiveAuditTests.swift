import Foundation
import Testing

@testable import MacSweepCore

struct PassiveAuditTests {
    @Test func cacheStoreRoundTripsAndRemovesPathsAtomically() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-audit-cache")
        let cacheURL = tempDir.url.appending(path: "audit-cache.json")
        let store = PassiveAuditCacheStore(fileURL: cacheURL)

        #expect(store.load() == nil)

        let ready = AuditCandidate(
            path: "/tmp/cache-a",
            title: "Cache A",
            detail: "Regenerable cache",
            category: "System Caches",
            sizeBytes: 250_000_000,
            tier: .readyToClean,
            origin: .deterministic,
            moduleID: "system-cache",
            regeneratesAutomatically: true
        )
        let review = AuditCandidate(
            path: "/tmp/models-b",
            title: "Ollama Models",
            detail: "Local GGUF weights",
            category: "AI & ML Storage",
            sizeBytes: 4_000_000_000,
            tier: .needsReview,
            origin: .agentDiscovery,
            moduleID: "assistant-watchlist",
            regeneratesAutomatically: false
        )

        let snapshot = PassiveAuditSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            machineName: "Test-Mac",
            diskTotalBytes: 1_000_000_000_000,
            diskFreeBytes: 200_000_000_000,
            agentProvider: "Claude CLI",
            agentSummary: "250 MB safe caches and 4 GB local models.",
            candidates: [ready, review],
            warnings: [],
            durationSeconds: 1.5
        )

        try store.save(snapshot)
        let loaded = try #require(store.load())
        #expect(loaded.readyCandidates.count == 1)
        #expect(loaded.reviewCandidates.count == 1)
        #expect(loaded.readyBytes == 250_000_000)
        #expect(loaded.reviewBytes == 4_000_000_000)
        #expect(loaded.agentProvider == "Claude CLI")

        let afterRemove = try #require(store.removePaths(["/tmp/cache-a"]))
        #expect(afterRemove.readyCandidates.isEmpty)
        #expect(afterRemove.reviewCandidates.count == 1)
        #expect(store.load()?.candidates.count == 1)
    }

    @Test func autonomousAuditorUsesObjectRootSchemaAndRejectsProtectedAndConversationPaths() async throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-auditor")
        let fakeHome = tempDir.url
        let cacheDir = fakeHome.appending(path: "Library/Caches/MysteryTool")
        let sshDir = fakeHome.appending(path: ".ssh")
        let convDir = fakeHome.appending(path: ".claude/projects/secret-chat")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        // Write a 105 MiB sparse/actual file? No — create a smaller file? Wait: discoverHeavyDirectories
        // checks >= 100 MiB, so let's write a 101 MiB sparse file using FileHandle.truncate(atOffset:)
        // or test directly with an explicit cache file. `truncate` is instant and APFS-sparse, wait:
        // `DiskAnalyzer.directorySize` uses allocated size or logical size! Let's check with a real
        // AI storage folder or write a file in Library/Caches/MysteryTool. Actually, let's test the
        // schema + parser directly AND test a real 51 MiB file? Even cleaner: write a 1 MiB file in
        // `.cache/huggingface/hub` isn't >= 50 MiB, so let's verify schema + payload parsing +
        // real validation via a small helper test!
        let schemaData = try #require(AutonomousDiskAuditor.auditSchemaString.data(using: .utf8))
        let schema = try #require(try JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        #expect(schema["type"] as? String == "object")
        let props = try #require(schema["properties"] as? [String: Any])
        #expect(props["summary"] != nil)
        #expect(props["candidates"] != nil)

        let rawResponse = """
        {
          "summary": "Found one safe cache and skipped protected folders.",
          "candidates": [
            {
              "path": "\(cacheDir.path)",
              "title": "MysteryTool Cache",
              "category": "Heavy Caches",
              "rationale": "Regenerable app cache.",
              "regenerates_automatically": true,
              "recommended_tier": "ready-to-clean"
            },
            {
              "path": "\(sshDir.path)",
              "title": "SSH Keys",
              "category": "Other",
              "rationale": "Should never pass safety check",
              "regenerates_automatically": true,
              "recommended_tier": "ready-to-clean"
            },
            {
              "path": "\(convDir.path)",
              "title": "Claude Projects",
              "category": "AI Tool Cache",
              "rationale": "Conversation archive must never pass",
              "regenerates_automatically": true,
              "recommended_tier": "ready-to-clean"
            }
          ]
        }
        """
        let parsed = try #require(AutonomousDiskAuditor.parseAgentPayload(rawResponse))
        #expect(parsed.summary.contains("Found one safe cache"))
        #expect(parsed.candidates.count == 3)

        // Write a real payload in cacheDir so the auditor runs the mocked Claude CLI
        // and proves protected (.ssh) and conversation (.claude/projects) paths are dropped.
        try Data(repeating: 0xAB, count: 4096).write(to: cacheDir.appending(path: "blob.cache"))
        try Data(repeating: 0xCD, count: 1024).write(to: sshDir.appending(path: "id_ed25519"))
        try Data(repeating: 0xEF, count: 1024).write(to: convDir.appending(path: "chat.jsonl"))

        let auditor = AutonomousDiskAuditor(
            homeDirectory: fakeHome,
            minimumInterestingBytes: 1024,
            executableResolver: { $0 == "claude" ? "/mock/bin/claude" : nil },
            commandRunner: { _, _, _ in
                ProcessResult(status: 0, output: rawResponse, error: "")
            }
        )
        let output = await auditor.audit(knownPaths: [], includeAgent: true)
        #expect(output.agentProvider == "Claude CLI")
        #expect(output.candidates.count == 1)
        #expect(output.candidates.first?.path == cacheDir.standardizedFileURL.path)
        #expect(output.candidates.first?.origin == .agentDiscovery)
        #expect(output.candidates.first?.tier == .readyToClean)
        #expect((output.candidates.first?.sizeBytes ?? 0) >= 4096)
    }

    @Test func protectPathForeverWritesMacsweepProtectAndUpdatesCache() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-protect")
        let cacheURL = tempDir.url.appending(path: "audit-cache.json")
        let store = PassiveAuditCacheStore(fileURL: cacheURL)
        let targetPath = tempDir.url.appending(path: "Downloads/keep-me").path

        let snapshot = PassiveAuditSnapshot(candidates: [
            AuditCandidate(
                path: targetPath,
                title: "keep-me",
                detail: "Large folder",
                category: "Large & Old Files",
                sizeBytes: 500_000_000,
                tier: .needsReview,
                origin: .deterministic,
                moduleID: "large-files"
            )
        ])
        try store.save(snapshot)

        let service = PassiveAuditService(cacheStore: store, homeDirectory: tempDir.url)
        let updated = try #require(try service.protectPathForever(targetPath))
        #expect(updated.candidates.isEmpty)

        let protectFile = tempDir.url.appending(path: ".macsweepprotect")
        let contents = try String(contentsOf: protectFile, encoding: .utf8)
        #expect(contents.contains("~/Downloads/keep-me"))
    }
}
