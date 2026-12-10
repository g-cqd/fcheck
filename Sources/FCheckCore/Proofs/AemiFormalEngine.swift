internal import FormalSupport
internal import LeanKernel
internal import TLACore
internal import TLC

/// Direct in-process bridge to `AemiFormal`'s pure-Swift TLC model checker and independent
/// Lean 4 CIC kernel checker (v3.0/v3.1 NDJSON + classic text exports), removing any runtime
/// dependency on an external `aemiformal` binary on `PATH`.
public enum AemiFormalEngine {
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

    /// Runs `AemiFormal/TLC` in-process on a TLA+ module and `.cfg` configuration (safety + liveness).
    public static func checkTLA(
        specText: String,
        cfgText: String,
        workers: Int = 2,
        checkDeadlock: Bool = true,
        maxStates: Int = 1_000_000
    ) async -> TLAOutcome {
        do {
            var budget = Budget(maxSteps: 50_000_000, maxDepth: 2048, maxStates: maxStates)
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
                maxBytes: maxBytes,
                maxNodes: 25_000_000
            )
            let env = try LeanExportParser.parse(bytes: bytes, budget: &budget)
            let report: LeanChecker.Report
            if workers > 1 && env.declarationOrder.count >= 64 {
                report = try await LeanChecker.checkAllParallel(
                    env: env,
                    budget: budget,
                    allowedAxioms: allowedAxioms,
                    workers: workers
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
