import SwiftUI
import AppKit
import Darwin

// Headless visual-snapshot harness for the MacSweep GUI.
//
// Compiled IN-MODULE with the full app source set (minus MacSweepApp.swift, which
// owns the real @main) under `-DSWIFT_PACKAGE`, so it references ContentView,
// AppState, Feature and every feature view directly — no import needed.
//
// For each Feature it renders the *real* composed app shell (ContentView with
// `selectedFeature` preset) by hosting it in a fully OFF-SCREEN NSWindow (origin
// far in the negative quadrant, never ordered front) and capturing the hosting
// view's layer tree via `cacheDisplay(in:to:)`. This needs NO Screen Recording
// permission and never flashes a window on screen. It renders layout, text,
// icons, SF Symbols and shapes faithfully; pure-compositor effects (Liquid Glass
// refraction) are approximated, which is sufficient to verify structure — that
// the sidebar selection is the native highlight, not a broken custom pill, and
// that every feature screen lays out without crashing. If cacheDisplay yields an
// empty bitmap it falls back to SwiftUI's ImageRenderer so we always emit a PNG.
//
// Run via scripts/render-screenshots.sh. Output: scripts/screenshots/NN-feature.png,
// except README images, which keep an unnumbered name (see `publishedSlugs`).
@main
struct SnapshotRenderer {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        validateNavigationContract()

        let outDir = snapshotOutputDir()
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let shellSize = CGSize(width: 1000, height: 680)
        var index = 0
        var results: [(String, Bool, Int)] = []

        for feature in Feature.allCases {
            index += 1
            let slug = feature.slug
            let name = snapshotName(index: index, slug: slug)
            let url = outDir.appendingPathComponent("\(name).png")

            // Keep missing-permission recovery deterministic on the three
            // protected-data feature landings even when the host has granted
            // Full Disk Access to the harness. Smart Care gets a dedicated
            // direct-view variant below because its live monitors make the
            // composed navigation snapshot timing-sensitive.
            let needsMissingAccess = feature == .systemJunk
                || feature == .mailAttachments
                || feature == .privacy
            let appState = AppState(initialFullDiskAccess: !needsMissingAccess)
            appState.selectedFeature = feature
            let root = ContentView()
                .environmentObject(appState)
                .environment(\.colorScheme, .dark)
                .frame(width: shellSize.width, height: shellSize.height)

            let ok = renderToPNG(AnyView(root), size: shellSize, to: url)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            results.append((name, ok, bytes))
            FileHandle.standardError.write(Data("rendered \(name) ok=\(ok) bytes=\(bytes)\n".utf8))
        }

        // Data-state variants: the loop above captures every feature's empty launch
        // state; these extra passes capture populated, successful-empty, and error
        // layouts that only render after a scan has completed.
        for (slug, view) in dataStateVariants(size: shellSize) {
            index += 1
            let name = snapshotName(index: index, slug: slug)
            let url = outDir.appendingPathComponent("\(name).png")
            let ok = renderToPNG(view, size: shellSize, to: url)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            results.append((name, ok, bytes))
            FileHandle.standardError.write(Data("rendered \(name) ok=\(ok) bytes=\(bytes)\n".utf8))
        }

        for (slug, view, size) in onboardingVariants() {
            index += 1
            let name = snapshotName(index: index, slug: slug)
            let url = outDir.appendingPathComponent("\(name).png")
            let ok = renderToPNG(view, size: size, to: url)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            results.append((name, ok, bytes))
            FileHandle.standardError.write(Data("rendered \(name) ok=\(ok) bytes=\(bytes)\n".utf8))
        }

