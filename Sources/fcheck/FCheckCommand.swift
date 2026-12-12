import AemiIO
import AnalyzerCLI
import AnalyzerConfiguration
public import ArgumentParser
import CorpusScan
import FCheckCore
import ProjectModel
import SourceCorpus

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Writes `text` to a descriptor, so stdout carries only the result.
func write(_ text: String, to stream: DescriptorWriter) {
    try? stream.write(text)
}

@main
struct FCheckCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: ToolInfo.name,
        abstract:
            "Models Swift code and checks it: UML class and state diagrams, TLA+ for TLC, reentrancy checks, and proof citations.",
        version: ToolInfo.version,
        subcommands: [
            Classes.self, States.self, TLA.self, TLAPS.self, LSP.self, Check.self, Facts.self, Proofs.self,
            Verify.self, Rules.self, Explain.self, MovedAnalyze.self,
        ]
    )
}

/// What every subcommand reads: analyzerkit's Input and Cache groups (ADR-0019), and the configuration they lead to.
struct CorpusOptions: ParsableArguments {
    /// The obligation checks fcheck had before 0.5 moved to arcleak: a configuration failure naming one of their keys
    /// or rules says where they went.
    static func movedHint(_ failure: String) -> String? {
        let moved = ["resources", "flush", "includeTests", "leak-on-exit", "replace-not-durable", "cut-then-decode"]
        guard moved.contains(where: failure.contains) else { return nil }
        return "fcheck's obligation checks moved to arcleak in fcheck 0.5: run `arcleak obligations`, with these keys "
            + "under `obligations` in .arcleak.json (https://github.com/g-cqd/arcleak/blob/main/docs/obligations.md)"
    }

    @OptionGroup(title: OptionGroupTitle.input) var input: InputOptions
    @OptionGroup(title: OptionGroupTitle.cache) var cache: CacheOptions

    /// The run's configuration: `--config` or the configuration directory's files, then the command line's regions.
    /// - Throws: `ExitCode` 78 for a configuration that cannot be read or is invalid, 64 for an unknown region.
    func configuration(verbose: Bool = false, quiet: Bool = false) throws -> Configuration {
        func note(_ line: String) { if !quiet { write(line + "\n", to: .standardError) } }
        for deprecation in input.deprecations { note(deprecation.message(tool: ToolInfo.name)) }
        let resolved: (configuration: Configuration, sources: SharedConfiguration.Resolved)
        do {
            resolved = try Configuration.resolve(
                explicit: input.config,
                currentDirectory: FileManager.default.currentDirectoryPath,
                analyzedPaths: input.paths
            )
        } catch {
            write("\(ToolInfo.name): \(error)\n", to: .standardError)
            if let hint = Self.movedHint("\(error)") { write("\(ToolInfo.name): note: \(hint)\n", to: .standardError) }
            throw ExitCode(ExitStatus.badConfiguration.rawValue)
        }
        if verbose { for line in resolved.sources.verboseLines(tool: ToolInfo.name) { note(line) } }
        var configuration = resolved.configuration
        // `--define` adds to the configuration's defines (ADR-0029).
        configuration.defines = Array(Set(configuration.defines).union(input.defines)).sorted()
        if input.includeRegions != nil || input.excludeRegions != nil {
            do {
                let given = try RegionSelection(include: input.includeRegions, exclude: input.excludeRegions)
                configuration.regions = RegionSelection(
                    include: input.includeRegions == nil ? configuration.regions.include : given.include,
                    exclude: input.excludeRegions == nil ? configuration.regions.exclude : given.exclude
                )
            } catch {
                write("\(ToolInfo.name): \(error)\n", to: .standardError)
                throw ExitCode(ExitStatus.usage.rawValue)
            }
        }
        return configuration
    }

