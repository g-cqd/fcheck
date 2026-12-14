import AemiIO
import AnalyzerCLI
import ArgumentParser
import FCheckCore

struct TLA: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tla",
        abstract: "A TLA+ model and TLC configuration of one type's state and methods."
    )

    @OptionGroup var corpus: CorpusOptions

    @Option(name: .long, help: "The type to model, qualified or simple.")
    var type: String

    @Option(name: .long, help: "Write <Type>Model.tla and .cfg into this directory; without it the module is printed.")
    var output: String?

    @Option(name: .long, help: "Concurrent callers in the model.")
    var callers = 2

    @Option(name: .long, help: "The largest integer an integer member takes.")
    var intMax = 2

    @Option(name: .long, help: "Interchangeable values for members of other types.")
    var opaque = 2

    @Flag(
        name: .long,
        help: "Emit Apalache Snowcat @type: annotations for symbolic SMT model checking (valid TLA+ comments)."
    )
    var apalacheTypes = false

    @Flag(name: .long, help: "Run the in-process AemiFormal TLC model checker on the emitted TLA+ model.")
    var check = false

    @Flag(name: .long, help: "Enable ample-set Partial-Order Reduction (POR) when checking with --check.")
    var por = false

    @Flag(name: .long, help: "Release expanded BFS layers every level to reduce RAM on large state spaces.")
    var frontierOnly = false

    @Option(name: .long, help: "Spill visited fingerprints and frontier metadata to mmap files inside this directory.")
    var diskSpill: String?

    @Option(
        name: .long,
        help: "Run unbounded in-process symbolic verification (bmc, inductive, kinduction, or ic3) on an invariant."
    )
    var symbolic: String?

    @Option(name: .long, help: "Invariant name to verify with --symbolic (defaults to TypeOK).")
    var invariant = "TypeOK"

    func run() async throws {
        let facts = try await corpus.load()
        var bounds = TLAModule.Bounds()
        bounds.callers = callers
        bounds.integerMaximum = intMax
        bounds.opaqueValues = opaque
        bounds.emitApalacheTypes = apalacheTypes
        guard let model = TLAModule.render(type: type, in: facts, bounds: bounds) else {
            throw ValidationError(
                "'\(type)' is not a type of this corpus, or none of its methods touch a mutable member."
            )
        }
        if !model.untypedForApalache.isEmpty {
            write(
                "\(ToolInfo.name): --apalache-types: Snowcat cannot type "
                    + model.untypedForApalache.joined(separator: ", ")
                    + " (an optional Bool or integer: its set mixes values with \"nil\"); emit without the flag for TLC\n",
                to: .standardError
            )
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        if let output {
            try writeFiles(["\(model.name).tla": model.module, "\(model.name).cfg": model.config], to: output)
        } else if !check && symbolic == nil {
            write(model.module, to: .standardOutput)
        }
        if check {
            let outcome = await AemiFormalEngine.checkTLA(
                specText: model.module,
                cfgText: model.config,
                usePOR: por,
                frontierOnly: frontierOnly,
                diskSpillDirectory: diskSpill
            )
            write(
                "\(ToolInfo.name) tla: \(outcome.detail) (\(outcome.distinctStates) states, \(outcome.transitionsChecked) transitions, diameter \(outcome.diameter), porReductions \(outcome.ampleReductions))\n",
                to: .standardError
            )
            if !outcome.passed { throw ExitCode(ExitStatus.findings.rawValue) }
        }
        if let mode = symbolic {
            let sym = AemiFormalEngine.checkTLASymbolic(
                specText: model.module,
                invariantName: invariant,
                mode: mode
            )
            write("\(ToolInfo.name) tla --symbolic \(mode): \(sym.detail)\n", to: .standardError)
            // H6: exit non-zero unless symbolic checking actually PROVED the invariant!
            if !sym.proved { throw ExitCode(ExitStatus.findings.rawValue) }
        }
    }
}
