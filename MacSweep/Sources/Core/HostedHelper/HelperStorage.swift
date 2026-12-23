import Foundation
import Security

protocol HelperCredentialStore: Sendable {
    func load() -> HelperCredential?
    func save(_ credential: HelperCredential) throws
    func delete()
}

struct KeychainHelperCredentialStore: HelperCredentialStore {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.macsweep.helper",
            kSecAttrAccount as String: "pairing"
        ]
    }

    func load() -> HelperCredential? {
        var query = query
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(HelperCredential.self, from: data)
    }

    /// Updates in place, so a failed write can't lose the current pairing.
    func save(_ credential: HelperCredential) throws {
        let data = try JSONEncoder().encode(credential)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw HelperError.keychain }
    }

    func delete() { SecItemDelete(query as CFDictionary) }
}

/// Which local plan answers which job. Survives a crash, so a receipt still
/// reaches the adviser after the helper restarts.
struct HelperJournal: Codable, Equatable {
    /// Scan job to the plan it produced.
    var scans: [UUID: UUID] = [:]
    /// Cleanup job to its plan, until the receipt is delivered.
    var openCleanups: [UUID: UUID] = [:]
    /// Receipts to deliver exactly as they were first written.
    var receipts: [UUID: HelperCleanupReceipt] = [:]

    static func load(from url: URL) -> HelperJournal {
        (try? JSONDecoder().decode(HelperJournal.self, from: Data(contentsOf: url))) ?? HelperJournal()
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
