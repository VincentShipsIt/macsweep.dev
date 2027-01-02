# Changelog

All notable changes to MacSweep are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- The Queue shows six or more findings of the same kind as one row that opens, and
  lists everything an audit could not check, including when Full Disk Access is off.

### Fixed

- **Loose temporary files are no longer "ready to clean".** They can be unfinished
  work with no other copy, and cleaning them is permanent. They now need your
  review, and `macsweep apply` skips them. Known tool caches that rebuild
  themselves are still ready.
- "Ready to clean" now only lists what cleanup accepts. The Bun and Cargo caches
  moved to review and point to Package Managers (`#347`).
- **Clean Ready** no longer fails when the selection is above your max delete
  size. It cleans what fits and keeps the rest for the next clean (`#346`).

## [1.4.0] - 2026-12-24

### Added

- **`macsweep helper` (`#322`):** Pairs this Mac with the hosted adviser, so an
  assistant can ask for a scan or a cleanup without the MacSweep app. It sends
  categories, sizes and opaque IDs, never paths or file names. You review the
  real files, or the action a tool such as Docker will run, in Terminal or the
  app before anything is removed.

### Fixed

- Opening MacSweep no longer marks a cleanup running in another MacSweep process
  as interrupted.
- Trash Bins now loads its list on opening when only an external drive has items
  in its trash.

## [1.3.0] - 2026-12-21

### Added

- **Agent-led Passive Audit Queue (`Queue`):** MacSweep now persists a full
  passive disk audit cache (`~/Library/Application Support/macsweep.dev/audit-cache.json`)
  grouping findings into **Ready to Clean**, **Needs Your Call**, and
  **Environment & Health**. Opening the app or menu bar shows cached results
  immediately without forcing a manual scan, with one-click **Clean Ready** and
  **Protect Forever** (`~/.macsweepprotect`) actions.
- **Autonomous Disk Auditor & AI/ML Storage Discovery:** Discovers local LLM and
  ML storage (`~/.ollama/models`, `~/.cache/huggingface/hub`, `~/.lmstudio/models`,
  `~/.cache/mlx`, `~/.cache/torch`, Playwright/Puppeteer caches) and optionally
  invokes signed-in local `claude` or `codex` CLIs (read-only, object-root JSON
  schema) to explain heavy unknown directories while re-validating every path
  locally through `SafetyChecker`.
- **CLI `macsweep audit` & Local Stdio MCP Server (`macsweep mcp`):** Read or
  refresh the passive audit cache from scripts, or connect Claude Code, Codex,
  Cursor, and Claude Desktop directly via local JSON-RPC 2.0 stdio MCP tools.
- **Inline Agent Console:** The upgraded **Agent** view reads the latest passive
  audit context, runs targeted read-only inspections inline, and renders
  actionable Move-to-Trash / Protect-Forever cards directly in the conversation.
- **Agent cleanup with your approval (`#328`):** An agent connected over MCP can
  save an exact cleanup plan with `macsweep_dry_run`, ask for it with
  `macsweep_request_cleanup` and read the result with `macsweep_cleanup_status`.
  MacSweep scans again, skips whatever changed and removes nothing until you
  approve the request in the app. Plans expire after 24 hours and run once.
- **Audits while MacSweep is closed (`#328`):** An optional background audit
  checks about every 6 hours and can include a daily agent pass. Both are off by
  default, and neither removes anything.

### Changed

- **`macsweep_dry_run` returns a plan (`#328`):** The response now has a plan ID,
  the exact items, what was left out and why, and errors for each module. It
  refuses arguments it doesn't know instead of ignoring them.
- **Lowered minimum deployment target to macOS 15.0 (Sequoia):** Gated macOS 26
  Liquid Glass APIs in `LiquidGlass.swift` and `posix_spawn_file_actions_addchdir`
  with clean macOS 15 fallbacks while preserving native Liquid Glass on macOS 26+
  Tahoe.
