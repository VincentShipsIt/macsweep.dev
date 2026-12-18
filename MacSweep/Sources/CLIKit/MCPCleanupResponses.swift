import AppKit
import Foundation
import MacSweepCore

/// What `macsweep_dry_run` returns.
struct MCPDryRunResponse: Encodable {
    static let itemLimit = 200
    static let retainedLimit = 100

    /// Missing when there is nothing to clean, so there is no plan to request.
    let planId: String?
    let expiresAt: Date?
    let modules: [String]
    let totalItems: Int
    let totalBytes: Int64
    /// Largest first. `macsweep_cleanup_status` pages through the rest.
    let items: [MCPPlanItem]
    let itemsTruncated: Bool
    let totalRetained: Int
    let retained: [AgentCleanupPlan.RetainedItem]
    let retainedTruncated: Bool
    let moduleErrors: [MCPModuleError]
    let blockedReason: String?
    let nextStep: String

    init(_ plan: AgentCleanupPlan) {
        let isEmpty = plan.items.isEmpty
        planId = isEmpty ? nil : plan.id.uuidString
        expiresAt = isEmpty ? nil : plan.expiresAt
        modules = plan.modules
        totalItems = plan.items.count
        totalBytes = plan.totalBytes
        items = plan.items.prefix(Self.itemLimit).map { MCPPlanItem($0, entry: nil) }
        itemsTruncated = plan.items.count > Self.itemLimit
        totalRetained = plan.retained.count
        retained = Array(plan.retained.prefix(Self.retainedLimit))
        retainedTruncated = plan.retained.count > Self.retainedLimit
        moduleErrors = plan.moduleErrors.map { MCPModuleError(module: $0.path, message: $0.message) }
        blockedReason = plan.blockedReason
        if isEmpty {
            nextStep = plan.moduleErrors.isEmpty
                ? "Nothing to clean. No files were changed."
                : "Nothing to clean in the modules that could be scanned. See moduleErrors for the rest."
        } else if plan.blockedReason != nil {
            nextStep = "MacSweep would refuse this plan. Run macsweep_dry_run again with fewer modules."
        } else {
            nextStep = "Nothing was removed. To clean these items, call macsweep_request_cleanup with this planId. "
                + "The person at the Mac decides in MacSweep."
        }
    }
}

struct MCPModuleError: Encodable {
    let module: String
    let message: String
}

struct MCPPlanItem: Encodable {
    let module: String
    let path: String
    let type: String
    let size: Int64
    let disposition: String
    let reviewReason: String?
    let outcome: AgentCleanupReceipt.Outcome?
    let message: String?

    init(_ item: AgentCleanupPlan.Item, entry: AgentCleanupReceipt.Entry?) {
        module = item.module
        path = item.path
        type = item.type
        size = item.size
        disposition = entry?.action ?? item.disposition
        reviewReason = item.reviewReason
        outcome = entry?.outcome
        message = entry?.message
    }
}

/// What `macsweep_request_cleanup` and `macsweep_cleanup_status` return.
struct MCPCleanupStatusResponse: Encodable {
    static let defaultLimit = 50
    static let maximumLimit = 200

    struct ReceiptSummary: Encodable {
        let removed: Int
        let skipped: Int
        let failed: Int
        let removedBytes: Int64
        let message: String?
    }

    let planId: String
    let state: AgentCleanupPlan.State
    let expiresAt: Date
    let requestedAt: Date?
    let finishedAt: Date?
    let totalItems: Int
    let totalBytes: Int64
    let receipt: ReceiptSummary?
    let items: [MCPPlanItem]?
    let nextOffset: Int?
    let nextStep: String

    /// `page` is nil for a request, where the agent already has the items.
    init(_ plan: AgentCleanupPlan, page: (offset: Int, limit: Int)?, nextStep override: String? = nil) {
        let state = plan.state()
        planId = plan.id.uuidString
        self.state = state
        expiresAt = plan.expiresAt
        requestedAt = plan.requestedAt
        finishedAt = plan.finishedAt
        totalItems = plan.items.count
        totalBytes = plan.totalBytes
        receipt = plan.receipt.map {
            ReceiptSummary(
                removed: $0.count(.removed),
                skipped: $0.count(.skipped),
                failed: $0.count(.failed),
                removedBytes: $0.removedBytes,
                message: $0.message
            )
        }
        if let page {
            let entries = Dictionary(
                (plan.receipt?.entries ?? []).map { ([$0.module, $0.path], $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let slice = plan.items.dropFirst(page.offset).prefix(page.limit)
            items = slice.map { MCPPlanItem($0, entry: entries[[$0.module, $0.path]]) }
            let end = page.offset + slice.count
            nextOffset = !slice.isEmpty && end < plan.items.count ? end : nil
        } else {
            items = nil
            nextOffset = nil
        }
        nextStep = override ?? Self.nextStep(for: state)
    }

    private static func nextStep(for state: AgentCleanupPlan.State) -> String {
        switch state {
        case .planned:
            return "Not requested yet. Call macsweep_request_cleanup to ask the person at the Mac."
        case .requested:
            return "Waiting for the person at the Mac to review it in MacSweep. Nothing has been removed."
        case .running:
            return "The person approved it and MacSweep is cleaning. Check again shortly."
        case .completed:
            return "Finished. The receipt shows what was removed and what was skipped."
        case .failed:
            return "Finished with errors. Check each item's outcome. A plan runs once, so start again with macsweep_dry_run."
        case .declined:
            return "The person declined. Nothing was removed. Don't ask again unless they tell you to."
        case .expired:
            return "Expired before it was approved. Nothing was removed. Run macsweep_dry_run for a new plan."
        }
    }
}

/// Brings MacSweep forward so the person sees a new request.
public enum MacSweepAppLauncher {
    public static let bundleIdentifier = "dev.macsweep.app"

    /// Returns false when the app isn't installed or macOS wouldn't open it.
    public static func open() async -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return false
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return true
        } catch {
            return false
        }
    }
}
