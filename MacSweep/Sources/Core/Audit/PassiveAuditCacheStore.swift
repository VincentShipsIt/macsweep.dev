import Foundation

enum PassiveAuditCacheError: LocalizedError {
    case protectedPathStillCached(underlying: String)

    var errorDescription: String? {
        switch self {
        case .protectedPathStillCached(let underlying):
            return "The protection rule was saved, but the audit cache could not be updated: \(underlying)"
        }
    }
}

/// Persists the latest `PassiveAuditSnapshot` atomically on disk so launching
/// MacSweep, opening the menu bar, or invoking `macsweep audit` shows ready
/// findings immediately without forcing a fresh scan.
public struct PassiveAuditCacheStore: Sendable {
    public static let shared = PassiveAuditCacheStore()

    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
            self.fileURL = appSupport
                .appending(path: "macsweep.dev", directoryHint: .isDirectory)
                .appending(path: "audit-cache.json", directoryHint: .notDirectory)
        }
    }

    public func load() -> PassiveAuditSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(PassiveAuditSnapshot.self, from: data)
            guard snapshot.schemaVersion == PassiveAuditSnapshot.currentSchemaVersion else {
                return nil
            }
            // Earlier versions could save a summary whose totals no longer match the items.
            return snapshot.replacing(candidates: snapshot.candidates, warnings: snapshot.warnings)
        } catch {
            Log.scanError("Failed to read passive audit cache at \(fileURL.path): \(error.localizedDescription)")
            return nil
        }
    }

    public func save(_ snapshot: PassiveAuditSnapshot) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)

        let temporaryURL = directory.appending(path: ".audit-cache-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporaryURL, options: .atomic)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporaryURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    /// Removes `paths` from the persisted snapshot. Throws when the updated snapshot cannot be
    /// written, because the stale entries would then come back on the next load.
    @discardableResult
    public func removePaths(_ paths: Set<String>) throws -> PassiveAuditSnapshot? {
        guard let current = load() else { return nil }
        let updated = current.removing(paths: paths)
        try save(updated)
        return updated
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
