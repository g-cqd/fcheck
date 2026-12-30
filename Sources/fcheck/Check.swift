import AemiIO
import AnalyzerCLI
import ArgumentParser
import CorpusScan
import FCheckCore
import ProjectModel
import ReportSupport
import SourceCorpus
import Summaries

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// `fcheck check`, on analyzerkit's shared option groups (ADR-0019): Input, Output, Rules, Cache, in that order.
struct Check: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract:
            "Reports a check of a member that an await, or a gap between locks, can invalidate before the write that relies on it."
    )

    @OptionGroup var corpus: CorpusOptions
    @OptionGroup(title: OptionGroupTitle.output) var output: OutputOptions
    @OptionGroup(title: OptionGroupTitle.rules) var rules: RuleOptions
    @OptionGroup(title: OptionGroupTitle.index) var index: IndexOptions

    func validate() throws {
        // Without a scope every finding is already reported, so there is nothing to promote (ADR-0028).
        if output.reportNewSince != nil, corpus.input.only.isEmpty, corpus.input.onlyFrom == nil {
            throw ValidationError("--report-new-since requires --only or --only-from")
        }
    }

    func run() async throws {
        if index.required {
            write(
                IndexOptions.missingIndex(ToolInfo.name, reason: "fcheck does not read the index store") + "\n",
                to: .standardError
            )
            throw ExitCode(ExitStatus.badConfiguration.rawValue)
        }
        if index.requested {
            // Accepted with the shared option group (ADR-0019), but never honoured: say so rather than run without it.
            let flag =
                index.indexStorePath != nil
                ? "--index-store-path" : index.indexStoreBuild ? "--index-store-build" : "--index-store"
            write(
                "\(ToolInfo.name): \(flag) has no effect, fcheck does not read the index store; "
                    + "its checks follow writes through the sources' own functions without it\n",
                to: .standardError
            )
            throw ExitCode(ExitStatus.badConfiguration.rawValue)
        }
        // Read before the analysis, so a bad path fails with 78 without the analysis cost.
        let newSince = try output.reportNewSince.map(loadBaseline)
        var configuration = try corpus.configuration(verbose: output.verbose, quiet: output.quiet)
        if let wanted = rules.rules {
            var ids: [RuleID] = []
            for name in wanted {
                guard let rule = RuleID(rawValue: name) else {
                    write(
                        "\(ToolInfo.name): no rule named \(name); `fcheck rules` lists them\n",
                        to: .standardError
                    )
                    throw ExitCode(ExitStatus.usage.rawValue)
                }
                ids.append(rule)
            }
            configuration.disable = RuleID.allCases.filter { !ids.contains($0) }
        }
        let started = ContinuousClock.now
        let loaded = try await corpus.load(configuration, verbose: output.verbose, quiet: output.quiet)
        // Warm-cache CheckThenAct (Program + Summaries) keyed by all modelled file fingerprints + conditions +
        // executorTests + build identity. Any file or configuration change misses and recomputes cleanly.
        let causal: CheckThenAct.Result
        let cacheLocation = corpus.cache.noCache ? nil : corpus.cacheLocation()
        let cacheKey: String? =
            if cacheLocation != nil,
                let identity = CacheIdentity.current(tool: ToolInfo.name, version: ToolInfo.version),
                loaded.fingerprints.count == loaded.paths.count
            {
                CorpusResultCache.key(
                    identity: identity,
                    pass: "check-then-act-v1",
                    salt:
                        "defines=\(configuration.conditions.defines.sorted());platforms=\(configuration.conditions.platforms.sorted());exec=\(configuration.executorTests.map { "\($0.protocol).\($0.requirement)" }.sorted())",
                    fileFingerprints: loaded.fingerprints
                )
            } else {
                nil
            }
        if let cacheLocation, let cacheKey,
            let cached = CorpusResultCache.load(
                CheckThenAct.Result.self,
                from: cacheLocation,
                pass: "check-then-act-v1",
                key: cacheKey
            )
        {
            causal = cached
        } else {
            // The check-then-act rules read the modelled files again in full (analyzerkit ADR-0034).
            let sources = loaded.paths.compactMap { path in
                (try? String(contentsOfFile: path, encoding: .utf8)).map { (path: path, source: $0) }
            }
            let needsLargeStack = sources.contains {
                SafeSwiftParser.scanMaxDepths(utf8: Array($0.source.utf8)).needsLargeStack
            }
            let safeSources = sources.filter {
                let d = SafeSwiftParser.scanMaxDepths(utf8: Array($0.source.utf8))
                return d.bracket <= SafeSwiftParser.maxSafeBracketDepth
                    && d.total <= SafeSwiftParser.maxSafeStructureDepth
                    && d.angle <= SafeSwiftParser.maxSafeAngleDepth
                    && d.preprocessor <= SafeSwiftParser.maxSafePreprocessorDepth
                    && d.maxChain <= SafeSwiftParser.maxSafeChainRun
            }
            let conditions = configuration.conditions
            let executorTests = configuration.executorTests
            causal = SafeSwiftParser.runOnLargeStack(ifDepthExceedsInline: needsLargeStack) {
                let program = Program(
                    sources: safeSources,
                    conditions: conditions,
                    executorTests: executorTests
                )
                return CheckThenAct.analyze(program)
            }
            if let cacheLocation, let cacheKey {
                CorpusResultCache.save(causal, to: cacheLocation, pass: "check-then-act-v1", key: cacheKey)
            }
        }
        if causal.inconclusive > 0 {
            note("\(ToolInfo.name): \(causal.inconclusive) method(s) with a write the analysis could not decide")
        }
        let hazardRules: [RuleID] = [.unguardedFpToIntCast, .nanComparison, .invalidShiftOrDiv, .lockHeldAcrossAwait]
        let extraFindings: [Finding]
        if hazardRules.contains(where: { configuration.isEnabled($0) }) {
            let hazardSources = loaded.paths.compactMap { path in
                (try? String(contentsOfFile: path, encoding: .utf8)).map { (path: path, source: $0) }
            }
            extraFindings = SafeSwiftParser.runOnLargeStack {
                SafetyHazardAnalysis.analyze(sources: hazardSources)
            }
        } else {
            extraFindings = []
        }
        let checked = CheckResult(
            loaded.facts,
            configuration: configuration,
            causal: causal.findings,
            extraFindings: extraFindings
        )
        var findings = checked.findings
        let root = RepositoryRoot.common(of: findings.map(\.path)) ?? RepositoryRoot.common(of: corpus.input.paths)
        let fingerprint = { (finding: Finding) in finding.fingerprint(root: root) }

        var promoted: Set<String> = []
        var baselineMatchesNothing = false
        if let scope = try scopedFiles() {
            let inScope = findings.filter { scope.contains($0.path) }
            let outOfScope = findings.filter { !scope.contains($0.path) }
            findings = inScope
            if let newSince {
                baselineMatchesNothing = NewSince.matchesNothing(
                    inScope + outOfScope,
                    in: newSince.fingerprints,
                    fingerprint: fingerprint
                )
                let promotion = NewSince.promote(
                    inScope: inScope,
                    outOfScope: outOfScope,
                    notIn: newSince.fingerprints,
                    fingerprint: fingerprint
                )
                findings = promotion.reported.sorted(by: Finding.ordered)
                promoted = promotion.promoted
            }
        }
        if let path = output.writeBaseline {
            do { try Baseline(findings: findings, root: root).write(to: path) } catch {
                write("\(ToolInfo.name): cannot write baseline \(path): \(error)\n", to: .standardError)
                throw ExitCode(ExitStatus.outputFailure.rawValue)
            }
            note("\(ToolInfo.name): wrote a baseline of \(findings.count) finding(s) to \(path)")
            return
        }
        var context = CheckReport.Context()
        if let path = output.baseline {
            (findings, context.baselined) = try loadBaseline(path).filter(findings, root: root)
        }
        var notes: [RunNote] = loaded.cacheNote.map { [RunNote(code: "cache", severity: "note", message: $0)] } ?? []
        let relative = output.relativeTo.map(SourcePath.canonical)
        func shown(_ path: String) -> String { relative.map { RepositoryRoot.relativize(path, to: $0) } ?? path }
        notes += loaded.classificationIssues.map { issue in
            RunNote(
                code: issue.code,
                severity: "note",
                message: issue.message,
                paths: issue.paths.map(shown),
                verbose: output.verbose
            )
        }
        if let path = output.reportNewSince {
            // Counted after --baseline, so the note states what the report shows.
            let count = findings.count { promoted.contains(fingerprint($0)) }
            for message in NewSince.notes(promoted: count, matchesNothing: baselineMatchesNothing, baseline: path) {
                notes.append(RunNote(code: "report-new-since", severity: "note", message: message))
                note(message)
            }
        }
        context.fileCount = loaded.fileCount
        context.cacheHits = loaded.cacheHits
        context.suppressed = checked.suppressed.count
        context.runNotes = notes
        context.skippedFiles =
            loaded.unreadable.keys.sorted().map { SkippedFile(path: shown($0), reason: .unreadable) }
            + loaded.degraded.keys.sorted().map { SkippedFile(path: shown($0), reason: .degraded) }
        var timings = loaded.timings
        timings["rules"] = Self.seconds(ContinuousClock.now - started) - timings.values.reduce(0, +)
        if output.timings { context.timings = timings }

        write(
            try CheckReport.render(
                findings,
                format: CheckReport.Format(rawValue: output.format.rawValue) ?? .xcode,
                root: root,
                relativeTo: relative,
                context: context
            ),
            to: .standardOutput
        )
        if output.timings {
            for (phase, seconds) in timings.sorted(by: { $0.key < $1.key }) {
                let scaled = (seconds * 1000).rounded()
                let ms = (scaled.isFinite && scaled >= -0x1p63 && scaled < 0x1p63) ? Int(scaled) : 0
                note("\(ToolInfo.name): timing: \(phase) \(ms) ms")
            }
        }
        let errors = findings.count { $0.severity == .error }
        let warnings = findings.count { $0.severity == .warning }
        // What narrowed the analysis, so exit 0 is read with it: a pull request controls the configuration and the
        // suppressions, and can turn rules off or exclude paths as well as fix code.
        let disabled = configuration.disable.count
        let excluded = configuration.exclude.count + corpus.input.excludePaths.count
        note(
            "\(ToolInfo.name): \(findings.count) finding(s) (\(errors) error(s), \(warnings) warning(s)); "
                + "\(checked.suppressed.count) suppressed, \(context.baselined) baselined"
                + (disabled + excluded > 0 ? "; coverage: \(disabled) rule(s) off, \(excluded) exclusion(s)" : "")
        )
        // ADR-0018: an error fails the run, a warning only under --strict, a note never.
        if RunOutcome.fails(findings.map(\.severity), strict: output.strict) {
            throw ExitCode(ExitStatus.findings.rawValue)
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    /// A line on stderr, unless `--quiet`.
    private func note(_ line: String) {
        if !output.quiet { write(line + "\n", to: .standardError) }
    }

    private func loadBaseline(_ path: String) throws -> Baseline {
        do { return try Baseline.load(from: path) } catch {
            write("\(ToolInfo.name): \(error)\n", to: .standardError)
            throw ExitCode(ExitStatus.badConfiguration.rawValue)
        }
    }

    private func scopedFiles() throws -> Set<String>? {
        var entries = corpus.input.only
        if let onlyFrom = corpus.input.onlyFrom {
            if onlyFrom == "-" {
                while let line = readLine() { entries.append(line) }
            } else {
                let text = try String(contentsOfFile: onlyFrom, encoding: .utf8)
                entries += text.split(whereSeparator: \.isNewline).map(String.init)
            }
        }
        return entries.isEmpty && corpus.input.onlyFrom == nil ? nil : Set(entries.map(SourcePath.canonical))
    }
}
