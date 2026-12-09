import Testing

@testable import MacSweepCore

struct FeatureNavigationTests {
    @Test func visibleDestinationsHaveUniqueAccessibleMetadata() {
        let features = FeatureSection.allCases.flatMap(\.features)

        #expect(Set(features.map(\.rawValue)).count == features.count)
        #expect(features.allSatisfy { !$0.rawValue.isEmpty })
        #expect(features.allSatisfy { !$0.icon.isEmpty })
        #expect(features.allSatisfy { $0.section.features.contains($0) })
    }

    @Test func keyboardDestinationsLeadTheSidebar() {
        #expect(FeatureSection.main.features == [.auditQueue, .assistant, .smartScan, .cleanupHistory])
    }

    @Test func developerLogsStayInTheirGatedSection() {
        #expect(
            FeatureSection.developer.features == [
                .developerLogs, .environmentDoctor, .developerDiskMap, .staleProjects, .xcodeCleanup, .toolchains,
                .localSnapshots,
                .virtualMachines,
                .editorCaches
            ])
        #expect(Feature.developerLogs.section == .developer)
        #expect(Feature.environmentDoctor.section == .developer)
    }
}
