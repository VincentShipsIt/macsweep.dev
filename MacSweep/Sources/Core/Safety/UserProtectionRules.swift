import Foundation

enum UserProtectionRuleFileError: LocalizedError {
    case invalidPattern(String)
    case invalidRule(line: Int, reason: String)
    case readFailed(URL, any Error)
    case writeFailed(URL, any Error)
    case unexpectedFile(URL)
    case changedOnDisk(URL)

    var errorDescription: String? {
        switch self {
        case .invalidPattern(let reason):
            reason
        case .invalidRule(let line, let reason):
            "Rule on line \(line) is invalid: \(reason)"
        case .readFailed(let url, let error):
            "Couldn't read \(url.path): \(error.localizedDescription)"
        case .writeFailed(let url, let error):
            "Couldn't save \(url.path): \(error.localizedDescription)"
        case .unexpectedFile(let url):
            "Refused to save an unexpected rule file at \(url.path)."
        case .changedOnDisk(let url):
            "\(url.path) changed after it was loaded, so nothing was saved."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .invalidPattern:
            "Use an absolute path, a ~/ path, or a path relative to your home directory."
        case .invalidRule, .readFailed:
            "Fix the file at the displayed path, then reload it. Existing content was not changed."
        case .writeFailed:
            "Check the file and home-directory permissions, then try again. Existing content was not changed."
        case .unexpectedFile:
            "Reload the rule files from Settings before saving again."
        case .changedOnDisk:
            "Reload the file, then make your change again."
        }
    }
}

struct UserProtectionRuleStore {
    typealias ReadContents = (URL) throws -> String
    typealias WriteContents = (String, URL) throws -> Void

    let homeURL: URL
    private let fileManager: FileManager
    private let readContents: ReadContents
    private let writeContents: WriteContents

    init(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) {
        self.init(
            homeURL: homeURL,
            fileManager: fileManager,
            readContents: { try String(contentsOf: $0, encoding: .utf8) },
            writeContents: { contents, url in
                try contents.write(to: url, atomically: true, encoding: .utf8)
            }
        )
    }

    init(
        homeURL: URL,
        fileManager: FileManager,
        readContents: @escaping ReadContents,
        writeContents: @escaping WriteContents
    ) {
        self.homeURL = homeURL
        self.fileManager = fileManager
        self.readContents = readContents
        self.writeContents = writeContents
    }

    func load(_ kind: UserProtectionRuleKind) throws -> UserProtectionRuleDocument {
        let fileURL = homeURL.appending(path: kind.filename)
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return .empty(kind: kind, homeURL: homeURL)
        }

