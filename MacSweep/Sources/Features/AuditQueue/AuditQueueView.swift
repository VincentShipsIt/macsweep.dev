import AppKit
import SwiftUI

/// Primary agent-led home screen showing persisted findings from MacSweep's
/// passive disk auditor. Loads immediately from `audit-cache.json` with zero
/// forced clicking, grouping findings into Ready to Clean, Needs Your Call,
/// and Environment & Health.
struct AuditQueueView: View {
    @EnvironmentObject var appState: AppState
    @State private var deselectedReadyIDs: Set<AuditCandidate.ID> = []
    @State private var pendingCandidatesToClean: [AuditCandidate] = []
    @State private var showingCleanupReview = false
    @State private var agentReview: AgentCleanupReview?
    @State private var showingAgentCleanupReview = false
    @State private var showFDABanner = true
    @State private var snapshotOverride: PassiveAuditSnapshot?

    init(snapshot: PassiveAuditSnapshot? = nil) {
        _snapshotOverride = State(initialValue: snapshot)
    }

    private var activeSnapshot: PassiveAuditSnapshot? {
        snapshotOverride ?? appState.auditSnapshot
    }

    private var readyCandidates: [AuditCandidate] {
        activeSnapshot?.readyCandidates ?? []
    }

    private var selectedReadyCandidates: [AuditCandidate] {
        readyCandidates.filter { !deselectedReadyIDs.contains($0.id) && $0.isDirectlyCleanable }
    }

    private var selectedReadyBytes: Int64 {
        selectedReadyCandidates.reduce(0) { $0 + $1.sizeBytes }
    }

    /// What the next clean removes: as much of the selection as the size limit allows.
    private var nextBatch: [AuditCandidate] {
        DeletionGuard.fromPreferences().batch(from: selectedReadyCandidates)
    }

    private var reviewCandidates: [AuditCandidate] {
        activeSnapshot?.reviewCandidates ?? []
    }

    private var environmentCandidates: [AuditCandidate] {
        activeSnapshot?.environmentCandidates ?? []
    }

    private var pendingCleanupItems: [CleanupItem] {
        pendingCandidatesToClean.compactMap { $0.toCleanupItem() }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !appState.hasFullDiskAccess && showFDABanner && snapshotOverride == nil {
                FullDiskAccessWarningBanner(scope: .smartCare) {
                    showFDABanner = false
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 6)
            }

            if let snapshot = activeSnapshot {
                queueList(for: snapshot)
            } else {
                if appState.hasAgentCleanupActivity {
                    List { AgentCleanupRequestsSection(onReview: reviewAgentRequest) }
                        .listStyle(.inset)
                        .macSweepListSurface()
                        .frame(maxHeight: 280)
                }
                emptyInitialState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Queue")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await appState.refreshPassiveAudit(includeAgent: false) }
                } label: {
                    Label(appState.isAuditing ? "Auditing…" : "Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(appState.isAuditing)
                .help("Run fast passive audit and update cache")

                Button {
                    Task { await appState.refreshPassiveAudit(includeAgent: true) }
                } label: {
                    Label("Deep Agent Audit", systemImage: "sparkles")
                }
                .disabled(appState.isAuditing)
                .help("Use local Claude/Codex CLI (read-only) to audit unknown heavy folders")

                Button {
                    appState.selectedFeature = .assistant
                } label: {
                    Label("Ask Agent", systemImage: "bubble.left.and.text.bubble.right")
                }
                .help("Open Agent console")
            }
        }
        .cleanupReview(
            isPresented: $showingCleanupReview,
            items: pendingCleanupItems,
            disposition: .forItems(pendingCleanupItems),
            note: "Every path is re-checked live by SafetyChecker and DeletionGuard before any file changes.",
            onConfirm: {
                let result = await appState.cleanAuditCandidates(
                    pendingCandidatesToClean,
                    confirmedLargeDeletion: true
                )
                return result
            }
        )
        .cleanupReview(
            isPresented: $showingAgentCleanupReview,
            items: agentReview?.items ?? [],
            disposition: .forItems(agentReview?.items ?? []),
            note: agentReviewNote,
            alreadySkipped: agentReview?.skipped.count ?? 0,
            onConfirm: {
                guard let agentReview else { return nil }
                return await appState.approveAgentCleanup(agentReview)
            }
        )
        .onChange(of: showingAgentCleanupReview) { _, isPresented in
            if !isPresented { agentReview = nil }
        }
        .onChange(of: showingCleanupReview) { _, isPresented in
            if !isPresented {
                pendingCandidatesToClean = []
            }
        }
    }

    // MARK: - Agent Requests

    private var agentReviewNote: String {
        let skipped = agentReview?.skipped.count ?? 0
        let base = "An agent suggested this. MacSweep just scanned again, and these items are unchanged since the agent's scan."
        guard skipped > 0 else { return base }
        return base + " \(skipped) other \(skipped == 1 ? "item" : "items") will be skipped."
    }