- **Streamlined Navigation:** Pinned **Queue**, **Agent**, **Smart Care**, and
  **Cleanup History** at the top of the sidebar and grouped specialist inspectors
  under a collapsible **Inspectors & Tools** section with Developer tools enabled
  by default.

### Fixed

- Fixed AI Analysis failing on signed-in Claude CLI (`#325`) by wrapping the
  `--json-schema` payload in an object root (`{"findings": [...]}`) while
  preserving backward-compatible parsing.
- Fixed duplicate scans aborting the whole app or CLI when a file could not be
  read partway (`#327`). Cloud-only files (iCloud Drive and other providers) are
  now skipped before they are opened, so a scan never downloads them, and files
  that change size during a scan are no longer compared.
- Fixed duplicate dry runs that could run for hours or never finish on large
  libraries.
- Fixed duplicate scans offering package files, such as those in `node_modules`,
  from folders MacSweep otherwise leaves alone. Duplicate and large-file scans no
  longer walk those folders, so both finish much sooner.
- Fixed rules added to `.macsweepignore` or `.macsweepprotect` while MacSweep or
  its MCP server was running being missed until a restart. Scans and cleanups now
  read them each time.
- Fixed large-file scans missing files that a `!` rule allows inside an ignored
  folder.
- Fixed package caches, CLI logs, editor caches, Xcode data and other developer
  storage being held back as in use when nothing was using them. macOS watching
  your home folder, an app updater running, or one app MacSweep can't inspect no
  longer blocks everything.
- Fixed CLI log scans and cleanups that could take more than 10 minutes with
  thousands of logs.
- Agent passes that use Codex now run without its file and shell tools, so they
  see only the paths and sizes MacSweep sends. They also ignore your Codex
  configuration file.
- Fixed MacSweep sometimes starting without its main window after a crash or
  force quit.
- Fixed notifications not opening MacSweep's window when the menu bar icon is
  hidden.
- Fixed closing the main window quitting MacSweep, menu bar icon included. It now
  keeps running in the menu bar, and quits only when that icon is turned off.
- Fixed the cleanup result showing 0 skipped when the review had already set
  items aside.
- Fixed the Queue summary keeping old totals after a cleanup.
- The cleanup review now shows each item's size, and waiting agent requests show
  when they were made.

## [1.2.0] - 2026-10-25

### Added

- Dedicated developer storage and cleanup workflows: Developer Disk Map, Stale
  Projects (with verified ZIP archiving), Xcode Deep Clean, Toolchains,
  Environment Doctor (`macsweep doctor`), Local Snapshots, Virtual Machines,
  IDE & Editor Caches, App Leftovers, and unified Updates.

### Changed

- The user-facing product name and installed app bundle are consistently
  **MacSweep** and `MacSweep.app`. The production bundle identifiers remain
  unchanged so macOS privacy permissions and defaults identity stay stable:
  `dev.macsweep.app` (app), `dev.macsweep.core` (framework), `dev.macsweep.cli`
  (CLI), and `dev.macsweep.weeklyscan` (background task).
- The earlier identifier migration moved every bundle identifier from
  `com.vincentshipsit.macsweep` to the reverse-DNS of the domain:
  `dev.macsweep.app` (app), `dev.macsweep.core` (framework), `dev.macsweep.cli`
  (CLI), and `dev.macsweep.weeklyscan` (background task). The shared scheduler
  preferences suite and log subsystem stay on the org-level `dev.macsweep`
  namespace (the common parent the app and CLI both read); the app's Keychain
  service and the assistant config directory
  (`~/Library/Application Support/macsweep.dev`) follow the same rename.
  Because no signed build ever shipped under the old identifier, existing
  installs simply re-run onboarding: old preferences, the stored AI API key,
  and the scheduled-scan state are not migrated. The Homebrew tap coordinates
  (`vincentshipsit/tap/macsweep`) and the `macsweep` CLI binary are unchanged.
