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

/// `fcheck proofs`: checks that the code and its formal statements cite each other. Each `// @fc:proof` directive must
/// name a statement its prover declares, resting on allowed axioms and unchanged since the lock; each required
/// statement must be cited.
struct Proofs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check the @fc:proof citations between Swift code and Lean or TLA+ statements."
    )

    @Argument(help: "Swift files or directories to read citations from (default: the current directory).")
    var paths: [String] = []

    @Option(
        help: ArgumentHelp("The configuration file (default: .fcheck.json found from the paths).", valueName: "file")
    )
    var config: String?

    @Option(help: "xcode or json.")
    var format: String = "xcode"

    @Flag(help: "A warning (a changed statement, a misplaced directive) fails the run too.")
    var strict = false

    @Flag(
        help: "Record the cited statements as they are now in .fcheck-proofs.json, after reading the code against them."
    )
    var writeLock = false

    @Flag(help: "Do not run `lake build` first: the Lean project is already built.")
    var noBuild = false

    @Flag(help: "Run the configured SMT solver (default: z3) on cited .smt2 specifications.")
    var verifySmt = false

    @Flag(help: "Run AemiFormal's pure-Swift TLA+ model checker (`aemiformal tlc`) on .tla + .cfg pairs.")
    var verifyTla = false

    @Option(
        help: ArgumentHelp(
            "Independently replay a Lean 4 `lean4export` file via `aemiformal lean-check`.",
            valueName: "file"
        )
    )
    var verifyLeanExport: String?

    @Option(help: ArgumentHelp("Write an auditable JSON verification receipt to this file.", valueName: "file"))
    var receipt: String?

    @Flag(help: "Nothing on stderr but errors.") var quiet = false

    func validate() throws {
        guard ["xcode", "json"].contains(format) else { throw ValidationError("--format is xcode or json") }
    }

    func run() async throws {
        let roots = paths.isEmpty ? ["."] : paths
        if let missing = roots.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
            fail("no such file or directory: \(missing)", status: .usage)
        }
        let configuration: Configuration
        do {
            configuration = try Configuration.resolve(
                explicit: config,
                currentDirectory: FileManager.default.currentDirectoryPath,
                analyzedPaths: roots
            ).configuration
        } catch {
            fail("\(error)", status: .badConfiguration)
        }
        guard let proofs = configuration.proofs else {
            fail("no `proofs` object in .fcheck.json: say where the statements are", status: .badConfiguration)
        }
        let base = configuration.root ?? FileManager.default.currentDirectoryPath

        // Citations.
        var annotations: [ProofAnnotation] = []
        var problems: [(path: String, line: Int, column: Int, message: String)] = []
        let filter = configuration.pathFilter
        for file in roots.flatMap({ Self.swiftFiles($0, excluded: { filter.excludes($0) }) }) {
            guard let bytes = try? BoundedFileReader.read(path: file, cap: 16 << 20) else { continue }
            let src = String(decoding: bytes, as: UTF8.self)
            let fileResult:
                (annotations: [ProofAnnotation], problems: [(path: String, line: Int, column: Int, message: String)]) =
                    SafeSwiftParser.runOnLargeStack {
                        switch SafeSwiftParser.parse(source: src) {
                        case .parsed(let tree):
                            let scan = ProofAnnotationScan(path: file, source: tree)
                            return (scan.annotations, scan.problems.map { (file, $0.line, $0.column, $0.message) })
                        case .nestingLimitExceeded(let reason):
                            return ([], [(file, 1, 1, "cannot parse file: \(reason)")])
                        }
                    }
            annotations += fileResult.annotations
            problems += fileResult.problems
        }

        // What the provers say about the names cited.
        var facts: [String: ProofFacts] = [:]
        var proverSummaries: [VerificationReceipt.ProverSummary] = []
        var extraFindings: [ProofFinding] = []
        if let lean = proofs.lean {
            let names = Set(annotations.filter { $0.prover == "lean" }.map(\.name))
                .union(proofs.require.filter { $0.hasPrefix("lean:") }.map { String($0.dropFirst(5)) })
            let (leanFactMap, toolchain) = try await leanFacts(lean, names: names.sorted(), base: base)
            facts["lean"] = leanFactMap
            proverSummaries.append(
                .init(
                    prover: "lean",
                    mode: "kernel",
                    toolchain: toolchain,
                    verificationPath: "lean-kernel",
                    statementsChecked: leanFactMap.declarations.count
                )
            )
        }
        if let rocq = proofs.rocq {
            let rocqFactMap = Self.rocqFacts(rocq, base: base)
            facts["rocq"] = rocqFactMap
            proverSummaries.append(
                .init(
                    prover: "rocq",
                    mode: "syntax",
                    verificationPath: "syntax-only",
                    statementsChecked: rocqFactMap.declarations.count
                )
            )
        }
        if let tla = proofs.tla {
            let tlaFactMap = Self.tlaFacts(tla, base: base)
            facts["tla"] = tlaFactMap
            if verifyTla || (tla.verify == true) {
                let (passed, tlaFindings) = try await verifyTLA(tla, base: base)
                extraFindings += tlaFindings
                proverSummaries.append(
                    .init(
                        prover: "tla",
                        mode: "model-checker",
                        toolchain: tla.checker ?? "aemiformal",
                        verificationPath: "explicit-bfs",
                        statementsChecked: tlaFactMap.declarations.count,
                        solverChecksPassed: passed
                    )
                )
            } else {
                proverSummaries.append(
                    .init(
                        prover: "tla",
                        mode: "syntax",
                        verificationPath: "syntax-only",
                        statementsChecked: tlaFactMap.declarations.count
                    )
                )
            }
        }
        if let exportPath = verifyLeanExport {
            let resolved = Self.confined(exportPath, base: base, key: "--verify-lean-export")
            let replayFindings = try await verifyLeanExportFile(resolved, allowedAxioms: proofs.axioms)
            extraFindings += replayFindings
            proverSummaries.append(
                .init(
                    prover: "lean-replay",
                    mode: "independent-kernel",
                    toolchain: "aemiformal",
                    verificationPath: "independent-lean-kernel",
                    statementsChecked: 1,
                    solverChecksPassed: replayFindings.isEmpty ? 1 : 0
                )
            )
        }
        if let smt2 = proofs.smt2 {
            let smtFiles = Self.readProofFiles(
                paths: smt2.paths,
                extensions: [".smt2"],
                base: base,
                key: "proofs.smt2.paths"
            )
            let modules = smtFiles.map {
                (URL(fileURLWithPath: $0.file).lastPathComponent.replacing(".smt2", with: ""), $0.text)
            }
            let smtFactMap = SMT2Names.facts(modules: modules)
            facts["smt2"] = smtFactMap

            let shouldRunSolver = verifySmt || (smt2.verify == true)
            if shouldRunSolver {
                let solverName = smt2.solver ?? "aemiformal"
                guard !solverName.contains("/"), !solverName.isEmpty else {
                    fail(
                        "proofs.smt2.solver is a command name (looked up on PATH), not a path: \(solverName)",
                        status: .badConfiguration
                    )
                }
                let citedStems = Set(
                    annotations.filter { $0.prover == "smt2" }.map {
                        String($0.name.split(separator: "!", maxSplits: 1).first ?? Substring($0.name))
                    }
                )
                var passedCount = 0
                for (file, text) in smtFiles {
                    let stem = URL(fileURLWithPath: file).lastPathComponent.replacing(".smt2", with: "")
                    guard citedStems.isEmpty || citedStems.contains(stem) else { continue }
                    let header = SMT2SpecHeader.parse(text)
                    let result = try await executeChecker(failurePrefix: "cannot run SMT solver `\(solverName)`") {
                        try await ProofCLISupport.runSMTSolver(solverName, file: file, timeout: smt2.timeout)
                    }
                    switch SMT2Verdict.evaluate(
                        output: result.output,
                        exitStatus: result.status,
                        header: header,
                        source: text,
                        requireNonVacuity: true
                    ) {
                    case .passed:
                        passedCount += 1
                    case .failed(let reason):
                        extraFindings.append(
                            ProofFinding(
                                rule: .proofSolverFailed,
                                message: "smt2:\(stem) failed \(solverName) verification: \(reason)",
                                path: file,
                                line: 1,
                                column: 1
                            )
                        )
                    }
                }
                proverSummaries.append(
                    .init(
                        prover: "smt2",
                        mode: "solver",
                        toolchain: solverName,
                        verificationPath: solverName == "aemiformal" ? "in-process-formalsat" : "external-solver",
                        statementsChecked: smtFactMap.declarations.count,
                        solverChecksPassed: passedCount
                    )
                )
            } else {
                proverSummaries.append(
                    .init(
                        prover: "smt2",
                        mode: "syntax",
                        statementsChecked: smtFactMap.declarations.count
                    )
                )
            }
        }

        let lockPath = base + "/" + ProofLock.fileName
        if writeLock {
            let lock = ProofCheck.lock(annotations: annotations, facts: facts)
            writeJSON(lock, to: lockPath, label: "lock")
            let declCount = lock.declarations?.count ?? 0
            note(
                "fcheck: recorded \(lock.statements.count) statement(s) and \(declCount) declaration(s) in \(lockPath)"
            )
        }
        let lock = (try? Data(contentsOf: URL(fileURLWithPath: lockPath))).flatMap {
            try? AemiJSON.JSONDecoder().decode(ProofLock.self, from: [UInt8]($0))
        }
        let findings =
            ProofCheck.findings(
                annotations: annotations,
                problems: problems,
                configuration: proofs,
                facts: facts,
                lock: lock
            ) + extraFindings
        let cwd = FileManager.default.currentDirectoryPath
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        let receiptRoot =
            annotations.allSatisfy({ $0.path.hasPrefix(basePrefix) }) ? base : cwd
        let receiptValue = VerificationReceipt.make(
            annotations: annotations,
            configuration: proofs,
            facts: facts,
            provers: proverSummaries,
            findings: findings,
            rootPath: receiptRoot
        )
        if let receiptPath = receipt {
            writeJSON(receiptValue, to: receiptPath, label: "receipt")
            note("fcheck: wrote verification receipt (\(receiptValue.status.rawValue)) to \(receiptPath)")
        }
        report(findings, annotations: annotations)
        // H5: under `--strict`, a `tainted` receipt (e.g. syntax-only prover like Rocq/TLA without
        // live execution) MUST exit non-zero!
        let failing =
            findings.contains { $0.severity == .error || (strict && $0.severity == .warning) }
            || (strict && receiptValue.status != .verified)
        if failing { throw ExitCode(ExitStatus.findings.rawValue) }
    }

    /// Runs the generated report program in the Lean project's environment.
    ///
    /// The project must pin an exact Lean release in `lean-toolchain`: a proof checked by whichever Lean a channel
    /// resolves to today is not the one checked tomorrow. Each `lake` run has a deadline and a scrubbed environment
    /// (``ProofConfiguration/Lean/timeoutSeconds``, ``ProofConfiguration/Lean/environment``).
    private func leanFacts(
        _ lean: ProofConfiguration.Lean,
        names: [String],
        base: String
    ) async throws -> (ProofFacts, String?) {
        guard !names.isEmpty else { return (ProofFacts(), nil) }
        // `.fcheck.json` is the project's, so a pull request's: what it names stays inside the project, and `lake` is
        // a command looked up on the scrubbed PATH, never a file the checkout provides.
        let project = Self.confined(lean.project, base: base, key: "proofs.lean.project")
        let toolchainPath = project + "/lean-toolchain"
        let toolchain = (try? BoundedFileReader.read(path: toolchainPath, cap: 4096))
            .map { String(decoding: $0, as: UTF8.self) }
        guard let toolchain else {
            fail("no \(toolchainPath): pin the Lean release the proofs are checked with", status: .badConfiguration)
        }
        guard let pinned = ProofConfiguration.Lean.pinnedRelease(toolchain: toolchain) else {
            fail(
                "\(toolchainPath) names no exact Lean release (a channel such as stable or nightly moves): "
                    + "pin one, as leanprover/lean4:v4.21.0",
                status: .badConfiguration
            )
        }
        let lake = lean.lake ?? "lake"
        guard !lake.contains("/"), !lake.isEmpty else {
            fail(
                "proofs.lean.lake is a command name (looked up on PATH), not a path: \(lake)",
                status: .badConfiguration
            )
        }
        if !noBuild {
            let build = try await execute(lake, ["build"], in: project, lean: lean)
            if build.status != 0 {
                fail("`lake build` failed in \(project):\n\(build.errors)", status: .internalFailure)
            }
        }
        let program = FileManager.default.temporaryDirectory.appendingPathComponent(
            "fcheck-proofs-\(UUID().uuidString).lean"
        )
        defer { try? FileManager.default.removeItem(at: program) }
        do {
            try Data(LeanReport.program(imports: lean.imports, names: names).utf8).write(to: program)
        } catch {
            fail("cannot write \(program.path): \(error)", status: .outputFailure)
        }
        let run = try await execute(lake, ["env", "lean", program.path], in: project, lean: lean)
        let facts = LeanReport.facts(run.output)
        // A run that answered nothing did not get as far as the names: the imports failed.
        if !run.output.contains("FCHECK\t") {
            fail("Lean could not run the report in \(project):\n\(run.errors)\(run.output)", status: .internalFailure)
        }
        return (facts, pinned)
    }

    private static func rocqFacts(_ rocq: ProofConfiguration.Rocq, base: String) -> ProofFacts {
        let modules = readProofFiles(
            paths: rocq.paths,
            extensions: [".v"],
            base: base,
            key: "proofs.rocq.paths"
        ).map { (URL(fileURLWithPath: $0.file).lastPathComponent.replacing(".v", with: ""), $0.text) }
        return RocqNames.facts(modules: modules)
    }

    private func writeJSON<T: Encodable>(_ value: T, to path: String, label: String) {
        do {
            try ProofCLISupport.encodePrettyJSON(value).write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            fail("cannot write \(label) \(path): \(error)", status: .outputFailure)
        }
    }

    private func verifyTLA(
        _ tla: ProofConfiguration.TLA,
        base: String
    ) async throws -> (passed: Int, findings: [ProofFinding]) {
        let checker = tla.checker ?? "aemiformal"
        guard !checker.contains("/"), !checker.isEmpty else {
            fail("proofs.tla.checker must be a command name on PATH, not a path: \(checker)", status: .badConfiguration)
        }
        let tlaFiles = Self.readProofFiles(paths: tla.paths, extensions: [".tla"], base: base, key: "proofs.tla.paths")
        var passed = 0
        var findings: [ProofFinding] = []
        let workers = max(1, tla.workers ?? 2)
        let checkDeadlock = !(tla.noDeadlock ?? false)

        for (file, specText) in tlaFiles {
            let stemPath = String(file.dropLast(4))
            let stem = URL(fileURLWithPath: stemPath).lastPathComponent
            let mainCfg = stemPath + ".cfg"
            if FileManager.default.fileExists(atPath: mainCfg) {
                let (ok, output) = try await runSingleTLA(
                    checker: checker,
                    specPath: file,
                    specText: specText,
                    cfgPath: mainCfg,
                    workers: workers,
                    checkDeadlock: checkDeadlock,
                    timeout: tla.timeout
                )
                if ok {
                    passed += 1
                } else {
                    findings.append(
                        ProofFinding(
                            rule: .proofSolverFailed,
                            message: "tla:\(stem) failed \(checker) model check: \(output)",
                            path: file,
                            line: 1,
                            column: 1
                        )
                    )
                }
            }
            let buggyCfg = stemPath + ".buggy.cfg"
            if FileManager.default.fileExists(atPath: buggyCfg) {
                let (ok, _) = try await runSingleTLA(
                    checker: checker,
                    specPath: file,
                    specText: specText,
                    cfgPath: buggyCfg,
                    workers: workers,
                    checkDeadlock: checkDeadlock,
                    timeout: tla.timeout
                )
                if ok {
                    findings.append(
                        ProofFinding(
                            rule: .proofSolverFailed,
                            message: "tla:\(stem) buggy control \(buggyCfg) unexpectedly passed (must fail)",
                            path: buggyCfg,
                            line: 1,
                            column: 1
                        )
                    )
                } else {
                    passed += 1
                }
            }
        }
        return (passed, findings)
    }

    private func runSingleTLA(
        checker: String,
        specPath: String,
        specText: String,
        cfgPath: String,
        workers: Int,
        checkDeadlock: Bool,
        timeout: Duration
    ) async throws -> (passed: Bool, detail: String) {
        if checker == "aemiformal" {
            guard let cfgText = try? String(contentsOfFile: cfgPath, encoding: .utf8) else {
                return (false, "cannot read \(cfgPath)")
            }
            let outcome = await AemiFormalEngine.checkTLA(
                specText: specText,
                cfgText: cfgText,
                workers: workers,
                checkDeadlock: checkDeadlock
            )
            return (outcome.passed, outcome.detail)
        }
        var args = ["tlc", specPath, cfgPath, "--workers", "\(workers)", "--json"]
        if !checkDeadlock { args.append("--no-deadlock") }
        let outcome = try await executeChecker(failurePrefix: "cannot run `\(checker)`") {
            try await ProofCLISupport.runCommand(checker, arguments: args, timeout: timeout)
        }
        return (outcome.status == 0, outcome.output)
    }

    private func verifyLeanExportFile(_ path: String, allowedAxioms: [String]) async throws -> [ProofFinding] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return [
                ProofFinding(
                    rule: .proofSolverFailed,
                    message: "cannot read Lean export file \(path)",
                    path: path,
                    line: 1,
                    column: 1
                )
            ]
        }
        let allowed = Set(allowedAxioms.filter { $0 != "sorryAx" })
        let outcome = await AemiFormalEngine.checkLeanExport(bytes: [UInt8](data), allowedAxioms: allowed)
        if outcome.passed { return [] }
        return [
            ProofFinding(
                rule: .proofSolverFailed,
                message: "independent Lean kernel replay failed: \(outcome.detail)",
                path: path,
                line: 1,
                column: 1
            )
        ]
    }

    private func executeChecker(
        failurePrefix: String,
        _ work: () async throws -> ProofCLISupport.SolverRunResult
    ) async throws -> (status: Int32, output: String) {
        do {
            switch try await work() {
            case .completed(let status, let stdout, let stderr):
                return (status, stdout.isEmpty ? stderr : stdout)
            case .timedOut(let after):
                return (124, "timed out after \(after)")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            fail("\(failurePrefix): \(error)", status: .internalFailure)
        }
    }

    /// `path` from the configuration, absolute, provided it stays inside `base` once links are resolved; the run
    /// exits 78 otherwise.
    private static func confined(_ path: String, base: String, key: String) -> String {
        let full = SourcePath.absolute(path, in: base)
        let root = SourcePath.canonical(base)
        guard full == root || full.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            write("\(ToolInfo.name): \(key) leads out of the project (\(path) is \(full))\n", to: .standardError)
            processExit(ExitStatus.badConfiguration.rawValue)
        }
        return full
    }

    private static func tlaFacts(_ tla: ProofConfiguration.TLA, base: String) -> ProofFacts {
        var modules: [(name: String, text: String)] = []
        var configurations: [String] = []
        for (file, text) in readProofFiles(
            paths: tla.paths,
            extensions: [".tla", ".cfg"],
            base: base,
            key: "proofs.tla.paths"
        ) {
            if file.hasSuffix(".tla") {
                modules.append((URL(fileURLWithPath: file).lastPathComponent.replacing(".tla", with: ""), text))
            } else {
                configurations.append(text)
            }
        }
        return TLANames.facts(modules: modules, configurations: configurations)
    }

    private static func readProofFiles(
        paths: [String],
        extensions: [String],
        base: String,
        key: String
    ) -> [(file: String, text: String)] {
        var result: [(file: String, text: String)] = []
        for path in paths {
            let full = confined(path, base: base, key: key)
            let files =
                extensions.contains(where: { full.hasSuffix($0) })
                ? [full]
                : SourceDiscovery.files(under: full) { f in extensions.contains(where: { f.hasSuffix($0) }) }
            for file in files {
                guard let bytes = try? BoundedFileReader.read(path: file, cap: 4 << 20) else { continue }
                result.append((file, String(decoding: bytes, as: UTF8.self)))
            }
        }
        return result
    }

    private static func swiftFiles(_ path: String, excluded: @escaping @Sendable (String) -> Bool) -> [String] {
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        if type == .typeDirectory { return SourceDiscovery.swiftFiles(under: path, isExcluded: excluded) }
        return path.hasSuffix(".swift") && !excluded(path) ? [path] : []
    }

    /// Runs `tool` (looked up on the scrubbed `PATH`) in `directory` with the project's deadline, at most
    /// ``outputLimit`` bytes kept of each stream, and only the scrubbed environment plus what the configuration names.
    private func execute(
        _ tool: String,
        _ arguments: [String],
        in directory: String,
        lean: ProofConfiguration.Lean
    ) async throws -> (status: Int32, output: String, errors: String) {
        let environment = BoundedProcess.environment(
            .scrubbedAdding(Set(["ELAN_HOME"] + (lean.environment ?? []))),
            source: ProcessInfo.processInfo.environment
        )
        do {
            let result = try await BoundedProcess.run(
                "/usr/bin/env",
                [tool] + arguments,
                directory: directory,
                environment: environment,
                timeout: lean.timeout,
                outputLimit: Self.outputLimit
            )
            if result.outputTruncated {
                fail(
                    "`\(tool) \(arguments.first ?? "")` wrote more than \(Self.outputLimit) bytes",
                    status: .internalFailure
                )
            }
            return (result.exitStatus, result.standardOutputText, result.standardErrorText)
        } catch .timedOut(_, let after) {
            fail(
                "`\(tool) \(arguments.joined(separator: " "))` in \(directory) ran past its \(after) deadline "
                    + "(proofs.lean.timeoutSeconds); it was stopped",
                status: .internalFailure
            )
        } catch .cancelled {
            throw CancellationError()
        } catch {
            fail("cannot run \(tool): \(error)", status: .internalFailure)
        }
    }

    /// The most each stream of a `lake` run keeps: a report of every cited name, with room to spare.
    private static let outputLimit = 64 << 20

    private func report(_ findings: [ProofFinding], annotations: [ProofAnnotation]) {
        if format == "json" {
            struct Report: Encodable {
                let schemaVersion = 1
                let tool = "fcheck"
                let version = ToolInfo.version
                let citations: [ProofAnnotation]
                let findings: [ProofFinding]
            }
            var encoder = AemiJSON.JSONEncoder()
            encoder.prettyPrinted = true
            encoder.options.keyOrder = .sorted
            let bytes = (try? encoder.encodeToBytes(Report(citations: annotations, findings: findings))) ?? []
            write(String(decoding: bytes, as: UTF8.self) + "\n", to: .standardOutput)
        } else {
            for finding in findings {
                let place = finding.path.map { "\($0):\(finding.line ?? 1):\(finding.column ?? 1): " } ?? ""
                write(
                    "\(place)\(finding.severity.rawValue): [\(finding.rule.rawValue)] \(finding.message)\n",
                    to: .standardOutput
                )
            }
        }
        let errors = findings.count { $0.severity == .error }
        let warnings = findings.count { $0.severity == .warning }
        note(
            "fcheck: \(annotations.count) citation(s), \(findings.count) finding(s) (\(errors) error(s), "
                + "\(warnings) warning(s))"
        )
    }

    private func note(_ line: String) {
        if !quiet { write(line + "\n", to: .standardError) }
    }

    private func fail(_ message: String, status: ExitStatus) -> Never {
        write("fcheck: \(message)\n", to: .standardError)
        processExit(status.rawValue)
    }
}
