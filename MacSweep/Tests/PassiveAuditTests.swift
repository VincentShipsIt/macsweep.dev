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

        let afterRemove = try #require(try store.removePaths(["/tmp/cache-a"]))
        #expect(afterRemove.readyCandidates.isEmpty)
        #expect(afterRemove.reviewCandidates.count == 1)
        #expect(store.load()?.candidates.count == 1)
        #expect(afterRemove.agentSummary == "250 MB safe caches and 4 GB local models.", "an agent's words stay as written")
    }

    @Test func ownSummaryFollowsRemovedItems() {
        let candidates = [("/tmp/a", Int64(1_000_000)), ("/tmp/b", 2_000_000)].map { path, size in
            AuditCandidate(
                path: path, title: path, detail: "", category: "Test", sizeBytes: size,
                tier: .readyToClean, origin: .deterministic, moduleID: "system-cache")
        }
        let snapshot = PassiveAuditSnapshot(
            machineName: "Test-Mac",
            agentSummary: PassiveAuditSnapshot.deterministicSummary(for: candidates), candidates: candidates)
        let after = snapshot.removing(paths: ["/tmp/a"])
        #expect(after.agentSummary == "\(Int64(2_000_000).formattedFileSize) ready to clean safely.")
        #expect(after.removing(paths: ["/tmp/b"]).agentSummary?.hasPrefix("Your Mac looks clean") == true)
    }

    /// Earlier versions saved totals that no longer matched the items beside them.
    @Test func loadingRepairsAnOutdatedSummaryButKeepsAnAgentsWords() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-summary")
        let store = PassiveAuditCacheStore(fileURL: tempDir.url.appending(path: "audit-cache.json"))
        let candidate = AuditCandidate(
            path: "/tmp/a", title: "a", detail: "", category: "Test", sizeBytes: 2_000_000,
            tier: .readyToClean, origin: .deterministic, moduleID: "system-cache")
        for (provider, expected) in [
            (nil, "\(Int64(2_000_000).formattedFileSize) ready to clean safely."),
            ("Claude CLI", "9 GB ready to clean safely.")
        ] {
            try store.save(PassiveAuditSnapshot(
                machineName: "Test-Mac", agentProvider: provider,
                agentSummary: "9 GB ready to clean safely.", candidates: [candidate]))
            #expect(store.load()?.agentSummary == expected)
        }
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

    private func candidate(
        _ path: String, module: String = "large-files", moduleName: String? = nil
    ) -> AuditCandidate {
        AuditCandidate(
            path: path, title: "Title", detail: "Detail", category: "Other", sizeBytes: 1_024,
            tier: .needsReview, origin: .deterministic, moduleID: module, moduleName: moduleName)
    }

    private func ready(_ path: String, module: String, size: Int64 = 1_024, name: String? = nil) -> AuditCandidate {
        AuditCandidate(
            path: path, title: "Title", detail: "Detail", category: "Other", sizeBytes: size,
            tier: .readyToClean, origin: .deterministic, moduleID: module, moduleName: name)
    }

    @Test func readyFindingsMustPassTheCleanupChecks() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let checker = SafetyChecker(userRules: UserProtectionRules(
            ignoreContents: "", protectContents: "", homeURL: FileManager.default.homeDirectoryForCurrentUser))
        let cache = ready(home + "/Library/Caches/com.example.app", module: "system-cache")
        #expect(cache.verifyingReadiness(with: checker).tier == .readyToClean)

        for path in ["/.bun/install/cache", "/.cargo/registry"] {
            let package = ready(home + path, module: "ai-analysis").verifyingReadiness(with: checker)
            #expect(package.tier == .needsReview)
            #expect(package.detail.contains("Package Managers"))
            #expect(package.destinationFeature == Feature.devTools.rawValue)
            #expect(!package.isDirectlyCleanable)
        }
        // The Queue has no way to clean this module, and never cleans a protected path.
        #expect(ready(home + "/x", module: "package-managers").verifyingReadiness(with: checker).tier == .needsReview)
        #expect(ready(home + "/.ssh", module: "system-cache").verifyingReadiness(with: checker).tier == .needsReview)
    }

    @Test func oneCleanTakesOnlyWhatTheLimitAllows() {
        var limits = DeletionGuard()
        limits.maxTotalSize = 100
        func sizes(_ values: [Int64]) -> [Int64] {
            limits.batch(from: values.map { ready("/c/\($0)", module: "system-cache", size: $0) }).map(\.sizeBytes)
        }
        #expect(sizes([10, 20, 30]) == [30, 20, 10])
        #expect(sizes([150, 60, 50, 25]) == [60, 25])
        #expect(sizes([150, 95]) == [95])
        #expect(sizes([150]).isEmpty)
        #expect(sizes([]).isEmpty)
    }

    @Test func manyFindingsOfOneKindShareARow() {
        let many = (0..<8).map { ready("/t/\($0)", module: "system-cache", size: 10, name: "Temporary Files") }
        let few = (0..<2).map { ready("/c/\($0)", module: "system-cache", size: 50, name: "User Caches") }
        let groups = AuditCandidateGroup.groups(of: many + few)
        #expect(groups.map(\.candidates.count) == [8, 1, 1])
        #expect(groups.map(\.isCollapsed) == [true, false, false])
        #expect(Set(groups.map(\.id)).count == 3)
    }

    @Test func claudeRunsWithoutToolsOrUserMCPServers() throws {
        let arguments = AutonomousDiskAuditor.claudeArguments(prompt: "PROMPT")
        let tools = try #require(arguments.firstIndex(of: "--tools"))
        #expect(arguments[tools + 1] == "")
        #expect(arguments.contains("--strict-mcp-config"))
        #expect(arguments.contains("--no-session-persistence"))
        #expect(arguments.last == "PROMPT")
    }

    @Test func codexAuditsCannotReadFiles() {
        let arguments = AutonomousDiskAuditor.codexArguments(
            prompt: "PROMPT", schema: URL(filePath: "/tmp/schema"), output: URL(filePath: "/tmp/output"))
        #expect(arguments.contains("--ignore-user-config"))
        #expect(arguments.contains("--ephemeral"))
        for feature in ["shell_tool", "view_image", "apps"] {
            #expect(arguments.contains("features.\(feature)=false"))
        }
        #expect(arguments.last == "PROMPT")
    }

    @Test func exhaustedReconnaissanceReportsWhatItDidNotMeasure() async throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-recon-budget")
        let cache = tempDir.url.appending(path: "Library/Caches/Big")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(count: 8_192).write(to: cache.appending(path: "blob"))

        let auditor = AutonomousDiskAuditor(
            homeDirectory: tempDir.url, minimumInterestingBytes: 1_024, reconnaissanceBudget: 0)
        let output = await auditor.audit(knownPaths: [], includeAgent: false)
        #expect(output.candidates.isEmpty)
        #expect(output.warnings.contains { $0.contains("ran out of time") && $0.contains("Caches") })
    }

    @Test func reconnaissanceReportsWhatItCouldNotRead() async throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-recon-unreadable")
        let locked = tempDir.url.appending(path: "Library/Caches/Big/locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }

        let output = await AutonomousDiskAuditor(homeDirectory: tempDir.url)
            .audit(knownPaths: [], includeAgent: false)
        #expect(output.warnings.contains { $0.contains("could not read everything") && $0.contains("Big") })
        #expect(!output.warnings.contains { $0.contains("ran out of time") })
    }

    @Test func reconnaissanceReportsTheItemCap() async throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-recon-cap")
        for index in 0..<81 {
            try FileManager.default.createDirectory(
                at: tempDir.url.appending(path: "Downloads/item-\(index)"), withIntermediateDirectories: true)
        }
        let output = await AutonomousDiskAuditor(homeDirectory: tempDir.url)
            .audit(knownPaths: [], includeAgent: false)
        #expect(output.warnings.contains("Reconnaissance checked 80 of 81 items in Downloads."))
    }

    @Test func cachedAuditWithoutAgentCannotServeAnAgentRequest() {
        let plain = PassiveAuditSnapshot(candidates: [])
        let agent = PassiveAuditSnapshot(agentProvider: "Claude CLI", candidates: [])
        #expect(PassiveAuditService.canServe(plain, includeAgent: false, maxAge: 60))
        #expect(!PassiveAuditService.canServe(plain, includeAgent: true, maxAge: 60))
        #expect(PassiveAuditService.canServe(agent, includeAgent: true, maxAge: 60))
        let stale = PassiveAuditSnapshot(
            generatedAt: Date(timeIntervalSinceNow: -120), agentProvider: "Claude CLI", candidates: [])
        #expect(!PassiveAuditService.canServe(stale, includeAgent: true, maxAge: 60))
    }

    @Test func protectedAndIgnoredFindingsLeaveTheAudit() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-user-ruled")
        let home = tempDir.url
        try "~/keep\n".write(to: home.appending(path: ".macsweepprotect"), atomically: true, encoding: .utf8)
        try "~/ignored\n".write(to: home.appending(path: ".macsweepignore"), atomically: true, encoding: .utf8)
        let paths = ["keep/models", "ignored", "other"].map { home.appending(path: $0).path }
        let kept = PassiveAuditService.excludingUserRuled(
            paths.map { candidate($0) }, rules: UserProtectionRules.load(homeURL: home))
        #expect(kept.map(\.path) == [paths[2]])
    }

    @Test func protectExpandsTildeAgainstTheServiceHome() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-protect-tilde")
        let store = PassiveAuditCacheStore(fileURL: tempDir.url.appending(path: "audit-cache.json"))
        try store.save(PassiveAuditSnapshot(candidates: [candidate(tempDir.url.appending(path: "keep").path)]))
        let updated = try PassiveAuditService(cacheStore: store, homeDirectory: tempDir.url)
            .protectPathForever("~/keep")
        #expect(updated?.candidates.isEmpty == true)
        let rules = try String(contentsOf: tempDir.url.appending(path: ".macsweepprotect"), encoding: .utf8)
        #expect(rules.contains("~/keep"))
    }

    @Test func unreadableProtectionFileIsNeverOverwritten() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-protect-unreadable")
        let file = tempDir.url.appending(path: ".macsweepprotect")
        let original = Data([0x7E, 0x2F, 0xFF, 0xFE, 0x0A])
        try original.write(to: file)
        let store = PassiveAuditCacheStore(fileURL: tempDir.url.appending(path: "audit-cache.json"))
        #expect(throws: (any Error).self) {
            _ = try PassiveAuditService(cacheStore: store, homeDirectory: tempDir.url).protectPathForever("~/new")
        }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func protectReportsACacheThatStillHoldsThePath() throws {
        let tempDir = try TempTestDirectory(prefix: "macsweep-protect-cache-failure")
        let folder = tempDir.url.appending(path: "cache")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = PassiveAuditCacheStore(fileURL: folder.appending(path: "audit-cache.json"))
        let target = tempDir.url.appending(path: "keep").path
        try store.save(PassiveAuditSnapshot(candidates: [candidate(target)]))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        #expect(throws: PassiveAuditCacheError.self) {
            _ = try PassiveAuditService(cacheStore: store, homeDirectory: tempDir.url).protectPathForever(target)
        }
        let rules = try String(contentsOf: tempDir.url.appending(path: ".macsweepprotect"), encoding: .utf8)
        #expect(rules.contains("~/keep"))
    }

    private func service(in temp: borrowing TempTestDirectory) -> PassiveAuditService {
        PassiveAuditService(
            cacheStore: PassiveAuditCacheStore(fileURL: temp.url.appending(path: "audit-cache.json")),
            homeDirectory: temp.url)
    }

    @Test func filesCleanedDuringAnAuditStayOutOfIt() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-audit-race")
        var service = service(in: temp)
        let history = CleanupHistoryStore(inMemory: true)
        service.cleanupHistory = history
        func item(_ name: String) -> CleanupItem {
            CleanupItem(
                id: UUID(), path: temp.url.appending(path: name), size: 1, type: .file, module: "m", moduleName: "M")
        }
        let cleaned = CleanupResult(itemsProcessed: 1, bytesFreed: 1)
        history.record(items: [item("back-again")], result: cleaned)
        let start = Date()
        history.record(items: [item("cleaned")], result: CleanupResult(itemsProcessed: 1, bytesFreed: 1))
        history.recordFailure(items: [item("failed")], error: CocoaError(.fileNoSuchFile))

        let names = ["cleaned", "failed", "back-again"]
        let snapshot = PassiveAuditSnapshot(candidates: names.map { candidate(temp.url.appending(path: $0).path) })
        let kept: [String?] = names.dropFirst().map { temp.url.appending(path: $0).path }
        try await lastScanStore { lastScan in
            let saved = service.commit(snapshot, startedAt: start, lastScanStore: lastScan)
            #expect(saved.candidates.map(\.path) == kept)
            #expect(service.cacheStore.load()?.candidates.map(\.path) == kept)
        }
    }

    @Test func agentPromptHoldsOnlyPathsAndSizes() {
        let prompt = AutonomousDiskAuditor.makeAuditPrompt(directories: [
            .init(path: "/Users/me/Library/Caches/Big", sizeBytes: 2_048, lastModified: Date(timeIntervalSince1970: 0))
        ])
        let line = prompt.split(separator: "\n").last.map(String.init)
        #expect(line == "- /Users/me/Library/Caches/Big | size=\(Int64(2_048).formattedFileSize)")
        #expect(!prompt.contains("sample") && !prompt.contains("1970"))
    }

    @Test func cachedAuditFollowsRulesAddedAfterItWasSaved() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-cached-rules")
        let service = service(in: temp)
        let paths = ["keep/models", "other"].map { temp.url.appending(path: $0).path }
        try service.cacheStore.save(PassiveAuditSnapshot(candidates: paths.map { candidate($0) }))
        try "~/keep\n".write(
            to: temp.url.appending(path: ".macsweepprotect"), atomically: true, encoding: .utf8)
        let served = await service.loadOrAudit(includeAgent: false, maxAge: 3_600)
        #expect(served.candidates.map(\.path) == [paths[1]])
    }

    @Test func unreadableRulesAreReportedOnceAndClearWhenFixed() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-rule-warning")
        let service = service(in: temp)
        let rules = temp.url.appending(path: ".macsweepprotect")
        try Data([0xFF, 0xFE, 0x0A]).write(to: rules)
        let snapshot = PassiveAuditSnapshot(
            candidates: [candidate(temp.url.appending(path: "a").path)], warnings: ["Other"])

        let once = service.applyingCurrentRules(snapshot)
        #expect(once.candidates.count == 1)
        #expect(once.warnings.count == 2)
        #expect(once.warnings.last?.contains("Protection rules could not be read") == true)
        #expect(service.applyingCurrentRules(once).warnings == once.warnings)

        try FileManager.default.removeItem(at: rules)
        #expect(service.applyingCurrentRules(once).warnings == ["Other"])
    }

    @Test func protectingAgainOverridesALaterException() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-reprotect")
        let file = temp.url.appending(path: ".macsweepprotect")
        try "# Mine\n~/keep\n!~/keep\n".write(to: file, atomically: true, encoding: .utf8)
        let service = service(in: temp)
        _ = try service.protectPathForever("~/keep")

        let target = temp.url.appending(path: "keep").path
        let decision = UserProtectionRules.load(homeURL: temp.url).decision(for: target)
        guard case .protected = decision else {
            Issue.record("The path is still not protected")
            return
        }
        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(contents.hasPrefix("# Mine\n~/keep\n!~/keep\n"))
        _ = try service.protectPathForever("~/keep")
        #expect(try String(contentsOf: file, encoding: .utf8) == contents)
    }

    @Test func protectingAFolderRemovesWhatItContains() throws {
        let temp = try TempTestDirectory(prefix: "macsweep-protect-folder")
        let service = service(in: temp)
        let paths = ["keep", "keep/models/a", "keep-2"].map { temp.url.appending(path: $0).path }
        let snapshot = PassiveAuditSnapshot(candidates: paths.map { candidate($0) })
        try service.cacheStore.save(snapshot)
        #expect(try service.protectPathForever(paths[0])?.candidates.map(\.path) == [paths[2]])
    }

    private func lastScanStore(_ body: (LastScanStore) async throws -> Void) async throws {
        let defaults = InMemoryDefaults()
        try await body(LastScanStore(defaults: defaults, legacyDefaults: defaults))
    }

    @Test func auditThatCannotBeSavedSaysSo() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-save-failure")
        // A file where the cache folder belongs makes every save fail.
        let blocker = temp.url.appending(path: "blocked")
        try Data().write(to: blocker)
        let service = PassiveAuditService(
            cacheStore: PassiveAuditCacheStore(fileURL: blocker.appending(path: "audit-cache.json")),
            homeDirectory: temp.url)
        try await lastScanStore { lastScan in
            let saved = service.commit(PassiveAuditSnapshot(candidates: []), lastScanStore: lastScan)
            #expect(saved.warnings.contains { $0.contains("could not be saved") })
        }
    }

    @Test func cancelledAuditKeepsTheSavedOne() async throws {
        let temp = try TempTestDirectory(prefix: "macsweep-cancelled-audit")
        let service = service(in: temp)
        let path = temp.url.appending(path: "a").path
        try service.cacheStore.save(PassiveAuditSnapshot(candidates: [candidate(path)]))
        try await lastScanStore { lastScan in
            let warnings = await withTaskGroup(of: [String].self) { group in
                group.cancelAll()
                group.addTask {
                    service.commit(PassiveAuditSnapshot(candidates: []), lastScanStore: lastScan).warnings
                }
                return await group.next() ?? []
            }
            #expect(warnings.contains { $0.contains("cancelled") })
            #expect(service.cacheStore.load()?.candidates.map(\.path) == [path])
            #expect(lastScan.lastScan == nil)
        }
    }

    @Test func cleanupItemsKeepTheirModuleName() throws {
        let named = candidate("/tmp/a", module: "cloud-cleanup", moduleName: "Cloud Cleanup")
        let decoded = try JSONDecoder().decode(AuditCandidate.self, from: JSONEncoder().encode(named))
        #expect(decoded.toCleanupItem()?.moduleName == "Cloud Cleanup")
        #expect(candidate("/tmp/a").toCleanupItem()?.moduleName == "Title")
    }

    @Test(arguments: [1, 2]) func cacheWrittenUnderOlderRulesIsDiscarded(schemaVersion: Int) throws {
        let temp = try TempTestDirectory(prefix: "macsweep-old-cache")
        let store = PassiveAuditCacheStore(fileURL: temp.url.appending(path: "audit-cache.json"))
        try store.save(PassiveAuditSnapshot(
            schemaVersion: schemaVersion, candidates: [candidate("/tmp/a", module: "cloud-cleanup")]))
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(store.load() == nil)
    }

    @Test func onlyPathsWithoutAFailureCountAsCleaned() throws {
        let items = ["/tmp/ok", "/tmp/failed"].compactMap { candidate($0).toCleanupItem() }
        try #require(items.count == 2)
        let result = CleanupResult(
            itemsProcessed: 1, bytesFreed: 1_024,
            errors: [CleanupError(path: items[1].path, message: "Denied")])
        #expect(PassiveAuditService.cleanedPaths(items: items, result: result) == ["/tmp/ok"])
    }

    @Test func inlineInspectionReportsModulesThatCouldNotBeScanned() {
        #expect(AssistantInlineInspection().failureSummary == nil)
        let partial = AssistantInlineInspection(failures: [
            ModuleScanFailure(moduleID: "broken", moduleName: "Broken", message: "Denied")
        ])
        #expect(partial.failureSummary?.contains("incomplete") == true)
        #expect(partial.failureSummary?.contains("Broken") == true)
    }
}
