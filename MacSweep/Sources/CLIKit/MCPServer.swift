import Foundation
import MacSweepCore

/// Lightweight local stdio Model Context Protocol (MCP) server (`macsweep mcp`).
///
/// Speaks newline-delimited JSON-RPC 2.0 over stdin/stdout so local coding
/// agents (Claude Code, Codex, Cursor, Claude Desktop, T3) can read MacSweep's
/// passive audit cache, inspect disk usage, run Environment Doctor, plan
/// cleanups, ask the person at the Mac to run one, and add
/// `~/.macsweepprotect` rules without a hosted cloud backend.
///
/// Safety contract: no tool deletes files, and no tool can approve a cleanup.
/// `macsweep_request_cleanup` only marks a saved plan as requested. The app then
/// scans again, shows the items and cleans after the person confirms.
public struct MCPServer: Sendable {
    public static let protocolVersion = "2024-11-05"

    private let auditService: PassiveAuditService
    private let headlessService: MacSweepHeadlessService
    private let planStore: AgentCleanupPlanStore
    private let openApp: @Sendable () async -> Bool

    public init(
        auditService: PassiveAuditService = PassiveAuditService(),
        headlessService: MacSweepHeadlessService = MacSweepHeadlessService(),
        planStore: AgentCleanupPlanStore = .shared,
        openApp: @escaping @Sendable () async -> Bool = { await MacSweepAppLauncher.open() }
    ) {
        self.auditService = auditService
        self.headlessService = headlessService
        self.planStore = planStore
        self.openApp = openApp
    }

