import Foundation

typealias DiskAuditorExecutableResolver = @Sendable (_ command: String) -> String?
typealias DiskAuditorCommandRunner = @Sendable (
    _ executable: String,
    _ arguments: [String],
    _ timeout: TimeInterval
) async throws -> ProcessResult

/// Autonomous read-only disk auditor that:
/// 1. Deterministically measures high-value AI/ML model caches and heavy unknown
///    directories across `~`, `~/Library/Caches`, `~/Library/Application Support`,
///    `~/Library/Containers`, and `~/.cache`.
/// 2. Optionally invokes a local signed-in `claude` or `codex` CLI (read-only,
///    object-root JSON schema) to identify mystery bloat folders that static rules
///    miss, explaining *why* they are large and whether they regenerate safely.
/// 3. Re-validates every agent-returned path locally through `SafetyChecker`,
///    ownership guards, and real filesystem sizing before surfacing it.
struct AutonomousDiskAuditor: Sendable {
    struct MeasuredDirectory: Sendable, Equatable {
        let path: String
        let sizeBytes: Int64
        let lastModified: Date?
        let sampleChildren: [String]
    }

    struct AuditOutput: Sendable {
        let candidates: [AuditCandidate]
        let agentProvider: String?
        let agentSummary: String?
        let warnings: [String]
    }

    struct AgentPayload: Decodable {
        struct Entry: Decodable {
            let path: String
            let title: String?
            let category: String?
            let rationale: String
            let regeneratesAutomatically: Bool?
            let recommendedTier: String?

            enum CodingKeys: String, CodingKey {
                case path
                case title
                case category
                case rationale
                case regeneratesAutomatically = "regenerates_automatically"
                case recommendedTier = "recommended_tier"
            }
        }

        let summary: String
        let candidates: [Entry]
    }

    private static let providerTimeout: TimeInterval = 300
    private static let maximumChildrenPerRoot = 80
    static let defaultReconnaissanceBudget: TimeInterval = 20
    static let defaultMinimumInterestingBytes: Int64 = 100 * 1_048_576 // 100 MiB

