import Darwin
import Foundation

/// Evidence belongs to an exact scanned object; an inventory label never authorizes removal.
struct ManagedCleanupReceipt: Sendable {
    let identity: DevArtifactIdentity
    let nodes: [DevArtifactNode]
    let operation: ManagedCleanupOperation
    let preview: String
    let blockers: [DevProcessJob]
    let retentionReason: String?

    var isEligible: Bool { retentionReason == nil }
}

enum ManagedCleanupOperation: Equatable, Sendable {
    case trash
    case bunPrune(executable: String, version: String)
    case uvPrune(executable: String, version: String)

    var isNative: Bool { self != .trash }

    func arguments(path: URL) -> [String] {
        switch self {
        case .trash: return []
        case .bunPrune: return ["pm", "cache", "prune", "--max-age", "30", "--cache-dir", path.path]
        case .uvPrune: return ["cache", "prune", "--cache-dir", path.path, "--no-config", "--offline"]
        }
    }

    var executable: String? {
        switch self {
        case .trash: return nil
        case .bunPrune(let executable, _), .uvPrune(let executable, _): return executable
        }
    }
}

enum ManagedCleanupEvidence {
    static func identity(_ path: URL) throws -> DevArtifactIdentity {
        guard path.isFileURL,
            path.deletingLastPathComponent().resolvingSymlinksInPath().path
                == path.deletingLastPathComponent().standardizedFileURL.path
        else { throw DevArtifactSafetyError("Symbolic-link ancestors are retained.") }
        return try DevArtifactIdentity.read(path)
    }

    /// Bounded, no-follow inventory. Capture ctime as well as mtime to reject replacements and writes.
    static func nodes(_ root: URL, module: String) throws -> [DevArtifactNode] {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var nodes: [DevArtifactNode] = []
        let checker = SafetyChecker()
        func inspect(_ url: URL) throws {
            guard nodes.count < 100_000, ProcessInfo.processInfo.systemUptime < deadline else {
                throw DevArtifactSafetyError("Content inspection exceeded its safety limit; target retained.")
            }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_uid == getuid() else {
                throw DevArtifactSafetyError("Ownership or content metadata unavailable; target retained.")
            }
            let type = info.st_mode & S_IFMT
            guard [mode_t(S_IFREG), mode_t(S_IFDIR), mode_t(S_IFLNK)].contains(type),
                url.lastPathComponent != ".git",
                checker.validateForCleanup(url, moduleID: module, itemType: type == S_IFREG ? .file : .directory).isSafe
            else { throw DevArtifactSafetyError("Protected or special content retained: \(url.lastPathComponent).") }
            if type == S_IFLNK, !DevArtifactPaths.contains(root, url.resolvingSymlinksInPath()) {
                throw DevArtifactSafetyError("Cache links to external dependencies or environments; target retained.")
            }
            if type == S_IFREG {
                try validateLocks(url, info: info)
            }
            nodes.append(DevArtifactNode(path: url.path, status: info))
        }
        try inspect(root)
        if nodes[0].mode & S_IFMT == S_IFDIR {
            var failure: Error?
            guard
                let entries = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: nil,
                    errorHandler: { _, error in
                        failure = error
                        return false
                    })
            else { throw DevArtifactSafetyError("Cache contents unavailable.") }
            for case let entry as URL in entries { try inspect(entry) }
            if let failure { throw failure }
        }
        return nodes.sorted { $0.path < $1.path }
    }

    private static func validateLocks(_ url: URL, info: stat) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DevArtifactSafetyError("Cache file could not be opened safely.") }
        defer { close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == info.st_dev,
            flock(descriptor, LOCK_EX | LOCK_NB) == 0
        else { throw DevArtifactSafetyError("Cache file is locked or changed; target retained.") }
        _ = flock(descriptor, LOCK_UN)
        var recordLock = flock()
        recordLock.l_type = Int16(F_WRLCK)
        recordLock.l_whence = Int16(SEEK_SET)
        guard fcntl(descriptor, F_GETLK, &recordLock) == 0, recordLock.l_type == Int16(F_UNLCK) else {
            throw DevArtifactSafetyError("Cache file has an active record lock; target retained.")
        }
    }

    static func blockers(_ snapshot: DevProcessSnapshot, path: URL, manager: String? = nil) -> [DevProcessJob] {
        ProcessUsage(snapshot).blockers(path: path, manager: manager)
    }

    static func activityReason(_ snapshot: DevProcessSnapshot, blockers: [DevProcessJob]) -> String? {
        if !blockers.isEmpty {
            return "Retained for active jobs / lock holders: " + blockers.map(\.label).joined(separator: ", ")
        }
        let incompleteJobs = snapshot.jobs.contains { !$0.isSystemAgent && $0.inspectionIssue != nil }
        if !snapshot.issues.isEmpty || incompleteJobs {
            return "Activity inspection is incomplete; target retained."
        }
        return nil
    }

    static func validate(_ receipt: ManagedCleanupReceipt, path: URL, module: String) throws {
        guard receipt.isEligible else { throw DevArtifactSafetyError(receipt.retentionReason ?? "Target retained.") }
        guard try identity(path) == receipt.identity, try nodes(path, module: module) == receipt.nodes else {
            throw DevArtifactSafetyError("Content, ownership or identity changed since preview. Rescan first.")
        }
    }
}