    public func runStdio() async -> Int32 {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let response = await handleLine(trimmed) {
                if let output = (response + "\n").data(using: .utf8) {
                    FileHandle.standardOutput.write(output)
                }
            }
        }
        return CLIExitCode.success.rawValue
    }

    /// Processes a single JSON-RPC 2.0 request line and returns the serialized
    /// JSON response string (or `nil` for notifications that expect no reply).
    public func handleLine(_ line: String) async -> String? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String else {
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Parse error: invalid JSON-RPC request"]
            ])
        }

        let requestID = object["id"]
        let isNotification = requestID == nil

        switch method {
        case "notifications/initialized", "notifications/cancelled":
            return nil

        case "initialize":
            guard let requestID else { return nil }
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": requestID,
                "result": [
                    "protocolVersion": Self.protocolVersion,
                    "capabilities": [
                        "tools": ["listChanged": false]
                    ],
                    "serverInfo": [
                        "name": "macsweep",
                        "version": MacSweepVersion.current
                    ]
                ]
            ])

        case "ping":
            guard let requestID else { return nil }
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": requestID,
                "result": [:]
            ])

        case "tools/list":
            guard let requestID else { return nil }
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": requestID,
                "result": [
                    "tools": Self.toolDefinitions()
                ]
            ])

        case "tools/call":
            guard let requestID else { return nil }
            let params = object["params"] as? [String: Any] ?? [:]
            guard let toolName = params["name"] as? String else {
                return errorResponse(id: requestID, code: -32602, message: "Missing tool name.")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let result = await invokeTool(name: toolName, arguments: arguments)
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": requestID,
                "result": result
            ])

        default:
            if isNotification { return nil }
            return errorResponse(id: requestID ?? NSNull(), code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tools

    private func invokeTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        do {
            switch name {
            case "macsweep_audit_brief":
                let refresh = arguments["refresh"] as? Bool ?? false
                let includeAgent = arguments["include_agent"] as? Bool ?? false
                let snapshot = await auditService.loadOrAudit(
                    forceRefresh: refresh,
                    includeAgent: includeAgent
                )
                return toolSuccess(encodeCodable(snapshot))

            case "macsweep_disk_space":
                let disk = await headlessService.diskUsage()
                return toolSuccess(encodeCodable(disk))

            case "macsweep_space_lens":
                let path = arguments["path"] as? String
                let depth = min(6, max(1, arguments["depth"] as? Int ?? 2))
                let minMB = max(0, arguments["min_size_mb"] as? Int ?? 50)
                let (minBytes, overflow) = Int64(minMB).multipliedReportingOverflow(by: 1_048_576)
                guard !overflow else {
                    return toolError("'min_size_mb' is too large.")
                }
                let tree = try await headlessService.diskTree(
                    path: path,
                    depth: depth,
                    minSize: minBytes
                )
                return toolSuccess(encodeCodable(tree))

            case "macsweep_doctor":
                let report = await headlessService.doctor()
                return toolSuccess(encodeCodable(report))

            case "macsweep_dry_run":
                // A misread argument would quietly plan more than was asked for.
                let unknown = Set(arguments.keys).subtracting(["modules", "smart_care"]).sorted()
                guard unknown.isEmpty else {
                    return toolError("Unsupported arguments: \(unknown.joined(separator: ", ")). Use modules or smart_care.")
                }
                let modules = arguments["modules"] as? [String]
                guard arguments["modules"] == nil || modules != nil else {
                    return toolError("modules must be a list of module IDs.")
                }
                guard arguments["smart_care"] == nil || arguments["smart_care"] is Bool else {
                    return toolError("smart_care must be true or false.")
                }
                // Explicit modules replace Smart Care; the selection rejects both together.
                let smartCare = arguments["smart_care"] as? Bool ?? (modules == nil)
                let plan = try await headlessService.createAgentCleanupPlan(
                    request: HeadlessSelectionRequest(moduleIDs: modules, smartCare: smartCare),
                    store: planStore
                )
                return toolSuccess(encodeCodable(MCPDryRunResponse(plan)))

            case "macsweep_request_cleanup":
                // Anything beyond the plan ID and a reason would be ignored, so
                // refuse it: an agent must not think it narrowed the cleanup.
                let unknown = Set(arguments.keys).subtracting(["plan_id", "reason"]).sorted()
                guard unknown.isEmpty else {
                    return toolError("Unsupported arguments: \(unknown.joined(separator: ", ")). A cleanup can only be requested by plan_id.")
                }
                let request = try planStore.request(
                    id: try planID(from: arguments),
                    reason: arguments["reason"] as? String
                )
                var nextStep: String?
                if request.isNew, await !openApp() {
                    nextStep = "The request is saved, but MacSweep could not be opened. "
                        + "Ask the person to open MacSweep and review it in the Queue. Nothing has been removed."
                }
                return toolSuccess(encodeCodable(
                    MCPCleanupStatusResponse(request.plan, page: nil, nextStep: nextStep)
                ))

            case "macsweep_cleanup_status":
                guard let plan = planStore.plan(id: try planID(from: arguments)) else {
                    throw AgentCleanupPlanError.notFound
                }
                let offset = max(0, arguments["offset"] as? Int ?? 0)
                let limit = min(
                    MCPCleanupStatusResponse.maximumLimit,
                    max(1, arguments["limit"] as? Int ?? MCPCleanupStatusResponse.defaultLimit)
                )
                return toolSuccess(encodeCodable(
                    MCPCleanupStatusResponse(plan, page: (offset, limit))
                ))

            case "macsweep_protect_path":
                guard let path = arguments["path"] as? String, !path.isEmpty else {
                    return toolError("Missing required argument 'path'.")
                }
                _ = try auditService.protectPathForever(path)
                return toolSuccess("Added '\(path)' to ~/.macsweepprotect and removed it from the audit queue.")

            default:
                return toolError("Unknown tool: \(name)")
            }
        } catch {
            return toolError(error.localizedDescription)
        }
    }

    private func planID(from arguments: [String: Any]) throws -> UUID {
        guard let text = arguments["plan_id"] as? String, let id = UUID(uuidString: text) else {
            throw AgentCleanupPlanError.invalidID
        }
        return id
    }

    private static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "macsweep_audit_brief",
                "description": "Read MacSweep's persisted passive disk audit cache (ready-to-clean caches, AI/ML weights, stale developer artifacts, and environment warnings). Pass refresh=true to run a fresh bounded audit.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "refresh": ["type": "boolean", "description": "Force a fresh passive disk audit instead of reading the cache."],
                        "include_agent": ["type": "boolean", "description": "Also invoke a local read-only Claude/Codex pass to inspect heavy unknown folders."]
                    ]
                ]
            ],
            [
                "name": "macsweep_disk_space",
                "description": "Return current startup volume capacity, used bytes, and free space.",
                "annotations": ["readOnlyHint": true],
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "macsweep_space_lens",
                "description": "Measure top space-consuming folders under a path (read-only).",
                "annotations": ["readOnlyHint": true],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Directory path to inspect (defaults to home directory)."],
                        "depth": ["type": "integer", "description": "Traversal depth from 1 to 6 (default 2)."],
                        "min_size_mb": ["type": "integer", "description": "Minimum folder size in MiB to include (default 50)."]
                    ]
                ]
            ],
            [
                "name": "macsweep_doctor",
                "description": "Run MacSweep Environment Doctor (orphan launch items, broken symlinks, PATH checks, Homebrew doctor).",
                "annotations": ["readOnlyHint": true],
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "macsweep_dry_run",
                "description": "Scan and save an exact cleanup plan without deleting anything. Returns a planId (valid for 24 hours), the largest items, what was kept and why, and modules that failed to scan.",
                "annotations": ["readOnlyHint": true],
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "smart_care": ["type": "boolean", "description": "Plan only what Smart Care recommends (default true unless modules are given)."],
                        "modules": ["type": "array", "items": ["type": "string"], "description": "Module IDs to plan instead of Smart Care, including items that need review."]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "macsweep_request_cleanup",
                "description": "Ask the person at the Mac to run a saved plan. This never deletes anything and you can't approve it: MacSweep opens, scans again, skips anything that changed, and cleans only if they confirm. Poll macsweep_cleanup_status for the result.",
                "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": true],
                "inputSchema": [
                    "type": "object",
                    "required": ["plan_id"],
                    "additionalProperties": false,
                    "properties": [
                        "plan_id": ["type": "string", "description": "The planId returned by macsweep_dry_run."],
                        "reason": ["type": "string", "description": "One short sentence for the person on why you suggest this (up to 280 characters)."]
                    ]
                ]
            ],
            [
                "name": "macsweep_cleanup_status",
                "description": "Read a plan's state (planned, requested, running, completed, failed, declined, expired), its items, and after cleaning a receipt of what was removed, skipped or failed.",
                "annotations": ["readOnlyHint": true],
                "inputSchema": [
                    "type": "object",
                    "required": ["plan_id"],
                    "properties": [
                        "plan_id": ["type": "string", "description": "The planId returned by macsweep_dry_run."],
                        "offset": ["type": "integer", "description": "First item to return (default 0). Use nextOffset from the previous page."],
                        "limit": ["type": "integer", "description": "Items to return, from 1 to 200 (default 50)."]
                    ]
                ]
            ],
            [
                "name": "macsweep_protect_path",
                "description": "Add a path to ~/.macsweepprotect so MacSweep never suggests or cleans it.",
                "inputSchema": [
                    "type": "object",
                    "required": ["path"],
                    "properties": [
                        "path": ["type": "string", "description": "Absolute or ~/ path to protect permanently."]
                    ]
                ]
            ]
        ]
    }

    private func toolSuccess(_ text: String) -> [String: Any] {
        [
            "content": [["type": "text", "text": text]],
            "isError": false
        ]
    }

    private func toolError(_ message: String) -> [String: Any] {
        [
            "content": [["type": "text", "text": message]],
            "isError": true
        ]
    }

    private func errorResponse(id: Any, code: Int, message: String) -> String {
        encodeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message]
        ]) ?? #"{"jsonrpc":"2.0","error":{"code":-32603,"message":"Internal serialization error"}}"#
    }

    private func encodeCodable<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private func encodeJSON(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }
}