        // Summary line for the shell wrapper to parse.
        let good = results.filter { $0.1 && $0.2 > 5000 }.count
        FileHandle.standardError.write(Data("SNAPSHOT_SUMMARY rendered=\(results.count) usable=\(good) dir=\(outDir.path)\n".utf8))
        print("SNAPSHOT_DONE \(results.count) \(good) \(outDir.path)")
        exit(0)
    }

    /// Slugs the README embeds. Their file names must survive screens being added
    /// or reordered, so they carry no sequence number.
    static let publishedSlugs: Set<String> = [
        "agent-console",
        "audit-queue-results",
        "large-old-files-results",
        "system-junk-results"
    ]

    static func snapshotName(index: Int, slug: String) -> String {
        publishedSlugs.contains(slug) ? slug : String(format: "%02d-%@", index, slug)
    }

    @MainActor
    static func validateNavigationContract() {
        let expectedReachableFeatures: [FeatureSection: [Feature]] = [
            .cleanup: [.aiAnalysis, .browserCleanup],
            .files: [.largeOldFiles],
            .protection: [.loginItems],
            .speed: [.maintenance],
            .applications: [.updates]
        ]

        for (section, features) in expectedReachableFeatures {
            precondition(
                features.allSatisfy(section.features.contains),
                "Expected \(features) to be reachable from the \(section.rawValue) sidebar section"
            )
        }

        let sidebarFeatures = FeatureSection.allCases.flatMap(\.features)
        precondition(
            sidebarFeatures.count == Set(sidebarFeatures).count,
            "Each sidebar feature must appear in exactly one section"
        )
        precondition(
            FeatureSection.allCases.allSatisfy { section in
                section.features.allSatisfy { $0.section == section }
            },
            "Every sidebar feature must report the section that contains it"
        )
    }

    // MARK: - Data-state variants

    /// Builds populated / error layouts for cleanup-history and deletion flows.
    /// SystemCleanup reads its rows straight off `AppState`; the remaining views
    /// own their scan state (a shared `ScanFeatureModel` for the migrated flows, or
    /// local `@State` otherwise), so they take snapshot-injection initializers added
    /// on each view. Every view still renders through the real composed body — only
    /// the seed data is synthetic.
    @MainActor
    static func dataStateVariants(size: CGSize) -> [(String, AnyView)] {
        func wrap<V: View>(_ view: V, appState: AppState) -> AnyView {
            AnyView(
                view
                    .environmentObject(appState)
                    .environment(\.colorScheme, .dark)
                    .frame(width: size.width, height: size.height)
            )
        }

        let cleanupState = AppState()
        let cleanupItems = sampleCleanupItems()
        cleanupState.scanResults = cleanupItems
        cleanupState.selectedItems = Set(cleanupItems.prefix(3).map(\.id))

        let partialState = AppState()
        partialState.scanResults = cleanupItems
        partialState.selectedItems = Set(cleanupItems.prefix(2).map(\.id))
        partialState.smartCareSummary = SmartCareAnalyzer().summarize(items: cleanupItems, diskUsage: nil)
        partialState.scanFailures = [
            ModuleScanFailure(
                moduleID: "mail-attachments",
                moduleName: "Mail Attachments",
                message: "Operation not permitted while reading protected Mail data."
            ),
            ModuleScanFailure(
                moduleID: "docker",
                moduleName: "Docker",
                message: "Docker did not respond before the scan timeout."
            ),
        ]

        let smartCareState = sampleSmartCareState()

        let largeItems = sampleLargeItems()
        let largeSelection = Set(largeItems.prefix(2).map(\.id))

        let apps = sampleApps()

        let trashItems = sampleTrashItems()
        let trashSelection = Set(trashItems.prefix(2).map(\.id))

        let protectedArtifact = developerActivityFixture()

        let agentRequestState = AppState(initialFullDiskAccess: true)
        var agentPlan = AgentCleanupPlan(
            createdAt: sampleBaseDate, modules: ["trash-bins"], items: trashItems.map { .init($0) })
        agentPlan.reason = "These were deleted more than a week ago and the disk is nearly full."
        agentRequestState.agentCleanupRequests = [agentPlan]
        agentRequestState.agentCleanupNotice = AgentCleanupNotice(
            isError: false, message: "Removed 3 items (1.2 GB). 1 item was skipped.")

        return developerStateVariants(size: size) + [
            ("agent-cleanup-request", wrap(AuditQueueView(), appState: agentRequestState)),
            ("background-audit-settings", wrap(
                Form { BackgroundAuditSettingsSection() }.formStyle(.grouped),
                appState: AppState(initialFullDiskAccess: true)
            )),
            ("audit-queue-results", wrap(
                AuditQueueView(snapshot: sampleAuditSnapshot()),
                appState: AppState(initialFullDiskAccess: true)
            )),
            ("agent-console", wrap(
                AssistantView(),
                appState: AppState(initialFullDiskAccess: true)
            )),
            ("developer-activity-protection", wrap(
                VStack(alignment: .leading, spacing: 24) {
                    Text("Developer Tools").font(.largeTitle)
                    DeveloperActivityPanel(items: [protectedArtifact]) {}
                    ArtifactRow(item: protectedArtifact, isSelected: false)
                    Spacer()
                }.padding(32), appState: AppState()
            )),
            ("cleanup-history-results", wrap(
                CleanupHistoryView(snapshotRuns: sampleCleanupHistory()),
                appState: AppState()
            )),
            ("smart-care-partial-results", wrap(DashboardView(monitor: partialState.systemMonitor), appState: partialState)),
            ("smart-care-results", wrap(DashboardView(monitor: smartCareState.systemMonitor), appState: smartCareState)),
            ("smart-care-missing-full-disk-access", wrap(
                DashboardView(monitor: AppState().systemMonitor),
                appState: AppState(initialFullDiskAccess: false)
            )),
            ("system-junk-results", wrap(SystemCleanupView(), appState: cleanupState)),
            ("system-junk-empty", wrap(
                SystemCleanupView(snapshotPhase: .empty),
                appState: AppState(initialFullDiskAccess: false)
            )),
            ("mail-attachments-empty", wrap(
                MailAttachmentsView(snapshotItems: [], snapshotHasScanned: true),
                appState: AppState(initialFullDiskAccess: false)
            )),
            ("mail-attachments-results", wrap(
                MailAttachmentsView(snapshotItems: sampleMailAttachmentItems(), snapshotHasScanned: true),
                appState: AppState(initialFullDiskAccess: true)
            )),
            ("cloud-cleanup-empty", wrap(
                CloudCleanupView(snapshotItems: [], snapshotHasScanned: true),
                appState: AppState()
            )),
            ("cloud-cleanup-results", wrap(
                CloudCleanupView(snapshotItems: sampleCloudCleanupItems(), snapshotHasScanned: true),
                appState: AppState()
            )),
            privacyResultsVariant(size: size),
            ("trash-bins-results", wrap(
                TrashBinsView(snapshotItems: trashItems, snapshotSelection: trashSelection),
                appState: AppState()
            )),
            ("trash-bins-scanning", wrap(
                TrashBinsView(snapshotItems: [], snapshotIsScanning: true),
                appState: AppState()
            )),
            ("trash-bins-empty", wrap(
                TrashBinsView(snapshotItems: [], snapshotHasScanned: true),
                appState: AppState()
            )),
            ("trash-bins-error", wrap(
                TrashBinsView(
                    snapshotItems: [],
                    snapshotHasScanned: true,
                    snapshotError: "Couldn't scan Trash bins: permission denied"
                ),
                appState: AppState()
            )),
            ("large-old-files-results", wrap(
                LargeFilesView(snapshotItems: largeItems, snapshotSelection: largeSelection),
                appState: AppState()
            )),
            ("large-old-files-error", wrap(
                LargeFilesView(
                    snapshotItems: [],
                    snapshotError: "Couldn't scan for large files: permission denied"
                ),
                appState: AppState()
            )),
            ("uninstaller-results", wrap(
                AppUninstallerView(
                    snapshotApps: apps,
                    snapshotSelectedApp: apps.first
                ),
                appState: AppState()
            )),
            ("uninstaller-error", wrap(
                AppUninstallerView(
                    snapshotApps: [],
                    snapshotError: "Couldn't uninstall Google Chrome: Administrator privileges required"
                ),
                appState: AppState()
            )),
            ("environment-doctor-results", wrap(
                EnvironmentDoctorView(snapshotInventory: sampleDoctorInventory()), appState: AppState()
            )),
            ("environment-doctor-partial", wrap(
                EnvironmentDoctorView(snapshotInventory: DoctorInventory(issues: [
                    "Login PATH inspection timed out; PATH coverage is incomplete. No shell configuration was changed."
                ])), appState: AppState()
            )),
            ("package-and-cli-log-retention", wrap(
                PackageManagersView(snapshotItems: managedCleanupFixtures()), appState: AppState()
            )),
        ]
    }

    static func sampleTemporaryFiles() -> [AuditCandidate] {
        (1...12).map { index in
            AuditCandidate(
                path: "/private/var/folders/xx/T/render-\(index).mp4",
                title: "render-\(index).mp4",
                detail: SystemCacheModule.temporaryReviewReason,
                category: "System Caches",
                sizeBytes: 200_000_000,
                tier: .needsReview,
                origin: .deterministic,
                moduleID: "system-cache",
                moduleName: "System Caches - Temporary Files",
                destinationFeature: Feature.systemJunk.rawValue,
                isDirectory: false,
                protectedReason: SystemCacheModule.temporaryReviewReason
            )
        }
    }

    static func sampleAuditSnapshot() -> PassiveAuditSnapshot {
        PassiveAuditSnapshot(
            generatedAt: Date().addingTimeInterval(-900),
            machineName: "Mac Studio",
            diskTotalBytes: 2_000_000_000_000,
            diskFreeBytes: 412_000_000_000,
            agentProvider: "Claude CLI",
            agentSummary: "14.4 GB of safe regenerable caches ready to clean and 41.0 GB of local AI weights & temporary files queued for review.",
            candidates: sampleTemporaryFiles() + [
                AuditCandidate(
                    path: "/Users/you/Library/Caches/ms-playwright",
                    title: "Playwright Browser Binaries",
                    detail: "Downloaded headless Chromium/Firefox/WebKit binaries. Safely regenerates on demand.",
                    category: "AI & ML Storage",
                    sizeBytes: 3_400_000_000,
                    tier: .readyToClean,
                    origin: .deterministic,
                    moduleID: "assistant-watchlist",
                    regeneratesAutomatically: true
                ),
                AuditCandidate(
                    path: "/Users/you/Library/Caches/Google/Chrome/Default",
                    title: "Chrome Browser Cache",
                    detail: "Regenerable HTTP & GPU cache files.",
                    category: "Browser & Web Caches",
                    sizeBytes: 4_100_000_000,
                    tier: .readyToClean,
                    origin: .deterministic,
                    moduleID: "browser-chrome",
                    destinationFeature: Feature.browserCleanup.rawValue,
                    regeneratesAutomatically: true
                ),
                AuditCandidate(
                    path: "/Users/you/Library/Caches/com.example.editor",
                    title: "Editor Cache",
                    detail: "Regenerable project index and preview cache.",
                    category: "System Caches",
                    sizeBytes: 6_900_000_000,
                    tier: .readyToClean,
                    origin: .deterministic,
                    moduleID: "system-cache",
                    destinationFeature: Feature.systemJunk.rawValue,
                    regeneratesAutomatically: true
                ),
                AuditCandidate(
                    path: "/Users/you/.ollama/models",
                    title: "Ollama Local Models",
                    detail: "Local GGUF model weights. Review unused models before moving to Trash.",
                    category: "AI & ML Storage",
                    sizeBytes: 24_800_000_000,
                    tier: .needsReview,
                    origin: .deterministic,
                    moduleID: "assistant-watchlist",
                    destinationFeature: Feature.developerDiskMap.rawValue,
                    regeneratesAutomatically: false
                ),
                AuditCandidate(
                    path: "/Users/you/.cache/huggingface/hub",
                    title: "Hugging Face Model Hub Cache",
                    detail: "Older quantized checkpoints untouched for 4+ months.",
                    category: "AI & ML Storage",
                    sizeBytes: 13_800_000_000,
                    tier: .needsReview,
                    origin: .agentDiscovery,
                    moduleID: "assistant-watchlist",
                    destinationFeature: Feature.developerDiskMap.rawValue,
                    regeneratesAutomatically: false
                ),
                AuditCandidate(
                    path: "/Users/you/Library/LaunchAgents/com.example.oldtool.plist",
                    title: "Orphaned Launch Items issue",
                    detail: "The configured executable is missing: /usr/local/bin/old-tool",
                    category: "Environment Doctor",
                    sizeBytes: 0,
                    tier: .environment,
                    origin: .deterministic,
                    moduleID: "environment-doctor",
                    destinationFeature: Feature.environmentDoctor.rawValue,
                    regeneratesAutomatically: false,
                    isDirectory: false
                ),
            ],
            warnings: [],
            durationSeconds: 4.2
        )
    }

    static func managedCleanupFixtures() -> [CleanupItem] {
        let identity = DevArtifactIdentity(device: 1, inode: 1, type: 0, parentDevice: 1,
            parentInode: 2, parentPath: "/Users/example/.cache")
        struct Fixture {
            let name: String
            let path: String
            let reason: String?
            let preview: String
            let operation: ManagedCleanupOperation
        }
        let fixtures: [Fixture] = [
            Fixture(name: "UV Cache", path: ".cache/uv", reason: nil,
             preview: "Owner: uv. Native prune permanently removes eligible cache entries; no Trash recovery. "
                + "Selected size is an upper bound. Command: uv cache prune --cache-dir <reviewed root> --no-config --offline",
             operation: .uvPrune(executable: "/tools/uv", version: "uv 0.13.5")),
            Fixture(name: "gcloud CLI Log", path: ".config/gcloud/logs/2026.01.01/12.30.00.123456.log", reason: nil,
             preview: "Owner: gcloud. Keep logs newer than 30 days and at least 256 MiB of newest logs. "
                + "Selected old files move to Trash; restore until Trash is emptied.", operation: .trash),
            Fixture(name: "gcloud CLI Log", path: ".config/gcloud/logs/2026.10.21/12.30.00.123456.log",
             reason: "Recent log retained by age policy.", preview: "Owner: gcloud. Retention: 30 days / 256 MiB.",
             operation: .trash)
        ]
        return fixtures.enumerated().map { index, fixture in
            let receipt = ManagedCleanupReceipt(identity: identity, nodes: [], operation: fixture.operation,
                preview: fixture.preview, blockers: [], retentionReason: fixture.reason)
            return CleanupItem(id: UUID(), path: URL(fileURLWithPath: "/Users/example/" + fixture.path),
                size: Int64(256 - index * 64) * 1_048_576, type: index == 0 ? .directory : .file,
                module: index == 0 ? "package-managers" : "developer-cli-logs", moduleName: fixture.name,
                lastModified: Date(timeIntervalSince1970: 1_792_000_000),
                cleanupReviewReason: fixture.reason, managedCleanupReceipt: receipt)
        }
    }

    static func developerActivityFixture() -> CleanupItem {
        let project = URL(fileURLWithPath: "/Users/example/Projects/app")
        let compiler = DevProcessJob(
            identity: DevProcessIdentity(pid: 1234, seconds: 1, microseconds: 0, executable: "/tools/swiftc"),
            parentPID: 1, directory: project, arguments: ["swiftc", "build"], openFiles: [],
            sharedDependencies: [], inspectionIssue: nil)
        let importer = DevProcessJob(
            identity: DevProcessIdentity(pid: 5678, seconds: 2, microseconds: 0, executable: "/tools/python3"),
            parentPID: 1, directory: project, arguments: ["python3", "import-data.py"], openFiles: [],
            sharedDependencies: [], inspectionIssue: nil)
        let receipt = DevArtifactReceipt(identity: nil, project: project,
            reason: "In use by swiftc (PID 1234) and python3 (PID 5678). Retained until a fresh scan.",
            blockers: [compiler, importer], isEligible: false, projectType: .swift)
        return CleanupItem(id: UUID(), path: project.appendingPathComponent(".build"), size: 536_870_912,
                           type: .directory, module: "dev-tools", moduleName: "Swift .build",
                           cleanupReviewReason: receipt.reason, devArtifactReceipt: receipt)
    }

    static func sampleCleanupHistory() -> [CleanupHistoryRun] {
        let timestamp = Date(timeIntervalSince1970: 1_782_300_600)
        return [
            CleanupHistoryRun(
                timestamp: timestamp,
                records: [
                    CleanupHistoryRecord(
                        timestamp: timestamp,
                        moduleID: "dev-tools",
                        moduleName: "Xcode DerivedData",
                        originalPath: "/Users/example/Library/Developer/Xcode/DerivedData/Sample",
                        action: .moveToTrash,
                        bytes: 2_400_000_000,
                        outcome: .completed
                    ),
                    CleanupHistoryRecord(
                        timestamp: timestamp,
                        moduleID: "system-cache",
                        moduleName: "System Caches",
                        originalPath: "/Users/example/Library/Caches/locked-cache",
                        action: .deletePermanently,
                        bytes: 18_000_000,
                        outcome: .failed,
                        errorMessage: "Permission denied"
                    ),
                ]
            ),
        ]
    }

    @MainActor
    static func onboardingVariants() -> [(String, AnyView, CGSize)] {
        let size = CGSize(width: 650, height: 550)
        let root = OnboardingView(
            isPresented: .constant(true),
            initialPage: 2,
            initialFullDiskAccess: false
        )
        .environment(\.colorScheme, .dark)
        .frame(width: size.width, height: size.height)

        return [("onboarding-full-disk-access", AnyView(root), size)]
    }

    // MARK: - Sample data

    /// Fixed reference instant so successive renders produce stable "modified N
    /// days ago" labels; this binary is free to call `Date()` but a frozen base
    /// keeps the snapshots reproducible across runs.
    private static let sampleBaseDate = Date(timeIntervalSince1970: 1_749_000_000)

    private static func daysAgo(_ days: Double) -> Date {
        sampleBaseDate.addingTimeInterval(-days * 86_400)
    }

    @MainActor
    private static func sampleSmartCareState() -> AppState {
        let state = AppState()
        let items = sampleSmartCareItems()
        state.scanResults = items
        state.smartCareSummary = SmartCareAnalyzer().summarize(items: items, diskUsage: nil)
        state.selectRecommended()
        return state
    }

    @MainActor
    static func sampleSmartCareItems() -> [CleanupItem] {
        func item(_ name: String, _ size: Int64, _ module: String, _ moduleName: String) -> CleanupItem {
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: "/Users/you/\(name)"),
                size: size,
                type: .file,
                module: module,
                moduleName: moduleName,
                lastModified: daysAgo(8)
            )
        }

        return [
            item("Library/Caches/Xcode", 2_600_000_000, "dev-tools", "Developer Tools"),
            item("Library/Caches/Safari", 840_000_000, "system-cache", "System Junk"),
            item("Movies/archive.mov", 6_400_000_000, "large-files", "Large Files"),
            item("Pictures/duplicate.jpg", 18_000_000, "duplicates", "Duplicate Files"),
            item("Pictures/similar.jpg", 16_000_000, "similar-photos", "Similar Photos"),
        ]
    }

    static func sampleDoctorInventory() -> DoctorInventory {
        DoctorInventory(findings: [
            DoctorFinding(category: .launchItems,
                path: URL(fileURLWithPath: "/Users/you/Library/LaunchAgents/com.example.oldtool.plist"),
                evidence: "The configured executable is missing: /usr/local/bin/old-tool",
                remediation: "Restore the tool or review this exact orphaned launch plist. Loaded jobs are not stopped.",
                requiresAdministrator: false, repair: .orphanedLaunchItem(program: "/usr/local/bin/old-tool"), stamp: nil),
            DoctorFinding(category: .links, path: URL(fileURLWithPath: "/usr/local/bin/old-tool"),
                evidence: "Broken link → ../Cellar/old-tool/1.0/bin/old-tool",
                remediation: "Move the link itself to Trash or reinstall its owner.", requiresAdministrator: true,
                repair: .brokenLink(destination: "../Cellar/old-tool/1.0/bin/old-tool"), stamp: nil),
            DoctorFinding(category: .path, path: nil, evidence: "Duplicate PATH directory: /opt/homebrew/bin.",
                remediation: "Review .zprofile manually. MacSweep never edits shell configuration.",
                requiresAdministrator: false, repair: nil, stamp: nil),
            DoctorFinding(category: .homebrew, path: nil,
                evidence: "Warning: Some installed formulae are deprecated.",
                remediation: "Review brew doctor in Terminal and follow its specific instructions.",
                requiresAdministrator: false, repair: nil, stamp: nil)
        ])
    }

    /// System-junk rows for the SystemCleanup results layout: a realistic spread
    /// of cache/log directories across browsers, dev tooling and the OS.
    @MainActor
    static func sampleCleanupItems() -> [CleanupItem] {
        func item(_ name: String, _ size: Int64, _ moduleName: String, _ age: Double?) -> CleanupItem {
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: "/Users/you/Library/Caches/\(name)"),
                size: size,
                type: .directory,
                module: "system-cleanup",
                moduleName: moduleName,
                lastModified: age.map { daysAgo($0) }
            )
        }
        return [
            item("com.apple.Safari", 1_240_000_000, "Browser Cache", 2),
            item("Google/Chrome/Default", 4_100_000_000, "Browser Cache", 1),
            item("com.apple.dt.Xcode", 2_600_000_000, "Developer Cache", 5),
            item("Homebrew/downloads", 980_000_000, "Developer Cache", 9),
            item("com.apple.appstore", 312_000_000, "System Cache", 14),
            item("CrashReporter/diagnostics", 94_000_000, "System Logs", nil),
        ]
    }

    /// Populated Mail Attachments rows with dated and unavailable metadata. The
    /// long Outlook path verifies the exact location remains readable and
    /// selectable instead of being silently truncated.
    @MainActor
    static func sampleMailAttachmentItems() -> [CleanupItem] {
        [
            CleanupItem(
                id: UUID(),
                path: URL(
                    fileURLWithPath:
                        "/Users/you/Library/Group Containers/UBF8T346G9.Office/Outlook/"
                        + "Outlook 15 Profiles/Main Profile/Data/Attachments/"
                        + "quarterly-planning-review-final.pdf"
                ),
                size: 8_400_000,
                type: .file,
                module: "mail-attachments",
                moduleName: "Microsoft Outlook - Documents",
                lastModified: nil
            ),
            CleanupItem(
                id: UUID(),
                path: URL(
                    fileURLWithPath:
                        "/Users/you/Library/Mail Downloads/product-demo.mov"
                ),
                size: 42_000_000,
                type: .file,
                module: "mail-attachments",
                moduleName: "Apple Mail - Videos",
                lastModified: daysAgo(12)
            )
        ]
    }

    /// Populated Cloud Cleanup rows with both action rationales and a missing
    /// modification date. The long local-copy path verifies the exact cloud
    /// target remains readable rather than collapsing to its parent directory.
    @MainActor
    static func sampleCloudCleanupItems() -> [CleanupItem] {
        [
            CleanupItem(
                id: UUID(),
                path: URL(
                    fileURLWithPath:
                        "/Users/you/Library/Mobile Documents/com~apple~CloudDocs/"
                        + "Client Deliverables/2024 Product Demo Final.mov"
                ),
                size: 4_800_000_000,
                type: .file,
                module: "cloud-cleanup",
                moduleName: "iCloud Local Copy",
                lastModified: daysAgo(45),
                contentModificationDate: daysAgo(50)
            ),
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: "/Users/you/Library/Caches/Dropbox"),
                size: 780_000_000,
                type: .directory,
                module: "cloud-cleanup",
                moduleName: "Dropbox Cache",
                lastModified: nil
            )
        ]
    }

    /// Large-file rows for the LargeFiles results layout. The `moduleName` of each
    /// row drives the category colour/icon in the view, so the sample spans the
    /// distinct categories the view knows about. Every size is >= the 100 MB floor
    /// the view filters on so all rows survive into `filteredItems`.
    @MainActor
    static func sampleLargeItems() -> [CleanupItem] {
        func item(_ path: String, _ size: Int64, _ type: CleanupItem.ItemType, _ moduleName: String, _ age: Double) -> CleanupItem {
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: path),
                size: size,
                type: type,
                module: "large-files",
                moduleName: moduleName,
                lastModified: daysAgo(age)
            )
        }
        return [
            item("/Users/you/Movies/wwdc-keynote-4k.mov", 6_800_000_000, .file, "Video", 40),
            item("/Users/you/Downloads/Xcode_16.xip", 7_200_000_000, .file, "Archive", 120),
            item("/Users/you/Downloads/Sonoma-installer.dmg", 13_400_000_000, .file, "Disk Image", 200),
            item("/Users/you/Projects/old-monorepo", 3_900_000_000, .directory, "Folder", 95),
            item("/Users/you/Documents/architecture-review.pdf", 142_000_000, .file, "Document", 310),
            item("/Users/you/Music/Logic/session-stems.logicx", 2_100_000_000, .directory, "Audio", 58),
        ]
    }

    /// Trash rows for the TrashBins results layout. `moduleName` is the bin name
    /// the view groups its sections by, so the sample spans two bins (the main
    /// user Trash and an external-volume Trash) to exercise the grouped list.
    @MainActor
    static func sampleTrashItems() -> [CleanupItem] {
        func item(_ path: String, _ size: Int64, _ bin: String, _ age: Double?) -> CleanupItem {
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: path),
                size: size,
                type: .file,
                module: "trash-bins",
                moduleName: bin,
                lastModified: age.map { daysAgo($0) }
            )
        }
        return [
            item("/Users/you/.Trash/old-render.mov", 1_800_000_000, "Trash", 3),
            item("/Users/you/.Trash/Installer.dmg", 640_000_000, "Trash", 8),
            item("/Users/you/.Trash/screenshot-archive.zip", 210_000_000, "Trash", nil),
            item("/Volumes/Backup/.Trashes/501/nightly.sparsebundle", 4_300_000_000, "Backup (External)", 26),
            item("/Volumes/Backup/.Trashes/501/logs.tar", 96_000_000, "Backup (External)", 41),
        ]
    }

    /// Populated Privacy groups with both dated and unavailable metadata. The
    /// long Saved Application State path verifies evidence remains readable
    /// without truncating the exact artifact location.
    @MainActor
    static func samplePrivacyItems() -> [CleanupItem] {
        [
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath:
                    "/Users/you/Library/Application Support/com.apple.sharedfilelist/"
                        + "com.apple.LSSharedFileList.RecentDocuments.sfl2"
                ),
                size: 86_000,
                type: .file,
                module: "privacy",
                moduleName: "Recent Documents",
                lastModified: daysAgo(2),
                cleanupReviewReason: PrivacyModule.cleanupReviewReason
            ),
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath:
                    "/Users/you/Library/Saved Application State/"
                        + "com.example.very-long-application-identifier.savedState"
                ),
                size: 4_200_000,
                type: .directory,
                module: "privacy",
                moduleName: "Saved State - Example",
                lastModified: nil,
                cleanupReviewReason: PrivacyModule.cleanupReviewReason
            ),
            CleanupItem(
                id: UUID(),
                path: URL(fileURLWithPath: "/Users/you/Library/Safari/Downloads.plist"),
                size: 24_000,
                type: .file,
                module: "privacy",
                moduleName: "Safari Downloads History",
                lastModified: daysAgo(8),
                cleanupReviewReason: PrivacyModule.cleanupReviewReason
            )
        ]
    }

    @MainActor
    private static func privacyResultsVariant(size: CGSize) -> (String, AnyView) {
        (
            "privacy-results",
            AnyView(
                PrivacyView(
                    snapshotItems: samplePrivacyItems(),
                    snapshotExpandedCategories: ["Saved State - Example"]
                )
                .environmentObject(AppState(initialFullDiskAccess: true))
                .environment(\.colorScheme, .dark)
                .frame(width: size.width, height: size.height)
            )
        )
    }

    /// Three installed apps with their per-app leftovers for the Uninstaller
    /// results layout. `icon: nil` is handled by AppListRow (falls back to an SF
    /// Symbol), so no real bundle on disk is needed.
    @MainActor
    static func sampleApps() -> [InstalledApp] {
        func leftover(_ path: String, _ size: Int64, _ type: AppLeftover.LeftoverType) -> AppLeftover {
            AppLeftover(id: UUID(), path: URL(fileURLWithPath: path), size: size, type: type)
        }
        let chrome = InstalledApp(
            id: "com.google.Chrome",
            name: "Google Chrome",
            bundlePath: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
            version: "126.0.6478.62",
            bundleSize: 1_480_000_000,
            icon: nil,
            lastUsed: daysAgo(1),
            leftovers: [
                leftover("/Users/you/Library/Application Support/Google/Chrome", 2_300_000_000, .applicationSupport),
                leftover("/Users/you/Library/Caches/Google/Chrome", 540_000_000, .caches),
                leftover("/Users/you/Library/Preferences/com.google.Chrome.plist", 84_000, .preferences),
            ]
        )
        let figma = InstalledApp(
            id: "com.figma.Desktop",
            name: "Figma",
            bundlePath: URL(fileURLWithPath: "/Applications/Figma.app"),
            version: "124.6.4",
            bundleSize: 720_000_000,
            icon: nil,
            lastUsed: daysAgo(6),
            leftovers: [
                leftover("/Users/you/Library/Application Support/Figma", 410_000_000, .applicationSupport),
                leftover("/Users/you/Library/Logs/Figma", 26_000_000, .logs),
            ]
        )
        let slack = InstalledApp(
            id: "com.tinyspeck.slackmacgap",
            name: "Slack",
            bundlePath: URL(fileURLWithPath: "/Applications/Slack.app"),
            version: "4.38.121",
            bundleSize: 310_000_000,
            icon: nil,
            lastUsed: daysAgo(30),
            leftovers: [
                leftover("/Users/you/Library/Containers/com.tinyspeck.slackmacgap", 880_000_000, .containers),
                leftover("/Users/you/Library/Saved Application State/com.tinyspeck.slackmacgap.savedState", 12_000_000, .savedState),
            ]
        )
        return [chrome, figma, slack]
    }

    // MARK: - Output dir

    @MainActor
    static func snapshotOutputDir() -> URL {
        if let path = ProcessInfo.processInfo.environment["MACSWEEP_SCREENSHOT_DIR"] {
            return URL(fileURLWithPath: path)
        }
        // CWD is the repo root when invoked from the shell wrapper.
        let cwd = FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: cwd)
            .appendingPathComponent("scripts")
            .appendingPathComponent("screenshots")
    }

    // MARK: - Render

    @MainActor
    static func renderToPNG(_ view: AnyView, size: CGSize, to url: URL) -> Bool {
        // 1) Off-screen, no-permission, no-flash capture via cacheDisplay.
        if renderViaCacheDisplay(view, size: size, to: url), fileLooksUsable(url) {
            return true
        }
        // 2) Fallback: ImageRenderer (always produces a PNG).
        return renderWithImageRenderer(view, size: size, to: url)
    }

    @MainActor
    static func renderViaCacheDisplay(_ view: AnyView, size: CGSize, to url: URL) -> Bool {
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.wantsLayer = true
        hosting.layer?.contentsScale = 2.0   // retina-resolution bitmap
        // Back-fill the hosting layer with the dark base colour. Native material
        // surfaces (the sidebar's NSVisualEffectView) cannot composite in an
        // off-screen cacheDisplay bitmap and would otherwise capture as white;
        // a dark fill makes those regions read as the real dark app would.
        hosting.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1).cgColor

        // Host in a window placed far off any display and NEVER ordered front, so
        // SwiftUI performs a real layout pass (sidebar, lists, materials) without
        // anything appearing on screen and without Screen Recording permission.
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = hosting

        // Drive layout and let async first paints settle.
        hosting.layoutSubtreeIfNeeded()
        pumpRunLoop(0.5)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            window.close()
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        window.close()

        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try png.write(to: url)
            return true
        } catch {
            return false
        }
    }

    @MainActor
    static func renderWithImageRenderer(_ view: AnyView, size: CGSize, to url: URL) -> Bool {
        let renderer = ImageRenderer(content:
            view.frame(width: size.width, height: size.height)
        )
        renderer.scale = 2.0
        guard let nsImage = renderer.nsImage,
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: url)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Helpers

    @MainActor
    static func pumpRunLoop(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    static func fileLooksUsable(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int else { return false }
        return size > 5000
    }
}