    private func reviewAgentRequest(_ plan: AgentCleanupPlan) {
        Task {
            guard let review = await appState.prepareAgentCleanup(plan) else { return }
            agentReview = review
            showingAgentCleanupReview = true
        }
    }

    // MARK: - Populated Queue

    private func queueList(for snapshot: PassiveAuditSnapshot) -> some View {
        List {
            Section {
                heroHeader(for: snapshot)

                if appState.isAuditing {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(appState.auditStatusMessage ?? "Refreshing passive audit cache…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                if let deletionError = appState.lastDeletionError {
                    StatusMessageRow(
                        icon: "exclamationmark.triangle",
                        tint: .red,
                        title: "Cleanup Error",
                        detail: deletionError
                    )
                }

                if !snapshot.warnings.isEmpty {
                    DisclosureGroup {
                        ForEach(snapshot.warnings, id: \.self) { warning in
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } label: {
                        StatusMessageRow(
                            icon: "info.circle",
                            tint: .orange,
                            title: "Not fully checked (\(snapshot.warnings.count))",
                            detail: snapshot.warnings[0]
                        )
                    }
                }
            }

            if snapshotOverride == nil, appState.hasAgentCleanupActivity {
                AgentCleanupRequestsSection(onReview: reviewAgentRequest)
            }

            if !readyCandidates.isEmpty {
                Section {
                    ForEach(AuditCandidateGroup.groups(of: readyCandidates)) { group in
                        if group.isCollapsed {
                            DisclosureGroup {
                                ForEach(group.candidates) { readyRow($0) }
                            } label: {
                                readyGroupRow(group)
                            }
                        } else {
                            ForEach(group.candidates) { readyRow($0) }
                        }
                    }
                } header: {
                    HStack {
                        Text("Ready to Clean")
                        Spacer()
                        Text("\(selectedReadyCandidates.count) of \(readyCandidates.count) selected · \(selectedReadyBytes.formattedFileSize)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            if !reviewCandidates.isEmpty {
                Section {
                    ForEach(AuditCandidateGroup.groups(of: reviewCandidates)) { group in
                        if group.isCollapsed {
                            DisclosureGroup {
                                ForEach(group.candidates) { reviewRow($0) }
                            } label: {
                                groupLabel(group)
                            }
                        } else {
                            ForEach(group.candidates) { reviewRow($0) }
                        }
                    }
                } header: {
                    HStack {
                        Text("Needs Your Call")
                        Spacer()
                        Text("\(reviewCandidates.count) items · \(snapshot.reviewBytes.formattedFileSize)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            if !environmentCandidates.isEmpty {
                Section {
                    ForEach(environmentCandidates) { candidate in
                        environmentRow(candidate)
                    }
                } header: {
                    Text("Environment & Health")
                }
            }

            if readyCandidates.isEmpty && reviewCandidates.isEmpty && environmentCandidates.isEmpty {
                Section {
                    StatusMessageRow(
                        icon: "checkmark.circle.fill",
                        tint: .green,
                        title: "Nothing queued",
                        detail: "Your Mac is clean. Run a Deep Agent Audit anytime to inspect unknown folders."
                    )
                }
            }
        }
        .listStyle(.inset)
        .macSweepListSurface()
    }

    private func heroHeader(for snapshot: PassiveAuditSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(MacSweepTheme.accent)
                    .frame(width: 42, height: 42)
                    .background(MacSweepTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(snapshot.machineName)
                            .font(.headline)

                        if let provider = snapshot.agentProvider {
                            Text(provider)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.16), in: Capsule())
                                .foregroundStyle(.purple)
                        }
                    }

                    Text(snapshot.agentSummary ?? "Passive disk audit ready for review.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 12) {
                        Label(
                            "Audited \(snapshot.generatedAt.formatted(.relative(presentation: .named)))",
                            systemImage: "clock"
                        )
                        if let free = snapshot.diskFreeBytes, let total = snapshot.diskTotalBytes, total > 0 {
                            Label(
                                "\(free.formattedFileSize) free of \(total.formattedFileSize)",
                                systemImage: "internaldrive"
                            )
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 12)

                if !selectedReadyCandidates.isEmpty {
                    cleanReadyButton
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var cleanReadyButton: some View {
        let batch = nextBatch
        let batchBytes = batch.reduce(0) { $0 + $1.sizeBytes }
        let limit = DeletionGuard.fromPreferences().maxTotalSize.formattedFileSize
        return VStack(alignment: .trailing, spacing: 6) {
            Button {
                pendingCandidatesToClean = batch
                showingCleanupReview = true
            } label: {
                Label("Clean Ready (\(batchBytes.formattedFileSize))", systemImage: "trash")
            }
            .glassButton(prominent: true)
            .tint(.green)
            .disabled(appState.isAuditing || batch.isEmpty)

            if batch.count < selectedReadyCandidates.count {
                Text(batch.isEmpty
                    ? "Every selected item is over your \(limit) limit. Raise Max delete size in Settings > Safety."
                    : "One clean is limited to \(limit). "
                        + "The other \((selectedReadyBytes - batchBytes).formattedFileSize) stays here for the next one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 220, alignment: .trailing)
            }
        }
    }

    // MARK: - Rows

    private func readyGroupRow(_ group: AuditCandidateGroup) -> some View {
        let ids = Set(group.candidates.map(\.id))
        let isSelected = deselectedReadyIDs.isDisjoint(with: ids)
        return HStack(spacing: 12) {
            Button {
                if isSelected {
                    deselectedReadyIDs.formUnion(ids)
                } else {
                    deselectedReadyIDs.subtract(ids)
                }
            } label: {
                Image(systemName: isSelected
                    ? "checkmark.circle.fill" : ids.isSubset(of: deselectedReadyIDs) ? "circle" : "minus.circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Deselect all \(group.title)" : "Select all \(group.title)")

            groupLabel(group)
        }
    }

    private func groupLabel(_ group: AuditCandidateGroup) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(group.title)
                    .font(.subheadline.weight(.medium))
                Text("\(group.candidates.count) items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(group.bytes.formattedFileSize)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.vertical, 4)
    }

    private func readyRow(_ candidate: AuditCandidate) -> some View {
        let isSelected = !deselectedReadyIDs.contains(candidate.id)
        return HStack(spacing: 12) {
            Button {
                if isSelected {
                    deselectedReadyIDs.insert(candidate.id)
                } else {
                    deselectedReadyIDs.remove(candidate.id)
                }
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Deselect \(candidate.title)" : "Select \(candidate.title)")

            candidateDetails(candidate)

            Spacer(minLength: 8)

            Text(candidate.formattedSize)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()

            candidateQuickButtons(candidate, showTrash: false)
        }
        .padding(.vertical, 4)
    }

    private func reviewRow(_ candidate: AuditCandidate) -> some View {
        HStack(spacing: 12) {
            Image(systemName: candidate.origin == .agentDiscovery ? "sparkles" : "exclamationmark.circle")
                .font(.body.weight(.semibold))
                .foregroundStyle(candidate.origin == .agentDiscovery ? .purple : .orange)
                .frame(width: 24)

            candidateDetails(candidate)

            Spacer(minLength: 8)

            Text(candidate.formattedSize)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()

            candidateQuickButtons(candidate, showTrash: candidate.isDirectlyCleanable)
        }
        .padding(.vertical, 4)
    }

    private func environmentRow(_ candidate: AuditCandidate) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "stethoscope")
                .font(.body)
                .foregroundStyle(.blue)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.title)
                    .font(.subheadline.weight(.medium))
                Text(candidate.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if let feature = candidate.destinationFeature.flatMap(Feature.init(rawValue:)) {
                Button("Inspect") {
                    appState.selectedFeature = feature
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func candidateDetails(_ candidate: AuditCandidate) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(candidate.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                Text(candidate.category)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
                    .foregroundStyle(.secondary)

                if candidate.origin == .agentDiscovery {
                    Text("Agent")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.15), in: Capsule())
                        .foregroundStyle(.purple)
                }
            }

            Text(candidate.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            if let path = candidate.path {
                Text(path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func candidateQuickButtons(_ candidate: AuditCandidate, showTrash: Bool) -> some View {
        HStack(spacing: 6) {
            if let feature = candidate.destinationFeature.flatMap(Feature.init(rawValue:)) {
                Button {
                    appState.selectedFeature = feature
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                }
                .buttonStyle(.borderless)
                .help("Open \(feature.rawValue)")
            }

            if let path = candidate.path {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")

                Button {
                    appState.protectAuditCandidate(candidate)
                } label: {
                    Image(systemName: "lock.shield")
                }
                .buttonStyle(.borderless)
                .help("Protect forever (adds to ~/.macsweepprotect)")
            }

            if showTrash {
                Button {
                    pendingCandidatesToClean = [candidate]
                    showingCleanupReview = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .help("Review and move to Trash")
            }
        }
    }

    // MARK: - Empty State (First Launch Before First Audit)

    private var emptyInitialState: some View {
        VStack(spacing: 18) {
            Spacer()

            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 46))
                .foregroundStyle(MacSweepTheme.accent)

            Text("Passive Disk Audit Queue")
                .font(.title2.weight(.semibold))

            Text(
                "MacSweep audits caches, developer artifacts, local AI/ML weights, and heavy unknown folders in the background and caches a ready-to-approve cleanup brief."
            )
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)

            if appState.isAuditing {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(appState.auditStatusMessage ?? "Auditing disk…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } else {
                HStack(spacing: 12) {
                    Button {
                        Task { await appState.refreshPassiveAudit(includeAgent: false) }
                    } label: {
                        Label("Build Audit Cache", systemImage: "play.fill")
                    }
                    .glassButton(prominent: true)

                    Button {
                        Task { await appState.refreshPassiveAudit(includeAgent: true) }
                    } label: {
                        Label("Run Deep Agent Audit", systemImage: "sparkles")
                    }
                    .glassButton()
                }
                .padding(.top, 4)
            }

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
