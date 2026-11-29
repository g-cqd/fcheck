# Recipes

What to run for a given goal. Every option is described in [options](options.md).

## Find races in an actor or a locked type, locally

```sh
fcheck check Sources
```

Each finding names the check, the `await` (or the lock gap) and the write, with the path between them as notes. Add
`--verbose` to see every path of a note. When a finding is intended (a check that is safe to repeat), suppress it where
it is written: `// @fc:accept reentrancy -- the cache is idempotent` on the line before.

## Gate pull requests in CI

```sh
fcheck check Sources --format sarif --relative-to . --strict --no-cache > fcheck.sarif
```

Upload `fcheck.sarif` to code scanning; the exit status fails the job on a warning. On a codebase with existing findings,
accept them once and gate only new ones:

```sh
fcheck check Sources --write-baseline .ci/baselines/fcheck.json   # once, committed
fcheck check Sources --baseline .ci/baselines/fcheck.json --strict --relative-to .
```

With swift-ci, list `fcheck` under `quality.analyzers`: it runs `check` with those options and the committed baseline.

## Review only what a change touched

```sh
git diff --name-only origin/main -- '*.swift' | fcheck check Sources --only-from - --strict
```

The whole corpus is still read (a race can involve another file); only findings in the changed files are reported.

## Draw a type before changing it

```sh
fcheck classes Sources --type Session --depth 2 > Session.mmd   # its neighbours, two edges out
fcheck states Sources --type Session                            # how its enum members move
```

Both print Mermaid, which GitHub renders in Markdown (` ```mermaid ` blocks). A transition marked `stale` was guarded
before an `await`: the guard may no longer hold when it is taken.

## Model-check a type with TLC

```sh
fcheck tla Sources --type Session --output Model
tlc -config Model/SessionModel.cfg Model/SessionModel.tla
```

TLC explores every interleaving of two callers (`--callers 2`) through the type's methods, split at each `await`, and
prints a trace when an invariant fails. The model over-approximates: a trace TLC shows can happen, a model that passes
does not prove the code. See [the TLA+ model](tla-model.md) for what each action and variable means, and
[options](options.md#model-sizes-fcheck-tla) to grow the bounds.

## Tie code to the proofs it relies on

```sh
fcheck proofs Sources Tests --strict
```

With `proofs` set up in `.fcheck.json`, every `// @fc:proof` directive must name a Lean or TLA+ statement that exists,
rests on allowed axioms, and has not changed since `.fcheck-proofs.json`. See [proof citations](proofs.md).

## Feed another tool

```sh
fcheck facts Sources > facts.json
```

Everything the commands use (types, members, state machines, findings) as one JSON document, `schemaVersion` 1, with
sorted keys so two runs can be compared with `diff`.
