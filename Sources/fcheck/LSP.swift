import ArgumentParser
import FCheckCore

struct LSP: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lsp",
        abstract: "Run the JSON-RPC 2.0 Language Server for TLA+, PlusCal, TLAPS, and SMT-LIB 2 over stdio."
    )

    func run() {
        AemiFormalEngine.runLSPStdioLoop()
    }
}