    let homeDirectory: URL
    let minimumInterestingBytes: Int64
    let reconnaissanceBudget: TimeInterval
    let executableResolver: DiskAuditorExecutableResolver
    let commandRunner: DiskAuditorCommandRunner
    let checkerProvider: @Sendable () -> SafetyChecker

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        minimumInterestingBytes: Int64 = AutonomousDiskAuditor.defaultMinimumInterestingBytes,
        reconnaissanceBudget: TimeInterval = AutonomousDiskAuditor.defaultReconnaissanceBudget,
        executableResolver: @escaping DiskAuditorExecutableResolver = { AgentCLI.path(for: $0) },
        commandRunner: @escaping DiskAuditorCommandRunner = { executable, arguments, timeout in
            try await AgentCLI.run(executable: executable, arguments: arguments, timeout: timeout)
        },
        checkerProvider: @escaping @Sendable () -> SafetyChecker = { SafetyChecker() }
    ) {
        self.homeDirectory = homeDirectory
        self.minimumInterestingBytes = minimumInterestingBytes
        self.reconnaissanceBudget = reconnaissanceBudget
        self.executableResolver = executableResolver
        self.commandRunner = commandRunner
        self.checkerProvider = checkerProvider
    }

    func audit(
        knownPaths: Set<String>,
        includeAgent: Bool
    ) async -> AuditOutput {
        let checker = checkerProvider()
        var candidates: [AuditCandidate] = []
        var warnings: [String] = []

        // 1. Deterministic AI/ML & local model storage discovery (review-tier so
        // multi-gigabyte model weights are never auto-deleted without consent).
        let aiStorage = await scanAIModelStorage(checker: checker)
        candidates.append(contentsOf: aiStorage.candidates)
        warnings.append(contentsOf: aiStorage.warnings)

        var covered = Set(knownPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        for candidate in candidates {
            if let path = candidate.path {
                covered.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
            }
        }

        // 2. Measure heavy directories across home + Library that deterministic
        // modules did not already classify.
        let heavyDirs = await discoverHeavyDirectories(excluding: covered, checker: checker)
        warnings.append(contentsOf: heavyDirs.warnings)

        // 3. Optional local LLM agent pass (Claude CLI -> Codex CLI) over the
        // measured directory inventory to classify mystery bloat in plain English.
        var agentProvider: String?
        var agentSummary: String?

        if includeAgent && !heavyDirs.directories.isEmpty {
            let prompt = Self.makeAuditPrompt(directories: heavyDirs.directories)
            let agentResult = await runLocalAgent(prompt: prompt)
            agentProvider = agentResult.provider
            if let warning = agentResult.warning {
                warnings.append(warning)
            }
            if let payload = agentResult.payload {
                agentSummary = payload.summary
                let validated = await validateAgentCandidates(
                    payload.candidates,
                    knownSizes: Dictionary(uniqueKeysWithValues: heavyDirs.directories.map { ($0.path, $0) }),
                    checker: checker
                )
                candidates.append(contentsOf: validated)
            }
        }

        // Deterministic fallback: surface top unclassified heavy directories (> 500 MiB)
        // in Library/Caches or ~/.cache as review items even when no agent CLI ran.
        if agentProvider == nil {
            let existing = Set(candidates.compactMap(\.path))
            for dir in heavyDirs.directories where dir.sizeBytes >= 500 * 1_048_576 && !existing.contains(dir.path) {
                let lower = dir.path.lowercased()
                let isCacheRoot = lower.contains("/library/caches/") || lower.contains("/.cache/")
                guard isCacheRoot else { continue }
                let url = URL(fileURLWithPath: dir.path)
                guard checker.validateForScan(url, moduleID: AssistantWatchlistModule.moduleID).isSafe,
                      !EditorCleanupOwnership.overlaps(url),
                      DeveloperCleanupOwnership.owner(of: url) == nil else {
                    continue
                }
                let cleanupValidation = checker.validateForCleanup(
                    url,
                    moduleID: AssistantWatchlistModule.moduleID,
                    itemType: .directory
                )
                candidates.append(AuditCandidate(
                    path: dir.path,
                    title: url.lastPathComponent,
                    detail: "Large cache folder (\(dir.sizeBytes.formattedFileSize)) discovered during passive disk reconnaissance.",
                    category: "Heavy Caches",
                    sizeBytes: dir.sizeBytes,
                    tier: .needsReview,
                    origin: .deterministic,
                    moduleID: AssistantWatchlistModule.moduleID,
                    regeneratesAutomatically: true,
                    isDirectory: true,
                    lastModified: dir.lastModified,
                    protectedReason: cleanupValidation.isSafe ? nil : cleanupValidation.reason
                ))
            }
        }

        return AuditOutput(
            candidates: candidates.sorted { $0.sizeBytes > $1.sizeBytes },
            agentProvider: agentProvider,
            agentSummary: agentSummary,
            warnings: warnings
        )
    }

    // MARK: - AI / Local LLM Storage Discovery

    private struct AIStorageRoot {
        let relativePath: String
        let title: String
        let detail: String
        let regenerates: Bool
    }

    private static let aiStorageRoots: [AIStorageRoot] = [
        AIStorageRoot(
            relativePath: ".cache/huggingface/hub",
            title: "Hugging Face Model Hub Cache",
            detail: "Downloaded local Hugging Face weights and snapshots. Review before moving old models to Trash.",
            regenerates: false
        ),
        AIStorageRoot(
            relativePath: ".ollama/models",
            title: "Ollama Local Models",
            detail: "Local GGUF/Ollama model weights stored on disk. Prefer `ollama rm <model>` or review before Trash.",
            regenerates: false
        ),
        AIStorageRoot(
            relativePath: ".lmstudio/models",
            title: "LM Studio Local Models",
            detail: "Local model weights downloaded by LM Studio. Review unused checkpoints before moving to Trash.",
            regenerates: false
        ),
        AIStorageRoot(
            relativePath: ".cache/mlx",
            title: "Apple MLX Model Cache",
            detail: "Cached Apple Silicon MLX weights and compiled kernels.",
            regenerates: false
        ),
        AIStorageRoot(
            relativePath: ".cache/torch",
            title: "PyTorch Cache & Weights",
            detail: "PyTorch hub checkpoints and inductor build caches.",
            regenerates: false
        ),
        AIStorageRoot(
            relativePath: "Library/Caches/ms-playwright",
            title: "Playwright Browser Binaries",
            detail: "Downloaded headless Chromium/Firefox/WebKit binaries for Playwright. Re-downloads on demand.",
            regenerates: true
        ),
        AIStorageRoot(
            relativePath: ".cache/ms-playwright",
            title: "Playwright Browser Cache",
            detail: "Downloaded Playwright headless browsers. Safely regenerates via `npx playwright install`.",
            regenerates: true
        ),
        AIStorageRoot(
            relativePath: ".cache/puppeteer",
            title: "Puppeteer Browser Cache",
            detail: "Cached Chromium binaries for Puppeteer. Safely regenerates when needed.",
            regenerates: true
        ),
    ]

    private func scanAIModelStorage(checker: SafetyChecker) async -> (candidates: [AuditCandidate], warnings: [String]) {
        var candidates: [AuditCandidate] = []
        var warnings: [String] = []
        let fm = FileManager.default

        for root in Self.aiStorageRoots {
            if Task.isCancelled { break }
            let url = homeDirectory.appending(path: root.relativePath)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard checker.validateForScan(url, moduleID: AssistantWatchlistModule.moduleID).isSafe else { continue }

            do {
                let size = try await DiskAnalyzer.directorySize(at: url)
                guard size >= 50 * 1_048_576 else { continue } // >= 50 MiB
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let cleanupCheck = checker.validateForCleanup(
                    url,
                    moduleID: AssistantWatchlistModule.moduleID,
                    itemType: .directory
                )
                let tier: AuditTier = (root.regenerates && cleanupCheck.isSafe) ? .readyToClean : .needsReview
                candidates.append(AuditCandidate(
                    path: url.path,
                    title: root.title,
                    detail: root.detail,
                    category: "AI & ML Storage",
                    sizeBytes: size,
                    tier: tier,
                    origin: .deterministic,
                    moduleID: AssistantWatchlistModule.moduleID,
                    destinationFeature: Feature.developerDiskMap.rawValue,
                    regeneratesAutomatically: root.regenerates,
                    isDirectory: true,
                    lastModified: modified,
                    protectedReason: cleanupCheck.isSafe ? nil : cleanupCheck.reason
                ))
            } catch {
                warnings.append("Could not measure \(root.title): \(error.localizedDescription)")
            }
        }

        return (candidates, warnings)
    }

    // MARK: - Heavy Unknown Directory Reconnaissance

    private func discoverHeavyDirectories(
        excluding coveredPaths: Set<String>,
        checker: SafetyChecker
    ) async -> (directories: [MeasuredDirectory], warnings: [String]) {
        let searchRoots = [
            homeDirectory.appending(path: "Library/Caches"),
            homeDirectory.appending(path: "Library/Application Support"),
            homeDirectory.appending(path: "Library/Containers"),
            homeDirectory.appending(path: ".cache"),
            homeDirectory.appending(path: "Downloads"),
        ]

        let fm = FileManager.default
        var measured: [MeasuredDirectory] = []
        var warnings: [String] = []
        var unfinished: [String] = []
        var unreadable: [String] = []
        let deadline = ProcessInfo.processInfo.systemUptime + reconnaissanceBudget

        for root in searchRoots {
            if Task.isCancelled { break }
            guard fm.fileExists(atPath: root.path) else { continue }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                unfinished.append(root.lastPathComponent)
                continue
            }

            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    options: []
                )
            } catch {
                warnings.append("Reconnaissance skipped \(root.lastPathComponent): \(error.localizedDescription)")
                continue
            }

            // Cap per-root entries so reconnaissance stays snappy on giant folders.
            if children.count > Self.maximumChildrenPerRoot {
                warnings.append(
                    "Reconnaissance checked \(Self.maximumChildrenPerRoot) of \(children.count) items in "
                        + "\(root.lastPathComponent).")
            }
            for child in children.prefix(Self.maximumChildrenPerRoot) {
                if Task.isCancelled { break }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    unfinished.append(root.lastPathComponent)
                    break
                }
                let standardized = child.standardizedFileURL.path
                guard !coveredPaths.contains(standardized) else { continue }
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      values.isDirectory == true,
                      values.isSymbolicLink != true else { continue }
                guard !Self.isConversationHistory(standardized) else { continue }
                guard checker.validateForScan(child, moduleID: AssistantWatchlistModule.moduleID).isSafe else { continue }

                guard let measurement = try? await DiskAnalyzer.boundedDirectorySize(at: child, deadline: deadline)
                else { continue }
                guard measurement.isComplete else {
                    // A partial size is a lower bound, so it is reported and never offered as a candidate.
                    let entry = "\(child.lastPathComponent) (at least \(measurement.bytes.formattedFileSize))"
                    if ProcessInfo.processInfo.systemUptime >= deadline {
                        unfinished.append(entry)
                    } else {
                        unreadable.append(entry)
                    }
                    continue
                }
                let size = measurement.bytes
                guard size >= minimumInterestingBytes else { continue }

                let sample = (try? fm.contentsOfDirectory(atPath: child.path))?
                    .prefix(6)
                    .sorted() ?? []

                measured.append(MeasuredDirectory(
                    path: standardized,
                    sizeBytes: size,
                    lastModified: values.contentModificationDate,
                    sampleChildren: Array(sample)
                ))
            }
        }

        if !unfinished.isEmpty {
            warnings.append(
                "Reconnaissance ran out of time before finishing: \(unfinished.joined(separator: ", ")).")
        }
        if !unreadable.isEmpty {
            warnings.append(
                "Reconnaissance could not read everything in: \(unreadable.joined(separator: ", ")).")
        }

        let top = measured.sorted { $0.sizeBytes > $1.sizeBytes }.prefix(30)
        return (Array(top), warnings)
    }

    // MARK: - Local Read-Only Agent Audit (Claude CLI -> Codex CLI)

    /// The agent only classifies the inventory in its prompt, so it gets no tools, no MCP
    /// servers and no saved session. `--tools ""` disables every built-in tool.
    static func claudeArguments(prompt: String) -> [String] {
        [
            "-p", "--tools", "", "--strict-mcp-config", "--no-session-persistence",
            "--json-schema", auditSchemaString, prompt,
        ]
    }

    /// The read-only sandbox still lets Codex open files, so the tools that can
    /// are off, along with the person's own MCP servers and hooks. A version that
    /// doesn't know these options refuses to run instead of running with more access.
    static func codexArguments(prompt: String, schema: URL, output: URL) -> [String] {
        [
            "exec",
            "--skip-git-repo-check",
            "--sandbox", "read-only",
            "--ignore-user-config",
            "-c", "features.shell_tool=false",
            "-c", "features.view_image=false",
            "-c", "features.apps=false",
            "--ephemeral",
            "--output-schema", schema.path,
            "-o", output.path,
            prompt,
        ]
    }

    private func runLocalAgent(prompt: String) async -> (payload: AgentPayload?, provider: String?, warning: String?) {
        var errors: [String] = []

        if let claude = executableResolver("claude") {
            do {
                let result = try await commandRunner(
                    claude,
                    Self.claudeArguments(prompt: prompt),
                    Self.providerTimeout
                )
                if result.didSucceed, let payload = Self.parseAgentPayload(result.output) {
                    return (payload, "Claude CLI", nil)
                }
                let detail = result.error.isEmpty ? result.output : result.error
                errors.append("Claude CLI audit failed: \(detail.prefix(200))")
            } catch {
                errors.append("Claude CLI audit failed: \(error.localizedDescription)")
            }
        }

        if let codex = executableResolver("codex") {
            let tmp = FileManager.default.temporaryDirectory
            let schemaURL = tmp.appending(path: "macsweep-audit-schema-\(UUID().uuidString).json")
            let outputURL = tmp.appending(path: "macsweep-audit-out-\(UUID().uuidString).json")
            defer {
                try? FileManager.default.removeItem(at: schemaURL)
                try? FileManager.default.removeItem(at: outputURL)
            }
            do {
                try Self.auditSchemaString.write(to: schemaURL, atomically: true, encoding: .utf8)
                let result = try await commandRunner(
                    codex,
                    Self.codexArguments(prompt: prompt, schema: schemaURL, output: outputURL),
                    Self.providerTimeout
                )
                let text = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? result.output
                if result.didSucceed, let payload = Self.parseAgentPayload(text) {
                    return (payload, "Codex CLI", nil)
                }
                let detail = result.error.isEmpty ? result.output : result.error
                errors.append("Codex CLI audit failed: \(detail.prefix(200))")
            } catch {
                errors.append("Codex CLI audit failed: \(error.localizedDescription)")
            }
        }

        let warning = errors.isEmpty ? nil : errors.joined(separator: " ")
        return (nil, nil, warning)
    }

    private func validateAgentCandidates(
        _ entries: [AgentPayload.Entry],
        knownSizes: [String: MeasuredDirectory],
        checker: SafetyChecker
    ) async -> [AuditCandidate] {
        var results: [AuditCandidate] = []
        var seen = Set<String>()

        for entry in entries {
            let expanded = URL(fileURLWithPath: entry.path.expandingTilde).standardizedFileURL
            let canonicalPath = expanded.path
            guard seen.insert(canonicalPath).inserted else { continue }
            guard !Self.isConversationHistory(canonicalPath),
                  !Self.isSensitiveDirectory(canonicalPath) else { continue }
            guard !EditorCleanupOwnership.overlaps(expanded),
                  DeveloperCleanupOwnership.owner(of: expanded) == nil else {
                continue
            }
            guard FileManager.default.fileExists(atPath: canonicalPath) else { continue }
            guard checker.validateForScan(expanded, moduleID: AssistantWatchlistModule.moduleID).isSafe else {
                continue
            }

            // Always use locally measured bytes — never trust an LLM size guess.
            let measured = knownSizes[canonicalPath]
            let sizeBytes: Int64
            if let known = measured {
                sizeBytes = known.sizeBytes
            } else if let computed = try? await DiskAnalyzer.size(of: expanded), computed > 0 {
                sizeBytes = computed
            } else {
                continue
            }

            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: canonicalPath, isDirectory: &isDir)
            let cleanupCheck = checker.validateForCleanup(
                expanded,
                moduleID: AssistantWatchlistModule.moduleID,
                itemType: isDir.boolValue ? .directory : .file
            )

            // Agent discoveries default to `needsReview`; only explicitly regenerable
            // cache directories inside cache roots that pass cleanup checks become `readyToClean`.
            let lower = canonicalPath.lowercased()
            let inCacheLocation = lower.contains("/library/caches/")
                || lower.contains("/.cache/")
                || lower.contains("code cache")
                || lower.contains("gpucache")
            let regenerates = entry.regeneratesAutomatically ?? false
            let tier: AuditTier
            if cleanupCheck.isSafe && regenerates && inCacheLocation && entry.recommendedTier == "ready-to-clean" {
                tier = .readyToClean
            } else {
                tier = .needsReview
            }

            results.append(AuditCandidate(
                path: canonicalPath,
                title: entry.title ?? expanded.lastPathComponent,
                detail: entry.rationale,
                category: entry.category ?? "Agent Discovery",
                sizeBytes: sizeBytes,
                tier: tier,
                origin: .agentDiscovery,
                moduleID: AssistantWatchlistModule.moduleID,
                regeneratesAutomatically: regenerates,
                isDirectory: isDir.boolValue,
                lastModified: measured?.lastModified,
                protectedReason: cleanupCheck.isSafe ? nil : cleanupCheck.reason
            ))
        }

        return results
    }

    static func parseAgentPayload(_ text: String) -> AgentPayload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        let slice = String(trimmed[start...end])
        guard let data = slice.data(using: .utf8) else { return nil }
        if let direct = try? JSONDecoder().decode(AgentPayload.self, from: data) {
            return direct
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let structured = json["structured_output"],
           let nestedData = try? JSONSerialization.data(withJSONObject: structured),
           let decoded = try? JSONDecoder().decode(AgentPayload.self, from: nestedData) {
            return decoded
        }
        return nil
    }

    static func makeAuditPrompt(directories: [MeasuredDirectory]) -> String {
        let formatter = ISO8601DateFormatter()
        let lines = directories.map { dir -> String in
            let modified = dir.lastModified.map { formatter.string(from: $0) } ?? "unknown"
            let children = dir.sampleChildren.isEmpty ? "" : " | sample: \(dir.sampleChildren.joined(separator: ", "))"
            return "- \(dir.path) | size=\(dir.sizeBytes.formattedFileSize) | modified=\(modified)\(children)"
        }.joined(separator: "\n")

        return """
        You are MacSweep's read-only passive disk auditor for a developer Mac.
        Review the measured heavy directories below and identify genuine cleanup or review candidates.

        Rules:
        - ONLY reference exact paths present in the list below (or safe cache subdirectories you can see in sample children).
        - NEVER flag conversation archives (.claude/projects, .codex/sessions, .codex/archived_sessions, local-agent-mode-sessions), credentials, keychains, SSH keys, mail databases, or user source code.
        - Mark `recommended_tier` as "ready-to-clean" ONLY for strictly regenerable caches (GPU/Code/Shader caches, browser caches, temp build caches).
        - Mark `recommended_tier` as "needs-review" for downloaded models, app data, exports, installers, or anything the user might still want.
        - Write a crisp 1-2 sentence `summary` explaining where the biggest reclaimable bloat is.

        Measured directories:
        \(lines)
        """
    }

    static var auditSchemaString: String {
        """
        {
          "type": "object",
          "required": ["summary", "candidates"],
          "additionalProperties": false,
          "properties": {
            "summary": { "type": "string" },
            "candidates": {
              "type": "array",
              "items": {
                "type": "object",
                "required": ["path", "rationale", "recommended_tier"],
                "properties": {
                  "path": { "type": "string" },
                  "title": { "type": "string" },
                  "category": { "type": "string" },
                  "rationale": { "type": "string" },
                  "regenerates_automatically": { "type": "boolean" },
                  "recommended_tier": {
                    "type": "string",
                    "enum": ["ready-to-clean", "needs-review"]
                  }
                }
              }
            }
          }
        }
        """
    }

    private static func isSensitiveDirectory(_ path: String) -> Bool {
        let components = Set(URL(fileURLWithPath: path.expandingTilde).standardized.pathComponents.map { $0.lowercased() })
        return !components.isDisjoint(with: [".ssh", ".gnupg", ".aws", ".kube", "keychains"])
    }

    private static func isConversationHistory(_ path: String) -> Bool {
        let components = URL(fileURLWithPath: path.expandingTilde).standardized.pathComponents.map { $0.lowercased() }
        if components.contains(where: { ["vm_bundles", "claude-code-vm", "local-agent-mode-sessions"].contains($0) }) {
            return true
        }
        for (index, component) in components.enumerated() where index + 1 < components.count {
            if component == ".codex", ["sessions", "archived_sessions"].contains(components[index + 1]) { return true }
            if component == ".claude", components[index + 1] == "projects" { return true }
        }
        return false
    }
}
