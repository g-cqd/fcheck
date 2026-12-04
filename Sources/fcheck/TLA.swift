import AnalyzerCLI
import ArgumentParser
import FCheckCore
import SystemPackage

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
        } else {
            write(model.module, to: .standardOutput)
        }
    }
}
