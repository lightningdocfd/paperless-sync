# Proposed structural improvements

Date: 2026-12-23. Commit examined: `a3c2648`. Status: items 1–8 in the priorities table were implemented afterwards (item 9's untracked Gemini image was left for the owner to decide) (swift-format removed under option A, routing comparison cut to 100 × 100, `.dSYM` zip added to releases); the loose-file and icon moves in section 4 were also done; the text below is the original proposal.

The repository contains no Rust. "Build hygiene" is read as the SwiftPM build, CI and lint tooling.

## Bottom line

The repo is in good shape: `Package.swift` is minimal, there are no dependencies, Git history is only
2.1 MB, and a clean debug build with tests takes about 36 s. Restructuring modules would gain little.
The worthwhile work is four small things:

1. **Fix a memory problem in hashing and upload preparation.** Both read in chunks, but the chunks are
   not released until the whole file is done, so a 1 GB document can use up to about 1 GB of RAM.
2. **Make the swift-format check mean something.** It reports 4,933 warnings on every CI run and passes.
3. **Cut CI waiting time** by dropping a build cache that saves nothing, running CodeQL less often,
   and trimming a few slow tests.
4. **Strip the release binary**, which takes it from 6.2 MB to 2.8 MB.

## How this was measured

- **Measured** means a command was run or a CI log was read. **Estimated** means calculated from those.
- Builds ran in a scratch copy with Swift 6.4.4 on a 10-core, 16 GB Apple silicon Mac. The repo's own
  `.build` was not touched.
- Local timings are noisy because other heavy jobs were running. Ranges are given, and small
  differences should not be trusted. A planned third round and repeat clean builds were stopped
  because of that load.
- CI figures come from GitHub Actions runs between 12 and 21 December 2026. Step timings are from run
  `50385757580` unless stated.
- The test suite was **not** run locally, because it uses the real Keychain and menu bar. Its runtime
  comes from CI, and its memory use was not measured.

### Baseline

| Item | Value (measured) |
| :--- | :--- |
| Source / tests | 143 files, 23,773 lines / 227 files, 40,118 lines |
| Tracked files | 396; Git pack 2.1 MB |
| `.build` in the repo / fresh debug build with tests | 749 MB / 385 MB |
| `build/` (app bundle) | 6.6 MB |
| Clean debug build with tests | 36 s |
| Build with nothing changed | 2–3 s |
| Rebuild with tests after a comment in one view | 5–6 s quiet, 10–21 s under load |
| Rebuild with tests after editing `Logger.swift` | 23–31 s quiet, 30–51 s under load |
| Same edit, app only | 9 s quiet, 11–14 s under load |
| Rebuild after editing one test file | 8–11 s quiet, 10–12 s under load |
| Clean release build | 59 s |
| CI `macos` job | 425–502 s, of which tests take 353–388 s |
| CodeQL workflow | median 16 min, range 11–48 (24 successful runs) |
| Installed app after 7 days running | 121 MB in `top`, 18 MB resident |

---

## 1. Memory and disk

### 1.1 Release file chunks as they are read — **DO FIRST**

**What changes.** Wrap each loop iteration in `autoreleasepool { }` in two places:

- `ChecksumUtility.computeSHA256` (1 MB chunks)
- `fillMultipartBody` in `PaperlessTransport+Upload.swift` (256 KB chunks)

**Why.** `FileHandle.read(upToCount:)` returns autoreleased buffers. In a detached task nothing frees
them until the task finishes, so memory grows with file size. The comments in both files promise the
opposite. `FileScanner` has a pool around each *file*, which does not help within one large file.

**Expected improvement: peak RAM (measured in a standalone test program).**

| Operation | 100 MB file | 1 GB file | 1 GB file with the pool |
| :--- | :--- | :--- | :--- |
| Hashing, the repo's `ChecksumUtility.swift` unmodified | 105 MB | 759 MB | not run |
| Hashing, equivalent loop | not run | 913–1,028 MB | 6 MB |
| Copying to the upload body, equivalent loop | 105 MB | 504 MB | 5 MB |

Hashing 1 GB also got about 17% faster (0.67–0.68 s to 0.56 s). With the default three concurrent
uploads, peaks can add up, so three 1 GB files could approach 3 GB (estimated). Typical scans of a few
megabytes see little difference. This was not measured inside the running app.

**Risk/effort.** Low; under an hour. Add a test that hashes a large sparse file and checks peak memory,
and confirm it fails without the pool.

**Opinion.** The best change here: a few lines that fix a real defect.

### 1.2 Strip the release binary — **DO**

**What changes.** In `scripts/build-app.sh`, run `strip -x` on the copied executable before signing.
Keep the `.dSYM` with each release so crash reports can still be read.

**Expected improvement: app size (measured).** The binary goes from 6.2 MB to 2.8 MB (−56%). A stripped
copy signed with the hardened runtime and passed `codesign -v`; it was not launched.

**Risk/effort.** Low; 30 minutes, including launching the signed app once.

**Opinion.** Worth doing. It shrinks the download, but does not noticeably change RAM use.

### 1.3 Build with `-Osize` — **SKIP**

It saves a further 0.4 MB after stripping (2.76 to 2.35 MB, measured). That is not worth giving up
speed optimizations. The build-time difference (59 s to 49 s) came from single, noisy runs.

### 1.4 Clear old build output occasionally — **DO**

**What changes.** Run `swift package clean`, or delete `.build`, after toolchain or macOS updates. No
repo change is needed.

**Expected improvement: disk.** `.build` is 749 MB, against 385 MB for a fresh debug build with tests
(both measured), so about 230–360 MB comes back depending on whether you also keep a release build
(estimated). Most of the excess is precompiled SDK modules: 276 MB, against 71 MB in a fresh build.

**Risk/effort.** None, beyond one 36 s rebuild.

**Opinion.** Worth doing now, since the disk is 94% full. It does not need automating.

### 1.5 Stop writing a temporary copy of each upload — **SKIP**

Each upload writes a full temporary copy, so three concurrent 1 GB uploads need about 3 GB of free disk
(estimated). Streaming would remove that, but the file makes progress reporting and retries simple and
keeps memory low. The copy is deleted after each upload.

### 1.6 Other runtime memory — **SKIP**

No other hot spot was found in the code. The event buffer is capped at 4,096 entries, scans are
recorded in batches of 100, history queries have limits, and network sessions are ephemeral. Log files
are read whole, but rotate at 5 MB.

---

## 2. CI

The repository is public, so standard GitHub runners should be free. The gain is waiting time and
runner use, not money.

### 2.1 Remove the `.build` cache — **DO**

**What changes.** Delete the "Cache SwiftPM" step from `ci.yml`.

**Why.** The cache restores successfully, and then all 370 Swift files compile anyway (measured from the
log). The likely cause is that a fresh checkout gives every file a new modification time. There are no
package dependencies to cache either.

**Expected improvement.** About 9–14 s per run from restore and save steps (measured), and 2.5 GB of
cache storage across 21 entries (measured).

**Risk/effort.** Very low; 5 minutes. Compare the build step before and after: it currently takes
39–75 s, and a small hidden benefit, such as reused SDK modules, cannot be ruled out.

**Opinion.** Worth doing. It is simpler and slightly faster.

### 2.2 Run CodeQL less often — **DO**

**What changes.** Remove the `pull_request` trigger from `codeql.yml`. Keep pushes to `main`, the weekly
run and the manual trigger. Also skip docs-only changes, as `ci.yml` already does.

**Why.** CodeQL is the slowest check. In the sampled run its build step took 850 s, against 39 s for the
normal CI build.

**Expected improvement.** Time until all pull request checks finish falls from a median of about 16
minutes to about 8 (estimated), and one macOS job per PR push goes away.

**Risk/effort.** Low; 10 minutes. Findings would appear after merge rather than before. If CodeQL is a
required check, update branch protection at the same time.

**Opinion.** A good trade for a small project. Keep the PR trigger if you accept much outside code.

### 2.3 Trim the slowest tests — **DO**

XCTest tests take 311 s and Swift Testing tests 40 s (measured). Three suites account for 145 s:

| Suite | CI time (measured) |
| :--- | :--- |
| `LifecycleChurnStressTests` | 61 s |
| `MetadataRoutingVerificationTests` | 50 s, nearly all in one test |
| `DatabaseScaleAbuseStressTests` | 33 s |

**What changes.**

1. **Shrink the routing comparison.** One test compares the current routing code with a frozen old copy
   (`LegacySyncRoutingOracle.swift`) over 300 × 300 = 90,000 cases. Using 100 × 100 should save about
   44 s (estimated). Once that refactor is considered settled, delete the comparison and the old copy.
2. **Move two stress suites out of the per-push run.** `stress.yml` says its suites are "too slow for
   every push", but `ci.yml` runs all of them on every push anyway. Skip `LifecycleChurnStressTests` and
   `DatabaseScaleAbuseStressTests` in `ci.yml`, add the second to `stress.yml`, and give that workflow a
   weekly schedule. `release.yml` would still run everything.

**Expected improvement.** About 44 s from step 1 and 95 s from step 2 (estimated). Together that is
roughly 140 s, or 37–40% of the test step.

**Risk/effort.** Low for step 1. Medium for step 2: a concurrency bug could reach `main` and be caught
up to a week later. About an hour in total.

**Opinion.** Do step 1 without hesitation. Step 2 is worthwhile only with the weekly schedule, because
these suites guard the rule that originals are never removed before the server confirms them.

### 2.4 Run tests in parallel — **NO-GO (assessed 2026-12-23)**

A follow-up assessment found SwiftPM's `--parallel` starts one process per XCTest method (about 1,000
launches, most tests under 0.1 s), which would cost roughly what it saves on a 3-core runner. The Keychain
is not a cross-process blocker (each process gets a throwaway one); the fixed defaults suite shared by
about 37 files, in-process globals and timing budgets are. Keep `--no-parallel`.

