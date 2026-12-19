import Testing
import Foundation
@testable import MacSweepCore

/// Correctness coverage for LargeFilesModule after the O(files × depth) sizing
/// rewrite. The scan now sizes every directory once (folding each file into its
/// ancestors) instead of re-walking each subtree via `DiskAnalyzer.directorySize`
/// at every level. These tests prove the surfaced set and the reported sizes are
/// unchanged: folders are surfaced by their FULL subtree size (deep files
/// included), a surfaced folder swallows its children, and the size a folder
/// reports equals `DiskAnalyzer.directorySize` exactly.
final class LargeFilesModuleTests {
    private let temp: TempTestDirectory
    private let root: URL

    // Comfortably clear of filesystem block rounding on both sides of the
    // threshold, so allocation-size padding can't flip a pass/fail.
    private let threshold: Int64 = 20_000
    private let bigBytes = 50_000
    private let tinyBytes = 1_000

    init() throws {
        temp = try TempTestDirectory(prefix: "MacSweepLargeFilesTests")
        root = temp.url
    }

    private func makeDir(_ relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ bytes: Int, to relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(count: bytes).write(to: url)
    }

    /// Builds the shared fixture tree:
    ///   loose.bin            large  → surfaced as a file (top-level, no folder to swallow it)
    ///   big/b1.bin           large  → big/ surfaced as a folder, b1 swallowed
    ///   heavy/sub/h1.bin     large  → heavy/ surfaced by a DEPTH-2 file, subtree swallowed
    ///   mid/m1.bin           tiny   → mid/ (and inner/) stay below threshold, surface nothing
    ///   mid/inner/i1.bin     tiny
    private func buildFixture() throws {
        try write(bigBytes, to: "loose.bin")
        try write(bigBytes, to: "big/b1.bin")
        try write(bigBytes, to: "heavy/sub/h1.bin")
        try write(tinyBytes, to: "mid/m1.bin")
        try write(tinyBytes, to: "mid/inner/i1.bin")
    }

    private func module(_ kind: LargeFilesModule.ScanKind) -> LargeFilesModule {
        var module = LargeFilesModule()
        module.threshold = threshold
        module.scanKind = kind
        module.searchPaths = [root]
        return module
    }

    private func names(_ items: [CleanupItem]) -> Set<String> {
        Set(items.map { $0.path.lastPathComponent })
    }

