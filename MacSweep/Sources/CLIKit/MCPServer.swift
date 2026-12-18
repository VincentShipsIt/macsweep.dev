import Foundation
import MacSweepCore

/// Lightweight local stdio Model Context Protocol (MCP) server (`macsweep mcp`).
///
/// Speaks newline-delimited JSON-RPC 2.0 over stdin/stdout so local coding
/// agents (Claude Code, Codex, Cursor, Claude Desktop, T3) can read MacSweep's
/// passive audit cache, inspect disk usage, run Environment Doctor, preview
/// dry-run cleanup plans, and add `~/.macsweepprotect` rules without a hosted
/// cloud backend.
///
/// Safety contract: every tool exposed by `macsweep mcp` is strictly read-only
/// or writes only to `~/.macsweepprotect`. No files are deleted over MCP.
public struct MCPServer: Sendable {
    public static let protocolVersion = "2024-11-05"

    private let auditService: PassiveAuditService
    private let headlessService: MacSweepHeadlessService

    public init(
        auditService: PassiveAuditService = PassiveAuditService(),
        headlessService: MacSweepHeadlessService = MacSweepHeadlessService()
    ) {
        self.auditService = auditService
        self.headlessService = headlessService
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
                let modules = arguments["modules"] as? [String]
                // Explicit modules replace Smart Care; the selection rejects both together.
                let smartCare = arguments["smart_care"] as? Bool ?? (modules == nil)
                let plan = try await headlessService.prepareCleanup(
                    request: HeadlessSelectionRequest(moduleIDs: modules, smartCare: smartCare)
                )
                return toolSuccess(encodeCodable([
                    "reclaimableBytes": "\(plan.cleanupPreview.bytesFreed)",
                    "itemsCount": "\(plan.cleanupPreview.itemsProcessed)",
                    "summary": plan.scan.summary.errors.isEmpty
                        ? "Dry run complete (no files deleted)."
                        : "Dry run completed with \(plan.scan.summary.errors.count) module warnings."
                ]))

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
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "macsweep_space_lens",
                "description": "Measure top space-consuming folders under a path (read-only).",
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
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "macsweep_dry_run",
                "description": "Preview an exact safety-checked cleanup plan without deleting any files.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "smart_care": ["type": "boolean", "description": "Use the Smart Care safe default module set (default true unless modules are given)."],
                        "modules": ["type": "array", "items": ["type": "string"], "description": "Optional explicit module IDs."]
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