- The canonical product website is now [macsweep.dev](https://macsweep.dev),
  including the in-app About view and generated Homebrew cask metadata.

### Security

- Developer artifact cleanup now revalidates scan identity, Git/generated
  content, live current-user jobs and shared dependency links before Trash.
  The GUI shows protecting jobs and offers a separate, confirmed stop action
  for selected verified developer jobs, with process-start identity checks.
- Retain ambiguous build output, tracked/unignored files and persistent Xcode
  or simulator data. Discover hidden agent worktree artifacts and recognizable,
  ignored TypeScript build-info files without traversing dependency contents.


- Release builds now use Developer ID signing, secure timestamps, Apple
  notarization, ticket stapling, and Gatekeeper verification before GitHub
  assets are published. Distribution signing credentials remain isolated in a
  protected GitHub environment.
- Added the macOS privacy-purpose strings required for Apple Events, other app
  data, app bundles, and explicitly requested system-administration actions.
- Removed sandbox-only entitlements from the intentionally non-sandboxed app
  and disabled debugger-entitlement injection in Release builds.

## [1.1.4] - 2026-10-21

### Security

- Protect assistant conversation history from routine cache cleanup, including
  misclassified AI suggestions. AI cleanup now requires shared review and live
  preflight limits and records its results in cleanup history.

### Fixed

- Allow only supported attachment files through Mail cleanup safety checks;
  continue protecting message databases, provider state and symlinks.
- Preserve partial-scan diagnostics in Smart Care, feature scans and scheduled
  scans. Include hidden files in directory sizes and discover supported hidden
  developer build artifacts and agent worktree roots consistently.
- Expose Browser Cleanup and Large & Old Files in navigation. Developer scans
  display their current stage and support cancellation.
- Report malware-audit coverage and collection failures, inspect additional
  Chromium profiles, and avoid clean verdicts for empty or incomplete scans.

### Changed

- Label processed allocation as estimates and separate Trash moves, permanent
  targets and observed volume-space changes in results, JSON and history.
  Legacy JSON `bytesFreed` remains an explicitly marked estimate.
- Verification scripts select full Xcode when available alongside Command Line
  Tools, with an explicit environment override for custom toolchains.

## [1.0.8] - 2026-07-08

### Added

- The dashboard's Mac-overview row now opens a System detail popover (chip,
  macOS version, memory, storage, uptime), matching the other six status rows.
- CLI JSON: malware-scan findings (`HeadlessThreatFinding`) now include `id` and
  `isKnownSignature`, so automation consumers can dedupe/reference individual
  findings and distinguish known-signature matches from review-tier items.
- CLI JSON: cache-analysis findings (`HeadlessCacheFinding`) now include a raw
  `sizeBytes` byte count (exact for fast-scan findings, absent for AI size
  estimates) so consumers can sum, sort, and threshold sizes. `sizeText` is kept
  for compatibility.

### Changed