### 2.5 Drop the newest-toolchain job — **SKIP**

It takes 83–161 s (measured), runs alongside a longer job, and so adds no waiting time. It tests a
different compiler (6.3.3, against 6.1.2 in the main job) and is useful early warning.

---

## 3. Lint and code hygiene

### 3.1 Make swift-format enforce something — **DO**

**What changes.** Pick one:

- **A (recommended):** remove the swift-format step and `scripts/pre-commit`, and rely on SwiftLint.
- **B:** settle the configuration, reformat everything in one commit, then add `--strict` to CI and the
  hook. List that commit in `.git-blame-ignore-revs`.

**Why.** Without `--strict`, swift-format exits successfully whatever it finds. It currently reports
4,933 warnings in CI and passes; with `--strict` it fails (measured locally). It also disagrees with
SwiftLint: lines may be 120 characters in one and 140 in the other, and SwiftLint deliberately ignores
trailing whitespace. SwiftLint itself is clean, with 0 violations in 370 files.

| swift-format rule | Warnings (measured) |
| :--- | :--- |
| Indentation | 2,939 |
| LineLength | 658 |
| AddLines | 356 |
| DoNotUseSemicolons | 346 |
| TrailingWhitespace | 268 |
| All others | 366 |

The pre-commit script has the same flaw. It is also not installed in this checkout, and its instructions
(copy into `.git/hooks`) have no effect where Git's `core.hooksPath` is set, as it is on this Mac.

