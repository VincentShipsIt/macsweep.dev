# MacSweep

[![Swift 6.2+](https://img.shields.io/badge/Swift-6.2+-orange.svg)](https://swift.org)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B%20Sequoia%20%2F%20Tahoe-blue.svg)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

**The open-source, agent-led Mac cleaner for developers.**  
Signed & notarized native SwiftUI app, Homebrew CLI, and local stdio MCP server — zero telemetry, safety-first defaults, Trash-first recovery.

**Website:** [macsweep.dev](https://macsweep.dev)

## Why MacSweep?

Traditional Mac cleaners make you click through 30 sidebar tabs and wait on spinners every week. MacSweep flips the workflow:

- **Passive Audit Queue** — Audits system caches, browser bloat, developer artifacts, local AI/ML model weights (Ollama, Hugging Face, LM Studio, MLX, PyTorch, Playwright), and heavy unknown folders into a persisted cleanup cache (`audit-cache.json`). Open MacSweep and approve in one click.
- **Autonomous Local Agent** — Uses your signed-in Claude or Codex CLI (strictly read-only) to inspect unknown heavy folders, explain *why* they're large, run inline inspections, and add permanent protection rules (`~/.macsweepprotect`).
- **Built for Developers** — Deep guarded workflows for `node_modules`, Xcode DerivedData & simulators, Docker, toolchains (`nvm`/`pyenv`/`mise`/`rustup`), local Time Machine snapshots, VMs, IDE/editor caches, stale git projects (with verified ZIP archive), App Leftovers, unified Updates, and Environment Doctor.
- **CLI + Local MCP Server (`macsweep mcp`)** — Connect Claude Code, Codex, Cursor, or Claude Desktop directly to MacSweep over local stdio JSON-RPC — no cloud account or hosted server required. Agents can plan a cleanup and ask for it; you approve it in the app.
- **Safety-First Core** — Default-deny `SafetyChecker`, live preflight re-measurement, 10 GiB single-run cap, conversation-archive protection, and Trash-first removal for user data.

## Screenshots

### Passive Audit Queue & Local Agent

<p align="center">
  <img src="scripts/screenshots/audit-queue-results.png" alt="MacSweep passive audit queue with ready-to-clean caches and AI storage review" width="49%">
  <img src="scripts/screenshots/agent-console.png" alt="MacSweep local agent console" width="49%">
</p>

### Review before you clean

<p align="center">
  <img src="scripts/screenshots/system-junk-results.png" alt="Reviewing selected system junk before cleanup" width="49%">
  <img src="scripts/screenshots/large-old-files-results.png" alt="Finding and selecting large old files" width="49%">
</p>

### Recover protected-folder access

First-run onboarding explains why Full Disk Access is needed and links to the
correct System Settings pane.

![Full Disk Access onboarding](docs/assets/screenshots/full-disk-access-onboarding.png)

## Requirements

- macOS 15.0 (Sequoia) or later (adopts native Liquid Glass automatically on macOS 26+ Tahoe)
- Homebrew for the recommended CLI + app install
- Swift 6.2+ / Xcode command-line tools for building from source
- Full Disk Access permission (optional to launch; recommended for protected folders like Safari & Mail)

## Connect Your Coding Agent (Local MCP)

MacSweep ships a zero-config local stdio MCP server (`macsweep mcp`). Add it to Claude Code, Codex, Cursor, or Claude Desktop:

```json
{
  "mcpServers": {
    "macsweep": {
      "command": "macsweep",
      "args": ["mcp"]
    }
  }
}
```

### How an agent cleans up

1. **Plan:** `macsweep_dry_run` scans without removing anything. It returns a plan
   ID, the exact items, what it left out and why, and any module that failed.
   The plan is valid for 24 hours and can be used once.
2. **Ask:** `macsweep_request_cleanup` takes that plan ID and an optional reason.
   It doesn't accept paths, and it never removes anything.
3. **Approve:** MacSweep opens a review of the request, after scanning again and
   leaving out anything that changed. Only the person at the Mac can approve it.
4. **Report:** `macsweep_cleanup_status` tells the agent what was removed, skipped
   or failed.

The normal safety checks, protected paths and size limit apply to every request.

This approval step covers the MCP tools. An agent that can also run shell commands
could call `macsweep apply --yes`, or delete files without MacSweep, so keep your
agent's own command approvals on.

A full dry run can take a few minutes. If your agent gives up sooner, raise its MCP
tool timeout or plan fewer `modules` at a time.

### Audits while the app is closed

Turn on **Settings → General → Audit while MacSweep is closed** to check for
cleanable files about every 6 hours. These audits never remove anything. You can also
include a daily pass by your own Claude or Codex command line tool, which is off by
default.

Or run the passive auditor directly from your terminal:

```bash
macsweep audit --format json              # read cached audit brief (instant when fresh)
macsweep audit --refresh --agent          # run fresh audit + local Claude/Codex bloat pass
macsweep dry-run --smart-care             # preview exact safety-checked cleanup plan
```

## Installation

Choose the artifact that matches how you want to use MacSweep:

| Install | Includes | Use when |
| --- | --- | --- |
| Homebrew cask | Signed and notarized `MacSweep.app` plus the `macsweep` CLI formula | You want the recommended desktop install with automatic Homebrew upgrades |
| [Latest `MacSweep.dmg`](https://github.com/VincentShipsIt/macsweep.dev/releases/latest/download/MacSweep.dmg) | Signed and notarized native app | You want the GUI without installing the CLI |
| Homebrew formula | Headless `macsweep` CLI only | You use MacSweep from a terminal or automation |
| Source checkout | Local CLI build; Xcode project for the app | You are developing or auditing MacSweep |

### Agent-first install

Paste this into a terminal-capable coding agent to have it install MacSweep for
you:

```text
Install MacSweep on this Mac.

First run these read-only checks:
- Confirm this Mac is running macOS 15.0 Sequoia or later with `sw_vers`.
- Check whether Homebrew is installed with `command -v brew`.
- Check whether Apple's command-line tools can find Swift with `xcrun --find swift`.

If macOS is older than 15.0, stop and explain that MacSweep cannot be installed.
If Homebrew is missing, stop and ask me before installing Homebrew from https://brew.sh.
If Apple's command-line tools are missing, run `xcode-select --install`, then wait for me to finish Apple's installer prompt before continuing.

Then install the stable MacSweep app and CLI:

brew tap vincentshipsit/tap
brew trust --formula vincentshipsit/tap/macsweep
brew install --cask vincentshipsit/tap/macsweep
macsweep version

Do not run any cleanup, delete, apply, shred, uninstall, or maintenance commands.
When the install is done, tell me the installed CLI version, confirm MacSweep.app
is installed, and suggest `macsweep dry-run` as the first safe command.
```

### Homebrew (GUI + CLI, recommended)

MacSweep is distributed from the shared `vincentshipsit/tap`.

For the full desktop install, install the cask. It installs `MacSweep.app` and
pulls in the `macsweep` CLI formula as a dependency:

```bash
brew tap vincentshipsit/tap
brew trust --formula vincentshipsit/tap/macsweep   # required for the CLI formula
brew install --cask vincentshipsit/tap/macsweep     # installs GUI + CLI
```

Verify both entry points:

```bash
open -a MacSweep
macsweep version
```

Want only the headless CLI?

```bash
brew install --formula vincentshipsit/tap/macsweep
```

Prefer the bleeding edge from `master`:

```bash
brew install --formula --HEAD vincentshipsit/tap/macsweep  # CLI only
```

Keep the full desktop install current:

```bash
brew update
brew upgrade --cask vincentshipsit/tap/macsweep
brew upgrade --formula vincentshipsit/tap/macsweep
```

The GUI also checks for signed updates with Sparkle and exposes **MacSweep ›
Check for Updates…**. Sparkle updates the app bundle; the separately packaged CLI
continues to update through Homebrew.

The CLI formula still supports self-update helpers:

```bash
macsweep self-update           # prints the CLI formula upgrade command
macsweep self-update --yes     # upgrades the CLI formula now
```

The first install may take a few minutes because Homebrew compiles the Swift CLI
package locally. If Apple's command-line tools are missing, Homebrew or macOS may
prompt you to install them.

> [!NOTE]
> MacSweep used to be installed from this repo acting as its own tap
> (`vincentshipsit/macsweep`). It now lives in the shared
> [vincentshipsit/tap](https://github.com/VincentShipsIt/homebrew-tap). If you
> tapped the old path, migrate with:
> ```bash
> brew untap vincentshipsit/macsweep
> brew tap vincentshipsit/tap
> ```

### Build from Source

```bash
git clone https://github.com/VincentShipsIt/macsweep.dev.git
cd macsweep.dev/MacSweep
source ../scripts/toolchain.sh
swift build -c release --product macsweep
```

To build the SwiftUI app, open `MacSweep.xcodeproj` in Xcode 26 or later and build
the app target. Local and CI builds use ad-hoc signing without hardened runtime
so the embedded Sparkle framework can load without a Developer ID Team ID. The
release and nightly workflows explicitly restore hardened runtime when signing
with the Developer ID certificate.

### Testing & QA

```bash
zsh scripts/test.sh        # unit suite (swift-testing; works on CLT-only hosts)
zsh scripts/e2e.sh         # CLI e2e safety smoke suite (non-destructive, self-contained fixtures)
zsh scripts/coverage.sh    # unit suite with coverage + safety-critical coverage floors
zsh scripts/render-screenshots.sh   # render every GUI state to scripts/screenshots/ for visual QA
```

CI runs the unit suite with coverage floors and the e2e smoke suite on every
push/PR, renders GUI snapshots as a PR artifact, and repeats e2e + coverage on
a daily schedule (`.github/workflows/nightly.yml`).

Verification scripts prefer full Xcode when both Xcode and Command Line Tools
are installed. Set `MACSWEEP_DEVELOPER_DIR` to use a particular toolchain without
changing the system-wide selection.

### Scan completeness and cleanup accounting

Scans retain readable findings when another location fails and report incomplete
coverage explicitly. CLI scan and dry-run commands exit nonzero for partial
results; an empty finding list alone does not establish that every location was
readable. Malware scanning is a persistence audit of launch agents, daemons,
supported browser extensions and crontab, rather than a full-file antivirus scan.

Cleanup results distinguish estimated target allocation, targets moved to Trash,
permanently removed targets, local-copy eviction and tool-managed operations.
Observed volume-available changes include timestamps, volume identity and the
capacity metric; they include concurrent activity from other apps. APFS clones,
shared extents and open deleted files can delay or reduce recovery. A Trash move
does not free disk space until Trash is emptied.

CLI JSON retains the legacy `bytesFreed` estimate for compatibility, marks it with
`bytesFreedIsEstimate: true`, and supplies the separate `accounting` object.
Conversation archives are protected user data and never routine cache cleanup.

### Release signing for app updates

The protected GitHub `release` environment must contain the Developer ID,
notarization, and Sparkle credentials consumed by
`.github/workflows/release.yml`:

- Secrets: `DEVELOPER_ID_P12_BASE64`, `DEVELOPER_ID_P12_PASSWORD`,
  `APPLE_API_PRIVATE_KEY_P8_BASE64`, and `SPARKLE_PRIVATE_ED_KEY`.
- Variables: `APPLE_TEAM_ID`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`, and
  `SPARKLE_PUBLIC_ED_KEY`.

The Sparkle-specific values are:

- Variable `SPARKLE_PUBLIC_ED_KEY`: the base64 Ed25519 public key embedded in
  release builds.
- Secret `SPARKLE_PRIVATE_ED_KEY`: the matching base64 private seed exported by
  Sparkle's `generate_keys` tool.

The private key must be backed up outside GitHub and must never be committed.
On every version tag, the release workflow verifies the embedded public key,
signs the notarized app ZIP, generates `appcast.xml`, and publishes both files
to the GitHub release. `scripts/release.sh bump X.Y.Z` advances both the visible
version and Sparkle's bundle build version.

### Nightly app channel

`.github/workflows/nightly-app.yml` publishes a rolling, signed prerelease from
`master`. It uses a separate `nightly` environment because the protected
`release` environment requires approval and would block scheduled builds.

The `nightly` environment must mirror these `release` values:

- Secrets: `DEVELOPER_ID_P12_BASE64`, `DEVELOPER_ID_P12_PASSWORD`,
  `APPLE_API_PRIVATE_KEY_P8_BASE64`, and `SPARKLE_PRIVATE_ED_KEY`.
- Variables: `APPLE_TEAM_ID`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`, and
  `SPARKLE_PUBLIC_ED_KEY`.

Copy the same four secret values from `release`; do not generate a second
Developer ID certificate, App Store Connect key, or Sparkle key for this
same-app prerelease channel.

Nightly intentionally uses the same Sparkle keypair because it is a rolling
prerelease of the same signed app and update trust root, not a separately
installable channel. Its unattended path is constrained by the master-only
environment, protected-branch CI, and GitHub prerelease publication. A future
independent nightly channel must use a separate keypair, embedded public key,
bundle identity, and appcast.

Keep the environment free of required reviewers and restrict its deployment
branch policy to `master`. Verify names and policy without printing secret
values:

```bash
gh secret list --repo VincentShipsIt/macsweep.dev --env nightly
gh variable list --repo VincentShipsIt/macsweep.dev --env nightly
gh api repos/VincentShipsIt/macsweep.dev/environments/nightly \
  --jq '{protection_rules, deployment_branch_policy}'
gh api repos/VincentShipsIt/macsweep.dev/environments/nightly/deployment-branch-policies \
  --jq '.branch_policies[] | [.name, .type]'
```

Run the final endpoint only when the preceding environment response reports
`deployment_branch_policy.custom_branch_policies: true`; a `404` from that
final command means the policy is not configured as required.

These checks are operator-owned and must be repeated after environment-policy
changes. Do not give the signing workflow an administration token so it can
self-audit GitHub configuration.

Do not move the signing secrets to repository scope as a shortcut: keeping them
in the master-only environment prevents untrusted branches from reading
distribution credentials.

## Safety

MacSweep treats scan results as a proposal, not permission to delete:

- **Dry-run first** - The CLI's `dry-run` command reports the plan without
  deleting. Destructive CLI commands require their explicit command and
  confirmation flags; GUI scans do not clean until you review and confirm.
- **Trash-first for user data** - Review-oriented cleanup such as large files,
  developer artifacts, app bundles and leftovers moves items to Trash for
  recovery. Operations that are inherently irreversible, including secure
  shredding, emptying Trash, privacy clearing, and removal of regenerable cache
  data, say so in their confirmation copy.
- **Protected paths** - Automated cleanup is default-deny and refuses whole
  critical roots such as `~/Documents`, `~/Desktop`, `~/Pictures`, `~/Downloads`,
  credential directories (`~/.ssh`, `~/.gnupg`, `~/.aws`), `/System`,
  `/Applications`, and `~/Applications`. Explicit app removal is narrower:
  a non-symlink `.app` directly inside `/Applications` or `~/Applications` may
  move to Trash after dedicated validation, but removal of either root remains
  blocked. Paths are re-checked immediately before removal.
- **Confirmation and deletion caps** - Operations above 1 GiB require explicit
  confirmation. The cleanup engine blocks a single run above its 10 GiB hard cap,
  so the Queue cleans what fits and keeps the rest for the next run.
- **Live preflight checks** - MacSweep re-measures selected paths and applies the
  safety policy at deletion time instead of trusting stale scan metadata.
- **Assistant guardrails** - AI-planned scans use the same safety checks as
  deterministic scans; the assistant cannot bypass confirmation or protected
  paths.

### Developer artifact safety

Developer cleanup checks current-user process working directories, descendants,
open files and shared dependency symlinks. The app lists jobs protecting a target.
You can separately confirm SIGTERM for selected recognized compilers or task
runners; imports, unknown jobs, platform agents and jobs with unknown descendants
remain protected. Stopping jobs always requires a fresh scan before cleanup.

Project artifacts need a Git-ignored boundary with no tracked or unignored
content. Generic `build`/`dist` directories also need compiled-output evidence;
source, fixtures, configuration, lockfiles and ambiguous files are retained.
Ignored, untracked `*.tsbuildinfo` files must contain recognizable TypeScript
build information. Xcode archives, device-support data and simulator devices
require review in their owning tool.

The GUI and CLI share these findings and cleanup checks. Before Trash, cleanup
rechecks filesystem identity, generated-content evidence and live activity,
and compares content against the scan receipt. Changes require a fresh scan.
Inspection limits or unavailable evidence retain the target. Partial scans keep
the findings already inspected and report incomplete coverage. Filesystem and
process inspection runs on utility queues with bounded budgets. Activity evidence
covers the current user; it cannot guarantee that another user or a privileged
service will not start using a target after inspection. Recent-edit timestamps
are informational. Kernel access restrictions can limit platform-service open-file
coverage; platform services are never offered for stopping.

### User ignore and protection rules

The native app and `macsweep` CLI load the same optional files from your home
directory:

- `~/.macsweepignore` omits matching paths from scans and blocks cleanup.
- `~/.macsweepprotect` keeps matching paths visible as review-only findings but
  blocks cleanup.

Each non-comment line is an absolute path, a `~/` path, or a path relative to
your home directory. Plain paths match that path and everything below it. Globs
support `*` within one path component, `**` across directories, and `?` for one
character. A leading `!` makes an exception to an earlier rule in the same file;
the last matching rule wins.

For example, protect source workspaces while allowing known generated artifacts:

```gitignore
# ~/.macsweepprotect
~/www
!~/www/**/node_modules/**
!~/www/**/.build/**
!~/www/**/dist/**
!~/www/**/coverage/**
!~/www/**/.turbo/**
```

Exceptions only cancel user rules. They never override MacSweep's built-in
system, credential, cloud, sensitive-file, symlink, or deletion-cap protections.
If either rule file exists but cannot be read, scans remain available for review
and cleanup fails closed until the file is fixed.

## Full Disk Access

Full Disk Access is optional for launching MacSweep, but protected data sources
such as Safari data, Mail attachments, and some system caches cannot be scanned
completely without it.

1. Open **System Settings → Privacy & Security → Full Disk Access**.
2. Add and enable the exact `MacSweep.app` bundle you installed. If it is not
   listed, use the **+** button and select that bundle wherever it is installed,
   commonly `/Applications` or `~/Applications`.
3. Quit and reopen MacSweep if macOS asks you to relaunch it.
4. Run the scan again. A partial result is not proof that protected folders are
   empty.

Grant Full Disk Access only to the signed app you intended to install. The CLI
reports inaccessible paths rather than treating them as clean.

## Known Limitations and Deferred Work

- MacSweep currently requires macOS 15 Sequoia or later; older macOS releases
  are not supported.
- Results can be partial when macOS denies access, a volume is offline, or an
  external tool such as Docker or Homebrew is unavailable.
- Large files, duplicates, similar photos, uninstaller leftovers, and developer
  project findings require manual review; they are not automatic background
  cleanup.
- The extensions manager, iOS companion, cloud sync, paid licensing, App Store
  distribution, and automatic background deletion are deferred.
- AI analysis is optional and needs a user-supplied provider key. Deterministic
  scanning and safety checks remain available without AI.
## Assistant Config

MacSweep seeds persistent assistant config under:

- `~/Library/Application Support/macsweep.dev/assistant/providers.toml`
- `~/Library/Application Support/macsweep.dev/watchlists/watchlists.toml`
- `~/Library/Application Support/macsweep.dev/watchlists/README.md`

The TOML files are the source of truth for provider defaults and saved watchlists. The markdown file explains the watchlist format and safety boundaries.

## Privacy & Network

MacSweep includes an optional AI Analysis feature that can send directory metadata
(names and sizes, not file contents) to the Anthropic API for intelligent cache
identification. This feature:

- Is **opt-in** — requires you to provide your own API key
- Never sends file contents, only directory names and sizes
- Can be used without AI (deterministic scan works without an API key)
- API key is stored in your macOS Keychain, never in plaintext

Agent audits use your signed-in Claude or Codex command line tool instead of an API
key. They send folder paths and sizes to that provider, never file contents. An
agent connected over MCP sees the paths and sizes in the results it asks for.

## Tech Stack

- **SwiftUI** - Modern declarative UI
- **Combine** - Reactive state management
- **Swift Concurrency** - Async/await for scanning
- **Sparkle 2** - Signed in-app updates for the macOS app

## License

MIT