// Compact filesystem-safe name per feature, derived from the stable enum case.
extension Feature {
    var slug: String {
        switch self {
        case .auditQueue: return "queue"
        case .smartScan: return "smart-care"
        case .assistant: return "agent"
        case .share: return "share"
        case .cleanupHistory: return "cleanup-history"
        case .systemJunk: return "system-junk"
        case .browserCleanup: return "browser-cleanup"
        case .mailAttachments: return "mail-attachments"
        case .trashBins: return "trash-bins"
        case .devTools: return "developer-tools"
        case .aiAnalysis: return "ai-analysis"
        case .networkCleanup: return "network-cleanup"
        case .cloudCleanup: return "cloud-cleanup"
        case .malwareRemoval: return "malware-removal"
        case .privacy: return "privacy"
        case .loginItems: return "login-items"
        case .optimization: return "optimization"
        case .batteryMonitor: return "battery-monitor"
        case .maintenance: return "maintenance"
        case .uninstaller: return "uninstaller"
        case .updates: return "updates"
        case .spaceLens: return "space-lens"
        case .largeOldFiles: return "large-old-files"
        case .duplicateFiles: return "duplicate-files"
        case .similarPhotos: return "similar-photos"
        case .shredder: return "shredder"
        case .developerLogs: return "developer-logs"
        case .environmentDoctor: return "environment-doctor"
        case .appLeftovers: return "app-leftovers"
        case .developerDiskMap: return "developer-disk-map"
        case .staleProjects: return "stale-projects"
        case .xcodeCleanup: return "xcode-cleanup"
        case .toolchains: return "toolchains"
        case .localSnapshots: return "local-snapshots"
        case .virtualMachines: return "virtual-machines"
        case .editorCaches: return "editor-caches"
        }
    }
}


