internal import FCheckContracts
internal import FormalLSP
internal import FormalPlugin
internal import FormalSAT
internal import FormalSupport
public import Foundation
internal import LeanKernel
internal import PlusCal
internal import Symbolic
internal import TLACore
internal import TLAPS
internal import TLC

/// Direct in-process bridge to `AemiFormal`'s pure-Swift `FormalSAT` (`QF_BV`/`QF_ABV` SMT-LIB2),
/// `TLC` (explicit-state, parallel, liveness, ample-set POR, checkpoint/resume), `Symbolic`
/// (BMC, k-induction, IC3/PDR, parameterized counting abstraction), `PlusCal`, `TLAPS`,
/// `FormalPlugin`, `FormalLSP`, and independent `LeanKernel` CIC checker (NDJSON + native `.olean`).
@Proof(.realizes, .tla("WorkerPool!Safe"))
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
        public let ampleReductions: Int

        public init(
            passed: Bool,
            detail: String,
            distinctStates: Int,
            transitionsChecked: Int,
            diameter: Int,
            ampleReductions: Int = 0
        ) {
            self.passed = passed
            self.detail = detail
            self.distinctStates = distinctStates
            self.transitionsChecked = transitionsChecked
            self.diameter = diameter
            self.ampleReductions = ampleReductions
        }
    }

    public struct SymbolicOutcome: Equatable, Sendable {
        public let proved: Bool
        public let counterexampleFound: Bool
        public let detail: String
        public let traceLength: Int
    }

    public struct TLAPSOutcome: Equatable, Sendable {
        public let allProved: Bool
        public let provedCount: Int
        public let omittedCount: Int
        public let failedCount: Int
        public let detail: String
    }

    public struct LeanExportOutcome: Equatable, Sendable {
        public let passed: Bool
        public let detail: String
        public let checkedDeclarations: Int
        public let exprNodes: Int
    }

    /// Runs `AemiFormal/FormalSAT` in-process on a `QF_BV`/`QF_ABV` SMT-LIB2 script.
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

    /// Runs `AemiFormal/TLC` in-process on a TLA+ module and `.cfg` configuration
    /// (supporting sequential BFS, parallel BFS, ample-set POR, and liveness checking).
    public static func checkTLA(
        specText: String,
        cfgText: String,
        workers: Int = 2,
        checkDeadlock: Bool = true,
        maxStates: Int = 1_000_000,
        usePOR: Bool = false,
        frontierOnly: Bool = false,
        diskSpillDirectory: String? = nil
    ) async -> TLAOutcome {
        do {
            var budget = Budget(maxSteps: 50_000_000, maxDepth: 2048, maxStates: clampedMaxStates(maxStates))
            let module = try TLAParser.parse(specText, budget: &budget)
            var config = try TLAConfig.parse(cfgText, budget: &budget)
            if !checkDeadlock { config.checkDeadlock = false }
            let safety: TLCResult
            var ampleReductions = 0
            if usePOR {
                let por = try TLCChecker.checkWithPOR(module: module, config: config, budget: &budget)
                safety = por.result
                ampleReductions = por.ampleReductions
            } else if let spillDir = diskSpillDirectory {
                safety = try TLCChecker.checkDiskSpilled(
                    module: module,
                    config: config,
                    spillDirectory: spillDir,
                    budget: &budget
                )
            } else if frontierOnly && workers > 1 {
                safety = try await TLCChecker.checkFrontierOnlyParallel(
                    module: module,
                    config: config,
                    workers: effectiveWorkers(requested: workers),
                    budget: &budget
                )
            } else if frontierOnly {
                safety = try TLCChecker.checkFrontierOnly(module: module, config: config, budget: &budget)
            } else if workers > 1 {
                safety = try await TLCChecker.checkParallel(
                    module: module,
                    config: config,
                    workers: effectiveWorkers(requested: workers),
                    budget: &budget
                )
            } else {
                safety = try TLCChecker.check(module: module, config: config, budget: &budget)
            }
            var finalResult = safety
            if safety.verdict == .ok {
                // Report #16 §4 (`proofs/tla2`, `proofs/tla3`): a model check exploring 0 distinct
                // states (unsatisfiable `Init` or `CONSTRAINT`) vacuously satisfies all invariants!
                if safety.distinctStates == 0 {
                    return TLAOutcome(
                        passed: false,
                        detail: "vacuous model check: 0 distinct initial states satisfied Init and CONSTRAINT",
                        distinctStates: 0,
                        transitionsChecked: 0,
                        diameter: 0,
                        ampleReductions: ampleReductions
                    )
                }
                for prop in config.properties {
                    let live = try TLCChecker.checkProperty(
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
                diameter: finalResult.diameter,
                ampleReductions: ampleReductions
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

    /// Runs `AemiFormal/Symbolic` (`bmc`, `inductive`, `kinduction`, or `ic3`) in-process on a TLA+ spec.
    public static func checkTLASymbolic(
        specText: String,
        initName: String = "Init",
        nextName: String = "Next",
        invariantName: String = "Inv",
        mode: String = "ic3",
        bitWidth: Int = 16,
        maxDepth: Int = 12
    ) -> SymbolicOutcome {
        do {
            var budget = Budget(maxSteps: 10_000_000)
            let module = try TLAParser.parse(specText, budget: &budget)
            let cfg = SymbolicConfig(
                initName: initName,
                nextName: nextName,
                invariantName: invariantName,
                bitWidth: clampedSymbolicBitWidth(bitWidth),
                maxDepth: clampedSymbolicDepth(maxDepth)
            )
            let res: SymbolicResult
            switch mode.lowercased() {
            case "bmc":
                res = try SymbolicChecker.checkBMC(module: module, config: cfg, budget: &budget)
            case "inductive":
                res = try SymbolicChecker.checkInductive(module: module, config: cfg, budget: &budget)
            case "kinduction":
                res = try SymbolicChecker.checkKInduction(module: module, config: cfg, budget: &budget)
            default:
                res = try SymbolicChecker.checkIC3(module: module, config: cfg, budget: &budget)
            }
            switch res {
            case .proved(let method, let depth, let lemmas):
                return SymbolicOutcome(
                    proved: true,
                    counterexampleFound: false,
                    detail: "proved (\(method), depth=\(depth), lemmas=\(lemmas))",
                    traceLength: 0
                )
            case .boundedSafe(let depth):
                return SymbolicOutcome(
                    proved: false,
                    counterexampleFound: false,
                    detail: "bounded-safe (depth=\(depth))",
                    traceLength: 0
                )
            case .counterexample(let trace, _):
                return SymbolicOutcome(
                    proved: false,
                    counterexampleFound: true,
                    detail: "counterexample (trace length \(trace.count))",
                    traceLength: trace.count
                )
            case .inconclusive(_, let reason):
                return SymbolicOutcome(
                    proved: false,
                    counterexampleFound: false,
                    detail: "inconclusive: \(reason)",
                    traceLength: 0
                )
            }
        } catch {
            return SymbolicOutcome(proved: false, counterexampleFound: false, detail: "\(error)", traceLength: 0)
        }
    }

    /// Runs `AemiFormal/TLAPS` in-process in parallel across `workers` Swift tasks.
    public static func checkTLAPSParallel(
        source: String,
        bitWidth: Int = 16,
        workers: Int = 4
    ) async -> TLAPSOutcome {
        do {
            var budget = Budget(maxSteps: 10_000_000)
            let report = try await TLAPSChecker.checkParallel(
                source: source,
                bitWidth: clampedTLAPSBits(bitWidth),
                workers: effectiveWorkers(requested: workers),
                budget: &budget
            )
            let ok = isAllTLAPSProved(
                total: report.entries.count,
                proved: report.provedCount,
                omitted: report.omittedCount,
                failed: report.failedCount
            )
            return TLAPSOutcome(
                allProved: ok,
                provedCount: report.provedCount,
                omittedCount: report.omittedCount,
                failedCount: report.failedCount,
                detail:
                    "\(report.provedCount)/\(report.entries.count) proved, \(report.omittedCount) omitted, \(report.failedCount) failed"
            )
        } catch {
            return TLAPSOutcome(allProved: false, provedCount: 0, omittedCount: 0, failedCount: 1, detail: "\(error)")
        }
    }

    /// Runs `AemiFormal/TLAPS` in-process on a structured TLA+ proof module (`<1>1`, `<1>2`, `<1>3 QED`).
    public static func checkTLAPS(source: String, bitWidth: Int = 16) -> TLAPSOutcome {
        do {
            var budget = Budget(maxSteps: 10_000_000)
            let report = try TLAPSChecker.check(
                source: source,
                bitWidth: clampedTLAPSBits(bitWidth),
                budget: &budget
            )
            let ok = isAllTLAPSProved(
                total: report.entries.count,
                proved: report.provedCount,
                omitted: report.omittedCount,
                failed: report.failedCount
            )
            return TLAPSOutcome(
                allProved: ok,
                provedCount: report.provedCount,
                omittedCount: report.omittedCount,
                failedCount: report.failedCount,
                detail:
                    "\(report.provedCount)/\(report.entries.count) proved, \(report.omittedCount) omitted, \(report.failedCount) failed"
            )
        } catch {
            return TLAPSOutcome(allProved: false, provedCount: 0, omittedCount: 0, failedCount: 1, detail: "\(error)")
        }
    }

    /// Translates a PlusCal specification into TLA+ using `AemiFormal/PlusCal`.
    public static func translatePlusCal(source: String) throws -> String {
        var budget = Budget(maxSteps: 5_000_000)
        return try PlusCalTranslator.translateToTLA(source, budget: &budget)
    }

    /// Processes a sequence of JSON-RPC 2.0 LSP message payloads through a fresh `FormalLSPServer`
    /// and returns all emitted response/notification JSON payloads.
    public static func runLSPMessages(_ payloads: [Data]) -> [Data] {
        var server = FormalLSPServer()
        var out: [Data] = []
        for payload in payloads {
            out.append(contentsOf: server.handleJSONRPC(payload))
        }
        return out
    }

    /// Runs the JSON-RPC 2.0 stdio LSP server loop over standard input / standard output.
    public static func runLSPStdioLoop() {
        var server = FormalLSPServer()
        let stdin = FileHandle.standardInput
        let stdout = FileHandle.standardOutput
        var buffer = Data()
        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            for payload in FormalLSPTransport.drainMessages(from: &buffer) {
                for outgoing in server.handleJSONRPC(payload) {
                    stdout.write(FormalLSPTransport.frame(outgoing))
                }
                if let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
                    (obj["method"] as? String) == "exit"
                {
                    return
                }
            }
        }
    }

    /// Lists all registered built-in `AemiFormal/FormalPlugin` tool identifiers.
    public static func standardPluginIDs() -> [String] {
        FormalPluginRegistry.standard().registeredIDs
    }

    /// Clamps `maxStates` for in-process TLC checking into `1...50_000_000`.
    @Proof(.realizes, .smt2("clampedMaxStates"))
    @Spec(ensures: ["result >= 1", "result <= 50_000_000"])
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
    @Proof(.realizes, .smt2("clampedExportBytes"))
    @Spec(ensures: ["result >= 1024", "result <= 1_073_741_824"])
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
    @Proof(.realizes, .smt2("effectiveWorkers"))
    @Spec(ensures: ["result >= 1", "result <= 64"])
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
    @Proof(.realizes, .smt2("shouldRunParallel"))
    @Spec(
        requires: ["workers >= 1", "declarationCount >= 0"],
        ensures: ["implies(result, workers > 1 && declarationCount >= 64)"]
    )
    static func shouldRunParallel(workers: Int, declarationCount: Int) -> Bool {
        workers > 1 && declarationCount >= 64
    }

    /// Clamps symbolic model checking bit width into `4...64`.
    @Proof(.realizes, .smt2("clampedSymbolicBitWidth"))
    @Spec(ensures: ["result >= 4", "result <= 64"])
    static func clampedSymbolicBitWidth(_ bits: Int) -> Int {
        if bits < 4 { return 4 }
        if bits > 64 { return 64 }
        return bits
    }

    /// Clamps symbolic unrolling / IC3 frame depth into `1...128`.
    @Proof(.realizes, .smt2("clampedSymbolicDepth"))
    @Spec(ensures: ["result >= 1", "result <= 128"])
    static func clampedSymbolicDepth(_ depth: Int) -> Int {
        if depth < 1 { return 1 }
        if depth > 128 { return 128 }
        return depth
    }

    /// Clamps TLAPS bit-vector width into `4...64`.
    @Proof(.realizes, .smt2("clampedTLAPSBits"))
    @Spec(ensures: ["result >= 4", "result <= 64"])
    static func clampedTLAPSBits(_ bits: Int) -> Int {
        if bits < 4 { return 4 }
        if bits > 64 { return 64 }
        return bits
    }

    /// Returns `true` iff every TLAPS proof obligation was proved with zero omitted or failed steps.
    @Proof(.realizes, .smt2("isAllTLAPSProved"))
    @Spec(
        requires: ["total >= 0", "proved >= 0", "omitted >= 0", "failed >= 0"],
        ensures: [
            "implies(result, total > 0 && proved == total && omitted == 0 && failed == 0)",
            "implies(omitted > 0 || failed > 0, !result)",
        ]
    )
    static func isAllTLAPSProved(total: Int, proved: Int, omitted: Int, failed: Int) -> Bool {
        total > 0 && proved == total && omitted == 0 && failed == 0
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

    /// Runs `AemiFormal/LeanKernel` natively on a compiled Lean 4 `.olean` binary file.
    public static func checkLeanOLean(
        path: String,
        searchPaths: [String] = [],
        allowedAxioms: Set<String> = [
            "propext", "Classical.choice", "Quot.sound", "Lean.ofReduceBool", "Lean.trustCompiler",
        ],
        workers: Int = 4
    ) async -> LeanExportOutcome {
        do {
            let rootURL = URL(fileURLWithPath: path)
            let rootBytes = Array(try Data(contentsOf: rootURL))
            let rootName = rootURL.deletingPathExtension().lastPathComponent
            var budget = Budget(
                maxSteps: 500_000_000,
                maxDepth: 4096,
                maxBytes: 1024 * 1024 * 1024,
                maxNodes: 25_000_000
            )
            let loaded = try LeanOLeanLoader.loadWithImports(
                rootName: rootName,
                rootBytes: rootBytes,
                resolveImport: { moduleName throws(LeanError) in
                    let relPath = moduleName.split(separator: ".").joined(separator: "/") + ".olean"
                    for dir in searchPaths {
                        let candidate = URL(fileURLWithPath: dir).appendingPathComponent(relPath)
                        if let data = try? Data(contentsOf: candidate) {
                            return Array(data)
                        }
                    }
                    throw .parseError(line: 0, message: "missing .olean import: \(moduleName)")
                },
                budget: &budget
            )
            let clampedWorkers = effectiveWorkers(requested: workers)
            let report = try await LeanChecker.checkAllParallel(
                env: loaded.environment,
                budget: budget,
                allowedAxioms: allowedAxioms,
                workers: clampedWorkers
            )
            return LeanExportOutcome(
                passed: true,
                detail: "ok (\(report.checkedDeclarations) declarations from .olean)",
                checkedDeclarations: report.checkedDeclarations,
                exprNodes: loaded.environment.exprs.count
            )
        } catch {
            return LeanExportOutcome(passed: false, detail: "\(error)", checkedDeclarations: 0, exprNodes: 0)
        }
    }

    private static func describeTLCVerdict(_ verdict: TLCResult.Verdict) -> String {
        switch verdict {
        case .ok:
            "ok"
        case .boundedSafe(let traces, let maxDepth):
            "bounded-safe (\(traces) traces, max depth \(maxDepth))"
        case .invariantViolated(let name, let trace):
            "invariant-violated: \(name) (trace length \(trace.count))"
        case .deadlock(let trace):
            "deadlock (trace length \(trace.count))"
        case .livenessViolated(let name, let stem, let cycle):
            "liveness-violated: \(name) (stem \(stem.count), cycle \(cycle.count))"
        }
    }
}
