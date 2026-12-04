# Threat model

fcheck reads a Swift checkout and reports concurrency findings, in CI on pull requests and on developers' machines.
Everything a pull request can change is untrusted: the sources, `.fcheck.json`, suppression comments, baselines, and
any file a link in the checkout leads to. The runner, its environment, the toolchain and fcheck's own binary are
trusted. `fcheck proofs` additionally builds a Lean project, which is code: it is checked only on trusted changes.

## Inputs

| Input | Source | Trust | Limit | Tests |
|---|---|---|---|---|
| Swift sources of the checkout | pull request | untrusted | 250 000 files per scan and 4 GiB of source per run (`ANALYZER_MAX_FILES`, `ANALYZER_MAX_BYTES`), 3600 s per run (`ANALYZER_TIME_LIMIT`), exit 75; deep syntax is modelled or listed as degraded | `more files than ANALYZER_MAX_FILES stop the run with 75, before any is read`, `more source than ANALYZER_MAX_BYTES stops the run with 75`, `a deep file is modelled or listed as degraded, and the corpus still loads` |
| Paths named on the command line | CI (changed files) | untrusted | a path spelled inside the current directory that a link leads out of is not read | `a path inside the checkout that links outside it is not read` |
| `.fcheck.json` | pull request | untrusted | unknown keys exit 78; `proofs.lean.project` and `proofs.tla.paths` stay inside the project; `proofs.lean.lake` is a command name, not a path | `an unknown key under proofs fails, so a typo never turns the check off`, `a proofs configuration cannot name a lake path or a project outside the checkout` |
| Suppressions and the rules a configuration turns off | pull request | untrusted | reported, never silent: the summary names what narrowed the run; swift-ci's coverage-drift report lists suppressions added or removed | `the summary names the rules the configuration turned off` |
| The Lean project's toolchain and lake runs | pull request | partly trusted | an exact `lean-toolchain` release is required; each lake run has a deadline, 64 MiB per stream and a scrubbed environment | `a lean-toolchain pins an exact release; a channel or anything else does not`, `lake runs get a deadline and only the variables the configuration names` |
| The facts cache | previous runs of this account | partly trusted | a shard not owned by the account, or writable by group or others, is rebuilt; such a cache root is not used (AnalyzerKit's FactsStore, tested there); CI runs with `--no-cache` | `more files than ANALYZER_MAX_FILES stop the run with 75, before any is read` |
| The runner environment and toolchain | CI image | trusted | — | |

The cache's ownership check is tested in AnalyzerKit, which implements it; the hostile-input suite runs every case with
`--no-cache`, as CI does, so no cache carries state between untrusted runs.

## Trust boundaries

- **Checkout → fcheck.** Every byte fcheck reads from the checkout is bounded (per file by analyzerkit's
  `BoundedFileReader`, per run by `JobLimits`) and never leaves the directory it was named in through a link.
- **Configuration → analysis.** The checkout's configuration can narrow the analysis but never silently: the run
  summary and swift-ci's coverage-drift report show what it turned off.
- **fcheck → child processes.** `lake` and `lean` run with a deadline, an output cap and only the variables named in
  `proofs.lean.environment` on top of a minimal set: no token reaches them.
- **fcheck → CI log.** Diagnostics escape control characters, so a file name or message cannot forge a log line.

## Residual risks

- `fcheck proofs` builds the Lean project's `lakefile`, which runs arbitrary code by design: the job should only run
  on trusted branches.
- On Linux, the release archives bundle the Swift toolchain's ICU (76.1, CVE-2026-137326, no fixed release); the
  analyzers no longer import Foundation, so the next release links none of it. swift-ci's nightly artifact scan
  reports it until then.
