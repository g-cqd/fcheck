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
            let scan = ProofAnnotationScan(
                path: file,
                source: Parser.parse(source: String(decoding: bytes, as: UTF8.self))
            )
            annotations += scan.annotations
            problems += scan.problems.map { (file, $0.line, $0.column, $0.message) }
        }

        // What the provers say about the names cited.
        var facts: [String: ProofFacts] = [:]
        if let lean = proofs.lean {
            let names = Set(annotations.filter { $0.prover == "lean" }.map(\.name))
                .union(proofs.require.filter { $0.hasPrefix("lean:") }.map { String($0.dropFirst(5)) })
            facts["lean"] = try await leanFacts(lean, names: names.sorted(), base: base)
        }
        if let tla = proofs.tla {
            facts["tla"] = Self.tlaFacts(tla, base: base)
        }
        if let smt2 = proofs.smt2 {
            facts["smt2"] = Self.smt2Facts(smt2, base: base)
        }

        let lockPath = base + "/" + ProofLock.fileName
        if writeLock {
            let lock = ProofCheck.lock(annotations: annotations, facts: facts)
            var encoder = AemiJSON.JSONEncoder()
            encoder.prettyPrinted = true
            encoder.options.keyOrder = .sorted
            do {
                try encoder.encode(lock).write(to: URL(fileURLWithPath: lockPath), options: .atomic)
            } catch {
                fail("cannot write \(lockPath): \(error)", status: .outputFailure)
            }
            let declCount = lock.declarations?.count ?? 0
            note(
                "fcheck: recorded \(lock.statements.count) statement(s) and \(declCount) declaration(s) in \(lockPath)"
            )
        }
        let lock = (try? Data(contentsOf: URL(fileURLWithPath: lockPath))).flatMap {
            try? AemiJSON.JSONDecoder().decode(ProofLock.self, from: [UInt8]($0))
        }
        let findings = ProofCheck.findings(
            annotations: annotations,
            problems: problems,
            configuration: proofs,
            facts: facts,
            lock: lock
        )
        report(findings, annotations: annotations)
        let failing = findings.contains { $0.severity == .error || (strict && $0.severity == .warning) }
        if failing { throw ExitCode(ExitStatus.findings.rawValue) }
    }

    /// Runs the generated report program in the Lean project's environment.
    ///
    /// The project must pin an exact Lean release in `lean-toolchain`: a proof checked by whichever Lean a channel
    /// resolves to today is not the one checked tomorrow. Each `lake` run has a deadline and a scrubbed environment
    /// (``ProofConfiguration/Lean/timeoutSeconds``, ``ProofConfiguration/Lean/environment``).
    private func leanFacts(_ lean: ProofConfiguration.Lean, names: [String], base: String) async throws -> ProofFacts {
        guard !names.isEmpty else { return ProofFacts() }
        // `.fcheck.json` is the project's, so a pull request's: what it names stays inside the project, and `lake` is
        // a command looked up on the scrubbed PATH, never a file the checkout provides.
        let project = Self.confined(lean.project, base: base, key: "proofs.lean.project")
        let toolchainPath = project + "/lean-toolchain"
        let toolchain = (try? BoundedFileReader.read(path: toolchainPath, cap: 4096))
            .map { String(decoding: $0, as: UTF8.self) }
        guard let toolchain else {
            fail("no \(toolchainPath): pin the Lean release the proofs are checked with", status: .badConfiguration)
        }
        guard ProofConfiguration.Lean.pinnedRelease(toolchain: toolchain) != nil else {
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
        return facts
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

    private static func smt2Facts(_ smt2: ProofConfiguration.SMT2, base: String) -> ProofFacts {
        let modules = readProofFiles(
            paths: smt2.paths,
            extensions: [".smt2"],
            base: base,
            key: "proofs.smt2.paths"
        ).map { (URL(fileURLWithPath: $0.file).lastPathComponent.replacing(".smt2", with: ""), $0.text) }
        return SMT2Names.facts(modules: modules)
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