    @Test func bothModeSurfacesTopmostLargeFilesAndFolders() async throws {
        try buildFixture()

        let items = try await module(.both).scan()

        // loose.bin (file), big/ (folder), heavy/ (folder). The mid/ subtree is
        // under threshold and contributes nothing.
        #expect(names(items) == ["loose.bin", "big", "heavy"])

        // A surfaced folder swallows its descendants — the large child files must
        // NOT also appear (that would double-count bytes and trash the child after
        // the parent was already trashed).
        #expect(!names(items).contains("b1.bin"))
        #expect(!names(items).contains("h1.bin"))
        #expect(!names(items).contains("sub"))

        // Sorted by size, descending.
        #expect(items == items.sorted { $0.size > $1.size })

        // Types are correct.
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.path.lastPathComponent, $0) })
        #expect(byName["loose.bin"]?.type == .file)
        #expect(byName["big"]?.type == .directory)
        #expect(byName["heavy"]?.type == .directory)
    }

    @Test func surfacedFolderSizeMatchesDirectorySizeExactly() async throws {
        try buildFixture()

        let items = try await module(.both).scan()
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.path.lastPathComponent, $0) })

        // The whole point of the rewrite: the size the scan reports for a folder is
        // byte-for-byte what a full independent directorySize walk produces —
        // including the depth-2 file under heavy/sub.
        let heavySize = try await DiskAnalyzer.directorySize(at: root.appendingPathComponent("heavy"))
        let bigSize = try await DiskAnalyzer.directorySize(at: root.appendingPathComponent("big"))

        #expect(byName["heavy"]?.size == heavySize)
        #expect(byName["big"]?.size == bigSize)
        // heavy/ is sized entirely by its single deep file, so it must be > 0.
        #expect((byName["heavy"]?.size ?? 0) >= Int64(bigBytes))
    }

    @Test func foldersModeSurfacesOnlyFolders() async throws {
        try buildFixture()

        let items = try await module(.folders).scan()

        #expect(names(items) == ["big", "heavy"])
        #expect(items.allSatisfy { $0.type == .directory })
    }

    @Test func filesModeSurfacesLargeFilesAtEveryDepth() async throws {
        try buildFixture()

        let items = try await module(.files).scan()

        // With folders never surfaced, nothing gets swallowed, so every large file
        // is reported wherever it lives — including inside big/ and heavy/sub/.
        #expect(names(items) == ["loose.bin", "b1.bin", "h1.bin"])
        #expect(items.allSatisfy { $0.type == .file })
    }

    @Test func belowThresholdSubtreeSurfacesNothing() async throws {
        // Only the under-threshold mid/ subtree exists: no file and no folder
        // clears the bar, so the scan is empty — and the nested sizing (mid sizes
        // inner, inner sizes its file) must not accidentally surface anything.
        try write(tinyBytes, to: "mid/m1.bin")
        try write(tinyBytes, to: "mid/inner/i1.bin")

        let items = try await module(.both).scan()
        #expect(items.isEmpty)
    }

    @Test func visibleFolderIncludesHiddenDescendantsAndRespectsExcludedBoundaries() async throws {
        try write(bigBytes, to: "visible/.cache/deep/data.bin")
        try write(bigBytes, to: ".hidden-root/data.bin")
        try write(bigBytes, to: "excluded/data.bin")
        try write(bigBytes, to: "excluded-neighbor/data.bin")
        var scanner = module(.both)
        scanner.excludePaths = ["excluded"]

        let items = try await scanner.scan()

        #expect(names(items) == ["visible", "excluded-neighbor"])
        let visible = try #require(items.first { $0.path.lastPathComponent == "visible" })
        let expectedSize = try await DiskAnalyzer.directorySize(at: root.appending(path: "visible"))
        #expect(visible.size == expectedSize)
    }

    @Test func activityAgeCutoffsAreDeterministic() throws {
        let calendar = Calendar(identifier: .gregorian)
        let reference = try #require(calendar.date(from: DateComponents(
            year: 2026,
            month: 7,
            day: 14
        )))

        #expect(LargeFilesModule.ActivityAge.any.cutoffDate(relativeTo: reference, calendar: calendar) == nil)
        #expect(
            LargeFilesModule.ActivityAge.thirtyDays.cutoffDate(
                relativeTo: reference,
                calendar: calendar
            ) == calendar.date(byAdding: .day, value: -30, to: reference)
        )
        #expect(
            LargeFilesModule.ActivityAge.oneYear.cutoffDate(
                relativeTo: reference,
                calendar: calendar
            ) == calendar.date(byAdding: .day, value: -365, to: reference)
        )
    }

    @Test func userProtectedFolderIsSurfacedAsReviewOnly() async throws {
        try write(bigBytes, to: "protected/artifact.bin")
        var module = module(.folders)
        module.searchPaths = [root]

        let rules = UserProtectionRules(
            ignoreContents: "",
            protectContents: root.appending(path: "protected").path,
            homeURL: root
        )
        module.rules = { rules }

        let items = try await module.scan()
        let protected = try #require(items.first { $0.path.lastPathComponent == "protected" })
        #expect(protected.cleanupReviewReason?.contains(UserProtectionRules.protectFilename) == true)
    }

    @Test func ignoredDescendantsDoNotContributeToSurfacedFolderSize() async throws {
        try write(tinyBytes, to: "container/keep.bin")
        try write(bigBytes, to: "container/ignored/junk.bin")
        var module = module(.folders)
        let rules = UserProtectionRules(
            ignoreContents: root.appending(path: "container/ignored").path,
            protectContents: "",
            homeURL: root
        )
        module.rules = { rules }

        let items = try await module.scan()

        #expect(items.isEmpty)
    }

    @Test func foldersThatCannotBeSurfacedAreNotWalkedForTheirSize() async throws {
        try write(bigBytes, to: "visible/data.bin")
        // Reading this folder fails, so a walk that enters its parent records an issue.
        let unreadable = try makeDir("rejected/unreadable")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unreadable.path) }
        var module = module(.both)
        let rules = UserProtectionRules(
            ignoreContents: root.appending(path: "rejected").path,
            protectContents: "",
            homeURL: root
        )
        module.rules = { rules }

        let scanner = module
        let items = try await ScanDiagnostics.collect { try await scanner.scan() }

        #expect(names(items) == ["visible"])
    }

    @Test func exceptionsInsideIgnoredFoldersAreStillScanned() async throws {
        try write(bigBytes, to: "ignored/keep/data.bin")
        try write(bigBytes, to: "ignored/other/data.bin")
        var module = module(.folders)
        let ignored = root.appending(path: "ignored").path
        let rules = UserProtectionRules(
            ignoreContents: "\(ignored)\n!\(ignored)/keep",
            protectContents: "",
            homeURL: root
        )
        module.rules = { rules }

        let items = try await module.scan()

        #expect(names(items) == ["keep"])
    }

    @Test func oneLevelIgnoreKeepsAnEarlierExceptionForFilesBelow() async throws {
        try write(bigBytes, to: "ignored/keep/data.bin")
        try write(bigBytes, to: "ignored/other/data.txt")
        var module = module(.files)
        let rules = UserProtectionRules(
            ignoreContents: "ignored\n!ignored/keep\nignored/*",
            protectContents: "",
            homeURL: root
        )
        module.rules = { rules }

        let items = try await module.scan()

        #expect(names(items) == ["data.bin"])
    }
}
