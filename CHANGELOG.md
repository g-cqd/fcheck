# Changelog

Release history for `fcheck`. Each release has a structured note in [`release-notes/`](release-notes/),
which is also the body of its GitHub release.

- [`v0.7.4`](release-notes/v0.7.4.md) (2026-12-04) — `fcheck proofs` runs `lake` bounded, with a scrubbed environment, against a pinned Lean; whole-job limits (exit 75); paths and the proofs configuration stay inside the project; the Linux archive ships no ICU.
- [`v0.7.3`](release-notes/v0.7.3.md) (2026-12-01) — Refreshes `THIRD_PARTY_LICENSES.md` and pins `AnalyzerKit` `v0.8.3`.
- [`v0.7.2`](release-notes/v0.7.2.md) (2026-12-01) — Opt-in Apalache Snowcat `--apalache-types`; `AnalyzerKit` `v0.8.2` (`87ebb49`).
- [`v0.7.1`](release-notes/v0.7.1.md) (2026-12-01) — Fix nested-`withLock` `lock-gap` false positive on distinct mutexes; repin `AnalyzerKit` v0.8.1 + `AemiJSON` 6a621cb.
- [`v0.7.0`](release-notes/v0.7.0.md) (2026-12-01) — `CheckThenAct` early-return/sibling-claim/helper-predicate/generation-token fixes, warm `CorpusResultCache` (31.6x faster warm runs), full `AemiJSON`, `AnalyzerKit` v0.8.0.
- [`v0.6.0`](release-notes/v0.6.0.md) (2026-11-30) — `reentrancy` and `lock-gap` are reported from their cause, reduced to the platform's primitives (analyzerkit ADR-0034), instead of from method and member names.
- [`v0.5.1`](release-notes/v0.5.1.md) (2026-11-29) — No more runaway memory on test code, and far fewer `lock-gap` false positives on large projects.
- [`v0.5.0`](release-notes/v0.5.0.md) (2026-11-29) — fcheck becomes the modeler: class and state diagrams, a TLA+ module for TLC, and checks for the races an `await` or a lock makes possible, from what was the modeler tool (0.4.9). It adds `fcheck proofs`, which checks that Swift code and the Lean or TLA+ statements it relies on cite each other. fcheck's obligation checks moved to arcleak 0.18 as `arcleak obligations`.
- [`v0.4.10`](release-notes/v0.4.10.md) (2026-11-25) — Adds `PRIVACY.md`, `THIRD_PARTY_LICENSES.md`, GPG key verification instructions in `SECURITY.md`, exact dependency version pins in `Package.swift`, and GitHub SLSA Build Provenance attestations (`gh attestation verify`) on all release archives.
- [`v0.4.9`](release-notes/v0.4.9.md) (2026-11-25) — fcheck is rebuilt on `analyzerkit` 0.5.6 and the repinned Aemi packages. Its behaviour, findings and report format are unchanged; its tests and goldens pass as before.
- [`v0.4.8`](release-notes/v0.4.8.md) (2026-11-17) — fcheck is rebuilt on analyzerkit 0.5.2 and the repinned Aemi packages. Its behaviour, findings and report format are unchanged; its tests and goldens pass as before.
- [`v0.4.7`](release-notes/v0.4.7.md) (2026-11-17) — fcheck is rebuilt on analyzerkit 0.5.1. Its behaviour, findings and report format are unchanged; its tests and goldens pass as before.
- [`v0.4.6`](release-notes/v0.4.6.md) (2026-11-17) — 0.4.5 was tagged but never published: its Linux build failed in aemi's codec kernels (fixed in aemi `921fd8d`). fcheck builds on the family's current revisions: aemi `921fd8d`, AemiJSON `172164f`, AemiRegex `f59fff4`, AemiProtobuf `418182e`, analyzerkit `fb3f5d6`. They bring aemi's SIMD kernels for Base64, hex, percent-coding and byte search (aemi ADR 0025, 0026), whose answers are the same as the code they replace. fcheck's own code is unchanged; its tests and goldens pass as before.
- [`v0.4.5`](release-notes/v0.4.5.md) (2026-11-17) — fcheck builds on the family's current revisions: aemi `984c81a`, AemiJSON `ee95991`, AemiRegex `292f661`, AemiProtobuf `a4547bd`, analyzerkit `a1deea7`. They bring aemi's SIMD kernels for Base64, hex, percent-coding and byte search (aemi ADR 0025, 0026), whose answers are the same as the code they replace. fcheck's own code is unchanged; its tests and goldens pass as before.
- [`v0.4.4`](release-notes/v0.4.4.md) (2026-11-17) — fcheck builds on the family's current revisions: aemi `8087a01`, AemiJSON `60b3a5c`, AemiRegex `2cccb99`, AemiProtobuf `7b96250`, analyzerkit `b15fdbe`. The analyzer is unchanged: its findings are identical to 0.4.3.
- [`v0.4.3`](release-notes/v0.4.3.md) (2026-11-17) — fcheck builds on the family's current revisions: aemi `a4e7edc`, AemiRegex `b4a058f`, AemiJSON `f03e42f`, AemiProtobuf `9af5a96`, analyzerkit `df47839`. The tools keep pinning the same ones, so their packages still resolve together (analyzerkit ADR-0025). The analyzer is unchanged: its findings are identical to 0.4.2.
- [`v0.4.2`](release-notes/v0.4.2.md) (2026-11-17) — none
- [`v0.4.1`](release-notes/v0.4.1.md) (2026-11-17) — fcheck builds on the family's current revisions: analyzerkit `d76118d`, AemiJSON `cbac433`, AemiProtobuf `7393728`, aemi
- [`v0.4.0`](release-notes/v0.4.0.md) (2026-11-17) — `leak-on-exit` follows calls paired on a receiver or an argument, `cut-then-decode` reads the decodes that return nil,
- [`v0.3.0`](release-notes/v0.3.0.md) (2026-11-17) — Wave 2 of the analyzer release train (analyzerkit tag `analyzerkit-wave-2`). fcheck builds on the same analyzerkit
- [`v0.2.0`](release-notes/v0.2.0.md) (2026-11-17) — - Added: `--exclude-path`, `--include-regions`, `--exclude-regions`, `--report-new-since` (it requires
