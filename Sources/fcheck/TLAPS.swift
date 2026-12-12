import AemiIO
import AnalyzerCLI
import ArgumentParser
import FCheckCore

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

struct TLAPS: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tlaps",
        abstract: "Discharge structured TLA+ proof obligations (TLAPS) in-process via AemiFormal."
    )

    @Argument(help: "Path to a TLA+ module containing structured THEOREM / PROOF blocks.")
    var path: String

    @Option(name: .long, help: "Bit-vector width used by the in-process FormalSAT SMT backend.")
    var bits = 16

    @Option(name: .long, help: "Worker tasks used to discharge obligations in parallel.")
    var workers = 1

    func run() async throws {
        guard FileManager.default.fileExists(atPath: path) else {
            write("\(ToolInfo.name): no such file: \(path)\n", to: .standardError)
            throw ExitCode(ExitStatus.usage.rawValue)
        }
        let source = try String(contentsOfFile: path, encoding: .utf8)
        let outcome =
            if workers > 1 {
                await AemiFormalEngine.checkTLAPSParallel(source: source, bitWidth: bits, workers: workers)
            } else {
                AemiFormalEngine.checkTLAPS(source: source, bitWidth: bits)
            }
        write("\(ToolInfo.name) tlaps: \(outcome.detail)\n", to: .standardOutput)
        if !outcome.allProved {
            throw ExitCode(ExitStatus.findings.rawValue)
        }
    }
}