/// Finds the processes using a path. Build it once per snapshot: there can be tens of
/// thousands of open files, so checking each of them for every target takes minutes.
struct ProcessUsage: Sendable {
    private let jobs: [DevProcessJob]
    /// Paths that block a target when they are the target or inside it, sorted by path.
    private let inside: [(path: String, job: Int)]
    /// Paths that also block every target inside them.
    private let around: [String: Set<Int>]

    init(_ snapshot: DevProcessSnapshot) {
        jobs = snapshot.jobs
        var inside: [(path: String, job: Int)] = []
        var around: [String: Set<Int>] = [:]
        for (index, job) in snapshot.jobs.enumerated() {
            for url in job.sharedDependencies + job.argumentScopes { around[url.standardizedFileURL.path, default: []].insert(index) }
            let used =
                job.openFiles + job.sharedDependencies + job.argumentPaths
                + [job.directory, URL(fileURLWithPath: job.identity.executable)]
            for path in Set(used.map(\.standardizedFileURL.path)) { inside.append((path, index)) }
        }
        self.inside = inside.sorted { $0.path < $1.path }
        self.around = around
    }

    func blockers(path: URL, manager: String? = nil) -> [DevProcessJob] {
        let target = path.standardizedFileURL.path
        var matches = Set<Int>()
        for (prefix, exact) in [(target, true), (target + "/", false)] {
            var index = inside.partitioningIndex { $0.path >= prefix }
            while index < inside.count, exact ? inside[index].path == prefix : inside[index].path.hasPrefix(prefix) {
                matches.insert(inside[index].job)
                index += 1
            }
        }
        var parent = target
        while parent.count > 1 {
            matches.formUnion(around[parent] ?? [])
            parent = (parent as NSString).deletingLastPathComponent
        }
        return jobs.enumerated()
            .filter { matches.contains($0.offset) || manager.map($0.element.belongs(toManager:)) ?? false }
            .map(\.element)
    }
}

extension DevProcessJob {
    /// A manager may not hold its cache open between operations, so its cache is kept for the entire job.
    fileprivate func belongs(toManager manager: String) -> Bool {
        name == manager || (manager == "uv" && name == "uvx")
            || arguments.dropFirst().contains { URL(fileURLWithPath: $0).lastPathComponent == manager }
            || (manager == "gradle" && name == "java" && arguments.contains { $0.contains("org.gradle") })
            || (manager == "mvn" && name == "java"
                && arguments.contains { $0.contains("org.codehaus.plexus") || $0.contains("maven") })
    }
}

extension Array {
    /// The first index whose element satisfies `predicate`, in an array already split by it.
    fileprivate func partitioningIndex(_ predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
