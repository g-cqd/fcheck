import AemiIO
import AemiJSON
import AnalyzerCLI
import ArgumentParser
import FCheckCore
import ProcessSupport
import ProjectModel
import SourceCorpus
import SwiftParser
import SwiftSyntax

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// `fcheck verify`: verifies Swift `@Spec` contracts with bit-precise SMT (Z3) and lowers
/// contracts to SMT-LIB2, standard Lean 4 Lake projects, Rocq, or Swift Testing harnesses.
struct Verify: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract:
            "Verify Swift @Spec contracts with SMT (Z3) and lower specs to SMT-LIB2, Lean 4, Rocq, or Swift Testing."
    )

    @Argument(help: "Swift files or directories to scan for @Spec contracts (default: current directory).")
    var paths: [String] = []

    @Option(help: "SMT solver (`aemiformal` in-process default, or external command on PATH such as `z3` or `cvc5`).")
    var solver: String = "aemiformal"

    @Option(help: "Per-obligation solver timeout in seconds (default: 30).")
    var timeoutSeconds: Int = 30

    @Option(
        help: ArgumentHelp(
            "`auto` (default): swift-syntax, and for files beyond its safe depth limits the non-recursive deep engine; `deep`: only the deep engine (integer/Bool single-expression functions); `swiftsyntax`: no fallback.",
            valueName: "engine"
        )
    )
    var engine: String = "auto"

    @Flag(help: "Skip running the SMT solver (useful with --emit-*).")
    var noSolve = false

    @Option(help: ArgumentHelp("Write per-function combined .smt2 files to this directory.", valueName: "dir"))
    var emitSmt2: String?

    @Option(help: ArgumentHelp("Write a span-free Lean 4 Spec.lean module to this file.", valueName: "file"))
    var emitLean: String?

    @Option(
        help: ArgumentHelp(
            "Write a standard Lean 4 Lake project (lean-toolchain, lakefile.toml, <Module>.lean) to this directory.",
            valueName: "dir"
        )
    )
    var emitLeanProject: String?

    @Option(help: ArgumentHelp("Write a span-free Rocq Spec.v module to this file.", valueName: "file"))
    var emitRocq: String?

    @Option(help: ArgumentHelp("Write deterministic Swift Testing contract checks to this file.", valueName: "file"))
    var emitChecks: String?

    @Flag(help: "Fail if any --emit-* target differs from the generated output (CI freshness check).")
    var checkGenerated = false

    @Option(
        help: "Module name used for --emit-lean / --emit-lean-project / --emit-rocq / --emit-checks (default: Spec)."
    )
    var moduleName: String = "Spec"

    @Flag(
        help: "Also emit optimized canonical SIL via `swiftc -emit-sil -O` and report any remaining `cond_fail` traps."
    )
    var auditSil = false

    @Flag(help: "Print proof-strength tier breakdown (T0/T1/T2/T3), vacuity, and call-site stats.")
    var stats = false

    @Option(help: "xcode or json.")
    var format: String = "xcode"

    @Flag(help: "Nothing on stderr but errors.")
    var quiet = false

    func validate() throws {
        guard ["xcode", "json"].contains(format) else { throw ValidationError("--format is xcode or json") }
        guard !solver.contains("/"), !solver.isEmpty else {
            throw ValidationError("--solver must be a command name on PATH, not a path")
        }
    }

    struct FunctionResult: Encodable {
        let function: String
        let path: String
        let line: Int
        let tier: String
        let status: String
        let obligations: [ObligationResult]
        let silTraps: [String]?
        let error: String?
    }

    struct ObligationResult: Encodable {
        let id: String
        let kind: String
        let description: String
        let status: String
        let counterexample: String?
    }

    private struct PreparedContract: Sendable {
        let name: String
        let qualifiedName: String
        let path: String
        let line: Int
        let tier: ProofStrengthTier
        let unit: BitVecVCGen.GeneratedUnit?
        let error: String?
    }

    private struct PreparedBatch: Sendable {
        let readErrors: [(path: String, reason: String)]
        let emittedTargets: [(path: String, content: String)]
        let contracts: [PreparedContract]
        let callSiteViolations: [CallSiteViolation]
    }

    private static func deepPrepared(
        _ source: String,
        path: String,
        extraShadows: Set<String>
    ) -> [PreparedContract] {
        DeepEngine.contractsForCLI(in: source, extraShadows: extraShadows).map {
            PreparedContract(
                name: $0.name,
                qualifiedName: $0.qualifiedName,
                path: path,
                line: $0.line,
                tier: .tier1RangeBounds,
                unit: $0.unit,
                error: $0.error
            )
        }
    }

    func run() async throws {
        let cwd = FileManager.default.currentDirectoryPath
        let roots = paths.isEmpty ? ["."] : paths
        guard ["auto", "deep", "swiftsyntax"].contains(engine) else {
            write(
                "fcheck verify: invalid --engine `\(engine)` (expected `auto`, `deep`, or `swiftsyntax`)\n",
                to: .standardError
            )
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        if let missing = roots.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
            write("fcheck verify: no such file or directory: \(missing)\n", to: .standardError)
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        let files = roots.flatMap { Self.swiftFiles($0, root: cwd) }
        let silByFile = auditSil ? try await captureSILByFile(files) : [:]
        let emitLeanOpt = emitLean
        let emitLeanProjectOpt = emitLeanProject
        let emitRocqOpt = emitRocq
        let emitChecksOpt = emitChecks
        let modName = moduleName
        let engineMode = engine
        let runCallSiteAudit = !noSolve && solver == "aemiformal"

        // Report #20 §2: run ALL SwiftSyntax parsing, contract scanning, operator folding, VC
        // generation, artifact emission, AND syntax-tree deallocation on the 32 MB worker pool so
        // no `RawSyntaxArena.__deallocating_deinit` or recursive `foldAll` ever touches a 544 KB
        // cooperative async task thread!
        let batch: PreparedBatch = SafeSwiftParser.runOnLargeStack {
            var scans: [SpecScan] = []
            var parsedSources: [(path: String, tree: SourceFileSyntax)] = []
            var deepSources: [(path: String, src: String)] = []
            var readErrors: [(path: String, reason: String)] = []
            for file in files {
                do {
                    let bytes = try BoundedFileReader.read(path: file, cap: 16 << 20)
                    let src = String(decoding: bytes, as: UTF8.self)
                    if engineMode == "deep" {
                        deepSources.append((path: file, src: src))
                        continue
                    }
                    switch SafeSwiftParser.parse(source: src, rejectSyntaxErrors: true) {
                    case .parsed(let tree):
                        parsedSources.append((path: file, tree: tree))
                        scans.append(SpecScan(path: file, source: tree))
                    case .nestingLimitExceeded(let reason):
                        if engineMode == "auto", reason != SafeSwiftParser.syntaxErrorsReason {
                            deepSources.append((path: file, src: src))
                        } else {
                            readErrors.append((path: file, reason: reason))
                        }
                    }
                } catch {
                    readErrors.append((path: file, reason: "\(error)"))
                }
            }
            var deepShadows: Set<String> = []
            var deepUnannotated: [UnannotatedCallable] = []
            for entry in deepSources {
                let scanned = DeepEngine.scanCorpusShadows(in: entry.src)
                deepShadows.formUnion(scanned.shadowedBuiltins)
                deepUnannotated.append(contentsOf: scanned.unannotatedCallables)
            }
            let catalog = SpecScan.catalog(
                from: scans,
                extraShadowedBuiltins: deepShadows,
                extraUnannotatedCallables: deepUnannotated
            )
            var allShadows = deepShadows.union(catalog.shadowedBuiltins)
            for names in catalog.shadowedBuiltinsByScope.values {
                allShadows.formUnion(names)
            }
            var deepContracts: [PreparedContract] = []
            for entry in deepSources {
                deepContracts += Self.deepPrepared(entry.src, path: entry.path, extraShadows: allShadows)
            }
            if !deepContracts.isEmpty,
                emitLeanOpt != nil || emitLeanProjectOpt != nil || emitRocqOpt != nil || emitChecksOpt != nil
            {
                let firstPath = deepContracts[0].path
                readErrors.append(
                    (
                        path: firstPath,
                        reason:
                            "deep engine does not support --emit-lean, --emit-lean-project, --emit-rocq, or --emit-checks; use --emit-smt2"
                    )
                )
            }
            let verifiable = catalog.contracts.filter(\.hasExplicitSpec)
            var targets: [(path: String, content: String)] = []
            if let leanFile = emitLeanOpt {
                targets.append((leanFile, SpecLowering.emitLean(moduleName: modName, contracts: verifiable)))
            }
            if let leanDir = emitLeanProjectOpt {
                for (name, body) in SpecLowering.emitLeanProject(moduleName: modName, contracts: verifiable).files
                    .sorted(by: { $0.key < $1.key })
                {
                    targets.append((leanDir + "/" + name, body))
                }
            }
            if let rocqFile = emitRocqOpt {
                targets.append((rocqFile, SpecLowering.emitRocq(moduleName: modName, contracts: verifiable)))
            }
            if let checksFile = emitChecksOpt {
                let text = SpecLowering.emitSwiftChecks(
                    moduleImport: modName,
                    suiteName: "\(modName)ContractChecksTests",
                    contracts: verifiable
                )
                targets.append((checksFile, text))
            }
            var prepared: [PreparedContract] = []
            prepared.reserveCapacity(verifiable.count)
            for contract in verifiable {
                let tier = ProofTierClassifier.classify(contract, catalog: catalog)
                do {
                    let unit = try BitVecVCGen.generate(for: contract, catalog: catalog)
                    prepared.append(
                        PreparedContract(
                            name: contract.name,
                            qualifiedName: contract.qualifiedName,
                            path: contract.path,
                            line: contract.line,
                            tier: tier,
                            unit: unit,
                            error: nil
                        )
                    )
                } catch {
                    prepared.append(
                        PreparedContract(
                            name: contract.name,
                            qualifiedName: contract.qualifiedName,
                            path: contract.path,
                            line: contract.line,
                            tier: tier,
                            unit: nil,
                            error: "\(error)"
                        )
                    )
                }
            }
            prepared += deepContracts
            let callSiteViolations =
                runCallSiteAudit
                ? CallSitePreconditionAudit.audit(sources: parsedSources, catalog: catalog)
                : []
            return PreparedBatch(
                readErrors: readErrors,
                emittedTargets: targets,
                contracts: prepared,
                callSiteViolations: callSiteViolations
            )
        }

        var anyFailed = !batch.readErrors.isEmpty || !batch.callSiteViolations.isEmpty
        for err in batch.readErrors {
            write(
                "\(err.path):1:1: error: [verify-unreadable] cannot read source file: \(err.reason)\n",
                to: .standardError
            )
        }
        for target in batch.emittedTargets {
            anyFailed = try emitOrCheck(target.content, at: target.path) || anyFailed
        }
        var results: [FunctionResult] = []
        var smtFiles: [String: String] = [:]
        var verifyStats = VerifyStats(callSiteViolations: batch.callSiteViolations.count)

        for contract in batch.contracts {
            verifyStats.totalFunctions += 1
            verifyStats.record(tier: contract.tier)
            let silTraps: [String]? =
                if auditSil, let funcs = silByFile[contract.path],
                    let matched = SILParser.find(functionName: contract.name, in: funcs)
                {
                    matched.trapSites.map { "\($0.block): \($0.message)" }
                } else {
                    nil
                }
            if let unit = contract.unit {
                smtFiles["\(contract.name).smt2"] = unit.combinedSMT2
                let (obResults, fnFailed, isVacuous) = try await evaluateObligations(unit.obligations)
                if fnFailed { anyFailed = true }
                if isVacuous {
                    verifyStats.vacuous += 1
                    verifyStats.failed += 1
                } else if fnFailed {
                    verifyStats.failed += 1
                } else if !noSolve {
                    verifyStats.proved += 1
                }
                results.append(
                    FunctionResult(
                        function: contract.qualifiedName,
                        path: contract.path,
                        line: contract.line,
                        tier: contract.tier.label,
                        status: isVacuous ? "vacuous" : (fnFailed ? "failed" : (noSolve ? "generated" : "proved")),
                        obligations: obResults,
                        silTraps: silTraps,
                        error: nil
                    )
                )
            } else {
                anyFailed = true
                verifyStats.unsupported += 1
                results.append(
                    FunctionResult(
                        function: contract.qualifiedName,
                        path: contract.path,
                        line: contract.line,
                        tier: contract.tier.label,
                        status: "unsupported",
                        obligations: [],
                        silTraps: silTraps,
                        error: contract.error
                    )
                )
            }
        }

        if let smtDir = emitSmt2 {
            for (name, content) in smtFiles.sorted(by: { $0.key < $1.key }) {
                anyFailed = try emitOrCheck(content, at: smtDir + "/" + name) || anyFailed
            }
        }
        report(results, callSiteViolations: batch.callSiteViolations, stats: verifyStats)
        if anyFailed { throw ExitCode(ExitStatus.findings.rawValue) }
    }

    private func evaluateObligations(
        _ obligations: [ProofObligation]
    ) async throws -> (results: [ObligationResult], failed: Bool, vacuous: Bool) {
        if noSolve {
            let generated = obligations.map {
                ObligationResult(
                    id: $0.id,
                    kind: $0.kind.rawValue,
                    description: $0.description,
                    status: "generated",
                    counterexample: nil
                )
            }
            return (generated, false, false)
        }
        var results: [ObligationResult] = []
        var failed = false
        var vacuous = false
        for ob in obligations {
            // Honest proof accounting: once preconditions prove UNSAT (`spec-vacuous-requires`), do NOT
            // mark downstream `false => ensures` obligations as `"proved"`!
            if vacuous {
                results.append(
                    ObligationResult(
                        id: ob.id,
                        kind: ob.kind.rawValue,
                        description: ob.description,
                        status: "vacuous-skipped",
                        counterexample: "skipped because preconditions are unsatisfiable"
                    )
                )
                continue
            }
            let outcome = try await solve(ob)
            if outcome.status != "proved" {
                failed = true
                if ob.kind == .nonVacuity {
                    vacuous = true
                }
            }
            results.append(outcome)
        }
        return (results, failed, vacuous)
    }

    private func emitOrCheck(_ content: String, at path: String) throws -> Bool {
        if checkGenerated {
            let existing = (try? Data(contentsOf: URL(fileURLWithPath: path))).map {
                String(decoding: $0, as: UTF8.self)
            }
            if existing != content {
                write("fcheck verify: generated file out of date: \(path)\n", to: .standardError)
                return true
            }
            return false
        }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        if !quiet { write("fcheck verify: wrote \(path)\n", to: .standardError) }
        return false
    }

    private func solve(_ obligation: ProofObligation) async throws -> ObligationResult {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fcheck-vc-\(UUID().uuidString).smt2")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data(obligation.smt2.utf8).write(to: tmp)
        let seconds = max(1, timeoutSeconds)
        do {
            switch try await ProofCLISupport.runSMTSolver(solver, file: tmp.path, timeout: .seconds(seconds + 5)) {
            case .completed(_, let stdout, let stderr):
                let lines = stdout.split(whereSeparator: \.isNewline).map { ProofCLISupport.trimHorizontal($0) }
                let verdict = lines.first ?? ""
                if verdict == obligation.expected {
                    return ObligationResult(
                        id: obligation.id,
                        kind: obligation.kind.rawValue,
                        description: obligation.description,
                        status: "proved",
                        counterexample: nil
                    )
                }
                let model = lines.dropFirst().joined(separator: "\n")
                let detail =
                    verdict == "sat" && obligation.expected == "unsat"
                    ? (model.isEmpty ? "counterexample found (sat)" : model)
                    : (verdict.isEmpty ? stderr : "got `\(verdict)`, expected `\(obligation.expected)`")
                return ObligationResult(
                    id: obligation.id,
                    kind: obligation.kind.rawValue,
                    description: obligation.description,
                    status: "failed",
                    counterexample: detail
                )
            case .timedOut:
                return ObligationResult(
                    id: obligation.id,
                    kind: obligation.kind.rawValue,
                    description: obligation.description,
                    status: "timeout",
                    counterexample: "timed out after \(seconds)s"
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            write("fcheck verify: cannot run solver `\(solver)`: \(error)\n", to: .standardError)
            throw ExitCode(ExitStatus.internalFailure.rawValue)
        }
    }

    private func report(
        _ results: [FunctionResult],
        callSiteViolations: [CallSiteViolation],
        stats verifyStats: VerifyStats
    ) {
        if format == "json" {
            struct Report: Encodable {
                let schemaVersion = 1
                let tool = ToolInfo.name
                let version = ToolInfo.version
                let solver: String
                let stats: VerifyStats
                let functions: [FunctionResult]
                let callSiteViolations: [CallSiteViolation]
            }
            let data =
                (try? ProofCLISupport.encodePrettyJSON(
                    Report(
                        solver: solver,
                        stats: verifyStats,
                        functions: results,
                        callSiteViolations: callSiteViolations
                    )
                )) ?? Data()
            write(String(decoding: data, as: UTF8.self) + "\n", to: .standardOutput)
            return
        }
        for fn in results {
            if let error = fn.error {
                write(
                    "\(fn.path):\(fn.line):1: error: [verify-unsupported] \(fn.function): \(error)\n",
                    to: .standardOutput
                )
                continue
            }
            for ob in fn.obligations
            where ob.status != "proved" && ob.status != "generated" && ob.status != "vacuous-skipped" {
                let tag = ob.kind == ProofObligation.Kind.nonVacuity.rawValue ? "spec-vacuous-requires" : ob.kind
                let extra = ob.counterexample.map { " — \($0.replacing("\n", with: " "))" } ?? ""
                write(
                    "\(fn.path):\(fn.line):1: error: [\(tag)] \(fn.function): \(ob.description)\(extra)\n",
                    to: .standardOutput
                )
            }
        }
        for violation in callSiteViolations {
            write(
                "\(violation.path):\(violation.line):1: error: [call-site-precondition] \(violation.caller): call `\(violation.callExpression)` violates `\(violation.callee)` requires `\(violation.clause)`\n",
                to: .standardOutput
            )
        }
        let proved = results.count { $0.status == "proved" }
        let failed = results.count { $0.status != "proved" && $0.status != "generated" }
        if !quiet {
            let csNote = callSiteViolations.isEmpty ? "" : ", \(callSiteViolations.count) call-site violation(s)"
            write(
                "fcheck verify: \(results.count) function(s), \(proved) proved, \(failed) failed\(csNote)\n",
                to: .standardError
            )
            if stats {
                write("fcheck verify: \(verifyStats.summary)\n", to: .standardError)
            }
        }
    }

    private func captureSILByFile(_ files: [String]) async throws -> [String: [SILFunction]] {
        let env = BoundedProcess.environment(.scrubbedAdding([]), source: ProcessInfo.processInfo.environment)
        var out: [String: [SILFunction]] = [:]
        for file in files {
            let result = try? await BoundedProcess.run(
                "/usr/bin/env",
                ["swiftc", "-emit-sil", "-O", "-parse-as-library", file],
                directory: FileManager.default.currentDirectoryPath,
                environment: env,
                timeout: .seconds(max(1, timeoutSeconds)),
                outputLimit: ProofCLISupport.outputLimit
            )
            if let result, result.exitStatus == 0 {
                out[file] = SILParser.parse(result.standardOutputText)
            }
        }
        return out
    }

    private static func swiftFiles(_ path: String, root: String) -> [String] {
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        if type == .typeDirectory {
            return SourceDiscovery.swiftFiles(under: path) { SourcePath.escapes($0, root: root) }
        }
        guard path.hasSuffix(".swift"), !SourcePath.escapes(path, root: root) else { return [] }
        return [path]
    }
}
