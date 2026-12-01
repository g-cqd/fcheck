import AemiJSON
import AnalyzerCLI
import ArgumentParser
import FCheckCore
import Foundation
import ProjectModel
import SourceCorpus
import SwiftParser
import SystemPackage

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
            facts["lean"] = try leanFacts(lean, names: names.sorted(), base: base)
        }
        if let tla = proofs.tla {
            facts["tla"] = Self.tlaFacts(tla, base: base)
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
            note("fcheck: recorded \(lock.statements.count) statement(s) in \(lockPath)")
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
    private func leanFacts(_ lean: ProofConfiguration.Lean, names: [String], base: String) throws -> ProofFacts {
        guard !names.isEmpty else { return ProofFacts() }
        let project = lean.project.hasPrefix("/") ? lean.project : base + "/" + lean.project
        let lake = lean.lake ?? "lake"
        if !noBuild {
            let build = try Self.execute(lake, ["build"], in: project)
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
        let run = try Self.execute(lake, ["env", "lean", program.path], in: project)
        let facts = LeanReport.facts(run.output)
        // A run that answered nothing did not get as far as the names: the imports failed.
        if !run.output.contains("FCHECK\t") {
            fail("Lean could not run the report in \(project):\n\(run.errors)\(run.output)", status: .internalFailure)
        }
        return facts
    }

    private static func tlaFacts(_ tla: ProofConfiguration.TLA, base: String) -> ProofFacts {
        var modules: [(name: String, text: String)] = []
        var configurations: [String] = []
        for path in tla.paths {
            let full = path.hasPrefix("/") ? path : base + "/" + path
            let files =
                full.hasSuffix(".tla")
                ? [full] : SourceDiscovery.files(under: full) { $0.hasSuffix(".tla") || $0.hasSuffix(".cfg") }
            for file in files {
                guard let bytes = try? BoundedFileReader.read(path: file, cap: 4 << 20) else { continue }
                let text = String(decoding: bytes, as: UTF8.self)
                if file.hasSuffix(".tla") {
                    let name = (file as NSString).lastPathComponent.replacingOccurrences(of: ".tla", with: "")
                    modules.append((name, text))
                } else {
                    configurations.append(text)
                }
            }
        }
        return TLANames.facts(modules: modules, configurations: configurations)
    }

    private static func swiftFiles(_ path: String, excluded: @escaping @Sendable (String) -> Bool) -> [String] {
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        if type == .typeDirectory { return SourceDiscovery.swiftFiles(under: path, isExcluded: excluded) }
        return path.hasSuffix(".swift") && !excluded(path) ? [path] : []
    }

    private static func execute(_ tool: String, _ arguments: [String], in directory: String) throws -> (
        status: Int32, output: String, errors: String
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        // stderr goes to a file and stdout to a pipe read to its end: neither can fill and block the child.
        let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("fcheck-\(UUID().uuidString).err")
        _ = FileManager.default.createFile(atPath: errorFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errorFile) }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = try FileHandle(forWritingTo: errorFile)
        try process.run()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: out, as: UTF8.self),
            String(decoding: (try? Data(contentsOf: errorFile)) ?? Data(), as: UTF8.self)
        )
    }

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
        Foundation.exit(status.rawValue)
    }
}
