import SwiftUI

extension View {
    /// Presents the shared review → execute → result flow used by cleanup pages.
    /// The async operation must return a factual `CleanupResult` for the
    /// completed operation. Pass nil for `additionalBytes` when no trustworthy
    /// estimate exists. Returning nil dismisses the sheet and leaves the page's
    /// existing error surface responsible for the failure message. Pass
    /// `alreadySkipped` for items left out before the review, so the result
    /// counts them too.
    func cleanupReview(
        isPresented: Binding<Bool>,
        items: [CleanupItem],
        disposition: CleanupDisposition,
        note: String? = nil,
        additionalCount: Int = 0,
        additionalBytes: Int64? = 0,
        additionalModules: [String] = [],
        additionalPaths: [URL] = [],
        alreadySkipped: Int = 0,
        onConfirm: @escaping () async -> CleanupResult?
    ) -> some View {
        modifier(CleanupReviewModifier(
            isPresented: isPresented,
            items: items,
            disposition: disposition,
            note: note,
            additionalCount: additionalCount,
            additionalBytes: additionalBytes,
            additionalModules: additionalModules,
            additionalPaths: additionalPaths,
            alreadySkipped: alreadySkipped,
            onConfirm: onConfirm
        ))
    }
}

extension CleanupDisposition {
    /// Accent for the prominent confirm button. Hard deletes read red;
    /// reversible / mixed dispositions use a milder caution accent.
    var tint: Color {
        switch self {
        case .trash, .permanent: return .red
        case .localCloudCopy, .mixed, .toolNative: return .orange
        }
    }
}

struct CleanupReviewModifier: ViewModifier {
    @Binding var isPresented: Bool
    let items: [CleanupItem]
    let disposition: CleanupDisposition
    let note: String?
    let additionalCount: Int
    let additionalBytes: Int64?
    let additionalModules: [String]
    let additionalPaths: [URL]
    let alreadySkipped: Int
    let onConfirm: () async -> CleanupResult?

    @State private var isRunning = false
    @State private var result: CleanupResult?
    @State private var requestedCount = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: reset) {
            CleanupReviewSheet(
                summary: summary,
                disposition: disposition,
                note: note,
                isRunning: isRunning,
                result: result,
                requestedCount: requestedCount,
                alreadySkipped: alreadySkipped,
                showsSpaceMetric: !items.isEmpty || additionalBytes != nil,
                onCancel: { isPresented = false },
                onConfirm: runCleanup
            )
            .interactiveDismissDisabled(isRunning)
        }
    }

    private var summary: CleanupReviewSummary {
        CleanupReviewSummary(
            items: items,
            additionalCount: additionalCount,
            additionalBytes: additionalBytes ?? 0,
            additionalModules: additionalModules,
            additionalPaths: additionalPaths
        )
    }

    private func runCleanup() {
        guard !isRunning else { return }
        requestedCount = summary.itemCount
        isRunning = true
        Task { @MainActor in
            let completed = await onConfirm()
            isRunning = false
            guard let completed else {
                isPresented = false
                return
            }
            // Cross-fade review → result inside the still-open sheet instead of
            // swapping instantly at the moment cleanup finishes.
            if reduceMotion {
                result = completed
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    result = completed
                }
            }
        }
    }

    private func reset() {
        isRunning = false
        result = nil
        requestedCount = 0
    }
}

