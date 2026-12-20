# Proof citations and formal verification

`fcheck proofs` checks that Swift code and the formal statements it relies on name each other, and that what they name
still holds. `fcheck verify` discharges `@Spec` contracts directly with bit-precise SMT (Z3) and lowers contracts to
SMT-LIB2, Lean 4, Rocq (Coq), and Swift Testing harnesses.

## Idiomatic Swift annotations (`FCheckContracts`)

Import `FCheckContracts` to attach compiler-checked, zero-runtime-cost macros instead of raw comments:

```swift
import FCheckContracts

@Proof(.realizes, .lean("Litmus.Narrowing.runFails"))
@Spec(requires: ["a >= 0", "b > 0"], ensures: ["result >= 0", "result <= a"])
func safeDivide(_ a: Int64, by b: Int64) -> Int64 {
    #proofAssert(b != 0)
    return a / b
}
```

- `@Proof(.realizes | .establishes | .relies | .checked, .lean(_) | .rocq(_) | .tla(_) | .smt2(_), note:)` is an
  inert `@attached(peer)` macro (zero runtime/ABI cost) scanned by `fcheck proofs` alongside legacy `// @fc:proof`.
- `@Spec(requires:ensures:decreases:effects:)` validates expression syntax at compile time and synthesizes a dead
  type-check peer against the exact function signature so `swiftc` catches renamed parameters and type mismatches.
- `#loopInvariant(...)`, `#proofAssert(...)`, and `#snapshot(...)` are type-checked inline by `swiftc` and erase to
  `()` / identity at runtime.
- `ProofWitness<Claim>` (`~Copyable`) provides zero-cost linear typestate tokens, and `Refined<Value, Predicate>` /
  `@CheckedRefined` handle runtime boundary validation.

```sh
fcheck proofs Sources Tests --strict                      # verify citations, axioms, and bidirectional drift lock
fcheck proofs Sources --verify-smt --receipt receipt.json # also execute Z3 and emit a TCB verification receipt
fcheck proofs Sources --verify-tla --verify-lean-export Proofs/export.txt # run AemiFormal TLC & Lean kernel replay
fcheck proofs Sources --write-lock                        # record statement and Swift AST fingerprints
fcheck verify Sources                                     # prove @Spec trap-freedom, loops, and postconditions with Z3
fcheck verify Sources --emit-lean-project Proofs/lean --module-name Spec --check-generated
fcheck verify Sources --emit-lean Spec.lean --emit-rocq Spec.v --emit-checks Tests/Checks.swift
```

## Directives (comment form)

`// @fc:proof <role> <prover>:<name> [-- note]` (or `@fcheck:proof`) remains fully supported in comments directly
before a declaration. A directive inside a body, or before nothing, is reported (`proof-unattached`).

| Role | The code… |
| --- | --- |
| `realizes` | is the algorithm the statement defines or is about (a Lean/Rocq `def`, a TLA+ action). |
| `establishes` | makes a hypothesis of the statement true (a check, a control run, a fallback). |
| `relies` | is correct because the statement holds (it narrows, skips or trusts on it). |
| `checked` | tests the implementation against the statement (a differential test, a model test). |

Names are the prover's: `lean:Litmus.Covering.close_exact`, `rocq:Module.theorem`, `tla:Module!Name`, or
`smt2:spec_stem` / `smt2:spec_stem!define_name`.

## Configuration

Under `proofs` in `.fcheck.json`:

```json
{
  "proofs": {
    "lean": { "project": "proofs", "imports": ["Litmus"] },
    "rocq": { "paths": ["proofs/rocq"] },
    "tla": { "paths": ["docs/formal"] },
    "smt2": { "paths": ["docs/formal"], "solver": "z3", "verify": true },
    "require": ["lean:Litmus.Covering.close_exact", "lean:Litmus.Narrowing.no_lost_kill"],
    "axioms": ["propext", "Classical.choice", "Quot.sound"]
  }
}
```

