internal import FormalSAT
internal import FormalSupport
internal import LeanKernel
internal import TLACore
internal import TLC

/// Direct in-process bridge to `AemiFormal`'s pure-Swift `FormalSAT` (`QF_BV` SMT-LIB2 solver),
/// TLC model checker, and independent Lean 4 CIC kernel checker (v3.0/v3.1 NDJSON + `.olean` +
/// classic text exports), removing any runtime dependency on external `z3` or `aemiformal` binaries.
public enum AemiFormalEngine {
    public struct SMTOutcome: Equatable, Sendable {
        public let passed: Bool
        public let output: String
        public let detail: String
    }

    public struct TLAOutcome: Equatable, Sendable {
        public let passed: Bool
        public let detail: String
        public let distinctStates: Int
        public let transitionsChecked: Int
        public let diameter: Int
    }

    public struct LeanExportOutcome: Equatable, Sendable {
        public let passed: Bool
        public let detail: String
        public let checkedDeclarations: Int
        public let exprNodes: Int
    }

    /// Runs `AemiFormal/FormalSAT` in-process on a `QF_BV` SMT-LIB2 script, producing Z3-compatible
    /// per-query `sat` / `unsat` output lines (and `(model ...)` blocks for `(get-model)`) with
    /// zero external process spawn.
    public static func checkSMT(
        source: String,
        maxSteps: Int = 50_000_000,
        maxNodes: Int = 5_000_000
    ) -> SMTOutcome {
        do {
            var budget = Budget(maxSteps: max(1_000, maxSteps), maxNodes: max(1_000, maxNodes))
            let (results, output) = try SMTSolver.runWithOutput(source: source, budget: &budget)
            return SMTOutcome(passed: true, output: output, detail: "ok (\(results.count) query/queries)")
        } catch {
            return SMTOutcome(passed: false, output: "", detail: "\(error)")
        }
    }

    /// Runs `AemiFormal/TLC` in-process on a TLA+ module and `.cfg` configuration (safety + liveness).
    public static func checkTLA(
        specText: String,
        cfgText: String,
        workers: Int = 2,
        checkDeadlock: Bool = true,
        maxStates: Int = 1_000_000
    ) async -> TLAOutcome {
        do {
            var budget = Budget(maxSteps: 50_000_000, maxDepth: 2048, maxStates: clampedMaxStates(maxStates))
            let module = try TLAParser.parse(specText, budget: &budget)
            var config = try TLAConfig.parse(cfgText, budget: &budget)
            if !checkDeadlock { config.checkDeadlock = false }
            let safety: TLCResult =
                if workers > 1 {
                    try await TLCChecker.checkParallel(
                        module: module,
                        config: config,
                        workers: workers,
                        budget: &budget
                    )
                } else {
                    try TLCChecker.check(module: module, config: config, budget: &budget)
                }
            var finalResult = safety
            if safety.verdict == .ok {
                for prop in config.properties {
                    let live = try TLCChecker.checkEventually(
                        module: module,
                        config: config,
                        property: prop,
                        budget: &budget
                    )
                    if live.verdict != .ok {
                        finalResult = live
                        break
                    }
                }
            }
            return TLAOutcome(
                passed: finalResult.verdict == .ok,
                detail: describeTLCVerdict(finalResult.verdict),
                distinctStates: finalResult.distinctStates,
                transitionsChecked: finalResult.transitionsChecked,
                diameter: finalResult.diameter
            )
        } catch {
            return TLAOutcome(
                passed: false,
                detail: "\(error)",
                distinctStates: 0,
                transitionsChecked: 0,
                diameter: 0
            )
        }
    }

    /// Clamps `maxStates` for in-process TLC checking into `1...50_000_000`.
    ///
    /// @fc:proof realizes smt2:clampedMaxStates
    /// @fc:spec ensures: result >= 1
    /// @fc:spec ensures: result <= 50_000_000
    static func clampedMaxStates(_ requested: Int) -> Int {
        if requested < 1 {
            return 1
        }
        if requested > 50_000_000 {
            return 50_000_000
        }
        return requested
    }

    /// Clamps `maxBytes` for in-process Lean export loading into `1024...1_073_741_824` (1 GiB cap).
    ///
    /// @fc:proof realizes smt2:clampedExportBytes
    /// @fc:spec ensures: result >= 1024
    /// @fc:spec ensures: result <= 1_073_741_824
    static func clampedExportBytes(_ requested: Int) -> Int {
        if requested < 1024 {
            return 1024
        }
        if requested > 1_073_741_824 {
            return 1_073_741_824
        }
        return requested
    }

    /// Clamps requested worker concurrency into `1...64`.
    ///
    /// @fc:proof realizes smt2:effectiveWorkers
    /// @fc:spec ensures: result >= 1
    /// @fc:spec ensures: result <= 64
    static func effectiveWorkers(requested: Int) -> Int {
        if requested < 1 {
            return 1
        }
        if requested > 64 {
            return 64
        }
        return requested
    }

    /// Decides whether parallel Lean declaration checking should fan out across worker tasks.
    ///
    /// @fc:proof realizes smt2:shouldRunParallel
    /// @fc:spec requires: workers >= 1
    /// @fc:spec requires: declarationCount >= 0
    /// @fc:spec ensures: implies(result, workers > 1 && declarationCount >= 64)
    static func shouldRunParallel(workers: Int, declarationCount: Int) -> Bool {
        workers > 1 && declarationCount >= 64
    }

    /// Runs `AemiFormal/LeanKernel` in-process on a Lean 4 export (NDJSON v3.0/v3.1 or classic text).
    public static func checkLeanExport(
        bytes: [UInt8],
        allowedAxioms: Set<String> = ["propext", "Classical.choice", "Quot.sound"],
        workers: Int = 4,
        maxBytes: Int = 1024 * 1024 * 1024
    ) async -> LeanExportOutcome {
        do {
            var budget = Budget(
                maxSteps: 500_000_000,
                maxDepth: 4096,
                maxBytes: clampedExportBytes(maxBytes),
                maxNodes: 25_000_000
            )
            let env = try LeanExportParser.parse(bytes: bytes, budget: &budget)
            let clampedWorkers = effectiveWorkers(requested: workers)
            let report: LeanChecker.Report
            if shouldRunParallel(workers: clampedWorkers, declarationCount: env.declarationOrder.count) {
                report = try await LeanChecker.checkAllParallel(
                    env: env,
                    budget: budget,
                    allowedAxioms: allowedAxioms,
                    workers: clampedWorkers
                )
            } else {
                var checker = LeanChecker(env: env, budget: budget)
                report = try checker.checkAll(allowedAxioms: allowedAxioms)
            }
            return LeanExportOutcome(
                passed: true,
                detail: "ok (\(report.checkedDeclarations) declarations, \(env.exprs.count) expr nodes)",
                checkedDeclarations: report.checkedDeclarations,
                exprNodes: env.exprs.count
            )
        } catch {
            return LeanExportOutcome(
                passed: false,
                detail: "\(error)",
                checkedDeclarations: 0,
                exprNodes: 0
            )
        }
    }

    private static func describeTLCVerdict(_ verdict: TLCResult.Verdict) -> String {
        switch verdict {
        case .ok:
            "ok"
        case .invariantViolated(let name, let trace):
            "invariant-violated: \(name) (trace length \(trace.count))"
        case .deadlock(let trace):
            "deadlock (trace length \(trace.count))"
        case .livenessViolated(let name, let stem, let cycle):
            "liveness-violated: \(name) (stem \(stem.count), cycle \(cycle.count))"
        }
    }
}
