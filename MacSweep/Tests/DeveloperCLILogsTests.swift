import Darwin
import Foundation
import os
import Testing

@testable import MacSweepCore

final class DeveloperCLILogsTests {
    let temp: TempTestDirectory
    let home: URL
    let reference = Date(timeIntervalSince1970: 1_800_000_000)
    init() throws {
        temp = try TempTestDirectory(prefix: "GcloudRetention")
        home = temp.url.resolvingSymlinksInPath()
    }
    private func log(_ name: String = "12.30.00.123456.log", age: Double = 31, size: Int = 4096) throws -> URL {
        let path = home.appendingPathComponent(".config/gcloud/logs/2026.01.01/\(name)")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: size).write(to: path)
        try FileManager.default.setAttributes(
            [.modificationDate: reference.addingTimeInterval(-age * 86_400)], ofItemAtPath: path.path)
        return path
    }
    private func module() -> DeveloperCLILogsModule {
        var module = DeveloperCLILogsModule()
        module.homeDirectory = home
        module.now = { self.reference }
        module.retention.retainedBytes = 0
        module.processSnapshot = { DevProcessSnapshot() }
        return module
    }
    private func writer(_ path: URL) -> DevProcessJob {
        DevProcessJob(
            identity: DevProcessIdentity(pid: 4321, seconds: 1, microseconds: 0, executable: "/tools/python3"),
            parentPID: 1, directory: home, arguments: ["python3"], openFiles: [path], sharedDependencies: [],
            inspectionIssue: nil)
    }
    @Test func exactLogAllowlistPreservesCredentialAndConfigurationSiblings() async throws {
        let eligible = try log()
        let unexpected = try log("credentials.db")
        let adjacent = home.appendingPathComponent(".config/gcloud/credentials.db")
        try Data("secret".utf8).write(to: adjacent)
        let config = home.appendingPathComponent(".config/gcloud/configurations")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("account".utf8).write(to: config.appendingPathComponent("config_default"))
        let module = module()
        #expect(DeveloperCLILogsModule.isLogPath(eligible, home: home))
        let validation = SafetyChecker().validateForCleanup(eligible, moduleID: module.id, itemType: .file)
        #expect(validation.isSafe, Comment(rawValue: validation.reason ?? ""))
        let items = try await module.scan()
        try #require(items.count == 1)
        #expect(items[0].path == eligible)
        #expect(items[0].managedCleanupReceipt?.preview.contains("gcloud") == true)
        let result = try await module.clean(items: items, dryRun: false)
        #expect(result.itemsProcessed == 1)
        #expect(!FileManager.default.fileExists(atPath: eligible.path))
        #expect(FileManager.default.fileExists(atPath: unexpected.path))
        #expect(try Data(contentsOf: adjacent) == Data("secret".utf8))
        #expect(FileManager.default.fileExists(atPath: config.path))
    }
    @Test func ageBoundaryAndRetainedSizeAreConservative() async throws {
        let boundary = try log(age: 30)
        let recent = try log("12.30.01.123456.log", age: 1)
        let old = try log("12.30.02.123456.log", age: 31)
        var module = module()
        let items = try await module.scan()
        #expect(items.first { $0.path == boundary }?.managedCleanupReceipt?.isEligible == false)
        #expect(items.first { $0.path == recent }?.managedCleanupReceipt?.isEligible == false)
        #expect(items.first { $0.path == old }?.managedCleanupReceipt?.isEligible == true)
        module.retention.retainedBytes = 20_000
        #expect(try await module.scan().allSatisfy { $0.managedCleanupReceipt?.isEligible == false })
    }
    @Test func activeWriterBeforeOrAfterScanRetainsLog() async throws {
        let path = try log()
        var module = module()
        let items = try await module.scan()
        module.processSnapshot = { DevProcessSnapshot(jobs: [self.writer(path)]) }
        let active = try await module.scan()
        #expect(active[0].cleanupReviewReason?.contains("PID 4321") == true)
        #expect(try await module.clean(items: items, dryRun: false).itemsProcessed == 0)
        #expect(FileManager.default.fileExists(atPath: path.path))
    }
    @Test func changedFileAndSymlinkReplacementAreRejected() async throws {
        let path = try log()
        let module = module()
        let items = try await module.scan()
        try Data("written since preview".utf8).write(to: path)
        #expect(try await module.clean(items: items, dryRun: false).itemsProcessed == 0)
        _ = try log()
        let fresh = try await module.scan()
        let protected = home.appendingPathComponent("credentials.db")
        try Data("keep".utf8).write(to: protected)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: protected)
        #expect(try await module.clean(items: fresh, dryRun: false).itemsProcessed == 0)
        #expect(try Data(contentsOf: protected) == Data("keep".utf8))
    }
    @Test func symlinkRootAndHardlinkedCredentialFixturesAreNotScanned() async throws {
        let path = try log()
        let secret = home.appendingPathComponent("credentials.db")
        try FileManager.default.linkItem(at: path, to: secret)
        let module = module()
        #expect(try await module.scan().isEmpty)
        let saved = home.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: module.root, to: saved)
        try FileManager.default.createSymbolicLink(at: module.root, withDestinationURL: saved)
        do {
            _ = try await module.scan()
            Issue.record("Symlink log root must fail")
        } catch {}
        #expect(FileManager.default.fileExists(atPath: secret.path))
    }
    @Test func cleaningManyLogsDoesNotInspectProcessesForEachOne() async throws {
        for second in 10..<22 { _ = try log("12.30.\(second).123456.log") }
        let inspections = OSAllocatedUnfairLock(initialState: 0)
        var module = module()
        let items = try await module.scan()
        module.processSnapshot = {
            inspections.withLock { $0 += 1 }
            return DevProcessSnapshot()
        }
        #expect(try await module.clean(items: items, dryRun: false).itemsProcessed == 12)
        #expect(inspections.withLock { $0 } < 12)
    }
    @Test func dryRunAndPartialFailuresReportOnlyCompletedFiles() async throws {
        let first = try log()
        let second = try log("12.30.02.123456.log")
        var module = module()
        let items = try await module.scan()
        #expect(try await module.clean(items: items, dryRun: true).itemsProcessed == 2)
        #expect(FileManager.default.fileExists(atPath: first.path))
        module.remove = { path in
            if path == second { throw DevArtifactSafetyError("fixture failure") }
            try FileManager.default.removeItem(at: path)
        }
        let result = try await module.clean(items: items, dryRun: false)
        #expect(result.itemsProcessed == 1)
        #expect(result.bytesFreed == 4096)
        #expect(result.errors.count == 1)
        #expect(FileManager.default.fileExists(atPath: second.path))
    }
    @Test func onlyOpenFilesInsideTheTargetCountAsUse() async throws {
        let path = try log()
        var module = module()
        // macOS agents keep the home and Library folders open to watch them.
        module.processSnapshot = {
            DevProcessSnapshot(jobs: [self.writer(self.home), self.writer(path.deletingLastPathComponent())])
        }
        #expect(try #require(await module.scan().first).cleanupReviewReason == nil)

        let snapshot = DevProcessSnapshot(jobs: [writer(path)])
        func blocked(_ target: URL) -> Bool { !ManagedCleanupEvidence.blockers(snapshot, path: target).isEmpty }
        #expect(blocked(path))
        #expect(blocked(path.deletingLastPathComponent()))
        #expect(blocked(home))
        #expect(!blocked(URL(filePath: path.path + ".old")))
        #expect(!blocked(URL(filePath: String(path.path.dropLast(4)))))
        #expect(snapshot.blockers(target: path, project: path).count == 1)
        #expect(
            DevProcessSnapshot(jobs: [writer(path.deletingLastPathComponent())])
                .blockers(target: path, project: path).isEmpty)
    }

    @Test func pathsInArgumentsCoverEverythingInsideThem() throws {
        let path = try log()
        func blockers(argument: String) -> Int {
            let job = DevProcessJob(
                identity: DevProcessIdentity(pid: 4321, seconds: 1, microseconds: 0, executable: "/tools/python3"),
                parentPID: 1, directory: URL(filePath: "/"), arguments: ["python3", argument], openFiles: [],
                sharedDependencies: [], inspectionIssue: nil)
            return ManagedCleanupEvidence.blockers(DevProcessSnapshot(jobs: [job]), path: path).count
        }
        #expect(blockers(argument: path.path) == 1)
        #expect(blockers(argument: path.deletingLastPathComponent().path) == 1)
        #expect(blockers(argument: "/") == 0)
        #expect(blockers(argument: "/elsewhere") == 0)
    }

    @Test func homeFolderInArgumentsDoesNotCoverEverythingInIt() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cache = home.appendingPathComponent(".fixture-cache/data")
        func blocked(_ argument: URL, _ target: URL) -> [Bool] {
            let job = DevProcessJob(
                identity: DevProcessIdentity(pid: 4321, seconds: 1, microseconds: 0, executable: "/tools/updater"),
                parentPID: 1, directory: URL(filePath: "/"), arguments: ["updater", argument.path], openFiles: [],
                sharedDependencies: [], inspectionIssue: nil)
            let snapshot = DevProcessSnapshot(jobs: [job])
            return [
                !ManagedCleanupEvidence.blockers(snapshot, path: target).isEmpty,
                !snapshot.blockers(target: target, project: target).isEmpty,
            ]
        }
        #expect(blocked(home, cache) == [false, false])
        #expect(blocked(home.deletingLastPathComponent(), cache) == [false, false])
        #expect(blocked(home, home) == [true, true])
        #expect(blocked(cache.deletingLastPathComponent(), cache) == [true, true])
        #expect(blocked(cache, cache.deletingLastPathComponent()) == [true, true])
    }

    @Test func deletedWorkingFoldersStillFindTheProjectAroundThem() throws {
        let project = home.appendingPathComponent("project")
        let shared = home.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: project.appendingPathComponent("package.json"))
        try FileManager.default.createSymbolicLink(
            at: project.appendingPathComponent("node_modules"), withDestinationURL: shared)
        var cache: [String: [URL]] = [:]
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        let targets = try DevProcessActivity.dependencyTargets(
            project.appendingPathComponent("apps/deleted"), cache: &cache, deadline: deadline)
        #expect(targets.map(\.lastPathComponent) == ["shared"])

        // An unreadable folder outside an app container is still a gap.
        let locked = home.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o700) }
        #expect(throws: (any Error).self) {
            try DevProcessActivity.dependencyTargets(locked, cache: &cache, deadline: deadline)
        }
    }

    @Test func runningProcessWithAReplacedExecutableCanBeInspected() throws {
        let tool = home.appendingPathComponent("replaced-tool")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // A copy of an Apple tool is refused at launch unless it is signed again.
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: tool)
        let sign = try Process.run(URL(filePath: "/usr/bin/codesign"), arguments: ["-f", "-s", "-", tool.path])
        sign.waitUntilExit()
        let process = try Process.run(tool, arguments: ["30"])
        defer { process.terminate() }
        try FileManager.default.removeItem(at: tool)
        let identity = try #require(DevProcessActivity.identity(for: process.processIdentifier))
        #expect(identity.executable == "/replaced-tool")
    }

    @Test func heldLockIsVisibleAndProtectsOldLog() async throws {
        let path = try log()
        let descriptor = open(path.path, O_RDONLY)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        let module = module()
        let items = try await module.scan()
        let item = try #require(items.first)
        #expect(item.cleanupReviewReason?.contains("locked") == true)
        #expect(try await module.clean(items: items, dryRun: false).itemsProcessed == 0)
        #expect(FileManager.default.fileExists(atPath: path.path))
    }

    @Test func realHomeSafetyScopeAllowsOnlyExactLogsAfterUserRules() {
        let real = FileManager.default.homeDirectoryForCurrentUser
        let good = real.appendingPathComponent(".config/gcloud/logs/2026.01.01/12.30.00.123456.log")
        let bad = real.appendingPathComponent(".config/gcloud/credentials.db")
        #expect(DeveloperCLILogsModule.isLogPath(good))
        #expect(SafetyChecker().validateForCleanup(good, moduleID: "developer-cli-logs", itemType: .file).isSafe)
        #expect(!SafetyChecker().validateForCleanup(bad, moduleID: "developer-cli-logs", itemType: .file).isSafe)
        #expect(!SafetyChecker().validateForCleanup(good, moduleID: "ai-analysis", itemType: .file).isSafe)
    }
}
