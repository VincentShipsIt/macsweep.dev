import Foundation
import Testing
@testable import MacSweepCore

@MainActor
struct BackgroundAuditTests {
    private final class Recorder {
        var agentFlags: [Bool] = []
        var notified: [Int64] = []
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let recorder = Recorder()

    private func withAudit(
        cachedAge: TimeInterval? = nil, cachedProvider: String? = nil, readyBytes: Int64 = 0,
        body: (inout BackgroundAudit, UserDefaults) async -> Void
    ) async throws {
        let suite = "macsweep-background-audit-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = recorder, start = start
        let cached = cachedAge.map {
            PassiveAuditSnapshot(generatedAt: start - $0, agentProvider: cachedProvider, candidates: [])
        }
        let found = PassiveAuditSnapshot(candidates: [
            AuditCandidate(
                path: "/tmp/cache", title: "Cache", detail: "", category: "Caches", sizeBytes: readyBytes,
                tier: .readyToClean, origin: .deterministic, moduleID: "system-cache")
        ])
        var audit = BackgroundAudit(
            defaults: defaults, now: { start }, hasFullDiskAccess: { true }, cachedSnapshot: { cached },
            runAudit: { recorder.agentFlags.append($0); return found }, isAppOpen: { false },
            notificationInterval: { 7 * 86_400 }, notify: { recorder.notified.append($0); return true })
        await body(&audit, defaults)
    }

    @Test func withoutFullDiskAccessNothingIsScanned() async throws {
        try await withAudit { audit, _ in
            audit.hasFullDiskAccess = { false }
            #expect(await audit.run() == .needsFullDiskAccess)
            #expect(recorder.agentFlags.isEmpty)
        }
    }

    @Test func agentStaysOffUntilTurnedOn() async throws {
        try await withAudit { audit, _ in
            #expect(await audit.run() == .audited(includedAgent: false, notified: false))
            #expect(recorder.agentFlags == [false])
        }
    }

    @Test func recentAuditIsKeptAndAnOldOneIsReplaced() async throws {
        try await withAudit(cachedAge: 4 * 3600) { audit, _ in #expect(await audit.run() == .stillFresh) }
        try await withAudit(cachedAge: 6 * 3600) { audit, _ in
            #expect(await audit.run() == .audited(includedAgent: false, notified: false))
        }
        // A saved audit dated in the future must not block every later run.
        try await withAudit(cachedAge: -86_400) { audit, _ in #expect(await audit.run() != .stillFresh) }
    }

    @Test func agentRunsAtMostDailyAndItsFindingsAreNotReplaced() async throws {
        try await withAudit(cachedAge: 6 * 3600, cachedProvider: "Claude CLI") { audit, defaults in
            defaults.set(true, forKey: BackgroundAudit.includeAgentKey)
            #expect(await audit.run() == .audited(includedAgent: true, notified: false))
            #expect(await audit.run() == .stillFresh)
            let later = start + 24 * 3600
            audit.now = { later }
            #expect(await audit.run() == .audited(includedAgent: true, notified: false))
            #expect(recorder.agentFlags == [true, true])
        }
    }

    @Test func failedAgentPassFallsBackToPlainAudits() async throws {
        try await withAudit(cachedAge: 6 * 3600) { audit, defaults in
            defaults.set(true, forKey: BackgroundAudit.includeAgentKey)
            defaults.set(start - 6 * 3600, forKey: BackgroundAudit.lastAgentAttemptKey)
            #expect(await audit.run() == .audited(includedAgent: false, notified: false))
        }
    }

    @Test func notifiesOncePerIntervalAndOnlyWhenTheAppIsClosed() async throws {
        try await withAudit(readyBytes: 200_000_000) { audit, _ in
            audit.isAppOpen = { true }
            #expect(await audit.run() == .audited(includedAgent: false, notified: false))
            audit.isAppOpen = { false }
            #expect(await audit.run() == .audited(includedAgent: false, notified: true))
            #expect(await audit.run() == .audited(includedAgent: false, notified: false))
            #expect(recorder.notified == [200_000_000])
        }
    }

    @Test func refusedNotificationIsTriedAgain() async throws {
        try await withAudit(readyBytes: 200_000_000) { audit, defaults in
            audit.notify = { _ in false }
            #expect(await audit.run() == .audited(includedAgent: false, notified: false))
            #expect(defaults.object(forKey: BackgroundAudit.lastNotificationKey) == nil)
        }
    }

    /// launchd runs exactly what this file says, and a typo in it fails silently.
    @Test func launchAgentStartsTheAuditAndNothingElse() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "LaunchAgents/\(BackgroundAudit.plistName)")
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(BackgroundAudit.plistName == "\(plist["Label"] as? String ?? "").plist")
        #expect(plist["BundleProgram"] as? String == "Contents/MacOS/MacSweep")
        #expect(plist["ProgramArguments"] as? [String] == ["MacSweep", BackgroundAudit.launchArgument])
        #expect(plist["RunAtLoad"] == nil)
    }

    @Test func agentToolsGetAPathThatFindsTheirOwnFolder() async throws {
        let folder = try TempTestDirectory(prefix: "macsweep-agent-cli")
        let helper = folder.url.appending(path: "macsweep-fake-node")
        let tool = folder.url.appending(path: "claude")
        try "#!/bin/sh\necho found\n".write(to: helper, atomically: true, encoding: .utf8)
        try "#!/usr/bin/env macsweep-fake-node\n".write(to: tool, atomically: true, encoding: .utf8)
        for file in [helper, tool] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let result = try await AgentCLI.run(executable: tool.path, arguments: [], timeout: 10)
        #expect(result.output == "found\n")
    }
}
