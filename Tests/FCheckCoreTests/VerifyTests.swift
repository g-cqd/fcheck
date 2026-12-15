import FCheckCore
import Foundation
import SwiftParser
import Testing

@Suite struct VerifyTests {
    private static func trimHorizontal(_ s: Substring) -> String {
        let start = s.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" })
        return String(start.reversed().drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" }).reversed())
    }

    private static func verifyAll(
        _ source: String,
        targetName: String? = nil
    ) throws -> [(ob: ProofObligation, verdict: String, raw: String)] {
        let scan = SpecScan(path: "Sample.swift", source: Parser.parse(source: source))
        let catalog = SpecScan.catalog(from: [scan])
        let contract: FunctionContract? =
            if let targetName {
                catalog.contracts.first { $0.name == targetName }
            } else {
                catalog.contracts.first { $0.hasExplicitSpec }
            }
        let chosen = try #require(contract)
        let unit = try BitVecVCGen.generate(for: chosen, catalog: catalog)
        var outcomes: [(ProofObligation, String, String)] = []
        for ob in unit.obligations {
            let outcome = AemiFormalEngine.checkSMT(source: ob.smt2)
            let raw = outcome.passed ? outcome.output : outcome.detail
            let first = raw.split(whereSeparator: \.isNewline).first.map { trimHorizontal($0) } ?? ""
            outcomes.append((ob, first, raw))
        }
        return outcomes
    }

    private static func findFCheckBinary() -> URL? {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let siblingBin = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appending(path: "fcheck")
        let candidates = [
            siblingBin,
            packageRoot.appending(path: ".build/debug/fcheck"),
            packageRoot.appending(path: ".build/release/fcheck"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    // MARK: - Core Scalar, Overflow, Loop, and Precedence Proofs

    @Test
    func `Z3 proves safeDiv, bit-hack midpoint, clamp, inout old(x), and @fc:spec comments`() throws {
        let safeDiv = try Self.verifyAll(
            """
            @Spec(requires: ["a >= 0", "b > 0"], ensures: ["result >= 0", "result <= a"])
            func safeDiv(_ a: Int64, by b: Int64) -> Int64 {
                #proofAssert(b != 0)
                return a / b
            }
            """
        )
        #expect(safeDiv.count == 5)
        for (ob, verdict, raw) in safeDiv { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let midpoint = try Self.verifyAll(
            """
            @Spec(ensures: ["result >= min(a, b)", "result <= max(a, b)"])
            func midpoint(_ a: UInt64, _ b: UInt64) -> UInt64 {
                return (a & b) + ((a ^ b) >> 1)
            }
            """
        )
        for (ob, verdict, raw) in midpoint { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let clamp = try Self.verifyAll(
            """
            @Spec(requires: "lo <= hi", ensures: ["result >= lo", "result <= hi"])
            func clamp(_ x: Int64, lo: Int64, hi: Int64) -> Int64 {
                if x < lo { return lo } else if x > hi { return hi } else { return x }
            }
            """
        )
        for (ob, verdict, raw) in clamp { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let bump = try Self.verifyAll(
            """
            @Spec(requires: "x < Int64.max", ensures: "x == old(x) + 1")
            func bump(_ x: inout Int64) { x += 1 }
            """
        )
        for (ob, verdict, raw) in bump { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let commentSpec = try Self.verifyAll(
            """
            /// @fc:spec requires: lo >= 0
            /// @fc:spec requires: lo <= hi
            /// @fc:spec ensures: result >= lo
            /// @fc:spec ensures: result <= hi
            func commentMid(_ lo: Int64, _ hi: Int64) -> Int64 { lo + ((hi - lo) >> 1) }
            """
        )
        for (ob, verdict, raw) in commentSpec { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }
    }

    @Test
    func `Z3 catches Int64.min / -1, checked overflow, wrapping postcondition, and vacuous preconditions`() throws {
        let buggyDiv = try Self.verifyAll(
            """
            @Spec(requires: "b != 0")
            func buggyDiv(_ a: Int64, _ b: Int64) -> Int64 { return a / b }
            """
        )
        let divCheck = try #require(buggyDiv.first { $0.ob.kind == .trapFreedom })
        #expect(divCheck.verdict == "sat")
        #expect(divCheck.raw.contains("8000000000000000"))

        let overflow = try Self.verifyAll(
            """
            @Spec(ensures: "result >= a")
            func uncheckedAdd(_ a: UInt64, _ b: UInt64) -> UInt64 { return a + b }
            """
        )
        #expect(try #require(overflow.first { $0.ob.kind == .trapFreedom }).verdict == "sat")

        let wrapping = try Self.verifyAll(
            """
            @Spec(ensures: "result >= a")
            func wrappingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 { return a &+ b }
            """
        )
        #expect(wrapping.allSatisfy { $0.ob.kind != .trapFreedom })
        #expect(try #require(wrapping.first { $0.ob.kind == .postcondition }).verdict == "sat")

        let vacuous = try Self.verifyAll(
            """
            @Spec(requires: ["x > 5", "x < 3"], ensures: "result == 999")
            func vacuous(_ x: Int64) -> Int64 { return x }
            """
        )
        #expect(try #require(vacuous.first { $0.ob.kind == .nonVacuity }).verdict == "unsat")
    }

    @Test
    func `Z3 respects Swift operator precedence, if-expressions, guard, and inductive while loops`() throws {
        let prec = try Self.verifyAll(
            """
            @Spec(ensures: "result == 4")
            func swiftPrecedence() -> UInt64 { return 1 | 2 + 1 }
            """
        )
        for (ob, verdict, raw) in prec { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let safeAbs = try Self.verifyAll(
            """
            @Spec(requires: "x > Int64.min", ensures: "result >= 0")
            func safeAbs(_ x: Int64) -> Int64 {
                guard x != 0 else { return 0 }
                return if x < 0 { -x } else { x }
            }
            """
        )
        for (ob, verdict, raw) in safeAbs { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let loop = try Self.verifyAll(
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
        #expect(loop.contains { $0.ob.kind == .loopInvariant })
        #expect(loop.contains { $0.ob.kind == .termination })
        for (ob, verdict, raw) in loop { #expect(verdict == ob.expected, "\(ob.id): \(raw)") }

        let stuck = try Self.verifyAll(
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
            stuck.first { $0.ob.kind == .termination && $0.ob.description.contains("strictly decreases") }
        )
        #expect(termCheck.verdict == "sat")
    }

    // MARK: - Track B: Modular @Pure / @Spec Calls, Struct @Invariant, and Span / InlineArray Bounds

    @Test
    func `Z3 verifies modular @Pure helper inlining and @Spec callee precondition + postcondition contracts`() throws {
        let source = """
            @Pure
            func isNonNeg(_ v: Int64) -> Bool { v >= 0 }

            @Spec(requires: "lo <= hi", ensures: ["result >= lo", "result <= hi"])
            func clampValue(_ x: Int64, _ lo: Int64, _ hi: Int64) -> Int64 {
                if x < lo { return lo }
                if x > hi { return hi }
                return x
            }

            @Spec(requires: "isNonNeg(limit)", ensures: ["result >= 0", "result <= limit"])
            func clampNonNeg(_ x: Int64, _ limit: Int64) -> Int64 {
                return clampValue(x, 0, limit)
            }

            @Spec(ensures: "result >= 0")
            func badCaller(_ x: Int64, _ limit: Int64) -> Int64 {
                return clampValue(x, 0, limit)
            }
            """
        let good = try Self.verifyAll(source, targetName: "clampNonNeg")
        #expect(good.contains { $0.ob.kind == .precondition })
        for (ob, verdict, raw) in good { #expect(verdict == ob.expected, "clampNonNeg \(ob.id): \(raw)") }

        // `badCaller` omits `limit >= 0`, so callee precondition `lo <= hi` (`0 <= limit`) MUST fail!
        let bad = try Self.verifyAll(source, targetName: "badCaller")
        let preCheck = try #require(bad.first { $0.ob.kind == .precondition })
        #expect(preCheck.verdict == "sat", "missing caller guard must fail callee precondition")
    }

    @Test
    func `Z3 verifies struct @Invariant establishment in init, preservation in mutating func, and struct params`()
        throws
    {
        let source = """
            @Invariant("lo <= hi")
            struct Interval {
                private(set) var lo: Int64
                private(set) var hi: Int64

                @Spec(requires: "a <= b")
                init(_ a: Int64, _ b: Int64) {
                    self.lo = a
                    self.hi = b
                }

                @Spec(requires: "lo >= 0 && hi >= 0", ensures: "result >= 0")
                func width() -> Int64 {
                    return hi - lo
                }

                @Spec(requires: "delta >= 0 && hi <= Int64.max - delta", ensures: "hi == old(hi) + delta")
                mutating func widen(by delta: Int64) {
                    self.hi += delta
                }

                @Spec(requires: "delta > 0 && lo <= Int64.max - delta")
                mutating func buggyShiftLo(by delta: Int64) {
                    self.lo += delta
                }
            }

            @Spec(requires: "r.lo >= 0 && r.hi >= 0", ensures: "result >= 0")
            func intervalLength(_ r: Interval) -> Int64 {
                return r.hi - r.lo
            }
            """
        let initRes = try Self.verifyAll(source, targetName: "init")
        #expect(initRes.contains { $0.ob.kind == .typeInvariant })
        for (ob, verdict, raw) in initRes { #expect(verdict == ob.expected, "init \(ob.id): \(raw)") }

        let widthRes = try Self.verifyAll(source, targetName: "width")
        for (ob, verdict, raw) in widthRes { #expect(verdict == ob.expected, "width \(ob.id): \(raw)") }

        let widenRes = try Self.verifyAll(source, targetName: "widen")
        #expect(widenRes.contains { $0.ob.kind == .typeInvariant })
        for (ob, verdict, raw) in widenRes { #expect(verdict == ob.expected, "widen \(ob.id): \(raw)") }

        // `buggyShiftLo` can push `lo > hi`, violating `@Invariant("lo <= hi")`!
        let buggyRes = try Self.verifyAll(source, targetName: "buggyShiftLo")
        let invCheck = try #require(buggyRes.first { $0.ob.kind == .typeInvariant })
        #expect(invCheck.verdict == "sat", "mutating method breaking @Invariant must fail")

        // Struct parameter automatically carries `@Invariant("lo <= hi")` as hypothesis!
        let paramRes = try Self.verifyAll(source, targetName: "intervalLength")
        for (ob, verdict, raw) in paramRes { #expect(verdict == ob.expected, "intervalLength \(ob.id): \(raw)") }
    }

    @Test
    func `Z3 verifies Span, InlineArray, and mutable array bounds-safety and functional stores in QF_ABV`() throws {
        let safeSpan = try Self.verifyAll(
            """
            @Spec(requires: "index >= 0 && index < bytes.count", ensures: "result == bytes[index]")
            func readByte(_ bytes: Span<UInt8>, at index: Int) -> UInt8 {
                return bytes[index]
            }
            """
        )
        #expect(safeSpan.contains { $0.ob.kind == .trapFreedom && $0.ob.smt2.contains("QF_ABV") })
        for (ob, verdict, raw) in safeSpan { #expect(verdict == ob.expected, "readByte \(ob.id): \(raw)") }

        // Unchecked index on `InlineArray<16, UInt8>`: `index < 16` without `index >= 0` MUST fail!
        let oobFixed = try Self.verifyAll(
            """
            @Spec(requires: "index < 16")
            func oobFixedRead(_ block: InlineArray<16, UInt8>, at index: Int) -> UInt8 {
                return block[index]
            }
            """
        )
        let boundsCheck = try #require(oobFixed.first { $0.ob.kind == .trapFreedom })
        #expect(boundsCheck.verdict == "sat", "negative index must trigger out-of-bounds counterexample")

        // Safe `InlineArray<16, UInt8>` with `0 <= index && index < 16` passes without needing `block.count`!
        let okFixed = try Self.verifyAll(
            """
            @Spec(requires: "index >= 0 && index < 16", ensures: "result == block[index]")
            func okFixedRead(_ block: InlineArray<16, UInt8>, at index: Int) -> UInt8 {
                return block[index]
            }
            """
        )
        for (ob, verdict, raw) in okFixed { #expect(verdict == ob.expected, "okFixedRead \(ob.id): \(raw)") }

        // Mutable slice write updates array via `(store ...)` and proves read-after-write equality!
        let writeRead = try Self.verifyAll(
            """
            @Spec(requires: "i >= 0 && i < buf.count", ensures: "buf[i] == value")
            func writeSlot(_ buf: inout [UInt64], at i: Int, value: UInt64) {
                buf[i] = value
            }
            """
        )
        for (ob, verdict, raw) in writeRead { #expect(verdict == ob.expected, "writeSlot \(ob.id): \(raw)") }
    }

    // MARK: - Unconditional Cross-Platform Tests (No External Solver Required)

    @Test func `unsupported types, non-exiting guard, and excessive depth fail closed`() throws {
        for snippet in [
            """
            @Spec(ensures: "result == s")
            func echo(_ s: String) -> String { return s }
            """,
            """
            @Spec(ensures: "result == x")
            func badGuard(_ x: Int64) -> Int64 {
                var y = x
                guard x > 0 else { y = 0 }
                return y
            }
            """,
            """
            @Spec(ensures: "result == x")
            func deep(_ x: Int64) -> Int64 { return \(String(repeating: "(", count: 70))x\(String(repeating: ")", count: 70)) }
            """,
        ] {
            switch SafeSwiftParser.parse(source: snippet) {
            case .nestingLimitExceeded:
                // Debug swift-syntax caps maximumNestingLevel at 25 -> SafeSwiftParser fails closed cleanly!
                continue
            case .parsed(let parsed):
                let scan = SafeSwiftParser.runOnLargeStack { SpecScan(path: "Bad.swift", source: parsed) }
                guard let contract = scan.contracts.first else {
                    Issue.record("expected contract in snippet")
                    continue
                }
                if contract.name == "deep" {
                    // Release swift-syntax parses 70 parens -> iterative paren unwrapping verifies cleanly!
                    let unit = try BitVecVCGen.generate(for: contract)
                    #expect(!unit.obligations.isEmpty)
                } else {
                    #expect(throws: VCGenError.self) {
                        _ = try BitVecVCGen.generate(for: contract)
                    }
                }
            }
        }
    }

    @Test func `SpecLowering emits span-free Lean 4 Lake project, Rocq, and Swift Testing checks`() {
        let sourceA = """
            @Spec(requires: "b != 0", ensures: "result <= a")
            func safeDiv(_ a: Int64, by b: Int64) -> Int64 { a / b }
            """
        let contractsA = SpecScan(path: "A.swift", source: Parser.parse(source: sourceA)).contracts
        let contractsB = SpecScan(path: "A.swift", source: Parser.parse(source: "\n\n\n" + sourceA)).contracts

        let leanA = SpecLowering.emitLean(moduleName: "MathSpec", contracts: contractsA)
        let leanB = SpecLowering.emitLean(moduleName: "MathSpec", contracts: contractsB)
        #expect(leanA == leanB)
        #expect(leanA.contains("def safeDiv_pre (a : Int64) (b : Int64) : Prop"))
        #expect(leanA.contains("theorem safeDiv_spec"))
        #expect(leanA.contains("bv_decide"))

        let project = SpecLowering.emitLeanProject(moduleName: "MathSpec", contracts: contractsA)
        #expect(project.files["lean-toolchain"] == "leanprover/lean4:v4.21.0\n")
        #expect(project.files["lakefile.toml"]?.contains("name = \"MathSpec\"") == true)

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
    }

    @Test func `SpecLowering escapes Lean 4 reserved keywords in function, parameter, and local identifiers`() {
        let source = """
            @Spec(requires: "start <= end", ensures: "result >= 0 && result == end - start")
            func match(start: UInt64, end: UInt64) -> UInt64 {
                let by = end - start
                return by
            }
            """
        let contracts = SpecScan(path: "Span.swift", source: Parser.parse(source: source)).contracts
        let lean = SpecLowering.emitLean(moduleName: "SpanSpec", contracts: contracts)
        #expect(lean.contains("def match_pre (start : UInt64) («end» : UInt64) : Prop :="))
        #expect(lean.contains("(start ≤ «end»)"))
        #expect(lean.contains("def «match» (start : UInt64) («end» : UInt64) : UInt64 :="))
        #expect(lean.contains("let «by» := («end» - start); «by»"))
        #expect(lean.contains("unfold match_pre match_post «match»"))
        #expect(!lean.contains("(end : UInt64)"))
    }

    @Test
    func `CLI fcheck verify and fcheck proofs --verify-smt --receipt work end-to-end`() throws {
        let bin = try #require(Self.findFCheckBinary(), "fcheck binary must be built")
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

        let goodRun = try runCLI([
            "verify", "Sources",
            "--emit-smt2", "Proofs/smt",
            "--emit-lean-project", "Proofs/lean-gen",
            "--emit-rocq", "Proofs/Spec.v",
            "--emit-checks", "Tests/Checks.swift",
            "--module-name", "MathProof",
            "--format", "json",
        ])
        #expect(goodRun.status == 0, "stderr: \(goodRun.err)\nstdout: \(goodRun.out)")
        #expect(goodRun.out.contains("\"status\" : \"proved\""))

        let configJSON = """
            {
              "proofs": {
                "smt2": { "paths": ["Proofs/smt"], "solver": "aemiformal", "verify": true },
                "require": ["smt2:orderedMid"]
              }
            }
            """
        try Data(configJSON.utf8).write(to: root.appending(path: ".fcheck.json"))
        let proofsRun = try runCLI([
            "proofs", "Sources", "--write-lock", "--receipt", "Proofs/receipt.json", "--strict",
        ])
        #expect(proofsRun.status == 0, "stderr: \(proofsRun.err)\nstdout: \(proofsRun.out)")
        let receipt = try String(contentsOf: root.appending(path: "Proofs/receipt.json"), encoding: .utf8)
        #expect(receipt.contains("\"status\" : \"verified\""))
        #expect(!receipt.contains(root.path))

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

    @Test
    func `Z3 verifies integer truncatingIfNeeded, bitPattern, and checked narrowing range traps`() throws {
        // Exact SwissTable controlTag pattern: `UInt8(truncatingIfNeeded: (hashHi & 0x7F) | 0x80)`!
        let trunc = try Self.verifyAll(
            """
            @Spec(ensures: ["result >= 128", "result != 0"])
            func controlTag(_ hashHi: UInt64) -> UInt8 {
                return UInt8(truncatingIfNeeded: (hashHi & 0x7F) | 0x80)
            }
            """
        )
        for (ob, verdict, raw) in trunc { #expect(verdict == ob.expected, "controlTag \(ob.id): \(raw)") }

        // Checked narrowing `UInt8(x)` passes when `x <= 255`, and fails trap-freedom when unguarded!
        let checkedOk = try Self.verifyAll(
            """
            @Spec(requires: "x <= 255", ensures: "UInt64(result) == x")
            func safeNarrow(_ x: UInt64) -> UInt8 {
                return UInt8(x)
            }
            """
        )
        for (ob, verdict, raw) in checkedOk { #expect(verdict == ob.expected, "safeNarrow \(ob.id): \(raw)") }

        let checkedBad = try Self.verifyAll(
            """
            @Spec(requires: "x <= 256")
            func buggyNarrow(_ x: UInt64) -> UInt8 {
                return UInt8(x)
            }
            """
        )
        let narrowTrap = try #require(checkedBad.first { $0.ob.kind == .trapFreedom })
        #expect(narrowTrap.verdict == "sat", "x == 256 must trigger checked narrowing overflow trap")

        // `bitPattern:` reinterprets negative Int64 as UInt64 >= 2^63 without trapping.
        let bitPat = try Self.verifyAll(
            """
            @Spec(requires: "x < 0", ensures: "result >= 0x8000000000000000")
            func negBits(_ x: Int64) -> UInt64 {
                return UInt64(bitPattern: x)
            }
            """
        )
        for (ob, verdict, raw) in bitPat { #expect(verdict == ob.expected, "negBits \(ob.id): \(raw)") }
    }

    @Test func `SILParser extracts functions, basic blocks, and cond_fail trap sites`() throws {
        let sampleSIL = """
            // Math.wrapping(_:_:)
            sil hidden @$s4Math8wrappingyS2i_SitF : $@convention(thin) (Int, Int) -> Int {
            bb0(%0 : $Int, %1 : $Int):
              %4 = builtin "add_Int64"(%2 : $Builtin.Int64, %3 : $Builtin.Int64) : $Builtin.Int64
              return %5 : $Int
            } // end sil function '$s4Math8wrappingyS2i_SitF'

            // Math.checked(_:_:)
            sil hidden @$s4Math7checkedyS2i_SitF : $@convention(thin) (Int, Int) -> Int {
            bb0(%0 : $Int, %1 : $Int):
              cond_fail %5 : $Builtin.Int1, "arithmetic overflow"
              return %6 : $Int
            } // end sil function '$s4Math7checkedyS2i_SitF'
            """
        let functions = SILParser.parse(sampleSIL)
        #expect(functions.count == 2)
        let wrapping = try #require(SILParser.find(functionName: "wrapping", in: functions))
        #expect(wrapping.isTrapFreeInSIL)
        let checked = try #require(SILParser.find(functionName: "checked", in: functions))
        #expect(!checked.isTrapFreeInSIL)
        #expect(checked.trapSites == [.init(block: "bb0", message: "arithmetic overflow")])
    }

    @Test func `in-process AemiFormal FormalSAT verifies every fcheck Proofs/smt contract without external z3`() throws
    {
        let smtDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Proofs/smt")
        let files = try FileManager.default.contentsOfDirectory(at: smtDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "smt2" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(files.count >= 12)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let header = SMT2SpecHeader.parse(source)
            let outcome = AemiFormalEngine.checkSMT(source: source)
            #expect(outcome.passed, "\(file.lastPathComponent): \(outcome.detail)")
            let verdict = SMT2Verdict.evaluate(output: outcome.output, exitStatus: 0, header: header)
            if case .passed = verdict {
                // verified natively in-process
            } else {
                Issue.record("\(file.lastPathComponent): \(verdict)")
            }
        }
    }

    @Test func `F01: in-process AemiFormal solver refutes signed-bound plus equality false contracts`() throws {
        let source = """
            @Spec(requires: ["b <= 10", "a == b"], ensures: "result >= 0")
            func f(_ a: Int32, _ b: Int32) -> Int32 {
                return a
            }

            @Spec(requires: ["Int32(bitPattern: b) <= 10", "a <= b"], ensures: "result <= 255")
            func g(_ a: UInt32, _ b: UInt32) -> UInt32 {
                return a
            }
            """
        for name in ["f", "g"] {
            let results = try Self.verifyAll(source, targetName: name)
            let post = try #require(results.first { $0.ob.kind == .postcondition })
            #expect(post.verdict == "sat", "\(name) postcondition must be refutable, got \(post.raw)")
        }
    }
}