        do {
            return try UserProtectionRuleDocument(
                kind: kind,
                fileURL: fileURL,
                contents: readContents(fileURL)
            )
        } catch let error as UserProtectionRuleFileError {
            throw error
        } catch {
            throw UserProtectionRuleFileError.readFailed(fileURL, error)
        }
    }

    /// Reads, changes and writes a rule file as one step, so the app, the CLI and the MCP server
    /// cannot overwrite each other's rules.
    @discardableResult
    func update(
        _ kind: UserProtectionRuleKind, _ change: (inout UserProtectionRuleDocument) throws -> Void
    ) throws -> UserProtectionRuleDocument {
        try withLock(for: kind) {
            var document = try load(kind)
            let original = document.renderedContents
            try change(&document)
            if document.renderedContents != original { try save(document) }
            return document
        }
    }

    /// Saves edits made to `loaded`. Rules appended to the file since then are kept after the
    /// edited ones; any other change on disk throws instead of being overwritten.
    func save(
        _ entries: [UserProtectionRuleDocument.Entry], editedFrom loaded: UserProtectionRuleDocument
    ) throws -> UserProtectionRuleDocument {
        try update(loaded.kind) { document in
            guard let appended = loaded.rulesAppended(in: document) else {
                throw UserProtectionRuleFileError.changedOnDisk(loaded.fileURL)
            }
            var edited = loaded
            try edited.replaceEntries(entries + appended)
            document = edited
        }
    }

    /// Locks the home directory itself: an atomic save replaces the rule file's inode, which
    /// would strand a lock held on the file.
    private func withLock<Result>(
        for kind: UserProtectionRuleKind, _ body: () throws -> Result
    ) throws -> Result {
        let descriptor = open(homeURL.path, O_RDONLY | O_CLOEXEC)
        guard descriptor != -1 else { throw lockFailure(for: kind) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw lockFailure(for: kind) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func lockFailure(for kind: UserProtectionRuleKind) -> UserProtectionRuleFileError {
        .writeFailed(
            homeURL.appending(path: kind.filename), POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
    }

    func save(_ document: UserProtectionRuleDocument) throws {
        let expectedURL = homeURL.appending(path: document.kind.filename).standardizedFileURL
        guard document.fileURL.standardizedFileURL == expectedURL else {
            throw UserProtectionRuleFileError.unexpectedFile(document.fileURL)
        }

        do {
            try writeContents(document.renderedContents, expectedURL)
        } catch {
            throw UserProtectionRuleFileError.writeFailed(expectedURL, error)
        }
    }
}

/// User-owned path rules shared by the GUI and CLI through ``SafetyChecker``.
///
/// MacSweep intentionally uses two small, line-oriented files in the user's home
/// directory instead of executable configuration:
///
/// - `~/.macsweepignore` omits matching paths from scans and blocks cleanup.
/// - `~/.macsweepprotect` keeps matching paths visible for review but blocks cleanup.
///
/// Rules use path-prefix matching by default. `*`, `**`, and `?` enable glob
/// matching, and a leading `!` makes an exception to an earlier rule in the same
/// file. The last matching rule wins. Exceptions only cancel user rules; they can
/// never weaken MacSweep's built-in safety protections.
struct UserProtectionRules: Sendable {
    enum Decision: Sendable, Equatable {
        case none
        case ignored(pattern: String)
        case protected(pattern: String)
        case loadFailed(reason: String)
    }

    private struct Rule: Sendable {
        let pattern: String
        let normalizedPattern: String
        let regex: String?
        let isException: Bool

        func matches(_ normalizedPath: String) -> Bool {
            if let regex {
                return normalizedPath.range(of: regex, options: .regularExpression) != nil
            }
            return normalizedPath == normalizedPattern
                || normalizedPath.hasPrefix(normalizedPattern + "/")
        }

        /// Errs towards true: a glob counts when the text before its first wildcard fits.
        func mayMatchInside(_ normalizedFolder: String) -> Bool {
            let folder = normalizedFolder + "/"
            guard regex != nil else { return matches(normalizedFolder) || normalizedPattern.hasPrefix(folder) }
            let fixedStart = normalizedPattern.prefix { $0 != "*" && $0 != "?" }
            return fixedStart.hasPrefix(folder) || folder.hasPrefix(fixedStart)
        }

        /// Whether matching a folder means matching everything below it too. A glob such as
        /// `folder/*` matches only one level.
        var includesDescendants: Bool { regex == nil || normalizedPattern.hasSuffix("/**") }
    }

    static let ignoreFilename = ".macsweepignore"
    static let protectFilename = ".macsweepprotect"
    static let empty = UserProtectionRules(
        ignoreContents: "",
        protectContents: "",
        homeURL: FileManager.default.homeDirectoryForCurrentUser
    )

    private let ignoreRules: [Rule]
    private let protectRules: [Rule]
    let loadFailureReason: String?

    init(
        ignoreContents: String,
        protectContents: String,
        homeURL: URL,
        loadFailureReason: String? = nil
    ) {
        self.ignoreRules = Self.parse(ignoreContents, homeURL: homeURL)
        self.protectRules = Self.parse(protectContents, homeURL: homeURL)
        self.loadFailureReason = loadFailureReason
    }

    static func load(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> UserProtectionRules {
        let ignoreURL = homeURL.appending(path: ignoreFilename)
        let protectURL = homeURL.appending(path: protectFilename)
        var failures: [String] = []

        func read(_ url: URL) -> String {
            guard fileManager.fileExists(atPath: url.path) else { return "" }
            do {
                return try String(contentsOf: url, encoding: .utf8)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                return ""
            }
        }

        let ignoreContents = read(ignoreURL)
        let protectContents = read(protectURL)
        return UserProtectionRules(
            ignoreContents: ignoreContents,
            protectContents: protectContents,
            homeURL: homeURL,
            loadFailureReason: failures.isEmpty ? nil : failures.joined(separator: "; ")
        )
    }

    func decision(for path: String) -> Decision {
        let normalizedPath = SafetyChecker.caseNormalized(
            URL(fileURLWithPath: path).standardized.path
        )

        if let pattern = blockingPattern(in: ignoreRules, for: normalizedPath) {
            return .ignored(pattern: pattern)
        }
        if let pattern = blockingPattern(in: protectRules, for: normalizedPath) {
            return .protected(pattern: pattern)
        }
        if let loadFailureReason {
            return .loadFailed(reason: loadFailureReason)
        }
        return .none
    }

    /// Whether an exception may allow something inside an ignored folder. Only a later rule
    /// that covers the whole folder cancels an earlier exception.
    func mayAllowInsideIgnoredFolder(_ folder: String) -> Bool {
        let normalizedFolder = SafetyChecker.caseNormalized(URL(fileURLWithPath: folder).standardized.path)
        let covering = ignoreRules.lastIndex {
            !$0.isException && $0.includesDescendants && $0.matches(normalizedFolder)
        }
        return ignoreRules[(covering ?? 0)...].contains { $0.isException && $0.mayMatchInside(normalizedFolder) }
    }

    private func blockingPattern(in rules: [Rule], for normalizedPath: String) -> String? {
        var blockedBy: String?
        for rule in rules where rule.matches(normalizedPath) {
            blockedBy = rule.isException ? nil : rule.pattern
        }
        return blockedBy
    }

    private static func parse(_ contents: String, homeURL: URL) -> [Rule] {
        contents.components(separatedBy: .newlines).compactMap { rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let entry = try? UserProtectionRuleDocument.parseEntry(rawLine)
            else { return nil }

            let expanded = expand(entry.pattern, homeURL: homeURL)
            let standardized = URL(fileURLWithPath: expanded).standardized.path
            let normalized = SafetyChecker.caseNormalized(
                standardized.count > 1 && standardized.hasSuffix("/")
                    ? String(standardized.dropLast())
                    : standardized
            )
            let hasGlob = normalized.contains("*") || normalized.contains("?")

            return Rule(
                pattern: entry.pattern,
                normalizedPattern: normalized,
                regex: hasGlob ? globRegex(normalized) : nil,
                isException: entry.isException
            )
        }
    }

    private static func expand(_ pattern: String, homeURL: URL) -> String {
        if pattern == "~" { return homeURL.path }
        if pattern.hasPrefix("~/") {
            return homeURL.appending(path: String(pattern.dropFirst(2))).path
        }
        if pattern.hasPrefix("/") { return pattern }
        return homeURL.appending(path: pattern).path
    }

    private static func globRegex(_ pattern: String) -> String {
        let characters = Array(pattern)
        var regex = "^"
        var index = 0

        while index < characters.count {
            let character = characters[index]
            if character == "/",
               index + 2 < characters.count,
               characters[index + 1] == "*",
               characters[index + 2] == "*",
               index + 3 == characters.count {
                regex += "(?:/.*)?"
                index += 3
            } else if character == "*" {
                if index + 1 < characters.count, characters[index + 1] == "*" {
                    if index + 2 < characters.count, characters[index + 2] == "/" {
                        regex += "(?:.*/)?"
                        index += 3
                    } else {
                        regex += ".*"
                        index += 2
                    }
                } else {
                    regex += "[^/]*"
                    index += 1
                }
            } else if character == "?" {
                regex += "[^/]"
                index += 1
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(character))
                index += 1
            }
        }

        return regex + "$"
    }
}

extension SafetyChecker {
    func validateUserRules(
        _ path: String,
        mode: ValidationContext.Mode
    ) -> ValidationResult? {
        switch userRules.decision(for: path) {
        case .none:
            return nil
        case .ignored(let pattern):
            return .protected(reason: "Excluded by ~/\(UserProtectionRules.ignoreFilename) rule: \(pattern)")
        case .protected(let pattern):
            switch mode {
            case .scan:
                return nil
            case .cleanup:
                return .protected(reason: "Protected by ~/\(UserProtectionRules.protectFilename) rule: \(pattern)")
            }
        case .loadFailed(let reason):
            switch mode {
            case .scan:
                return nil
            case .cleanup:
                return .protected(reason: "User protection rules could not be loaded: \(reason)")
            }
        }
    }
}
