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
#if canImport(Darwin)
    import Darwin
    private let processExit = Darwin.exit
#else
    import Glibc
    private let processExit = Glibc.exit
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

    @Option(help: "SMT solver command on PATH (default: z3).")
    var solver: String = "z3"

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
            fail("no such file or directory: \(missing)", status: .usage)
        }
        let files = roots.flatMap { Self.swiftFiles($0, root: cwd) }
        var contracts: [FunctionContract] = []
        for file in files {
            guard let bytes = try? BoundedFileReader.read(path: file, cap: 16 << 20) else { continue }
            contracts +=
                SpecScan(path: file, source: Parser.parse(source: String(decoding: bytes, as: UTF8.self))).contracts
        }

        var driftFound = false
        if let leanFile = emitLean {
            driftFound =
                try emitOrCheck(SpecLowering.emitLean(moduleName: moduleName, contracts: contracts), at: leanFile)
                || driftFound
        }
        if let leanDir = emitLeanProject {
            let project = SpecLowering.emitLeanProject(moduleName: moduleName, contracts: contracts)
            for (name, content) in project.files.sorted(by: { $0.key < $1.key }) {
                driftFound = try emitOrCheck(content, at: leanDir + "/" + name) || driftFound
            }
        }
        if let rocqFile = emitRocq {
            driftFound =
                try emitOrCheck(SpecLowering.emitRocq(moduleName: moduleName, contracts: contracts), at: rocqFile)
                || driftFound
        }
        if let checksFile = emitChecks {
            let checks = SpecLowering.emitSwiftChecks(
                moduleImport: moduleName,
                suiteName: "\(moduleName)ContractChecksTests",
                contracts: contracts
            )
            driftFound = try emitOrCheck(checks, at: checksFile) || driftFound
        }

        var results: [FunctionResult] = []
        var anyFailed = driftFound
        var smtFilesToWrite: [String: String] = [:]

        for contract in contracts {
            do {
                let unit = try BitVecVCGen.generate(for: contract)
                smtFilesToWrite["\(contract.name).smt2"] = unit.combinedSMT2
                var obResults: [ObligationResult] = []
                var fnFailed = false
                if !noSolve {
                    for ob in unit.obligations {
                        let outcome = try await solve(ob)
                        if outcome.status != "proved" { fnFailed = true }
                        obResults.append(outcome)
                    }
                } else {
                    obResults = unit.obligations.map {
                        ObligationResult(
                            id: $0.id,
                            kind: $0.kind.rawValue,
                            description: $0.description,
                            status: "generated",
                            counterexample: nil
                        )
                    }
                }
                if fnFailed { anyFailed = true }
                results.append(
                    FunctionResult(
                        function: contract.qualifiedName,
                        path: contract.path,
                        line: contract.line,
                        status: fnFailed ? "failed" : (noSolve ? "generated" : "proved"),
                        obligations: obResults,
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
                        error: "\(error)"
                    )
                )
            }
        }

        if let smtDir = emitSmt2 {
            for (name, content) in smtFilesToWrite.sorted(by: { $0.key < $1.key }) {
                anyFailed = try emitOrCheck(content, at: smtDir + "/" + name) || anyFailed
            }
        }
        report(results)
        if anyFailed { throw ExitCode(ExitStatus.findings.rawValue) }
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
        let args = solver == "z3" ? ["-smt2", "-T:\(seconds)", tmp.path] : [tmp.path]
        let environment = BoundedProcess.environment(.scrubbedAdding([]), source: ProcessInfo.processInfo.environment)
        do {
            let res = try await BoundedProcess.run(
                "/usr/bin/env",
                [solver] + args,
                directory: FileManager.default.currentDirectoryPath,
                environment: environment,
                timeout: .seconds(seconds + 5),
                outputLimit: 8 << 20
            )
            let lines = res.standardOutputText.split(whereSeparator: \.isNewline).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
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
                : (verdict.isEmpty ? res.standardErrorText : "got `\(verdict)`, expected `\(obligation.expected)`")
            return ObligationResult(
                id: obligation.id,
                kind: obligation.kind.rawValue,
                description: obligation.description,
                status: "failed",
                counterexample: detail
            )
        } catch .timedOut {
            return ObligationResult(
                id: obligation.id,
                kind: obligation.kind.rawValue,
                description: obligation.description,
                status: "timeout",
                counterexample: "timed out after \(seconds)s"
            )
        } catch .cancelled {
            throw CancellationError()
        } catch {
            fail("cannot run solver `\(solver)`: \(error)", status: .internalFailure)
        }
    }

    private func report(_ results: [FunctionResult]) {
        if format == "json" {
            struct Report: Encodable {
                let schemaVersion = 1; let tool = ToolInfo.name; let version = ToolInfo.version; let solver: String;
                let functions: [FunctionResult]
            }
            var encoder = AemiJSON.JSONEncoder()
            encoder.prettyPrinted = true
            encoder.options.keyOrder = .sorted
            let bytes = (try? encoder.encodeToBytes(Report(solver: solver, functions: results))) ?? []
            write(String(decoding: bytes, as: UTF8.self) + "\n", to: .standardOutput)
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

    private static func swiftFiles(_ path: String, root: String) -> [String] {
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        if type == .typeDirectory {
            return SourceDiscovery.swiftFiles(under: path) { candidate in
                SourcePath.escapes(candidate, root: root)
            }
        }
        guard path.hasSuffix(".swift"), !SourcePath.escapes(path, root: root) else { return [] }
        return [path]
    }

    private func fail(_ message: String, status: ExitStatus) -> Never {
        write("fcheck verify: \(message)\n", to: .standardError)
        processExit(status.rawValue)
    }
}
