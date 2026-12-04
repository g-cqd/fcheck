import Foundation
import Testing

/// The limits THREAT_MODEL.md states for each untrusted input, exercised on the built `fcheck`: every row of its
/// inputs table names one of these tests.
@Suite(.serialized) struct HostileInputTests {
    private static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private static func executable() throws -> URL {
        let build = packageRoot.appending(path: ".build")
        let candidates = ["debug", "release"].map { build.appending(path: "\($0)/fcheck") }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
        func modified(_ url: URL) -> Date {
            (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.modificationDate]
                as? Date ?? .distantPast
        }
        return try #require(candidates.max { modified($0) < modified($1) }, "build fcheck first")
    }

    /// A fresh directory with `Sources/A.swift`, removed after `body`.
    private static func workspace(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "fcheck-hostile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "Sources"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("actor A {\n    var x = 0\n}\n".utf8).write(to: root.appending(path: "Sources/A.swift"))
        try body(root)
    }

    /// The exit status and standard error of `fcheck arguments` in `root`, with `environment` added to a minimal one.
    private static func run(
        _ arguments: [String],
        in root: URL,
        environment: [String: String] = [:]
    ) throws -> (status: Int32, errors: String) {
        let process = Process()
        process.executableURL = try executable()
        process.arguments = arguments
        process.currentDirectoryURL = root
        let base = ProcessInfo.processInfo.environment.filter { ["PATH", "HOME", "TMPDIR"].contains($0.key) }
        process.environment = base.merging(environment) { $1 }
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()  // nosemgrep: swift-read-whole-file-unbounded
        process.waitUntilExit()  // nosemgrep: swift-process-wait-without-deadline
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test func `more files than ANALYZER_MAX_FILES stop the run with 75, before any is read`() throws {
        try Self.workspace { root in
            try Data("struct B {}\n".utf8).write(to: root.appending(path: "Sources/B.swift"))
            let run = try Self.run(
                ["check", "--no-cache", "Sources"],
                in: root,
                environment: ["ANALYZER_MAX_FILES": "1"]
            )
            #expect(run.status == 75 && run.errors.contains("ANALYZER_MAX_FILES"))
        }
    }

    @Test func `more source than ANALYZER_MAX_BYTES stops the run with 75`() throws {
        try Self.workspace { root in
            let run = try Self.run(
                ["check", "--no-cache", "Sources"],
                in: root,
                environment: ["ANALYZER_MAX_BYTES": "8"]
            )
            #expect(run.status == 75 && run.errors.contains("ANALYZER_MAX_BYTES"))
        }
    }

    @Test func `a path inside the checkout that links outside it is not read`() throws {
        try Self.workspace { root in
            let outside = FileManager.default.temporaryDirectory.appending(path: "fcheck-outside-\(UUID().uuidString)")
            try Data("actor Secret {}\n".utf8).write(to: outside)
            defer { try? FileManager.default.removeItem(at: outside) }
            try FileManager.default.createSymbolicLink(
                atPath: root.appending(path: "Sources/Leak.swift").path,
                withDestinationPath: outside.path
            )
            let run = try Self.run(["check", "--no-cache", "Sources/A.swift", "Sources/Leak.swift"], in: root)
            #expect(run.errors.contains("Sources/Leak.swift leads out of") && run.errors.contains("1 file(s)"))
        }
    }

    @Test func `a proofs configuration cannot name a lake path or a project outside the checkout`() throws {
        try Self.workspace { root in
            try FileManager.default.createDirectory(at: root.appending(path: "lp"), withIntermediateDirectories: true)
            try Data("leanprover/lean4:v4.21.0\n".utf8).write(to: root.appending(path: "lp/lean-toolchain"))
            try Data("// @fc:proof realizes lean:M.t\nfunc t() {}\n".utf8).write(
                to: root.appending(path: "Sources/P.swift")
            )
            for configuration in [
                #"{"proofs": {"lean": {"project": "lp", "imports": ["M"], "lake": "./evil.sh"}}}"#,
                #"{"proofs": {"lean": {"project": "..", "imports": ["M"]}}}"#,
            ] {
                try Data(configuration.utf8).write(to: root.appending(path: ".fcheck.json"))
                #expect(try Self.run(["proofs", "Sources/P.swift"], in: root).status == 78, "\(configuration)")
            }
        }
    }

    @Test func `the summary names the rules the configuration turned off`() throws {
        try Self.workspace { root in
            try Data(#"{"disable": ["reentrancy"]}"#.utf8).write(to: root.appending(path: ".fcheck.json"))
            let run = try Self.run(["check", "--no-cache", "Sources"], in: root)
            #expect(run.errors.contains("coverage: 1 rule(s) off"))
        }
    }
}
