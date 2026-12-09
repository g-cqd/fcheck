# Proof citations

`fcheck proofs` checks that Swift code and the formal statements it relies on name each other, and that what they name
still holds. A proof says nothing about code that drifts away from it; the citations are how the two stay tied.

```swift
/// Picks the runs a narrowed mutant makes, staged as the proof models them.
// @fc:proof realizes lean:Litmus.Narrowing.runFails
// @fc:proof establishes lean:Litmus.Narrowing.narrowed_kill_genuine -- each staged run is controlled
func selectionStages(_ site: Mutation) -> [[String]]? { … }
```

```sh
fcheck proofs Sources Tests                 # every citation resolves; required statements are cited
fcheck proofs Sources --strict              # a changed statement fails too
fcheck proofs Sources --write-lock          # after re-reading the code: record the statements as they are
fcheck proofs Sources --format json         # the citations and findings, for tools
```

## Directives

`// @fc:proof <role> <prover>:<name> [-- note]` (or `@fcheck:proof`), in the comments directly before a declaration,
doc comments included. The declaration is the code the statement is about. A directive inside a body, or before nothing,
is reported (`proof-unattached`).

| Role | The code… |
| --- | --- |
| `realizes` | is the algorithm the statement defines or is about (a Lean `def`, a TLA+ action). |
| `establishes` | makes a hypothesis of the statement true (a check, a control run, a fallback). |
| `relies` | is correct because the statement holds (it narrows, skips or trusts on it). |
| `checked` | tests the implementation against the statement (a differential test, a model test). |

Names are the prover's: `lean:Litmus.Covering.close_exact` (the fully qualified Lean name), `tla:Module!Name`, or `smt2:spec_stem` / `smt2:spec_stem!define_name`.

## Configuration

Under `proofs` in `.fcheck.json`:

```json
{
  "proofs": {
    "lean": { "project": "proofs", "imports": ["Litmus"] },
    "tla": { "paths": ["docs/formal"] },
    "smt2": { "paths": ["docs/formal"] },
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
| `lean.environment` | Variables passed to `lake` beyond `PATH`, `HOME`, the locale, `TMPDIR`, `TERM` and `ELAN_HOME`. Nothing else of the environment (tokens, credentials, loader variables) reaches the prover. |
| `tla.paths` | Directories (their `.tla` and `.cfg` files) or `.tla` files. |
| `smt2.paths` | Directories (their `.smt2` files) or `.smt2` files. |
| `require` | Statements some code must cite: the headline theorems. |
| `axioms` | The axioms a cited Lean statement may rest on. Lean's standard three by default; `sorryAx` is never allowed. |

`.fcheck.json` belongs to the project, so to whoever edits it: `lean.project` and `tla.paths` must stay inside the
project once links are resolved, and `lean.lake` is a command name looked up on the scrubbed `PATH`, never a path; either
violation exits 78. Checking proofs still builds the Lean project, whose `lakefile` is code: run it only on trusted
changes.

An unknown key fails the run with exit 78. So does a Lean project whose `lean-toolchain` names no exact release
(`leanprover/lean4:v4.21.0`, or a release candidate): a channel such as `stable` checks the proofs with whichever Lean
it resolves to that day. Each `lake` run keeps at most 64 MiB of each output stream; more fails the run.

## What is checked

| Rule | Severity | When |
| --- | --- | --- |
| `proof-missing` | error | A cited name is not declared by its prover. |
| `proof-admitted` | error | A cited Lean statement rests on an axiom outside `axioms`, `sorryAx` (a `sorry`) included. |
| `proof-uncited` | error | A `require`d statement is cited by no code. |
| `proof-unknown-prover` | error | A directive names a prover `proofs` does not set up. |
| `proof-changed` | warning | A cited statement changed since `.fcheck-proofs.json` was written. |
| `proof-code-changed` | warning | A cited Swift declaration's AST changed since `.fcheck-proofs.json` was written. |
| `proof-unattached` | warning | A directive is malformed, or not directly before a declaration. |

Exit status: 1 when an error is reported (or a warning, with `--strict`), 0 otherwise; 64 for a bad argument, 78 for a
bad configuration, 70 when Lean could not run, 74 when the lock cannot be written.

### How Lean is asked

fcheck runs `lake build` in the project (skip it with `--no-build`), then a generated Lean file in the project's own
environment (`lake env lean`). For each cited or required name, Lean's environment says whether it is declared, its kind,
a fingerprint of its statement (the hash of its type), and the axioms it rests on (`collectAxioms`, as `#print axioms`).
Nothing is parsed from the `.lean` sources. The fingerprint is Lean's: a new Lean toolchain can change every
fingerprint, so re-lock after a toolchain bump.

### How TLA+ is read

The `.tla` files are read as text: a name is declared by a top-level `Name ==`, `Name(args) ==` or `THEOREM Name ==`; a
name listed under `INVARIANT` or `PROPERTY` in a `.cfg` is an invariant. fcheck does not run TLC or SANY: it checks that
what the code cites exists. Run TLC (and a buggy configuration that must fail) in CI beside it.

## The lock

`.fcheck-proofs.json` is bidirectional: it records both each cited formal statement's fingerprint (`statements`) and each
cited Swift declaration's trivia-insensitive AST token fingerprint (`declarations`). When a formal statement changes,
every declaration citing it is reported (`proof-changed`); when a cited Swift declaration's code changes, it is
reported (`proof-code-changed`) until someone re-verifies code and proof together and runs `--write-lock`.
Commit the lock.

## In CI

```yaml
- run: fcheck proofs Sources Tests --strict
```

Lean must be installed (for example with `leanprover/lean-action`), and the Lake project buildable.