private struct CleanupReviewSheet: View {
    let summary: CleanupReviewSummary
    let disposition: CleanupDisposition
    let note: String?
    let isRunning: Bool
    let result: CleanupResult?
    let requestedCount: Int
    let alreadySkipped: Int
    let showsSpaceMetric: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let result {
                resultView(result)
                    .transition(.opacity)
            } else {
                reviewView
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 480, idealHeight: 560)
    }

    private var reviewView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: disposition.icon)
                    .font(.title)
                    .foregroundStyle(summary.exceedsConfirmationThreshold ? .orange : MacSweepTheme.accent)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Review Cleanup")
                        .font(.title2.weight(.semibold))
                    Text("Review the cleanup scope before confirming.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        reviewMetric("Items", value: "\(summary.itemCount)")
                        if showsSpaceMetric {
                            reviewMetric("Space", value: summary.totalBytes.formattedFileSize)
                        }
                        reviewMetric("Modules", value: "\(summary.moduleCounts.count)")
                    }

                    reviewSection("Action") {
                        Label(disposition.title, systemImage: disposition.icon)
                            .font(.headline)
                        Text(disposition.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if let note {
                            Text(note)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if summary.exceedsConfirmationThreshold {
                        Label(
                            largeCleanupWarning,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(12)
                        .background(MacSweepTheme.warningPanel, in: RoundedRectangle(cornerRadius: 10))
                    }

                    reviewSection("Modules") {
                        ForEach(summary.moduleCounts, id: \.name) { module in
                            HStack {
                                Text(module.name)
                                Spacer()
                                Text("\(module.count)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }

                    reviewSection("Paths") {
                        ForEach(summary.paths.prefix(12), id: \.self) { path in
                            HStack(alignment: .firstTextBaseline) {
                                Text(path.path)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                                Spacer()
                                if let size = summary.pathSizes[path] {
                                    Text(size.formattedFileSize)
                                        .font(.caption)
                                        .monospacedDigit()
                                }
                            }
                            .foregroundStyle(.secondary)
                        }
                        if summary.paths.count > 12 {
                            Text("and \(summary.paths.count - 12) more…")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(20)
            }

            Divider()
            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .glassButton()
                    .disabled(isRunning)
                Spacer()
                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                    Text("Cleaning…")
                        .foregroundStyle(.secondary)
                }
                Button(disposition.title, role: .destructive, action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .glassButton(prominent: true)
                    .tint(disposition.tint)
                    .disabled(isRunning || summary.itemCount == 0)
            }
            .padding(16)
        }
    }

    private func resultView(_ result: CleanupResult) -> some View {
        let skipped = result.skippedCount(requested: requestedCount, skippedBeforehand: alreadySkipped)
        return VStack(spacing: 20) {
            Spacer()
            Image(systemName: result.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 54))
                .foregroundStyle(result.errors.isEmpty ? .green : .orange)
            Text(result.errors.isEmpty ? "Cleanup Complete" : "Cleanup Finished with Issues")
                .font(.title2.weight(.semibold))
            Text(result.processedTargetSizeText(estimateAvailable: showsSpaceMetric))
                .font(.title3)
            if let accounting = result.accounting {
                if showsSpaceMetric {
                    Text("Moved to Trash: \(accounting.movedToTrashBytes.formattedFileSize) · Permanently removed targets: \(accounting.permanentlyRemovedTargetBytes.formattedFileSize)")
                        .font(.caption)
                }
                ForEach(accounting.volumeObservations, id: \.before.volumePath) { observation in
                    if let change = observation.observedAvailableChange {
                        Text("Observed available-space change: \(change >= 0 ? "+" : "−")\(change.magnitude.formatted()) bytes")
                            .font(.caption)
                    } else {
                        Text("Available-space measurement unavailable").font(.caption)
                    }
                }
            }
            Text("Trash moves do not free space until Trash is emptied. APFS shared data and open files can affect recovery. Observed volume changes include other apps' activity.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 30)

            HStack(spacing: 12) {
                reviewMetric("Processed", value: "\(result.itemsProcessed)")
                reviewMetric("Skipped", value: "\(skipped)")
                reviewMetric("Errors", value: "\(result.errors.count)")
            }
            .frame(maxWidth: 440)

            if !result.errors.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(result.errors) { error in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(error.path.path)
                                    .font(.caption.monospaced())
                                Text(error.message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding()
                .background(MacSweepTheme.panel, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 40)
            }

            Spacer()
            Button("Done", action: onCancel)
                .keyboardShortcut(.defaultAction)
                .glassButton(prominent: true)
                .padding(.bottom, 20)
        }
    }

    private func reviewMetric(_ title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.headline)
                .monospacedDigit()
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(MacSweepTheme.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private var largeCleanupWarning: String {
        let limits = DeletionGuard.fromPreferences()
        return "Large cleanup: this selection exceeds MacSweep's "
            + "\(limits.confirmationThreshold.formattedFileSize) confirmation threshold. "
            + "A single clean can't remove more than \(limits.maxTotalSize.formattedFileSize)."
    }

    private func reviewSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