**Expected improvement.** 4,933 fewer log lines per CI run. Option A saves 4–7 s per run (measured);
option B gives consistent formatting.

**Risk/effort.** A: very low, 15 minutes. B: a very large diff that will conflict with open branches,
about half a day.

**Opinion.** Do one of them; the current state only looks like a check. A fits a small project. Choose B
if you want automatic formatting, and do it while no branches are open, as now.

### 3.2 Correct outdated instructions — **DO**

**What changes.**

- `README.md` says `swift test` runs the suite serially. Use `swift test --no-parallel`, as CI and
  `CLAUDE.md` do; Swift Testing runs in parallel by default.
- `.periphery.yml` describes a `.periphery-baseline.json` that does not exist and CI does not use.
- `stress.yml` says its suites do not run on every push (see 2.3).
- `Package.swift` has a comment about a removed compiler flag; keep only the part on current behavior.

**Expected improvement.** No speed gain. Contributors avoid confusing test failures caused by suites
sharing the Keychain.

**Risk/effort.** None; 15 minutes. **Opinion.** Worth doing alongside any other change.

### 3.3 Rename tests by behavior — **MAYBE**

About 23 test files are named after the review that produced them, such as `ReviewR3NetTests` and
`Round10VerificationTests` (now renamed). Naming them for what they cover makes gaps and duplicates easier to see.
There is no build-time gain. Rename files as you touch them rather than in one pass.

