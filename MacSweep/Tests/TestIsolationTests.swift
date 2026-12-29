import Foundation
import Testing
@testable import MacSweepCore

/// The shared stores are what `ScanEngine` and friends use when a test injects nothing.
struct TestIsolationTests {
    @Test func sharedStoresStayOutOfTheRealUserData() throws {
        // Required first: everything below would write real data without it.
        try #require(TestProcess.isRunning)
        let defaults = try #require(SchedulerConfig.sharedDefaults as? InMemoryDefaults)

        CleanupHistoryStore.shared.recordFailure(
            items: [CleanupItem(
                id: UUID(), path: URL(filePath: "/tmp/test-isolation"), size: 1, type: .file,
                module: "test", moduleName: "Test"
            )],
            error: CocoaError(.fileNoSuchFile)
        )
        CleanupPerformanceStore.shared.record(CleanupResult(itemsProcessed: 1, bytesFreed: 1, errors: []))
        LastScanStore.shared.lastScan = ScanSummary(date: .now, bytesFound: 1, itemCount: 1)
        SchedulerConfig().setIntervalDays(9)

        #expect(defaults.data(forKey: CleanupHistoryStore.historyKey) != nil)
        #expect(defaults.data(forKey: CleanupPerformanceStore.historyKey) != nil)
        #expect(defaults.data(forKey: SchedulerConfig.lastScanKey) != nil)
        #expect(SchedulerConfig(defaults: defaults).intervalDays == 9)
        let log = AppLogStore.shared
        let marker = "test-isolation-\(UUID())"
        log.record(AppLogEvent(category: .scan, level: .notice, message: marker))
        #expect((try? String(contentsOf: log.fileURL, encoding: .utf8))?.contains(marker) != true)
    }
}
