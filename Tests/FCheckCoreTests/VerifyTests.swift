import FCheckCore
import Foundation
import SwiftParser
import Testing

@Suite struct VerifyTests {
    private static func z3Path() -> String? {
        ["/opt/homebrew/bin/z3", "/usr/local/bin/z3", "/usr/bin/z3"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    private static func runZ3(_ smt2: String) throws -> (status: Int32, output: String) {
        let z3 = try #require(z3Path(), "z3 must be installed for SMT verification tests")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fcheck-test-\(UUID().uuidString).smt2")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data(smt2.utf8).write(to: tmp)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: z3)
        proc.arguments = ["-smt2", "-T:15", tmp.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func verifyAll(_ source: String) throws -> [(ob: ProofObligation, verdict: String, raw: String)] {
        let scan = SpecScan(path: "Sample.swift", source: Parser.parse(source: source))
        let contract = try #require(scan.contracts.first)
        let unit = try BitVecVCGen.generate(for: contract)
        var outcomes: [(ProofObligation, String, String)] = []
        for ob in unit.obligations {
            let res = try runZ3(ob.smt2)
            let first =
                res.output.split(whereSeparator: \.isNewline).first.map {
                    String($0).trimmingCharacters(in: .whitespaces)
                } ?? ""
            outcomes.append((ob, first, res.output))
        }
        return outcomes
    }

    @Test func `Z3 proves safeDiv trap-free and postconditions valid for all 2^128 Int64 inputs`() throws {
        let outcomes = try Self.verifyAll(
            """
            @Spec(
                requires: ["a >= 0", "b > 0"],
                ensures: ["result >= 0", "result <= a"]
            )
            func safeDiv(_ a: Int64, by b: Int64) -> Int64 {
                #proofAssert(b != 0)
                return a / b
            }
            """
        )
        #expect(outcomes.count == 5)  // non-vacuity, proofAssert, div trap-freedom, 2 ensures
        for (ob, verdict, raw) in outcomes {
            #expect(verdict == ob.expected, "obligation \(ob.id) failed: \(raw)")
        }
    }

    @Test func `Z3 proves bit-hack overflow-free UInt64 midpoint for all 2^128 pairs`() throws {
        let outcomes = try Self.verifyAll(
            """
            @Spec(
                ensures: ["result >= min(a, b)", "result <= max(a, b)"]
            )
            func midpoint(_ a: UInt64, _ b: UInt64) -> UInt64 {
                return (a & b) + ((a ^ b) >> 1)
            }
            """
        )
        #expect(outcomes.count >= 4)
        for (ob, verdict, raw) in outcomes {
            #expect(verdict == ob.expected, "obligation \(ob.id) failed: \(raw)")
        }
    }

    @Test func `Z3 proves clamp control flow and inout old(x) contract`() throws {
        let clampOutcomes = try Self.verifyAll(
            """
            @Spec(
                requires: "lo <= hi",
                ensures: ["result >= lo", "result <= hi"]
            )
            func clamp(_ x: Int64, lo: Int64, hi: Int64) -> Int64 {
                if x < lo {
                    return lo
                } else if x > hi {
                    return hi
                } else {
                    return x
                }
            }
            """
        )
        for (ob, verdict, raw) in clampOutcomes {
            #expect(verdict == ob.expected, "clamp \(ob.id) failed: \(raw)")
        }

        let inoutOutcomes = try Self.verifyAll(
            """
            @Spec(
                requires: "x < Int64.max",
                ensures: "x == old(x) + 1"
            )
            func bump(_ x: inout Int64) {
                x += 1
            }
            """
        )
        for (ob, verdict, raw) in inoutOutcomes {
            #expect(verdict == ob.expected, "bump \(ob.id) failed: \(raw)")
        }
    }

    @Test func `Z3 catches Int64.min divided by -1 overflow trap when only b != 0 is guarded`() throws {
        let outcomes = try Self.verifyAll(
            """
            @Spec(requires: "b != 0")
            func buggyDiv(_ a: Int64, _ b: Int64) -> Int64 {
                return a / b
            }
            """
        )
        let divCheck = try #require(outcomes.first { $0.ob.kind == .trapFreedom })
        #expect(divCheck.verdict == "sat", "Z3 must find Int64.min / -1 counterexample")
        #expect(divCheck.raw.contains("8000000000000000"))
    }

    @Test func `Z3 catches checked addition overflow, false postconditions, and vacuous preconditions`() throws {
        let overflow = try Self.verifyAll(
            """
            @Spec(ensures: "result >= a")
            func uncheckedAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
                return a + b
            }
            """
        )
        let addTrap = try #require(overflow.first { $0.ob.kind == .trapFreedom })
        #expect(addTrap.verdict == "sat")

        // Wrapping addition emits no overflow trap obligation, but `result >= a` still fails on wraparound!
        let wrapping = try Self.verifyAll(
            """
            @Spec(ensures: "result >= a")
            func wrappingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
                return a &+ b
            }
            """
        )
        #expect(wrapping.allSatisfy { $0.ob.kind != .trapFreedom })
        let post = try #require(wrapping.first { $0.ob.kind == .postcondition })
        #expect(post.verdict == "sat")

        // Vacuous precondition `x > 5 && x < 3` is rejected by the non-vacuity check!
        let vacuous = try Self.verifyAll(
            """
            @Spec(requires: ["x > 5", "x < 3"], ensures: "result == 999")
            func vacuous(_ x: Int64) -> Int64 {
                return x
            }
            """
        )
        let nonVac = try #require(vacuous.first { $0.ob.kind == .nonVacuity })
        #expect(nonVac.verdict == "unsat", "contradictory preconditions must fail non-vacuity check")
    }

    @Test func `combined SMT2 output validates directly through SMT2SpecHeader and SMT2Verdict with Z3`() throws {
        let scan = SpecScan(
            path: "Midpoint.swift",
            source: Parser.parse(
                source: """
                    @Spec(requires: "a <= b", ensures: ["result >= a", "result <= b"])
                    func orderedMid(_ a: UInt64, _ b: UInt64) -> UInt64 {
                        return a + ((b - a) >> 1)
                    }
                    """
            )
        )
        let unit = try BitVecVCGen.generate(for: try #require(scan.contracts.first))
        let header = SMT2SpecHeader.parse(unit.combinedSMT2)
        #expect(header.hasNonVacuityWitness)
        let res = try Self.runZ3(unit.combinedSMT2)
        let verdict = SMT2Verdict.evaluate(output: res.output, exitStatus: res.status, header: header)
        if case .passed(_, let nonVacuous) = verdict {
            #expect(nonVacuous)
        } else {
            Issue.record("combined SMT2 failed: \(verdict)")
        }
    }

    @Test func `unsupported Swift types fail closed rather than silently passing`() {
        let scan = SpecScan(
            path: "Unsupported.swift",
            source: Parser.parse(
                source: """
                    @Spec(ensures: "result == s")
                    func echo(_ s: String) -> String { return s }
                    """
            )
        )
        #expect(throws: VCGenError.self) {
            _ = try BitVecVCGen.generate(for: try #require(scan.contracts.first))
        }
    }

    @Test func `SpecLowering emits span-free Lean 4, Rocq, and deterministic Swift Testing checks`() {
        let sourceA = """
            @Spec(requires: "b != 0", ensures: "result <= a")
            func safeDiv(_ a: Int64, by b: Int64) -> Int64 { a / b }
            """
        let sourceB = "\n\n\n\n" + sourceA
        let contractsA = SpecScan(path: "A.swift", source: Parser.parse(source: sourceA)).contracts
        let contractsB = SpecScan(path: "A.swift", source: Parser.parse(source: sourceB)).contracts

        let leanA = SpecLowering.emitLean(moduleName: "MathSpec", contracts: contractsA)
        let leanB = SpecLowering.emitLean(moduleName: "MathSpec", contracts: contractsB)
        #expect(leanA == leanB, "Lean spec must be span-free and byte-identical when lines shift")
        #expect(leanA.contains("def safeDiv_pre (a : Int64) (b : Int64) : Prop"))
        #expect(leanA.contains("b ≠ 0"))

        let rocq = SpecLowering.emitRocq(moduleName: "MathSpec", contracts: contractsA)
        #expect(rocq.contains("Definition safeDiv_pre (a : Z) (b : Z) : Prop :="))
        #expect(rocq.contains("(b <> 0)."))

        let checks = SpecLowering.emitSwiftChecks(
            moduleImport: "MyLib",
            suiteName: "MyLibChecks",
            contracts: contractsA
        )
        #expect(checks.contains("@Suite struct MyLibChecks"))
        #expect(checks.contains("safeDiv(a, by: b)"))
        #expect(checks.contains("SplitMix64"))
    }

    @Test
    func
        `CLI fcheck verify proves valid Swift code, rejects buggy code, and feeds fcheck proofs --verify-smt --receipt`()
        throws
    {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let debugBin = packageRoot.appending(path: ".build/debug/fcheck")
        let releaseBin = packageRoot.appending(path: ".build/release/fcheck")
        let bin = FileManager.default.isExecutableFile(atPath: debugBin.path) ? debugBin : releaseBin
        try #require(FileManager.default.isExecutableFile(atPath: bin.path), "fcheck binary must be built")

        let root = FileManager.default.temporaryDirectory
            .appending(path: "fcheck-verify-cli-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "Sources"), withIntermediateDirectories: true)
        try Data("gitdir: none\n".utf8).write(to: root.appending(path: ".git"))

        let goodSwift = """
            @Proof(.realizes, .smt2("orderedMid"))
            @Spec(requires: "a <= b", ensures: ["result >= a", "result <= b"])
            func orderedMid(_ a: UInt64, _ b: UInt64) -> UInt64 {
                return a + ((b - a) >> 1)
            }
            """
        try Data(goodSwift.utf8).write(to: root.appending(path: "Sources/Math.swift"))

        func runCLI(_ args: [String]) throws -> (status: Int32, out: String, err: String) {
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = args
            proc.currentDirectoryURL = root
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (
                proc.terminationStatus, String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self)
            )
        }

        // 1. `fcheck verify` proves `orderedMid` and emits SMT2 + Lean + Rocq + Swift Testing checks.
        let goodRun = try runCLI([
            "verify", "Sources",
            "--emit-smt2", "Proofs/smt",
            "--emit-lean", "Proofs/Spec.lean",
            "--emit-rocq", "Proofs/Spec.v",
            "--emit-checks", "Tests/Checks.swift",
            "--format", "json",
        ])
        #expect(goodRun.status == 0, "stderr: \(goodRun.err)\nstdout: \(goodRun.out)")
        #expect(goodRun.out.contains("\"status\" : \"proved\""))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Proofs/smt/orderedMid.smt2").path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Proofs/Spec.lean").path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Proofs/Spec.v").path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Tests/Checks.swift").path))

        // 2. Feed the emitted `.smt2` straight into `fcheck proofs --verify-smt --receipt`!
        let configJSON = """
            {
              "proofs": {
                "smt2": { "paths": ["Proofs/smt"], "solver": "z3", "verify": true },
                "require": ["smt2:orderedMid"]
              }
            }
            """
        try Data(configJSON.utf8).write(to: root.appending(path: ".fcheck.json"))
        let proofsRun = try runCLI([
            "proofs", "Sources", "--write-lock", "--receipt", "Proofs/receipt.json", "--strict",
        ])
        #expect(proofsRun.status == 0, "stderr: \(proofsRun.err)\nstdout: \(proofsRun.out)")
        let receiptText = try String(contentsOf: root.appending(path: "Proofs/receipt.json"), encoding: .utf8)
        #expect(receiptText.contains("\"status\" : \"verified\""))
        #expect(receiptText.contains("\"mode\" : \"solver\""))

        // 3. Introduce an overflow bug in `Math.swift` — `fcheck verify` MUST fail with exit 1!
        let buggySwift = """
            @Spec(ensures: "result >= a")
            func brokenMid(_ a: UInt64, _ b: UInt64) -> UInt64 {
                return (a + b) >> 1
            }
            """
        try Data(buggySwift.utf8).write(to: root.appending(path: "Sources/Buggy.swift"))
        let badRun = try runCLI(["verify", "Sources/Buggy.swift"])
        #expect(badRun.status == 1)
        #expect(badRun.out.contains("trap-freedom"))

        // 4. Emit a full standard Lean 4 Lake project and verify --check-generated catches drift.
        let leanRun = try runCLI([
            "verify", "Sources/Math.swift", "--no-solve",
            "--emit-lean-project", "Proofs/lean-gen", "--module-name", "MathProof",
        ])
        #expect(leanRun.status == 0, "stderr: \(leanRun.err)")
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Proofs/lean-gen/lean-toolchain").path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Proofs/lean-gen/lakefile.toml").path))
        let leanText = try String(contentsOf: root.appending(path: "Proofs/lean-gen/MathProof.lean"), encoding: .utf8)
        #expect(leanText.contains("theorem orderedMid_spec"))
        #expect(leanText.contains("bv_decide"))

        let checkClean = try runCLI([
            "verify", "Sources/Math.swift", "--no-solve",
            "--emit-lean-project", "Proofs/lean-gen", "--module-name", "MathProof", "--check-generated",
        ])
        #expect(checkClean.status == 0)

        try Data("stale\n".utf8).write(to: root.appending(path: "Proofs/lean-gen/MathProof.lean"))
        let checkStale = try runCLI([
            "verify", "Sources/Math.swift", "--no-solve",
            "--emit-lean-project", "Proofs/lean-gen", "--module-name", "MathProof", "--check-generated",
        ])
        #expect(checkStale.status == 1)
    }

    @Test func `Z3 respects Swift operator precedence, if-expressions, guard, and inductive while loops`() throws {
        // In Swift, `|` and `+` share AdditionPrecedence (left-associative): `(1 | 2) + 1 == 4`, whereas C gives `1 | 3 == 3`.
        let precOutcomes = try Self.verifyAll(
            """
            @Spec(ensures: "result == 4")
            func swiftPrecedence() -> UInt64 {
                return 1 | 2 + 1
            }
            """
        )
        for (ob, verdict, raw) in precOutcomes {
            #expect(verdict == ob.expected, "precedence \(ob.id) failed: \(raw)")
        }

        // Swift `if` expression + `guard` early exit.
        let absOutcomes = try Self.verifyAll(
            """
            @Spec(requires: "x > Int64.min", ensures: "result >= 0")
            func safeAbs(_ x: Int64) -> Int64 {
                guard x != 0 else { return 0 }
                return if x < 0 { -x } else { x }
            }
            """
        )
        for (ob, verdict, raw) in absOutcomes {
            #expect(verdict == ob.expected, "safeAbs \(ob.id) failed: \(raw)")
        }

        // Inductive `while` loop with `#loopInvariant(_, decreases:)` proved for ALL limit ∈ 0...Int64.max!
        let loopOutcomes = try Self.verifyAll(
            """
            @Spec(requires: "limit >= 0", ensures: "result == limit")
            func countUp(_ limit: Int64) -> Int64 {
                var i: Int64 = 0
                while i < limit {
                    #loopInvariant(i >= 0 && i <= limit, decreases: limit - i)
                    i += 1
                }
                return i
            }
            """
        )
        #expect(loopOutcomes.contains { $0.ob.kind == .loopInvariant })
        #expect(loopOutcomes.contains { $0.ob.kind == .termination })
        for (ob, verdict, raw) in loopOutcomes {
            #expect(verdict == ob.expected, "countUp \(ob.id) failed: \(raw)")
        }

        // Non-terminating loop (`decreases` does not decrease) MUST fail termination check.
        let nonTerm = try Self.verifyAll(
            """
            @Spec(requires: "limit >= 0", ensures: "result == limit")
            func stuckLoop(_ limit: Int64) -> Int64 {
                var i: Int64 = 0
                while i < limit {
                    #loopInvariant(i >= 0 && i <= limit, decreases: limit - i)
                    i += 0
                }
                return i
            }
            """
        )
        let termCheck = try #require(
            nonTerm.first { $0.ob.kind == .termination && $0.ob.description.contains("strictly decreases") }
        )
        #expect(termCheck.verdict == "sat")
    }

    @Test func `non-exiting guard else and excessive expression nesting fail closed`() throws {
        let badGuard = SpecScan(
            path: "BadGuard.swift",
            source: Parser.parse(
                source: """
                    @Spec(ensures: "result == x")
                    func badGuard(_ x: Int64) -> Int64 {
                        var y = x
                        guard x > 0 else { y = 0 }
                        return y
                    }
                    """
            )
        )
        #expect(throws: VCGenError.self) {
            _ = try BitVecVCGen.generate(for: try #require(badGuard.contracts.first))
        }

        let deepExpr = String(repeating: "(", count: 70) + "x" + String(repeating: ")", count: 70)
        let tooDeep = SpecScan(
            path: "Deep.swift",
            source: Parser.parse(
                source: """
                    @Spec(ensures: "result == x")
                    func deep(_ x: Int64) -> Int64 { return \(deepExpr) }
                    """
            )
        )
        #expect(throws: VCGenError.self) {
            _ = try BitVecVCGen.generate(for: try #require(tooDeep.contracts.first))
        }
    }

    @Test func `zero-dependency @fc:spec comment contracts verify identically to @Spec macros`() throws {
        let outcomes = try Self.verifyAll(
            """
            /// @fc:spec requires: lo >= 0
            /// @fc:spec requires: lo <= hi
            /// @fc:spec ensures: result >= lo
            /// @fc:spec ensures: result <= hi
            func midpoint(_ lo: Int64, _ hi: Int64) -> Int64 {
                lo + ((hi - lo) >> 1)
            }
            """
        )
        #expect(outcomes.count >= 4)
        for (ob, verdict, raw) in outcomes {
            #expect(verdict == ob.expected, "comment-spec \(ob.id) failed: \(raw)")
        }
    }
}