- Cache-analysis `sizeText` for fast-scan findings is now derived from the exact
  byte count (e.g. `1.26 GB` instead of `du`'s `1.2G`), matching the byte
  formatting used everywhere else in the app.

### Removed

- Unused `logo.png`/`logo.svg` are no longer bundled into the app (~1.5 MB
  smaller); the assets moved to `docs/assets/`.

## [1.0.6] - 2026-06-24

### Changed

- Polished the native dashboard titlebar/sidebar chrome so the main window uses
  the platform titlebar behavior while keeping MacSweep's compact launch size.
- Moved the Smart Care rescan control into the navigation toolbar placement and
  kept Clean Recommended as the primary dashboard action.

## [1.0.5] - 2026-06-24

### Added

- Homebrew GUI cask distribution: releases now publish a `MacSweep.app` zip and
  update `Casks/macsweep.rb`, whose GUI install depends on the `macsweep` CLI
  formula so `brew install --cask vincentshipsit/tap/macsweep` installs both.

## [1.0.2] - 2026-06-14

### Added

- `macsweep self-update` — prints the Homebrew upgrade command, or runs it with `--yes`.
- `macsweep schedule status` and `macsweep schedule set-interval <days>` — read and
  configure the weekly background-scan interval. The CLI and the GUI scheduler share
  the same `com.vincentshipsit.macsweep` preferences domain, so a change from either
  side is honoured by the other.
- CLI parity for network, running processes, privacy, and system monitoring.
- Deeper malware scanning — crontab `@reboot` indicators, Firefox profile coverage,
  Homebrew dependency/leaves analysis, and minimum-size gating.

### Changed

- The GUI now surfaces deletion and scan errors instead of silently swallowing them.
- Malware scanner: full-path pipe detection plus a dedicated `threatsFound` exit code.

### Security

- **Closed a GUI deletion bypass** — all cleanup now routes through
  `ScanEngine`/`DeletionGuard`, so deletions initiated from the GUI pass the same
  default-deny safety checks, protected-path rules, and aggregate size cap as the CLI.

### Internal

- CLI exit-code contract with partial-scan surfacing and parser test coverage.
- Safety-critical unit tests: `DeletionGuard`, `LoginItemController`, assistant
  watchlist, `CacheAnalyzer`, duplicate finder, malware pipeline, login enumerator.
- Release tooling: a tag-gated Homebrew CI job (validates the formula `sha256` against
  its pinned tarball, then installs build-from-source and runs `brew test`), five
  headless data-state snapshot variants for the deletion-bearing flows, and
  version-sync automation across the CLI and Xcode project.

## [1.0.1] - 2026-06-14

### Changed

- Malware scanner adopts an IoC-first severity model, so a machine with no
  indicators of compromise reports clean instead of surfacing benign noise.
- Malware allowlist is now forgery-resistant, resolving interpreter wrappers before
  matching so a renamed shell can't impersonate a trusted binary.

### Fixed

- Cleared all release-build warnings in the scan modules.

### Internal

- Migrated the test suite from XCTest to swift-testing; it now runs without a full
  Xcode install (CommandLineTools-only) and is wired into CI on `macos-15`.
- Added malware-pipeline and deletion-path unit tests.
- Documented the required `brew trust` step in the Homebrew formula install notes.

## [1.0.0] - 2026-06-13

Initial public release — a CLI-first native macOS system cleaner.

### Added

- **Smart Scan** — one-click deep scan for junk files.
- **System Cleanup** — caches, logs, and temporary files.
- **Browser & Network Cleanup** — browser caches, service workers, network caches.
- **Developer Tools cleanup** — `node_modules`, DerivedData, Docker, mise, sccache,
  deno, and other developer caches.
- **AI Analysis** — Claude-powered cache identification (opt-in, your own API key;
  sends directory names and sizes only, never file contents; key stored in Keychain).
- **AI Assistant** — local Codex/Claude planning with persistent watchlists, all
  routed through the same safety pipeline as manual cleanup.
- **Large & Old Files** finder and interactive **Space Lens** disk visualization.
- **App Uninstaller** with orphaned-leftover detection.
- **Malware scanner** with a signature/Homebrew/extension trust allowlist.
- **Login Items & Launch Agents** manager.
- **Homebrew updater** with AI changelog analysis.
- **File Shredder** for secure deletion, **Privacy** history clearing, **Menu Bar
  widget**, and real-time CPU/RAM/disk/battery/network monitoring.
- **Weekly background scan agent** with local notifications.
- **Safety pipeline** — dry-run by default, default-deny `SafetyChecker`, protected
  paths, aggregate `DeletionGuard` size cap, and trash-not-delete across all modules.
- **CLI-first design** — every feature is reachable headless with documented exit
  codes for agent automation.
- **Homebrew distribution** — build-from-source formula, no Apple Developer account
  or code signing required.

[Unreleased]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.4.0...HEAD
[1.4.0]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.1.4...v1.2.0
[1.0.8]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.0.7...v1.0.8
[1.0.6]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.0.5...v1.0.6
[1.0.5]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.0.4...v1.0.5
[1.0.2]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/VincentShipsIt/macsweep.dev/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/VincentShipsIt/macsweep.dev/releases/tag/v1.0.0
