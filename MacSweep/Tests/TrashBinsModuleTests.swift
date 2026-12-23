import Foundation
import Testing
@testable import MacSweepCore

@Suite("Trash bins")
struct TrashBinsModuleTests {
    @Test func unreadableTrashDoesNotMasqueradeAsEmpty() async throws {
        let temporaryDirectory = try TempTestDirectory(prefix: "UnreadableTrash")
        let trash = temporaryDirectory.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        try Data("still here".utf8).write(to: trash.appendingPathComponent("item.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: trash.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: trash.path
            )
        }

        await #expect(throws: (any Error).self) {
            try await TrashBinsModule().scanTrashBin(at: trash, name: "Test Trash")
        }
    }

    @Test func emptyAllResultCountsOnlyPreviewItemsConfirmedGone() {
        let removed = item(path: "/trash/removed", size: 120)
        let retained = item(path: "/trash/retained", size: 80)
        let addedAfterPreview = item(path: "/trash/new", size: 500)

        let result = TrashBinsModule.verifiedEmptyAllResult(
            previewItems: [removed, retained],
            remainingItems: [retained, addedAfterPreview]
        )

        #expect(result.itemsProcessed == 1)
        #expect(result.bytesFreed == 120)
        #expect(result.errors.map(\.path) == [retained.path])
        #expect(result.historyActions == [removed.id: .deletePermanently])
    }

    @Test func emptyAllResultReportsCompletePreviewRemoval() {
        let first = item(path: "/trash/first", size: 120)
        let second = item(path: "/trash/second", size: 80)

        let result = TrashBinsModule.verifiedEmptyAllResult(
            previewItems: [first, second],
            remainingItems: []
        )

        #expect(result.itemsProcessed == 2)
        #expect(result.bytesFreed == 200)
        #expect(result.errors.isEmpty)
    }

    @Test func detectsTrashThatIsOnlyOnAnotherVolume() throws {
        let root = try TempTestDirectory(prefix: "VolumeTrash")
        let userTrash = root.appendingPathComponent("UserTrash")
        let volume = root.appendingPathComponent("External")
        let volumeTrash = volume.appendingPathComponent(".Trashes/\(getuid())")
        let otherUserTrash = volume.appendingPathComponent(".Trashes/other-user")
        for directory in [userTrash, volumeTrash, otherUserTrash] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("theirs".utf8).write(to: otherUserTrash.appendingPathComponent("item.txt"))
        let volumes = [URL(fileURLWithPath: "/"), volume, root.appendingPathComponent("NoTrash")]

        #expect(!TrashBinsModule.hasTrash(userTrash: userTrash, volumes: volumes))

        try Data("mine".utf8).write(to: volumeTrash.appendingPathComponent(".hidden"))
        #expect(TrashBinsModule.hasTrash(userTrash: userTrash, volumes: volumes))
        #expect(!TrashBinsModule.hasTrash(userTrash: userTrash, volumes: []))
    }

    @Test func unreadableTrashStillTriggersAScanButMissingTrashDoesNot() throws {
        let root = try TempTestDirectory(prefix: "UnreadableTrash")
        let trash = root.appendingPathComponent("UserTrash")
        #expect(!TrashBinsModule.hasTrash(userTrash: trash, volumes: []))

        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: trash.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trash.path) }
        #expect(TrashBinsModule.hasTrash(userTrash: trash, volumes: []))
    }

    private func item(path: String, size: Int64) -> CleanupItem {
        CleanupItem(
            id: UUID(),
            path: URL(fileURLWithPath: path),
            size: size,
            type: .file,
            module: "trash-bins",
            moduleName: "User Trash"
        )
    }
}