---

## 4. Unnecessary files

There is little to remove, and no build output is committed.

| Item | Size (measured) | Recommendation | Verdict |
| :--- | :--- | :--- | :--- |
| `Gemini_Generated_Image_*.jpeg` (untracked, 2720 px wide) | 1.8 MB | Nothing refers to it. It may be the original icon artwork, so check, then move it out of the repo or delete it | **Do** |
| `.DS_Store` files (16, all ignored) | A few KB each | Harmless; delete if you like | **Skip** |
| Old `.gitignore` entries: `build_log.txt`, `build_log_2.txt`, `test_output.txt`, `Sources/combined.txt`, `Backup_Phase1_Native/` | – | Remove; they refer to old scratch files | **Do** |
| `icon.png` and `AppIcon.icns` in `Sources/` | 357 KB, 737 KB | Both are needed. Moving them to `Resources/` would remove the `exclude` list, but touches two scripts, the README and `Package.swift` | **Maybe** |
| `docs/images/icon.png` | 46 KB | Keep: it is a 256 px version used by the README, not a duplicate | **Skip** |
| `docs/images/history.png` | 157 KB | Keep: used by the README | **Skip** |
| `scripts/` (4 files) | 12 KB | Keep the three app and icon scripts; `pre-commit` depends on 3.1 | – |
| `docs/paperless-behind-sso.md` | 5.5 KB | Keep: linked from the README | **Skip** |

**Expected improvement.** About 1.8 MB of local disk and a clean `git status`. **Risk/effort.** Minimal,
as long as the image is checked first.

**Loose source files — MAYBE.** Eight files sit directly in `Utilities/` although matching folders exist.
For example, `QueueRepository*.swift` and `StatsRepository*.swift` belong in `Persistence/`. Moving them
helps navigation only. It takes about 20 minutes, including updating `CLAUDE.md`.

---

## 5. Build structure

### 5.1 Split into a library and a small app target — **SKIP FOR NOW**

**What changes.** All current code becomes a library, with a two-line executable that starts it. A
working trial in a scratch copy needed one new public entry point and no test changes.

| Parameter | Now | Split (measured) |
| :--- | :--- | :--- |
| Clean build with tests | 36 s | 37–40 s |
| Rebuild after a private edit to `Logger.swift` | 23–76 s | 24–42 s |
| Rebuild after an internal edit to `Logger.swift` | 26–51 s | 26–44 s |
| Fresh `.build` | 385 MB | 343 MB (−11%) |
| Release binary | 6.2 MB | 6.2 MB |

The rebuild ranges overlap and include runs under heavy load, so they show no clear speed gain.

**Risk/effort.** Low to medium; two to three hours with the scripts, CI, Periphery and docs.

**Opinion.** Saving 42 MB of build output does not justify it. Reconsider if you add a second executable,
such as a command-line tool.

### 5.2 Split into several modules — **PARTLY DONE (one leaf module)**

