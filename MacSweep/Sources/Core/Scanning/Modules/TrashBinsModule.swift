import Foundation
import AppKit

/// Module for managing and emptying trash bins
struct TrashBinsModule: ScanModule {
    static let cleanupReviewReason = "Already in Trash. Emptying removes this item permanently; "
        + "use Put Back first if you want to keep it."

    let id = "trash-bins"
    let name = "Trash Bins"
    let description = "Empty system and volume trash bins"
    let icon = "trash"

    func scan() async throws -> [CleanupItem] {
        var items: [CleanupItem] = []

        // User's main Trash
        let userTrash = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")
        items.append(contentsOf: try await scanTrashBin(at: userTrash, name: "User Trash"))

        // Volume trash bins (external drives, etc.)
        let volumeTrashItems = try await scanVolumeTrashBins()
        items.append(contentsOf: volumeTrashItems)

        return items.sorted { $0.size > $1.size }
    }

    func scanTrashBin(at url: URL, name: String) async throws -> [CleanupItem] {
        guard ScanFileSystem.exists(atPath: url.path) else { return [] }

        var items: [CleanupItem] = []

        // Do NOT skip hidden files: the Trash legitimately holds dot-named items
        // (deleted dotfiles, .DS_Store, external-volume housekeeping). Skipping
        // them understates the reported size and leaves them behind on cleanup, so
        // the Trash looks only partially emptied. SafetyChecker still gates each
        // path by component.
        let contents = try ScanFileSystem.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .contentModificationDateKey],
            options: []
        )

        for itemURL in contents {
            let size = (try? await DiskAnalyzer.size(of: itemURL)) ?? 0
            let values = try? itemURL.scanResourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])

            items.append(CleanupItem(
                id: UUID(),
                path: itemURL,
                size: size,
                type: values?.isDirectory == true ? .directory : .file,
                module: id,
                moduleName: name,
                lastModified: values?.contentModificationDate
            ))
        }

        return items
    }

    private func scanVolumeTrashBins() async throws -> [CleanupItem] {
        var items: [CleanupItem] = []

        for volumeURL in Self.mountedVolumes() {
            guard let userTrashPath = Self.userTrash(onVolume: volumeURL) else { continue }

            // Get volume name
            let volumeName = (try? volumeURL.scanResourceValues(forKeys: [.volumeNameKey]))?.volumeName
                ?? volumeURL.lastPathComponent

            items.append(contentsOf: try await scanTrashBin(
                at: userTrashPath,
                name: "\(volumeName) Trash"
            ))
        }

        return items
    }

    static func mountedVolumes() -> [URL] {
        FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeIsRemovableKey],
            options: [.skipHiddenVolumes]
        ) ?? []
    }

    /// This user's trash folder (named by UID) on a mounted volume. Nil for the
    /// boot volume, which `~/.Trash` already covers, and for volumes without one.
    static func userTrash(onVolume volumeURL: URL) -> URL? {
        guard volumeURL.path != "/" else { return nil }
        let trash = volumeURL.appending(path: ".Trashes").appending(path: "\(getuid())")
        return ScanFileSystem.exists(atPath: trash.path) ? trash : nil
    }

    /// Whether any of this user's trash folders holds something. Lists names only,
    /// so the view can decide to scan without measuring everything twice. A folder
    /// that can't be read counts, so the scan runs and reports the error.
    static func hasTrash(
        userTrash: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash"),
        volumes: [URL] = mountedVolumes()
    ) -> Bool {
        ([userTrash] + volumes.compactMap(userTrash(onVolume:))).contains { trash in
            guard ScanFileSystem.exists(atPath: trash.path) else { return false }
            return (try? ScanFileSystem.contentsOfDirectory(atPath: trash.path))?.isEmpty != true
        }
    }

    func clean(items: [CleanupItem], dryRun: Bool) async throws -> CleanupResult {
        await cleanItems(items, dryRun: dryRun) { item, _ in
            try CleanupFileRemover.permanent(item.path, module: item.module)
        }
    }

    /// Empty all trash bins using Finder (safer, handles protected items)
    func emptyAllTrash() async throws {
        // Use AppleScript to empty trash via Finder
        let script = """
        tell application "Finder"
            empty trash
        end tell
        """

        let appleScript = NSAppleScript(source: script)
        var errorInfo: NSDictionary?
        appleScript?.executeAndReturnError(&errorInfo)

        if let error = errorInfo {
            throw TrashError.emptyFailed(error.description)
        }
    }

    /// Build a conservative result for the scanned preview after Finder empties
    /// Trash. Items added after the preview are intentionally not claimed here.
    static func verifiedEmptyAllResult(
        previewItems: [CleanupItem],
        remainingItems: [CleanupItem]
    ) -> CleanupResult {
        let remainingPaths = Set(remainingItems.map(\.path))
        let removedItems = previewItems.filter { !remainingPaths.contains($0.path) }
        let errors = previewItems.compactMap { item -> CleanupError? in
            guard remainingPaths.contains(item.path) else { return nil }
            return CleanupError(path: item.path, message: "Finder left this item in Trash")
        }
        let bytesFreed = removedItems.reduce(Int64(0)) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(max(0, item.size))
            return overflow ? Int64.max : sum
        }

        return CleanupResult(
            itemsProcessed: removedItems.count,
            bytesFreed: bytesFreed,
            errors: errors,
            historyActions: Dictionary(
                uniqueKeysWithValues: removedItems.map { ($0.id, .deletePermanently) }
            )
        )
    }
}

enum TrashError: LocalizedError {
    case emptyFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyFailed(let reason):
            return "Failed to empty trash: \(reason)"
        }
    }
}
