import AemiIO
import AemiJSON
import AnalyzerCLI
import ArgumentParser
import FCheckCore
import ProcessSupport
import ProjectModel
import SourceCorpus
import SwiftParser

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

    func run() async throws {
        let cwd = FileManager.default.currentDirectoryPath
        let roots = paths.isEmpty ? ["."] : paths
        if let missing = roots.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
            write("fcheck verify: no such file or directory: \(missing)\n", to: .standardError)
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        let files = roots.flatMap { Self.swiftFiles($0, root: cwd) }
        var scans: [SpecScan] = []
        var readErrors: [(path: String, reason: String)] = []
        for file in files {
            do {
                let bytes = try BoundedFileReader.read(path: file, cap: 16 << 20)
                let src = String(decoding: bytes, as: UTF8.self)
                let depths = SafeSwiftParser.scanMaxDepths(utf8: bytes)
                let needsLargeStack = depths.total > SafeSwiftParser.inlineStackSafeDepth
                switch SafeSwiftParser.parse(source: src) {
                case .parsed(let tree):
                    scans.append(
                        SafeSwiftParser.runOnLargeStack(ifDepthExceedsInline: needsLargeStack) {
                            SpecScan(path: file, source: tree)
                        }
                    )
                case .nestingLimitExceeded(let reason):
                    // Report #13: fail closed without crashing on deeply nested Swift syntax!
                    readErrors.append((path: file, reason: reason))
                }
            } catch {
                // F23: never silently drop unreadable or oversized files; report error and exit non-zero!
                readErrors.append((path: file, reason: "\(error)"))
            }
        }
        let catalog = SpecScan.catalog(from: scans)
        let verifiable = catalog.contracts.filter(\.hasExplicitSpec)
        let silByFile = auditSil ? try await captureSILByFile(files) : [:]

        var anyFailed = !readErrors.isEmpty
        for err in readErrors {
            write(
                "\(err.path):1:1: error: [verify-unreadable] cannot read source file: \(err.reason)\n",
                to: .standardError
            )
        }
        anyFailed = (try emitRequestedArtifacts(contracts: verifiable)) || anyFailed
        var results: [FunctionResult] = []
        var smtFiles: [String: String] = [:]

        for contract in verifiable {
            let silTraps: [String]? =
                if auditSil, let funcs = silByFile[contract.path],
                    let matched = SILParser.find(functionName: contract.name, in: funcs)
                {
                    matched.trapSites.map { "\($0.block): \($0.message)" }
                } else {
                    nil
                }
            do {
                let unit = try BitVecVCGen.generate(for: contract, catalog: catalog)
                smtFiles["\(contract.name).smt2"] = unit.combinedSMT2
                let (obResults, fnFailed) = try await evaluateObligations(unit.obligations)
                if fnFailed { anyFailed = true }
                results.append(
                    FunctionResult(
                        function: contract.qualifiedName,
                        path: contract.path,
                        line: contract.line,
                        status: fnFailed ? "failed" : (noSolve ? "generated" : "proved"),
                        obligations: obResults,
                        silTraps: silTraps,
                        error: nil
                    )
                )
            } catch {
                anyFailed = true
                results.append(
                    FunctionResult(
                        function: contract.qualifiedName,
                        path: contract.path,
                        line: contract.line,
                        status: "unsupported",
                        obligations: [],
                        silTraps: silTraps,
                        error: "\(error)"
                    )
                )
            }
        }

        if let smtDir = emitSmt2 {
            for (name, content) in smtFiles.sorted(by: { $0.key < $1.key }) {
                anyFailed = try emitOrCheck(content, at: smtDir + "/" + name) || anyFailed
            }
        }
        report(results)
        if anyFailed { throw ExitCode(ExitStatus.findings.rawValue) }
    }

    private func emitRequestedArtifacts(contracts: [FunctionContract]) throws -> Bool {
        var targets: [(String, String)] = []
        if let leanFile = emitLean {
            targets.append((leanFile, SpecLowering.emitLean(moduleName: moduleName, contracts: contracts)))
        }
        if let leanDir = emitLeanProject {
            for (name, body) in SpecLowering.emitLeanProject(moduleName: moduleName, contracts: contracts).files.sorted(
                by: { $0.key < $1.key })
            {
                targets.append((leanDir + "/" + name, body))
            }
        }
        if let rocqFile = emitRocq {
            targets.append((rocqFile, SpecLowering.emitRocq(moduleName: moduleName, contracts: contracts)))
        }
        if let checksFile = emitChecks {
            let text = SpecLowering.emitSwiftChecks(
                moduleImport: moduleName,
                suiteName: "\(moduleName)ContractChecksTests",
                contracts: contracts
            )
            targets.append((checksFile, text))
        }
        var drift = false
        for (path, content) in targets {
            drift = try emitOrCheck(content, at: path) || drift
        }
        return drift
    }

    private func evaluateObligations(_ obligations: [ProofObligation]) async throws -> ([ObligationResult], Bool) {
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
            return (generated, false)
        }
        var results: [ObligationResult] = []
        var failed = false
        for ob in obligations {
            let outcome = try await solve(ob)
            if outcome.status != "proved" { failed = true }
            results.append(outcome)
        }
        return (results, failed)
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

    private func report(_ results: [FunctionResult]) {
        if format == "json" {
            struct Report: Encodable {
                let schemaVersion = 1
                let tool = ToolInfo.name
                let version = ToolInfo.version
                let solver: String
                let functions: [FunctionResult]
            }
            let data = (try? ProofCLISupport.encodePrettyJSON(Report(solver: solver, functions: results))) ?? Data()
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
            for ob in fn.obligations where ob.status != "proved" && ob.status != "generated" {
                let extra = ob.counterexample.map { " — \($0.replacing("\n", with: " "))" } ?? ""
                write(
                    "\(fn.path):\(fn.line):1: error: [\(ob.kind)] \(fn.function): \(ob.description)\(extra)\n",
                    to: .standardOutput
                )
            }
        }
        let proved = results.count { $0.status == "proved" }
        let failed = results.count { $0.status != "proved" && $0.status != "generated" }
        if !quiet {
            write(
                "fcheck verify: \(results.count) function(s), \(proved) proved, \(failed) failed\n",
                to: .standardError
            )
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
