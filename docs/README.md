# Using fcheck

fcheck models Swift code and checks the model: class and state diagrams, a TLA+ module for the TLC model checker, and
checks for the races an `await` or a lock makes possible.

- [Recipes](recipes.md): what to run for a goal (local checks, a CI gate, a model for TLC, proof citations).
- [Options](options.md): every option of every command, and how to choose them.
- [Commands](commands.md): `classes`, `states`, `tla`, `check`, `facts`; what `check` finds, and its limits.
- [The TLA+ model](tla-model.md): what the generated module means and how to run TLC on it.
- [Configuration](configuration.md): rules, severities, suppression.
- [Proof citations](proofs.md): `fcheck proofs`, tying code to Lean and TLA+ statements with `@fc:proof`.

## Moving from modeler, or from fcheck before 0.5

fcheck 0.5 is modeler under fcheck's name; fcheck's earlier checks moved to arcleak.

| Before | Now |
| --- | --- |
| `modeler <command>` | `fcheck <command>`, the same options |
| `.modeler.json`, a `"modeler"` section of `.swift-analyzers.json` | `.fcheck.json`, a `"fcheck"` section, the same keys |
| `@modeler:` and `@md:` comments | still read; `@fc:` and `@fcheck:` are the new spellings |
| reports' `tool: "modeler"`, SARIF `modeler/v1` fingerprints | `tool: "fcheck"`, `fcheck/v1` |
| `fcheck analyze` (`leak-on-exit`, `replace-not-durable`, `cut-then-decode`) | [`arcleak obligations`](https://github.com/g-cqd/arcleak/blob/main/docs/obligations.md) |

Baselines written by modeler keep working: the fingerprints are the same. An old fcheck configuration (`resources`,
`flush`, an obligation rule) fails with exit 78 and a note saying where those keys went.

## Limits and what narrows a run

Every scan is bounded by the environment (never by `.fcheck.json`): `ANALYZER_MAX_FILES` (250 000 files),
`ANALYZER_MAX_BYTES` (4 GiB of source) and `ANALYZER_TIME_LIMIT` (3600 seconds from the first scan); reaching one exits
75, since what was analyzed is not the whole. An explicit path spelled inside the current directory that a link leads
out of is not read. The summary line ends with `coverage: N rule(s) off, M exclusion(s)` whenever the configuration or
the command line narrowed the run, so an exit 0 is read with what it did not look at.
