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
        let bitsVal = bits
        let workersVal = workers
        // Report #15 §1: run TLAPS on an 8 MB dedicated stack thread when invoked from async CLI
        // so cooperative 512 KB task stacks never SIGBUS on deeply nested `~~~...` formulas!
        let outcome: AemiFormalEngine.TLAPSOutcome =
            if workersVal > 1 {
                await AemiFormalEngine.checkTLAPSParallel(source: source, bitWidth: bitsVal, workers: workersVal)
            } else {
                SafeSwiftParser.runOnLargeStack {
                    AemiFormalEngine.checkTLAPS(source: source, bitWidth: bitsVal)
                }
            }
        write("\(ToolInfo.name) tlaps: \(outcome.detail)\n", to: .standardOutput)
        if !outcome.allProved {
            throw ExitCode(ExitStatus.findings.rawValue)
        }
    }
}
