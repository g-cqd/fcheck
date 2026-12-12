# Options

Every option of every `fcheck` command, from its `--help`. CI checks that this page and `--help` name the same options
(`swift-ci options`). For what to pass in a given situation, see [recipes](recipes.md).

## Shared options

The analyzers of the family (arcleak, deadwood, dolly, fcheck) share these groups, with the same names and meaning
([the shared contract](https://github.com/g-cqd/AnalyzerKit/blob/main/docs/analyzer-contract.md)). `fcheck check` takes
all four; the model commands take Input and Cache.

| Input | Default | What it does |
| --- | --- | --- |
| `<paths>` | `.` | Swift files or directories to analyze. |
| `--config <file>` | `the tool's configuration file in the current directory, when present` | Configuration file. |
| `--exclude-path <pattern>` |  | Leave out the paths matching this pattern (repeatable): a substring, or a glob with *, ? or [. |
| `--include-regions <list>` |  | Regions to treat as first-class code: preview,debug,test,mock,generated,script, or all. |
| `--exclude-regions <list>` |  | Regions to keep out of scope, even under --include-regions all. |
| `--define <name>` |  | An #if condition to treat as set (repeatable; the compiler's -D). |
| `--only <file>` |  | Report only findings in this file (repeatable); the whole corpus is still analyzed. |
| `--only-from <file>` |  | Read --only paths from a file, one per line ('-' reads stdin). |

| Output | Default | What it does |
| --- | --- | --- |
| `--format <format>` | `xcode` | Output format: xcode (build-log diagnostics), json, or sarif. |
| `--relative-to <directory>` |  | Report paths relative to this directory (use `--relative-to .` in CI). |
| `--strict` |  | Fail on warnings as well as errors; notes never fail a run. |
| `--baseline <file>` |  | Baseline file: findings whose fingerprints it holds are left out. |
| `--write-baseline <file>` |  | Write the current findings as a baseline to this file, then exit 0. |
| `--report-new-since <file>` |  | The base branch's baseline file: findings outside --only that it does not hold are reported as new. |
| `--verbose` |  | Say more on stderr: every path of a note, and why a capability was or was not used. |
| `--quiet` |  | Print nothing on stderr but errors. |
| `--timings` |  | Add the time each phase took to the report and to stderr. |

| Rules | Default | What it does |
| --- | --- | --- |
| `--rules <list>` |  | Only these rules, comma-separated (see the `rules` subcommand). |

| Cache | Default | What it does |
| --- | --- | --- |
| `--cache-path <directory>` | `the tool's directory in the user cache directory` | The facts cache's root directory. |
| `--no-cache` |  | Do not read or write the facts cache. |

| Index Store | Default | What it does |
| --- | --- | --- |
| `--index-store` |  | Refused: `fcheck` does not read the index store, and exits 78. |
| `--index-store-path <path>` |  | Refused like `--index-store`. |
| `--index-store-build` |  | Refused like `--index-store`. |
| `--identity <mode>` | `syntactic` | How calls and type names are resolved: `syntactic` (default: only where the source proves it) or `index` (from the index store, required; exits 78 because `fcheck` does not read the index store). |

### Choosing among them

- **Paths.** Pass the source directories (`Sources`), not the package root: tests, fixtures and generated code are then
  out of scope unless a region is included. `--exclude-path` leaves out more (`--exclude-path /Generated/`).
- **Regions.** Only production code is read by default. `--include-regions test` adds test code (to model a test double,
  say); `all` reads everything, and `--exclude-regions` takes some back.
- **`--define`.** With no `--define`, every `#if` clause is read, so a model can mix code that never builds together.
  Pass the conditions your build sets (`--define DEBUG --define os(iOS)` style names as the compiler's `-D`) to model one
  configuration.
- **Output in CI.** `--format sarif` for code scanning, `--relative-to .` so paths do not carry the runner's checkout,
  `--strict` so warnings fail, `--baseline` once a backlog is accepted (`--write-baseline` writes one).
- **`--only` / `--only-from`.** Report findings only in the files a change touched, still analyzing the whole corpus (a
  check can depend on another file): `git diff --name-only main | fcheck check Sources --only-from -`.
- **Cache.** Facts are cached per file content in the user cache directory; `--no-cache` in CI where the cache would not
  survive anyway, `--cache-path` to keep it inside a CI cache directory.

## Commands

## `fcheck classes`

A Mermaid class diagram: types, members, conformance and ownership.

`fcheck classes [<paths> ...] [--config <file>] [--exclude-path <pattern> ...] [--include-regions <list>] [--exclude-regions <list>] [--define <name> ...] [--only <file> ...] [--only-from <file>] [--cache-path <directory>] [--no-cache] [--type <type> ...] [--depth <depth>]`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Cache (`--cache-path`, `--no-cache`) ([shared options](#shared-options)).

| Options | Default | What it does |
| --- | --- | --- |
| `--type <type>` |  | Centre the diagram on this type; repeatable. Without it every type is drawn. |
| `--depth <depth>` | `1` | How many edges away from --type to include. |


## `fcheck states`

Mermaid state diagrams of every enum-valued member the code assigns.

`fcheck states [<paths> ...] [--config <file>] [--exclude-path <pattern> ...] [--include-regions <list>] [--exclude-regions <list>] [--define <name> ...] [--only <file> ...] [--only-from <file>] [--cache-path <directory>] [--no-cache] [--type <type> ...] [--output <output>]`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Cache (`--cache-path`, `--no-cache`) ([shared options](#shared-options)).

| Options | Default | What it does |
| --- | --- | --- |
| `--type <type>` |  | Only machines whose owner or enum is this type; repeatable. |
| `--output <output>` |  | Write one .mmd file per machine into this directory instead of printing. |


## `fcheck tla`

A TLA+ model and TLC configuration of one type's state and methods.

`fcheck tla [<options>] [<paths> ...] --type <type>`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Cache (`--cache-path`, `--no-cache`) ([shared options](#shared-options)).

| Options | Default | What it does |
| --- | --- | --- |
| `--type <type>` |  | The type to model, qualified or simple. |
| `--output <output>` |  | Write <Type>Model.tla and .cfg into this directory; without it the module is printed. |
| `--callers <callers>` | `2` | Concurrent callers in the model. |
| `--int-max <int-max>` | `2` | The largest integer an integer member takes. |
| `--opaque <opaque>` | `2` | Interchangeable values for members of other types. |
| `--apalache-types` |  | Emit Apalache Snowcat `@type:` annotations on `VARIABLES` declarations for symbolic model checking: a `$proc` alias declared on a `<Model>_typedefs` operator, as Snowcat requires. An optional `Bool` or integer member has no Snowcat type (its set mixes values with `"nil"`): the command names it and exits 64. |
| `--check` |  | Run the in-process AemiFormal TLC model checker on the emitted TLA+ model. |
| `--por` |  | Enable ample-set Partial-Order Reduction (POR) when checking with `--check`. |
| `--frontier-only` |  | Release expanded BFS layers every level to reduce RAM on large state spaces. |
| `--disk-spill <disk-spill>` |  | Spill visited fingerprints and frontier metadata to mmap files inside this directory. |
| `--symbolic <symbolic>` |  | Run unbounded in-process symbolic verification (`bmc`, `inductive`, `kinduction`, or `ic3`) on an invariant. |
| `--invariant <invariant>` | `TypeOK` | Invariant name to verify with `--symbolic`. |


## `fcheck tlaps`

Discharge structured TLA+ proof obligations (TLAPS) in-process via AemiFormal.

`fcheck tlaps <path> [--bits <bits>] [--workers <workers>]`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<path>` |  | Path to a TLA+ module containing structured `THEOREM` / `PROOF` blocks. |

| Options | Default | What it does |
| --- | --- | --- |
| `--bits <bits>` | `16` | Bit-vector width used by the in-process FormalSAT SMT backend. |
| `--workers <workers>` | `1` | Worker tasks used to discharge obligations in parallel. |


## `fcheck lsp`

Run the JSON-RPC 2.0 Language Server for TLA+, PlusCal, TLAPS, and SMT-LIB 2 over stdio.

`fcheck lsp`


## `fcheck check`

Reports a check of a member that an await, or a gap between locks, can invalidate before the write that relies on it.

`fcheck check [<options>] [<paths> ...]`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Cache (`--cache-path`, `--no-cache`), Output (`--format`, `--relative-to`, `--strict`, `--baseline`, `--write-baseline`, `--report-new-since`, `--verbose`, `--quiet`, `--timings`), Rules (`--rules`) ([shared options](#shared-options)).


## `fcheck facts`

Every extracted fact, state machine and finding as JSON.

`fcheck facts [<paths> ...] [--config <file>] [--exclude-path <pattern> ...] [--include-regions <list>] [--exclude-regions <list>] [--define <name> ...] [--only <file> ...] [--only-from <file>] [--cache-path <directory>] [--no-cache]`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Cache (`--cache-path`, `--no-cache`) ([shared options](#shared-options)).


## `fcheck proofs`

Check the @fc:proof citations between Swift code and Lean or TLA+ statements.

`fcheck proofs [<paths> ...] [--config <file>] [--format <format>] [--strict] [--write-lock] [--no-build] [--quiet]`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<paths>` | `the current directory` | Swift files or directories to read citations from. |

| Options | Default | What it does |
| --- | --- | --- |
| `--config <file>` | `.fcheck.json found from the paths` | The configuration file. |
| `--format <format>` | `xcode` | xcode or json. |
| `--strict` |  | A warning (a changed statement, a misplaced directive) fails the run too. |
| `--write-lock` |  | Record the cited statements as they are now in .fcheck-proofs.json, after reading the code against them. |
| `--no-build` |  | Do not run `lake build` first: the Lean project is already built. |
| `--quiet` |  | Nothing on stderr but errors. |


## `fcheck rules`

The rules `check` applies: id, severity and what each checks; with an id, that rule explained.

`fcheck rules [<rule>]`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<rule>` |  | A rule id: explain that rule, as `fcheck explain <id>` does. |


## `fcheck explain`

What a rule requires and how to satisfy it.

`fcheck explain <rule>`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<rule>` |  | A rule id, from `fcheck rules`. |



## Model sizes (`fcheck tla`)

`--callers`, `--int-max` and `--opaque` bound the state space TLC explores. Each extra caller multiplies the
interleavings; start at the default 2, which already finds every race between two calls, and raise `--callers` to 3 only
for a bug that needs three. `--int-max 2` lets an integer member be 0, 1 or 2: enough for a counter compared with a
threshold, raise it when the code compares with a larger constant. `--opaque` is how many distinct values a member of
another type can take (2 is enough to see "the same" against "a different one").
