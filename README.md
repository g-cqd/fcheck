# fcheck

Models Swift code and checks it. fcheck reads source with [swift-syntax](https://github.com/swiftlang/swift-syntax) and
extracts the types, their members, and what each method body does to them. From that it writes class and state
diagrams, a TLA+ module that [TLC](https://github.com/tlaplus/tlaplus) can explore, and checks for races an `await` or a
lock makes possible.

```swift
actor Session {
    var state = State.idle

    func start() async {
        guard state == .idle else { return }
        await connect()       // another caller can run here
        state = .running      // reentrancy: `state` was checked before the await and is written without a new check
    }
}
```

| Command | Output |
| --- | --- |
| `fcheck classes` | A Mermaid class diagram. |
| `fcheck states` | A Mermaid state diagram for each enum-valued member the code assigns. |
| `fcheck tla --type T` | A TLA+ module and TLC configuration for one type. |
| `fcheck check` | Findings: `reentrancy`, `lock-gap`, `stale-index`. |
| `fcheck facts` | Everything above as JSON. |
| `fcheck proofs` | Checks `@Proof` macro attributes and `@fc:proof` citations against Lean, Rocq (Coq), TLA+, and SMT-LIB2, with optional Z3 solving and JSON receipts. |
| `fcheck verify` | Verifies Swift `@Spec` contracts with bit-precise SMT (Z3) and lowers contracts to SMT-LIB2, Lean 4, Rocq, or Swift Testing property harnesses. |

The TLA+ model over-approximates: TLC can show a trace the code can follow, and cannot prove the code correct.

fcheck 0.5 is modeler under a new name. The checks fcheck had before (`leak-on-exit` and two others) are now
[`arcleak obligations`](https://github.com/g-cqd/arcleak/blob/main/docs/obligations.md); see
[moving](docs/README.md#moving-from-modeler-or-from-fcheck-before-05).

## Install

Download an archive from the [releases](https://github.com/g-cqd/fcheck/releases), or build with Swift 6.4 on macOS 15
or later, or Linux:

```sh
swift build -c release
cp .build/release/fcheck /usr/local/bin/
```

## Use

```sh
fcheck check Sources
fcheck states Sources --type Session
fcheck tla Sources --type Session --output Model && tlc -config Model/SessionModel.cfg Model/SessionModel.tla
```

## Learn more

[User guide](docs/README.md): [recipes](docs/recipes.md), [options](docs/options.md), commands, the TLA+ model,
configuration, proof citations.

fcheck is one of a family of analyzers with the same options and reports: [arcleak](https://github.com/g-cqd/arcleak),
[deadwood](https://github.com/g-cqd/deadwood) and [dolly](https://github.com/g-cqd/dolly).

## Soundness & TCB Scope

- `fcheck verify` checks Swift `@Spec` / `@Invariant` contracts over bit-precise `QF_BV` / `QF_ABV` SMT-LIB 2 (via in-process `AemiFormal` or external Z3/CVC5), enforcing lexical scopes, callee preconditions even under `.mayTrap`, mutating/inout havoc, `@Invariant` encapsulation, `assert` obligations, loop target havoc, termination `decreases:` on total functions, and scope-aware symbol resolution without silently skipping unreadable/oversized files.
- For files that exceed `swift-syntax`'s safe nesting/chain limits (or when `--engine deep` is selected), `fcheck verify` uses an iterative, non-recursive linear-time `DeepEngine` (`DeepLexer` → shunting-yard `DeepExprParser` over a flat arena → depth-1 `define-fun` SMT lowering) that verifies single-expression integer/Bool `@Spec` functions at arbitrary parenthesis/expression depth in O(N) time and fails closed on constructs outside that subset or when corpus-wide shadowing is present.
- `fcheck proofs --verify-smt` requires an `unsat` safety obligation and a `sat` non-vacuity witness; `--strict` fails non-zero whenever a receipt is `.tainted` (e.g. syntax-only Rocq or unexecuted TLA+).
- `fcheck tla --symbolic` exits non-zero unless the invariant is proved (not merely bounded-safe or inconclusive).

## Contributing & Security

- [Contributing](CONTRIBUTING.md)
- [Security](SECURITY.md)
- [License](LICENSE) (MIT)

## Privacy & Verification

- **Privacy:** `fcheck` runs 100% offline with zero network calls, zero telemetry, and zero personal data collection. See [`PRIVACY.md`](PRIVACY.md).
- **Security & Signatures:** Commits and release tags are GPG-signed (`1BF1 901A 8C67 2E9B C12E 1B31 9FE7 C7E8 522E E497`), and published release archives carry SHA-256 checksums and GitHub SLSA build provenance attestations (`gh attestation verify`). See [`SECURITY.md`](SECURITY.md).
