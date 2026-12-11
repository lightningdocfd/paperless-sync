# Paperless Sync

Paperless Sync is a native macOS menu bar app for monitoring local folders and uploading documents to Paperless-ngx. It is designed as a low-touch document ingestion and backup helper, with local queueing, retry behavior, deduplication, and native macOS permission handling.

> **Disclaimer:** Paperless Sync is an independent project. It is not affiliated with, endorsed by, or sponsored by the Paperless-ngx project. "Paperless-ngx" is referred to only to describe the server this app uploads to.

## Current Status

**Built as a single-user, locally installed app.** See [Status and limitations](#status-and-limitations).

- Platform target: macOS 15+
- Package manager: Swift Package Manager
- App type: native menu bar app bundled from an SPM executable
- Language mode: **Swift 6** (`swift-tools-version: 6.0`, `.swiftLanguageMode(.v6)` on both
  targets) — data-race safety is enforced as errors, in every configuration
- Build: `swift build` completes clean — 0 errors, 0 warnings, debug and release
- Tests: `swift test` (XCTest and Swift Testing suites)
- Lint: `swiftlint lint --strict` is expected to report 0 violations
- Database schema: v11, with forward-version refusal on open

### What "ready" covers

Correctness and data safety are the bar here, not distribution. The upload path
treats `POST /api/documents/post_document/` as asynchronous: a 2xx means the
bytes were queued, so any destructive post-upload action waits on the consume
task reaching SUCCESS before it moves or trashes the original. Retention only
prunes finished history (`done`/`skipped`) and never deletes `pending`,
`failed`, or `awaiting_confirmation` rows. Queue claiming is atomic with lease
expiry, so a crash mid-upload recovers rather than stranding work.

Credentials — URLs, tokens, passwords, custom headers, TLS and pinning flags —
live in a single Keychain blob, not `UserDefaults`. Migration out of the legacy
plaintext storage is gated on a schema version rather than on field values, and
the legacy keys are deleted once migrated. The Keychain item uses
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. `scripts/build-app.sh` signs the bundle with the
hardened runtime (ad-hoc by default), and `scripts/install-app.sh` installs it root-owned.

### Known limitations

- Several UI polish and routing-surface items remain open; see the issue tracker.
  None of them affect upload correctness or data safety.

### Deliberately out of scope

Ad-hoc signing is sufficient for a single-user local build. A Developer ID
certificate, notarization, Sparkle-style auto-update, `SMAppService` login items,
and App Store submission all solve distribution problems this install does not
have. `scripts/build-app.sh` already accepts `SIGNING_IDENTITY` and
`NOTARY_PROFILE` if that ever changes.

## Status and limitations

- Paperless Sync is a single-user, local app. No prebuilt, notarized release is provided: builds are ad-hoc signed (hardened runtime) and not notarized, so
  Gatekeeper will reject the bundle on other Macs unless you sign it yourself
  (`SIGNING_IDENTITY` and `NOTARY_PROFILE` are accepted by `scripts/build-app.sh`).
  There is no auto-update and no App Store build.
- A Paperless URL may use plain `http://`. Over HTTP the API token or password
  travels unencrypted (Settings shows a warning); use HTTPS outside a trusted
  local network.
- Credentials live in one Keychain item, but any process running as your user
  and able to reach that item, or to replace the app bundle, is not stopped by
  this app. Root-owned installation only raises the bar for replacing the binary.
- On start, only files whose newest date (modified, created or added to the
  folder) is at or after the last completed scan are imported; uploads
  are decided by size, mtime and content hash, and a destructive post-upload
  action waits for the server to confirm the document.
- Not covered: multi-user or multi-Mac setups, a library browser or editor
  (the Paperless web UI does that), and Windows or Linux. Open polish items are
  tracked in the issue tracker.

## Core Features

- Watches one or more folders recursively using `FSEvents`
- Queues discovered files in SQLite for durable processing
- Uploads to Paperless-ngx with token or basic auth
- Supports tag extraction from folder structure
- Supports folder and filename routing rules for tags, correspondents, and document types
- Supports local and optional server-side deduplication
- Supports dry-run upload previews and configurable post-upload actions
- Handles retries, explicit pause reasons, health metrics, diagnostics export, and upload history

## Requirements

- macOS 15 or later
- Swift 6.0 toolchain or later (Xcode 16+; developed against Swift 6.3)

## Build and Run

### Xcode

1. Open this repository root in Xcode.
2. Select the `PaperlessSync` scheme.
3. Run with `Cmd+R`.

### Command line

For normal package builds:

```bash
swift build
```

To run the executable directly during development:

```bash
swift run PaperlessSync
```

For a bundled `.app` build with `Info.plist` and ad-hoc signing:

```bash
./scripts/build-app.sh
```

The app bundle will be created under `build/Paperless Sync.app`.

## Test

```bash
swift test
```

## Configuration

After launch, open the menu bar item and use **Settings** to configure:

- primary and optional secondary Paperless URL
- API token or username/password
- watch folders
- exclusions: built-in categories (archives, temporary files, images, …) plus typed custom rules, with a tester that previews what would be excluded
- deduplication and upload behavior
- pause behavior for network and power conditions
- upload routing rules and post-upload actions

## Operations

- Use **History → Preview Upload** to inspect routing, dedup decisions, and the selected server before uploading.
- Once an upload is confirmed, its History row links to the document: click the arrow to open it in the Paperless web UI, or right-click → **Preview Document** for a read-only preview.
- Use **Stats** to review pause reason, queue age, retry backlog, and secondary reachability.
- Use **Settings → Advanced → Export Diagnostics...** to generate a redacted support bundle.
- Use **Settings → Advanced** for database backup and restore.

## Install

```bash
./scripts/build-app.sh && ./scripts/install-app.sh
```

`install-app.sh` copies the bundle to `/Applications` owned by root (it prompts for
your password via `sudo`; set `DEST=` to install elsewhere). Re-run it after every build.

The app does not request Full Disk Access itself. Watch folders are added through the
folder picker; if a folder is unreadable (for example a protected location), grant
Full Disk Access to Paperless Sync in System Settings. If Paperless-ngx sits behind an SSO proxy, see `docs/paperless-behind-sso.md`
for the setup.

## Repository Notes

- Supplementary docs live under `docs/`; open
  polish items are tracked in the issue tracker
- `build/` and local logs are generated artifacts and are ignored by git

## High-Level Structure

- `Sources/PaperlessSync/PaperlessSyncApp.swift`: app entry point
- `Sources/PaperlessSync/Utilities/`: infrastructure and coordination code
- `Sources/PaperlessSync/Views/`: SwiftUI views
- `Tests/PaperlessSyncTests/`: unit, integration, and stress-style tests
- `docs/`: supplementary setup guides

## License

Paperless Sync is licensed under the GNU General Public License, version 3 only
(`GPL-3.0-only`); see [LICENSE](LICENSE). Copyright (C) Paperless Sync contributors.
Every Swift source file carries an `SPDX-License-Identifier: GPL-3.0-only` header.

## App icon

The app icon (`Sources/PaperlessSync/icon.png`, a 1024x1024 source image) is
AI-generated artwork supplied by the project owner. `scripts/generate-icon.sh`
regenerates `AppIcon.icns` from it with `sips` and `iconutil`.
