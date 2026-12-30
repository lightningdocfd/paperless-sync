# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Paperless Sync is a macOS 15+ menu bar app (SwiftUI, Swift 6 language mode, SwiftPM, no third-party dependencies) that watches folders with FSEvents and uploads new files to a Paperless-ngx server through a durable SQLite queue. A small leaf library target (`PaperlessSyncShared`), the main library target (`PaperlessSyncCore`, all other logic), a thin executable target (`PaperlessSyncApp`, product and binary `PaperlessSync`, only calls `runPaperlessSyncApp()`) and one test target (`PaperlessSyncTests`, `@testable import PaperlessSyncCore`). License is GPL-3.0-only; new Swift files start with `// SPDX-License-Identifier: GPL-3.0-only`.

## Commands

```bash
swift build --build-tests                 # CI builds with tests; zero warnings expected
swift test --no-parallel                  # full suite; must be serial (see below)
swift test --no-parallel --filter 'SomeTests/testName'   # single suite or test
swiftlint lint --strict                   # any warning fails CI
./scripts/build-app.sh                    # real .app bundle in build/ (ad-hoc signed unless SIGNING_IDENTITY is set)
swift run PaperlessSync                   # quick debug run; menu bar and notifications need the .app bundle instead
```

- Tests must run serially: suites share one defaults suite (`com.paperlesssync.macos.tests`), one temporary support directory (database, logs and placeholder list, never the installed app's), one in-process test Keychain, the real `NSStatusBar` status item and timing budgets. A test that needs its own preferences suite names it with `TestDefaults.suiteName(_:)`, so no plist is left in `~/Library/Preferences`. SwiftPM's `--parallel` would launch one process per XCTest method, which costs about as much as it saves. CI sets `PAPERLESSSYNC_PERF_BUDGET_MULTIPLIER=10` to loosen timing budgets on slow runners. With `CI=true`, the main-actor stall budget for startup maintenance in `StartupCostStressTests` only warns (cause of the roughly 1 s runner stall is unknown); it is enforced locally.
- CI also runs outskirts, a maintained Periphery fork (unused code, config in `.periphery.yml`), pinned by checksum in the `newest-toolchain` job after `swift build --build-tests`: `outskirts scan --skip-build --index-store-path .build/out --strict --no-superfluous-ignore-comments` (older toolchains use `.build/debug/index/store`).
- `stress.yml` runs weekly and on demand: `NuclearStressTests|ChaosTests|LifecycleChurnStressTests|DatabaseScaleAbuseStressTests`. `ci.yml` skips the last two; `release.yml` and a plain local `swift test` run everything, so expect those to be slow.
- `.swiftlint.yml` thresholds sit at the current worst offender (file ≤ 600 lines, function body ≤ 60, type body ≤ 300, complexity ≤ 10, 5 parameters). They may be tightened but should not be raised, which is why large types are split into `Type+Topic.swift` extensions.
- Releases: pushing a `v*` tag runs `release.yml`, which requires the tag to equal `CFBundleShortVersionString` in `Info.plist`, to be on `main`, and to have a passing CI run with no skipped jobs (`scripts/require-ci.sh` waits for it). Bump `Info.plist` in the release commit (`chore: release X.Y.Z`).

## Architecture

`Sources/PaperlessSyncShared/` is the leaf module (`Logger`, breadcrumbs, redaction, shared errors, `SettingsStore`, `observeChanges`): it imports nothing else from the package, and what other modules use is marked `package`. Files that use it need `import PaperlessSyncShared` (tests: `@testable import`). All other logic lives under `Sources/PaperlessSyncCore/Utilities/`; `Views/` is SwiftUI only. The app is mostly Swift actors plus a `@MainActor` lifecycle layer, wired through `*Dependencies.swift` structs of closures so tests can inject fakes.

**Pipeline:** `FileMonitor` (FSEvents, recursive, in `Monitoring/`) → event classification/filtering and `FileScanner` startup scans → rows in the SQLite queue (`QueueRepository`) → `SyncEngine` actor claims rows, uploads via `PaperlessTransport`, then settles them.

- **`SyncEngine`** (`Sync/`, actor, split across many `SyncEngine+*.swift` extensions): the cycle loop, dedup by checksum, upload, error classification, parking, and deferred confirmation. It delegates pause state to `PauseManager`, delays/backoff to `CycleScheduler`, and failure lockout to `CircuitBreaker`. Because these are extensions on one actor, isolation is unchanged by the split.
- **Delete-safety invariant:** a post-upload action (move/trash the original) must only run after the server confirms the document was stored. Uploads the server accepted but has not finished consuming sit in an `awaiting_confirmation` state and are polled by `SyncEngine+Confirmation`, outside the upload task group so slow consume tasks cost no upload slot. Rows stuck in `processing` are reclaimed by `resetExpiredLeases`, whose lease must stay longer than the confirmation timeout.
- **Persistence** (`Persistence/`, which also holds `QueueRepository` and `StatsRepository`): `DatabaseManager` owns the SQLite handle on one private serial queue (schema, backup, vacuum and integrity check are `DatabaseManager+*` extensions). `CompositeSyncRepository` composes the queue and stats repositories behind `SyncRepositoryProtocol`, which is what the engine and tests see.
- **Networking** (`Networking/`): `PaperlessClient`/`PaperlessTransport` (upload, MIME, preview, response parsing), `ConnectionSettings` (token or user/password, secondary server address, certificate pinning, Keychain-backed credentials), `InsecureHTTPPolicy` (refuses to send the token over non-local `http://` unless allowed), `NetworkMonitor`, and `PaperlessMetadataService` for tags, correspondents and document types.
- **Updates** (`Updates/`): the manual check against the latest GitHub release, used only by the About settings page. It never downloads anything.
- **Lifecycle** (`Lifecycle/`): `AppController` plus its `+DatabaseRestore/+DocumentLink/+MonitorRestart/+Pause` extensions, `LifecycleCoordinator`, `PaperlessSyncRuntime`, SIGTERM handling, and `LivenessWatchdog`, which detects a sync loop that is alive but has stopped starting cycles. `AppPauseStateEvaluator` and `PauseManager` fold Low Power Mode, network loss, FSEvents failure and permission errors into pause reasons.
- **Settings** (`Settings/`): `SyncSettings` and its rules (tag-from-folder, correspondent/document-type patterns, exclusions). `UploadType` (`Security/`) declares the file types; the allowlist, the extension lookup and the What to Upload switches derive from it, the content signatures are in `UploadTypeDetector` (`Networking/`), and a test keeps `DiagnosticsRedactor`'s extension list in step. In `ExclusionRules.categories`, being in the set always means "skip". `ExclusionTester` and `UploadPreview` (`UI/`) reuse the same routing logic (`Sync/SyncRouting.swift`) as real uploads so the previews match what would happen.
- **Diagnostics**: `DiagnosticsExporter` (`Monitoring/`) and `DiagnosticsRedactor` (`PaperlessSyncShared`) must redact file names, folder names and server addresses; keep that true when adding new log fields.

- **Removed watch folders:** `removeWatchPath` records the folder in `removedWatchRoots` (cleared when it is added again). `watchPathSpellings` keeps each folder's resolved path from while it was reachable (recorded on add and when monitoring starts), so removal and kept-folder matching still work after a link to it breaks. Never-sent rows beneath it, and not beneath a watched or unavailable folder, are dropped at removal and after a scan, and one that reaches a batch is dropped before its upload (`RemovedFolders`, `cancelRemoved`); no claim sweeps the queue. `removedFolders` is read on the main actor every cycle, so it makes no file-system calls; resolve kept folders with `resolvingKeptFolders` before matching.

- **Excluded files:** excluding a file in History sets `queue.user_excluded` on its row (`QueueRepository+Exclusion.swift`). That row is the only record of the exclusion. It is set to `skipped`, but an engine write already under way can leave it `failed` or `pending`, so any statement that deletes or re-queues queue rows must leave `user_excluded = 1` alone.

## Conventions specific to this repo

- Swift 6 strict concurrency is an error in every configuration. Where a type is `@unchecked Sendable`, the file carries a `// SAFETY:` comment explaining what guards the state (see `DatabaseManager`); follow that pattern.
- Each user-visible change gets a `CHANGELOG.md` entry under "## Unreleased". A release renames that heading to "## X.Y.Z - date"; `release.yml` puts the section at the top of the release notes and fails without it.
- Docs travel with the change: update `README.md` and `docs/` in the same commit as behavior changes. CI skips the macOS jobs for docs-only diffs (`docs/`, `*.md`, `LICENSE`, dependabot config).
- Secret scanning runs over full history (`.gitleaks.toml`), and workflow actions are pinned by SHA, so keep both when editing `.github/workflows/`.
- Credentials belong in the Keychain only, never in preferences or the queue database.

## Git remotes

`origin` is GitHub (`lightningdocfd/paperless-sync`, SSH). A `gitea` remote mirrors it on the self-hosted Gitea.