    /// Loads the corpus, printing a one-line summary, any unreadable file and the classification notes to stderr.
    /// - Throws: `ExitCode` 64 for a path that does not exist or no Swift file under the paths, 70 when no file found
    ///   could be read or modelled (ADR-0018).
    func load(_ configuration: Configuration, verbose: Bool = false, quiet: Bool = false) async throws -> Corpus.Report
    {
        func note(_ line: String) { if !quiet { write(line + "\n", to: .standardError) } }
        if let missing = input.paths.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
            write("\(ToolInfo.name): no such file or directory: \(missing)\n", to: .standardError)
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        let current = FileManager.default.currentDirectoryPath
        let commandLine = PathFilter(input.excludePaths, root: current)
        // A path spelled inside the checkout that a link leads out of is not read (a committed link to /etc/passwd
        // handed over in a list of changed files).
        let escaping = Set(input.paths.filter { SourcePath.escapes($0, root: current) })
        for path in input.paths where escaping.contains(path) {
            write("\(ToolInfo.name): \(path) leads out of \(current) through a link; not read\n", to: .standardError)
        }
        let report: Corpus.Report
        do {
            report = try await Corpus.load(
                paths: input.paths.filter { !escaping.contains($0) },
                cache: cache.noCache ? nil : cacheLocation(),
                configuration: configuration,
                isExcluded: { commandLine.excludes($0) }
            )
        } catch let limit as JobLimits.Exceeded {
            write("\(ToolInfo.name): \(limit)\n", to: .standardError)
            throw ExitCode(ExitStatus.limitReached.rawValue)
        }
        for (path, reason) in report.unreadable.sorted(by: { $0.key < $1.key }) {
            write("\(ToolInfo.name): could not read \(path): \(reason)\n", to: .standardError)
        }
        for (path, reason) in report.degraded.sorted(by: { $0.key < $1.key }) {
            write("\(ToolInfo.name): \(path): \(reason)\n", to: .standardError)
        }
        if let cacheNote = report.cacheNote { note("\(ToolInfo.name): \(cacheNote)") }
        for issue in report.classificationIssues {
            note("\(ToolInfo.name): note: \(issue.message)")
            if verbose { for path in issue.paths { note("    \(path)") } }
        }
        note(
            "\(ToolInfo.name): \(report.facts.types.count) type(s) in \(report.fileCount) file(s); cache: "
                + "\(report.cacheHits) reused, \(report.fileCount - report.cacheHits) parsed"
        )
        guard report.fileCount > 0 else {
            write(
                "\(ToolInfo.name): no Swift files under \(input.paths.joined(separator: ", "))\n",
                to: .standardError
            )
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        let skipped = report.unreadable.count + report.degraded.count
        if RunOutcome.status(
            severities: [],
            strict: false,
            analyzedFileCount: report.fileCount - skipped,
            skippedFileCount: skipped
        )
            == .internalFailure
        {
            write("\(ToolInfo.name): no file could be read or modelled\n", to: .standardError)
            throw ExitCode(ExitStatus.internalFailure.rawValue)
        }
        return report
    }

    /// The facts, for the diagram commands.
    func load() async throws -> ModelFacts {
        try await load(try configuration()).facts
    }

    /// The cache's root (`--cache-path`, or the user cache directory) and the workspace the run serves (ADR-0011).
    func cacheLocation() -> CacheLocation {
        let environment = ProcessInfo.processInfo.environment
        let root =
            cache.cachePath.map(SourcePath.absolute)
            ?? CacheLocation.defaultRoot(
                tool: ToolInfo.name,
                environment: environment,
                home: environment["HOME"] ?? "/tmp"
            )
        let workspace =
            ProjectLayout.discover(paths: input.paths)?.root ?? SourcePath.absolute(input.paths.first ?? ".")
        return CacheLocation(root: root, workspace: workspace)
    }
}

/// Writes `files` under `directory`, creating it; the names are the keys.
func writeFiles(_ files: [String: String], to directory: String) throws {
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    for (name, text) in files.sorted(by: { $0.key < $1.key }) {
        try text.write(toFile: directory + "/" + name, atomically: true, encoding: .utf8)
        write("\(ToolInfo.name): wrote \(directory)/\(name)\n", to: .standardError)
    }
}

/// `fcheck analyze` until 0.5: the obligation checks, now `arcleak obligations`. Hidden; says where they went.
struct MovedAnalyze: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Moved: the obligation checks are `arcleak obligations` since fcheck 0.5.",
        shouldDisplay: false
    )

    @Argument(parsing: .allUnrecognized) var arguments: [String] = []

    func run() throws {
        write(
            "\(ToolInfo.name): `fcheck analyze` moved to arcleak in fcheck 0.5: run `arcleak obligations` with the same "
                + "options (https://github.com/g-cqd/arcleak/blob/main/docs/obligations.md)\n",
            to: .standardError
        )
        throw ExitCode(ExitStatus.usage.rawValue)
    }
}
