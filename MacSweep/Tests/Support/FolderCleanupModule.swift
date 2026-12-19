import Foundation
@testable import MacSweepCore

/// Lists the files in one folder on every scan and really removes them on
/// clean, so agent cleanup tests can watch the disk.
struct FolderCleanupModule: ScanModule {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    var id = "folder"
    let name = "Folder"
    let description = "Test folder"
    let icon = "folder"
    let folder: URL
    /// Files reported as failed and left in place.
    var refusing: Set<String> = []
    /// Throws when reaching this file, after removing the ones before it.
    var throwingAt: String?
    /// Runs before each removal, so a test can change files mid-cleanup.
    var beforeRemoving: @Sendable (String) -> Void = { _ in }
    /// Reports nothing cleaned and no errors.
    var doesNothing = false
    /// While this file exists, scans fail.
    var scanFailureMarker: URL?

    func scan() async throws -> [CleanupItem] {
        if let scanFailureMarker, FileManager.default.fileExists(atPath: scanFailureMarker.path) {
            throw Failure(errorDescription: "folder is unreadable")
        }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().map { name in
            let url = folder.appendingPathComponent(name)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = attributes[.size] as? Int64 ?? 0
            let type: CleanupItem.ItemType = attributes[.type] as? FileAttributeType == .typeDirectory ? .directory : .file
            return CleanupItem(id: UUID(), path: url, size: size, type: type, module: id, moduleName: self.name)
        }
    }

    func clean(items: [CleanupItem], dryRun: Bool) async throws -> CleanupResult {
        if !dryRun, doesNothing { return CleanupResult(itemsProcessed: 0, bytesFreed: 0, errors: []) }
        var errors: [CleanupError] = []
        var freed: Int64 = 0
        for item in items.sorted(by: { $0.path.path < $1.path.path }) {
            let name = item.path.lastPathComponent
            if !dryRun, name == throwingAt { throw Failure(errorDescription: "stopped halfway") }
            if !dryRun, refusing.contains(name) {
                errors.append(CleanupError(path: item.path, message: "in use"))
                continue
            }
            if !dryRun {
                beforeRemoving(name)
                do {
                    try CleanupFileRemover.permanent(item.path, module: id)
                } catch {
                    errors.append(CleanupError(
                        path: item.path, message: error.localizedDescription, underlyingError: error))
                    continue
                }
            }
            freed += item.size
        }
        return CleanupResult(itemsProcessed: items.count - errors.count, bytesFreed: freed, errors: errors)
    }
}