`PaperlessSyncShared` (logging, redaction, shared errors, settings store) was extracted. Median of three
interleaved builds with tests, before and after:

| Case | Before | After |
| :--- | :--- | :--- |
| Clean debug build | 26.1 s | 26.0 s |
| Edit inside a function in `Logger.swift` | 6.6 s | 4.4 s |
| Edit inside a function in `DiagnosticsRedactor.swift` | 6.5 s | 4.3 s |
| Edit inside a function in `SyncEngine+Upload.swift` | 6.7 s | 6.8 s |
| Add a declaration to `Logger.swift` | 16.2 s | 14.4 s |

Adding a declaration still costs about 15 s in any layer. The remaining layers reference each other in
both directions, so splitting further needs those cycles removed first. The original estimate follows.

Separate modules for networking, persistence and sync could shorten rebuilds after deep changes, perhaps
from about 30 s to 15 s (estimated). It would mean adding access modifiers across 23,773 lines and
untangling shared types such as `Logger` and settings. That is several days of work and could reduce
optimization across modules. Most edits already rebuild in under 10 s on a quiet machine.

### 5.3 Change compiler flags or merge the split files — **SKIP**

`Package.swift` sets only the Swift 6 language mode, and SwiftPM's defaults are already appropriate:
incremental for debug, whole-module for release. The many `Type+Topic.swift` files showed no sign of
slowing the build, and they suit incremental compilation.

**Free tip:** use plain `swift build` while editing app code. After a `Logger.swift` change it took 9 s,
against 23–31 s with `--build-tests`.

---

## Priorities

| # | Proposal | Main gain | Basis | Effort | Risk | Verdict |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 1 | 1.1 Release file chunks | Up to about 1 GB to 6 MB peak RAM on a 1 GB file | Measured, standalone | < 1 h | Low | **Do first** |
| 2 | 3.1 Fix swift-format | Removes 4,933 ignored warnings | Measured | 15 min (A) | Very low | **Do** |
| 3 | 2.2 CodeQL off pull requests | PR checks about 16 to 8 min | Estimated | 10 min | Low | **Do** |
| 4 | 2.3 Trim slow tests | About 140 s per CI run | Estimated | 1 h | Low–medium | **Do** |
| 5 | 2.1 Remove build cache | 9–14 s per run, 2.5 GB cache storage | Measured | 5 min | Very low | **Do** |
| 6 | 1.2 Strip binary | 6.2 to 2.8 MB | Measured | 30 min | Low | **Do** |
| 7 | 1.4 Clear `.build` | 230–360 MB disk | Estimated | 1 min | None | **Do** |
| 8 | 3.2 Correct instructions | Fewer confusing failures | – | 15 min | None | **Do** |
| 9 | 4 Remove clutter | 1.8 MB, clean `git status` | Measured | 10 min | Very low | **Do** |
| 10 | 3.3, 4 Rename and move files | Navigation | – | Gradual | Low | **Maybe** |
| 11 | 2.4 Parallel tests | About half the test time | Estimated | 1–3 days | Medium–high | **Maybe, later** |
| 12 | 5.1 Library/app split | 42 MB of build output | Measured | 2–3 h | Low–medium | **Skip for now** |
| 13 | 5.2 Several modules | About 2 s on edits in the shared layer | Measured | Days for the rest | Medium–high | **One module done; skip the rest** |
| 14 | 1.3 `-Osize` | 0.4 MB | Measured | 5 min | Low | **Skip** |

## Overall recommendation

Yes, the improved build is worth trying, as a set of small changes rather than a restructure. Items 1–9
come to about half a day. I would make three commits or pull requests:

1. **The memory fix (1.1)** on its own, with its test, because it changes app behavior.
2. **CI and lint (2.1, 2.2, 2.3, 3.1, 3.2)**, comparing CI times before and after.
3. **Packaging and cleanup (1.2 and section 4)**, launching the stripped app before release.

Leave the rest of the module structure alone. The build is already quick, and the trial split showed no clear gain.
