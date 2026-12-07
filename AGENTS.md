# Working in `fcheck`

Swift modeler and concurrency checker: class and state diagrams, TLA+ modules, `@fc:proof` citations, and the `reentrancy`, `lock-gap` and `stale-index` checks (`g-cqd/fcheck`).

## Engineering principles

- **Verify claims with executable checks.** Add a failing test before fixing a bug; confirm rule precision and false-positive regressions on real fixtures.
- **Strictness.** Swift 6 language mode, strict memory safety, warnings as errors, zero force-unwraps on untrusted source inputs.
- **Safety boundaries.** Never execute user code during static analysis; bound file sizes, recursion depth, and memory; keep CLI flags, exit codes, and SARIF/Xcode outputs aligned with `analyzerkit`'s contract.
- **Factual documentation.** Keep `README.md`, `docs/`, and `Package.swift` aligned with the current codebase—no roadmaps or working diaries.

## Commands

```sh
swift test
swift build -c release --product fcheck
Scripts/no-gcd.sh
```