extension SnapshotRenderer {
    @MainActor
    static func developerStateVariants(size: CGSize) -> [(String, AnyView)] {
        func wrap<V: View>(_ view: V) -> AnyView {
            AnyView(view.environmentObject(AppState()).environment(\.colorScheme, .dark)
                .frame(width: size.width, height: size.height))
        }
        func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
        func identity(_ path: String) -> DevArtifactIdentity {
            DevArtifactIdentity(device: 1, inode: 2, type: mode_t(S_IFDIR), parentDevice: 1,
                parentInode: 1, parentPath: url(path).deletingLastPathComponent().path)
        }
        func node(_ path: String) -> DevArtifactNode {
            var metadata = stat()
            metadata.st_mode = mode_t(S_IFDIR | 0o755)
            metadata.st_size = 64_000_000
            return DevArtifactNode(path: path, status: metadata)
        }
        let old = Date(timeIntervalSince1970: 1_735_689_600)
        let xcode = XcodeCleanupInventory(targets: [
            XcodeCleanupTarget(id: "runtime-current", category: .runtimes, name: "iOS 26 Runtime",
                path: url("/Library/Developer/CoreSimulator/Volumes/iOS_26"), bytes: 8_000_000_000,
                lastUsed: old, mechanism: .runtime(UUID()), retentionReason: "Available runtime is retained.", evidence: nil),
            XcodeCleanupTarget(id: "old-symbols", category: .deviceSupport, name: "iOS 17 Device Support",
                path: url("/Users/you/Library/Developer/Xcode/iOS DeviceSupport/17.0"), bytes: 2_000_000_000,
                lastUsed: old, mechanism: .trash, evidence: XcodeCleanupEvidence(identity: nil, nodes: [], nativeSignature: nil))
        ], selectedDeveloper: "/Applications/Xcode.app/Contents/Developer", nativeCommandsAvailable: true)
        let runtimePath = "/Users/you/.pyenv/versions/3.10.0"
        let toolchains = ToolchainInventory(installations: [
            ToolchainInstallation(manager: .pyenv, tool: "python", version: "3.10.0", path: url(runtimePath),
                size: 240_000_000, lastUsedSignal: old, status: .stale,
                evidence: ["No project or global references in the complete reviewed scope."],
                command: ToolchainCommand(executable: "/opt/homebrew/bin/pyenv", arguments: ["uninstall", "-f", "3.10.0"]),
                identity: identity(runtimePath), executableIdentity: nil, executableStamp: nil, content: [], witnesses: []),
            ToolchainInstallation(manager: .rustup, tool: "rust", version: "stable-aarch64-apple-darwin",
                path: url("/Users/you/.rustup/toolchains/stable-aarch64-apple-darwin"), size: 600_000_000,
                lastUsedSignal: old, status: .active, evidence: ["Selected globally; retained."], command: nil,
                identity: nil, executableIdentity: nil, executableStamp: nil, content: [], witnesses: [])
        ], referenceRoots: [url("/Users/you/Projects")])
        let snapshots = LocalSnapshotInventory(snapshots: [
            LocalTimeMachineSnapshot(name: "com.apple.TimeMachine.2026-10-21-120000.local",
                dateToken: "2026-10-21-120000", created: old, isDataless: false)
        ], volumeID: "example-startup-volume",
            permissions: LocalSnapshotPermissions(hasFullDiskAccess: true, authorizationAvailable: true),
            nativeSupported: true, isBackupRunning: false)
        let vms = VirtualMachineInventory(targets: [
            VirtualMachineTarget(id: "colima-default", manager: .colima, name: "default",
                paths: [url("/Users/you/.colima/_lima/colima")], status: "Stopped",
                measuredBytes: 4_000_000_000, virtualCapacity: 64_000_000_000, modified: old,
                lastUsed: old, retentionReason: VirtualMachineManager.colima.retentionReason, evidence: nil,
                nativeSignature: nil, nativeName: "default", persistentState: true)
        ], installedManagers: [.colima, .docker])
        let orphanPath = "/Users/you/Library/Containers/com.example.removed"
        let leftovers = AppLeftoversReport(findings: [
            OrphanedAppData(path: url(orphanPath), identifier: "com.example.removed", category: "Containers",
                size: 64_000_000, modified: old, confidence: .grounded,
                evidence: "Container metadata identifies an absent app; complete ownership inventory has no remaining owner.",
                retentionReason: nil, nodes: [node(orphanPath)], identity: identity(orphanPath)),
            OrphanedAppData(path: url("/Users/you/Library/Group Containers/group.example.shared"),
                identifier: "group.example.shared", category: "Group Containers", size: 200_000_000,
                modified: old, confidence: .uncertain, evidence: "Shared app group membership cannot be proven.",
                retentionReason: "Shared-owner data retained.", nodes: [], identity: nil)
        ])
        let cachePath = "/Users/you/Library/Caches/JetBrains/OldIDE2023.1"
        let editor = EditorCachesReport(findings: [
            EditorCacheFinding(candidate: EditorCacheCandidate(path: url(cachePath),
                safetyRoot: url("/Users/you/Library/Caches/JetBrains"), owner: "OldIDE2023.1", ownerIDs: [],
                kind: .jetBrains, evidence: "No installed version selects this cache; no owner is running."),
                identity: identity(cachePath), nodes: [node(cachePath)], modified: old, size: 64_000_000,
                retentionReason: nil),
            EditorCacheFinding(candidate: EditorCacheCandidate(path: url("/Users/you/Library/Caches/JetBrains/IDE2026.2"),
                safetyRoot: url("/Users/you/Library/Caches/JetBrains"), owner: "IDE2026.2", ownerIDs: [],
                kind: .jetBrains, evidence: "Installed product selects this cache."),
                identity: nil, nodes: [], modified: old, size: 80_000_000,
                retentionReason: "Current installed IDE version retained.")
        ], issues: ["One inaccessible editor folder was retained; inventory is partial."])
        let brew = url("/opt/homebrew/bin/brew")
        let updates = UpdateInventory(packages: [
            PackageUpdate(source: .brewFormula,
                version: UpdateVersion(identifier: "example-tool", title: "example-tool", current: "1.0.0", latest: "1.1.0"),
                command: UpdateCommand(executable: brew.path, arguments: ["upgrade", "--formula", "example-tool"]),
                manager: brew, executableIdentity: identity(brew.path), executableStamp: nil,
                writableRoots: [], rootIdentities: [], blockedReason: nil)
        ], reports: [UpdateSourceReport(source: .mas, message: UpdateSource.mas.installHint, isError: false)])
        let projects = StaleProjectInventory(projects: [
            StaleProject(path: url("/Users/you/Projects/archived-example"), identity: identity("/Users/you/Projects/archived-example"),
                totalBytes: 4_000_000_000, sourceBytes: 500_000_000, artifactBytes: 3_500_000_000,
                lastFileModification: old,
                git: StaleProjectGitState(lastCommit: old, lastCheckout: old, remote: "origin", isClean: true,
                    unpushedCommits: 0, metadataIsContained: true, worktreeCount: 1),
                age: .stale, artifacts: [], archiveBlocker: nil, issues: []),
            StaleProject(path: url("/Users/you/Projects/work-in-progress"), identity: nil,
                totalBytes: nil, sourceBytes: nil, artifactBytes: 0, lastFileModification: old,
                git: StaleProjectGitState(lastCommit: old, remote: "origin", isClean: false, unpushedCommits: 2),
                age: .unknown, artifacts: [], archiveBlocker: "Incomplete manifest; checkout retained.",
                issues: ["One unreadable directory was retained."])
        ], roots: [url("/Users/you/Projects")])
        let map = DiskMapReport(roots: [
            DiskMapNode(id: "/Users/you/Projects/example", url: url("/Users/you/Projects/example"),
                name: "example", kind: .repository, owner: .developerTools,
                logicalBytes: 2_000_000_000, allocatedBytes: 1_600_000_000,
                generatedLogical: 1_700_000_000, generatedAllocated: 1_400_000_000),
            DiskMapNode(id: "/Users/you/.lima/default", url: url("/Users/you/.lima/default"),
                name: "Persistent VM", kind: .vmData, owner: .virtualMachines,
                logicalBytes: 64_000_000_000, allocatedBytes: 4_000_000_000,
                protectedReason: "Persistent native environment; inspect the dedicated VM review."),
            DiskMapNode(id: "/Users/you/Library/Caches/JetBrains", url: url("/Users/you/Library/Caches/JetBrains"),
                name: "IDE caches", kind: .cache, owner: .editorCaches,
                logicalBytes: 800_000_000, allocatedBytes: 600_000_000, coverage: .partial,
                protectedReason: "Current versions and Local History stay retained."),
            DiskMapNode(id: "/private/var/vm", url: url("/private/var/vm"), name: "System swap",
                kind: .swap, coverage: .unknown, protectedReason: "System-managed; no cleanup action.")
        ], issues: ["One large root reached its inspection budget; shown sizes are lower bounds."],
            cached: true, finished: false)
        return [
            ("xcode-cleanup-results", wrap(XcodeCleanupView(snapshotInventory: xcode))),
            ("toolchains-results", wrap(ToolchainsView(snapshotInventory: toolchains))),
            ("local-snapshots-results", wrap(LocalSnapshotsView(snapshotInventory: snapshots))),
            ("virtual-machines-results", wrap(VirtualMachinesView(snapshotInventory: vms))),
            ("app-leftovers-results", wrap(AppLeftoversView(snapshotReport: leftovers))),
            ("editor-caches-partial", wrap(EditorCachesView(snapshotReport: editor))),
            ("updates-results", wrap(UpdatesView(snapshotInventory: updates))),
            ("stale-projects-results", wrap(StaleProjectsView(snapshotInventory: projects))),
            ("developer-disk-map-partial", wrap(DeveloperDiskMapView(snapshotReport: map)))
        ]
    }
}
