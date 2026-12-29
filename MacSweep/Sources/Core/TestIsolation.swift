import Foundation

/// Keeps the test suite away from the real user's data.
enum TestProcess {
    /// SwiftPM hosts swift-testing in `swiftpm-testing-helper`; the other names
    /// cover `xctest`, Xcode and the standalone Command Line Tools runner.
    static let isRunning: Bool = {
        let name = ProcessInfo.processInfo.processName
        return name == "swiftpm-testing-helper"
            || name == "xctest"
            || name.contains("PackageTests")
            || name.hasSuffix("Tests")
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }()
}

/// `UserDefaults` that lives and dies with the instance. A named suite leaves a
/// plist in `~/Library/Preferences` even after `removePersistentDomain`.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
        set(nil as Any?, forKey: key)
    }

    // Foundation does not promise that the typed accessors go through the three above.
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ url: URL?, forKey key: String) { set(url as Any?, forKey: key) }

    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func float(forKey key: String) -> Float { object(forKey: key) as? Float ?? 0 }
    override func double(forKey key: String) -> Double { object(forKey: key) as? Double ?? 0 }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
}
