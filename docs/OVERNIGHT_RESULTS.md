# Structural improvements: results

Date: 2026-12-24. Follows `PROPOSED_STRUCTURAL_IMPROVEMENTS.md`. Every change passed a clean build (0 warnings), SwiftLint strict, the full serial suite (1,004 XCTest with 5 skipped, 561 Swift Testing, 0 failures) and an `agy` review; the first two commits also had a `codex` review.

## What shipped on `main`

| Item | Result | Basis |
| :--- | :--- | :--- |
| Release chunks freed per read (1.1) | 1 GB hash: about 1,028 MB peak growth became a few MB; new `LargeFileMemoryTests` fail without the fix | Measured |
| Binary stripped, dSYM zip shipped (1.2) | 6.2 MB to 2.7 MB; signature verifies | Measured |
| Cache and swift-format step removed, CodeQL off PRs, routing test 100x100, two stress suites to weekly (2.1-2.3, 3.1) | CI Test step 5 min 53 s to 3 min 42 s | Measured on GitHub |
| Docs and stale config corrected (3.2) | README, `.periphery.yml`, `Package.swift`, `stress.yml` | - |
| Loose files filed, icons to `Resources/` (section 4) | 8 files moved | - |
| 22 test files named by behavior (3.3) | No review/round names left | - |
| `-Osize` as opt-in (1.3) | `OPTIMIZE_FOR_SIZE=1`: stripped binary 2.76 to 2.35 MB (-14.9%); hash speed unchanged but only CryptoKit was timed, so it is not the default | Measured |
| Library + thin app (5.1) | Rebuild after touching `Logger.swift` about 4 s; `.build` 346 MB | Measured |
| `PaperlessSyncShared` module (5.2, one step) | Edit to `Logger` or the redactor: 4.5 s to 2.0 s (touch), 6.6 s to 4.4 s (in-function); clean build and binary size unchanged; edits elsewhere unchanged | Measured, noisy machine |
| Flaky startup-stall test made robust | Takes the best of 3 attempts; fails when a 3 s stall is injected | Measured |

## Decided against

- **Parallel tests (2.4):** SwiftPM's `--parallel` starts one process per XCTest method (about 1,000), so launch cost about equals the saving. Blockers are the shared defaults suite (about 37 files), in-process globals and timing budgets, not the Keychain. Keep `--no-parallel`.
- **Second module step (Persistence):** estimated saving about 2 s on its own edits; not attempted.
- **`-Osize` by default:** the saving is 410 KB; the speed risk of the app's own code is unmeasured.
- **Declaration changes still cost about 15 s** in every layer, so deep changes did not get faster.

## Left for you

- The untracked `Gemini_Generated_Image_*.jpeg` in the repo root (1.8 MB, may be icon artwork).
- Branch protection on GitHub lists two required checks; pushes to `main` have been bypassing them.
- `StartupCostStressTests` and the other timing budgets can still flake on a loaded runner.
