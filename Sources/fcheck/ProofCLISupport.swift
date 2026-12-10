import AemiIO
import AemiJSON
import ProcessSupport

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Shared SMT solver execution and deterministic JSON serialization helpers for `fcheck proofs` and `fcheck verify`.
enum ProofCLISupport {
    static let outputLimit = 64 << 20

    static func encodePrettyJSON<T: Encodable>(_ value: T) throws -> Data {
        var encoder = AemiJSON.JSONEncoder()
        encoder.prettyPrinted = true
        encoder.options.keyOrder = .sorted
        return try encoder.encode(value)
    }

    static func trimHorizontal(_ s: Substring) -> String {
        let start = s.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" })
        return String(start.reversed().drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" }).reversed())
    }

    enum SolverRunResult {
        case completed(status: Int32, stdout: String, stderr: String)
        case timedOut(Duration)
    }

    static func runCommand(
        _ command: String,
        arguments: [String],
        timeout: Duration
    ) async throws -> SolverRunResult {
        let env = BoundedProcess.environment(.scrubbedAdding([]), source: ProcessInfo.processInfo.environment)
        do {
            let result = try await BoundedProcess.run(
                "/usr/bin/env",
                [command] + arguments,
                directory: FileManager.default.currentDirectoryPath,
                environment: env,
                timeout: timeout,
                outputLimit: outputLimit
            )
            return .completed(
                status: result.exitStatus,
                stdout: result.standardOutputText,
                stderr: result.standardErrorText
            )
        } catch .timedOut(_, let after) {
            return .timedOut(after)
        } catch .cancelled {
            throw CancellationError()
        }
    }

    static func runSMTSolver(
        _ solver: String,
        file: String,
        timeout: Duration
    ) async throws -> SolverRunResult {
        let seconds = max(1, Int(timeout.components.seconds))
        let args = solver == "z3" ? ["-smt2", "-T:\(seconds)", file] : [file]
        return try await runCommand(solver, arguments: args, timeout: timeout)
    }
}