| Key | What it does |
| --- | --- |
| `lean.project` | The Lake project's directory, relative to the configuration file. |
| `lean.imports` | The modules to import; every cited name must be reachable from them. |
| `lean.lake` | The `lake` executable, if not the one on the `PATH`. |
| `lean.timeoutSeconds` | How long each `lake` run may take before its process group is stopped (exit 70). 1800 by default. |
| `lean.environment` | Variables passed to `lake` beyond `PATH`, `HOME`, the locale, `TMPDIR`, `TERM` and `ELAN_HOME`. |
| `rocq.paths` | Directories (their `.v` files) or `.v` files; indexes statements and flags `Admitted.` and `Axiom`. |
| `tla.paths` | Directories (their `.tla` and `.cfg` files) or `.tla` files. |
| `tla.checker` | Pure-Swift TLA+ checker command on `PATH` (default `aemiformal`); never a path. |
| `tla.verify` | When `true` (or with `--verify-tla`), runs `aemiformal tlc` on `.tla` + `.cfg` pairs and requires `.buggy.cfg` controls to fail. |
| `tla.workers` | Worker count passed to `aemiformal tlc --workers` (default `2`). |
| `tla.noDeadlock` | Pass `--no-deadlock` for terminating models (matching TLC `-deadlock`). |
| `tla.timeoutSeconds` | Per-model checker deadline in seconds (default `60`). |
| `smt2.paths` | Directories (their `.smt2` files) or `.smt2` files. |
| `smt2.solver` | Solver command on `PATH` (default `z3`); never a path. |
| `smt2.verify` | When `true` (or with `--verify-smt`), runs the SMT solver and checks `; expect:` / non-vacuity verdicts. |
| `smt2.timeoutSeconds` | Per-file SMT solver deadline in seconds (default 60). |
| `require` | Statements some code must cite: the headline theorems. |
| `axioms` | The axioms a cited Lean or Rocq statement may rest on. `sorryAx` and `Admitted` are never allowed. |

`.fcheck.json` belongs to the project, so to whoever edits it: `lean.project`, `rocq.paths`, `tla.paths`, and
`smt2.paths` must stay inside the project once links are resolved, and command names (`lean.lake`, `smt2.solver`) are
looked up on the scrubbed `PATH`, never paths; either violation exits 78.

An unknown key fails the run with exit 78. So does a Lean project whose `lean-toolchain` names no exact release
(`leanprover/lean4:v4.21.0`, or a release candidate). Each `lake` run keeps at most 64 MiB of each output stream.

## What is checked

| Rule | Severity | When |
| --- | --- | --- |
| `proof-missing` | error | A cited name is not declared by its prover. |
| `proof-admitted` | error | A cited Lean or Rocq statement rests on an axiom outside `axioms` (`sorryAx` and `Admitted` included). |
| `proof-uncited` | error | A `require`d statement is cited by no code. |
| `proof-unknown-prover` | error | A citation names a prover `proofs` does not set up. |
| `proof-solver-failed` | error | The SMT solver failed, returned a counterexample, or violated `; expect:` / non-vacuity. |
| `proof-changed` | warning | A cited statement changed since `.fcheck-proofs.json` was written. |
| `proof-code-changed` | warning | A cited Swift declaration's AST changed since `.fcheck-proofs.json` was written. |
| `proof-unattached` | warning | A `@fc:proof` or `@Proof` citation is malformed or not directly before a declaration. |

Exit status: 1 when an error is reported (or a warning, with `--strict`), 0 otherwise; 64 for a bad argument, 78 for a
bad configuration, 70 when a prover could not run, 74 when the lock or receipt cannot be written.

## `fcheck verify`

Verifies Swift `@Spec` and `/// @fc:spec` contracts over `Bool`, `Void`, fixed-width signed/unsigned integers
(`Int`, `Int8`–`Int64`, `UInt`, `UInt8`–`UInt64`), flat value `struct`s (with `@Invariant` / `@fc:invariant`), and
contiguous buffers (`Span<T>`, `MutableSpan<T>`, `[T]`, `InlineArray<N, T>`), lowering directly to SMT-LIB2 `QF_BV` /
`QF_ABV` with exact Swift semantics:

- **Non-vacuity:** checks that `requires` and assumed type invariants are satisfiable (`sat`), preventing vacuous proofs.
- **Trap & bounds freedom (SPARK Silver):** checked `+`, `-`, `*`, unary `-`, `/`, `%`, `<<`, `>>`, `precondition`,
  `assert`, and slice subscripts (`buf[i]`, `buf[i] = v`) emit explicit overflow, division-by-zero, `T.min / -1`,
  shift-range, and `0 <= i && i < count` bounds obligations unless `effects: .mayTrap` is set. Wrapping `&+`, `&-`,
  `&*`, `&<<`, `&>>` perform modular bit-vector arithmetic without trapping.
- **Modular calls, structs, loops & postconditions:** inlines `@Pure` helpers, checks callee `requires` and assumes
  callee `ensures` on `@Spec` calls, proves `@Invariant` establishment in `init` and preservation in `mutating func`,
  verifies `ensures` (including `old(x)` and `implies(p, q)`), `#proofAssert(...)`, and inductive `while` loops via
  `#loopInvariant(inv, decreases: rank)`, failing closed on unsupported constructs or excessive depth/paths.

### `fcheck verify` options

| Option | What it does |
| --- | --- |
| `--solver <name>` | SMT solver (`aemiformal` in-process default, or external command on `PATH` such as `z3` or `cvc5`). |
| `--timeout-seconds <n>` | Per-obligation solver timeout in seconds (default: `30`). |
| `--engine <engine>` | Verification parser/lowering engine: `auto` (default: `swift-syntax`, falling back to the non-recursive linear-time deep engine for files beyond `swift-syntax` safe depth limits), `deep` (only the non-recursive deep engine for single-expression integer/Bool `@Spec` functions), or `swiftsyntax` (no fallback). |
| `--no-solve` | Generate obligations and `--emit-*` outputs without invoking the SMT solver. |
| `--emit-smt2 <dir>` | Write one combined `.smt2` file per verified function to `<dir>`. |
| `--emit-lean <file>` | Write a span-free Lean 4 module to `<file>`. |
| `--emit-lean-project <dir>` | Write a complete standard Lean 4 Lake project (`lean-toolchain`, `lakefile.toml`, `<Module>.lean`) with lifted definitions and `bv_decide` theorems. |
| `--emit-rocq <file>` | Write a span-free Rocq (Coq) specification module to `<file>`. |
| `--emit-checks <file>` | Write deterministic seeded Swift Testing contract checks to `<file>`. |
| `--check-generated` | Fail (exit 1) if any `--emit-*` target differs from the newly generated content (CI freshness gate). |
| `--module-name <name>` | Module name used for `--emit-lean`, `--emit-lean-project`, `--emit-rocq`, and `--emit-checks` (default: `Spec`). |
| `--audit-sil` | Emit optimized canonical SIL via `swiftc -emit-sil -O` and report any remaining `cond_fail` trap sites alongside SMT obligations. |
| `--format <xcode\|json>` | Output format (`xcode` or `json`, default: `xcode`). |
| `--quiet` | Suppress summary messages on stderr (errors only). |

## The lock and verification receipt

`.fcheck-proofs.json` is bidirectional: it records both each cited formal statement's fingerprint (`statements`) and each
cited Swift declaration's trivia-insensitive AST token fingerprint (`declarations`, ignoring `@Proof` notes while
tracking code and `@Spec` edits). `--receipt <file>` writes a JSON receipt listing prover modes (`kernel`, `solver`,
`syntax`), pinned toolchains, axioms, digests, and explicit TCB assumptions (`verified` only when every prover ran a
kernel or solver with zero findings; `tainted` when any prover ran syntax-only or warnings were present).

## In CI

```yaml
- run: fcheck verify Sources
- run: fcheck proofs Sources Tests --verify-smt --strict --receipt receipt.json
```
