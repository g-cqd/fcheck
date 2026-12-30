import FCheckCore
import Foundation
import SwiftParser
import Testing

@Suite("al Waves 118-121 Ports — Vacuity, Proof Tiers, Call-Site Requires & Safety/Concurrency Hazards")
struct AlWavePortsSoundnessTests {
    private static func verifyAndCheck(_ source: String) throws -> (
        proved: Int, vacuous: Int, failed: Int, failedKinds: [ProofObligation.Kind]
    ) {
        let tree = Parser.parse(source: source)
        let scan = SpecScan(path: "test.swift", source: tree)
        let catalog = SpecScan.catalog(from: [scan])
        var proved = 0
        var vacuous = 0
        var failed = 0
        var failedKinds: [ProofObligation.Kind] = []
        for contract in catalog.contracts where contract.hasExplicitSpec {
            do {
                let unit = try BitVecVCGen.generate(for: contract, catalog: catalog)
                var fnVacuous = false
                var fnFailed = false
                for ob in unit.obligations {
                    if fnVacuous { break }
                    let verdict = AemiFormalEngine.checkSMT(source: ob.smt2)
                        .output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if verdict != ob.expected {
                        fnFailed = true
                        failedKinds.append(ob.kind)
                        if ob.kind == .nonVacuity { fnVacuous = true }
                    }
                }
                if fnVacuous {
                    vacuous += 1
                    failed += 1
                } else if fnFailed {
                    failed += 1
                } else {
                    proved += 1
                }
            } catch {
                failed += 1
            }
        }
        return (proved, vacuous, failed, failedKinds)
    }

    // MARK: - 1. Vacuity, Broken Postconditions, Ternary ? :, INT_MIN / -1 & Exact Bitwidth Shifts

    @Test("Vacuous preconditions fail non-vacuity and never pass downstream postconditions")
    func vacuousPreconditionsCaught() throws {
        let vacuousSrc = """
            @Spec(requires: ["x > 10", "x < 5"], ensures: "result == 999999")
            func vacuousFn(_ x: Int) -> Int { 0 }
            """
        let res = try Self.verifyAndCheck(vacuousSrc)
        #expect(res.proved == 0)
        #expect(res.vacuous == 1)
        #expect(res.failedKinds == [.nonVacuity])
    }

    @Test("Broken wrapping, ternary ensures, INT_MIN / -1, and out-of-width shifts are all refuted")
    func brokenPostconditionsAndTrapsRefuted() throws {
        // Wrapping arithmetic lie: UInt8 `x &+ 1` claiming `result > x` (false at x = 255).
        let wrapLie = """
            @Spec(ensures: "result > x")
            func wrapInc(_ x: UInt8) -> UInt8 { x &+ 1 }
            """
        #expect(try Self.verifyAndCheck(wrapLie).failed == 1)

        // Ternary `? :` in `ensures`: broken branch must be refuted, valid ternary proved!
        let badTernary = """
            @Spec(ensures: "x >= 0 ? result == 999 : result == 0")
            func brokenTernary(_ x: Int) -> Int { x >= 0 ? x : 0 }
            """
        #expect(try Self.verifyAndCheck(badTernary).failed == 1)

        let goodTernary = """
            @Spec(ensures: "x >= 0 ? result == x : result == 0")
            func clampZero(_ x: Int) -> Int { x >= 0 ? x : 0 }
            """
        #expect(try Self.verifyAndCheck(goodTernary).proved == 1)

        // `Int32.min / -1` trap-freedom failure when only `b != 0` is required.
        let int32MinDiv = """
            @Spec(requires: "b != 0")
            func div32(_ a: Int32, _ b: Int32) -> Int32 { a / b }
            """
        let divRes = try Self.verifyAndCheck(int32MinDiv)
        #expect(divRes.failed == 1 && divRes.failedKinds.contains(.trapFreedom))

        // `UInt32 << 32` shift-width trap-freedom failure.
        let badShift = """
            @Spec()
            func shift32(_ x: UInt32) -> UInt32 { x << 32 }
            """
        let shiftRes = try Self.verifyAndCheck(badShift)
        #expect(shiftRes.failed == 1 && shiftRes.failedKinds.contains(.trapFreedom))
    }

    // MARK: - 2. Proof-Strength Tier Classification (T0 / T1 / T2 / T3)

    @Test("ProofTierClassifier separates T0 totality, T1 constant bounds, T2 relational, and T3 functional equations")
    func proofTierClassificationAccuracy() {
        let src = """
            @Spec(requires: "b != 0")
            func t0Total(_ a: UInt64, _ b: UInt64) -> UInt64 { a / b }

            @Spec(ensures: "result >= 0 && result <= 1")
            func t1Bound(_ flag: Bool) -> Int { flag ? 1 : 0 }

            @Spec(ensures: "implies(x >= 0, result >= x)")
            func t2Relational(_ x: Int) -> Int { x >= 0 ? x : 0 }

            @Spec(requires: ["a >= 0", "a <= 100", "b >= 0", "b <= 100"], ensures: "result == a + b")
            func t3Equation(_ a: Int, _ b: Int) -> Int { a + b }
            """
        let scan = SpecScan(path: "tiers.swift", source: Parser.parse(source: src))
        let catalog = SpecScan.catalog(from: [scan])
        let byName = Dictionary(
            uniqueKeysWithValues: catalog.contracts.map {
                ($0.name, ProofTierClassifier.classify($0, catalog: catalog))
            }
        )
        #expect(byName["t0Total"] == .tier0TotalOnly)
        #expect(byName["t1Bound"] == .tier1RangeBounds)
        #expect(byName["t2Relational"] == .tier2RelationalInvariant)
        #expect(byName["t3Equation"] == .tier3FunctionalEquation)
    }

    // MARK: - 3. Non-@Spec Call-Site Precondition Enforcement (Free & Struct/Enum/Actor Static Methods)

    @Test("CallSitePreconditionAudit catches violating constants in non-@Spec callers and accepts valid calls")
    func callSitePreconditionAudit() {
        let src = """
            @Spec(requires: "divisor != 0")
            func safeDiv(_ a: Int, by divisor: Int) -> Int { a / divisor }

            struct MathBox {
                @Spec(requires: ["lo <= hi", "lo >= 0"])
                static func span(lo: Int, hi: Int) -> Int { hi - lo }
            }

            enum Guarded {
                @Spec(requires: "bits == 8 || bits == 16 || bits == 32 || bits == 64")
                static func bytes(bits: Int) -> Int { bits / 8 }
            }

            func badCaller(_ dynamicA: Int) -> Int {
                let x = safeDiv(dynamicA, by: 0)
                let y = MathBox.span(lo: 20, hi: 5)
                let z = Guarded.bytes(bits: 24)
                return x &+ y &+ z
            }

            func goodCaller(_ dynamicA: Int) -> Int {
                let x = safeDiv(dynamicA, by: 4)
                let y = MathBox.span(lo: 5, hi: 20)
                let z = Guarded.bytes(bits: 32)
                return x &+ y &+ z
            }
            """
        let tree = Parser.parse(source: src)
        let scan = SpecScan(path: "calls.swift", source: tree)
        let catalog = SpecScan.catalog(from: [scan])
        let violations = CallSitePreconditionAudit.audit(sources: [("calls.swift", tree)], catalog: catalog)

        #expect(violations.count == 3)
        #expect(violations.allSatisfy { $0.caller == "badCaller" })
        #expect(violations.contains { $0.callee.contains("safeDiv") && $0.clause == "divisor != 0" })
        #expect(violations.contains { $0.callee.contains("MathBox.span") && $0.clause == "lo <= hi" })
        #expect(violations.contains { $0.callee.contains("Guarded.bytes") })
    }

    // MARK: - 4. Safety & Concurrency Hazard Rules (`FpCastGuard`, `nan-comparison`, `invalid-shift-or-div`, `lock-held-across-await`)

    @Test(
        "SafetyHazardAnalysis catches unguarded FP-to-int casts, IEEE 2^63 round-up UB, NaN cmp, bad shifts/divs, and lock-across-await"
    )
    func safetyAndConcurrencyHazardsCaught() {
        let badSource = """
            import Foundation

            func unguardedCast(_ x: Double) -> Int64 {
                return Int64(x)
            }

            func ieeeRoundUpCast(_ x: Double) -> Int64 {
                if x.isFinite && x >= 0.0 && x <= Double(Int64.max) {
                    return Int64(x)
                }
                return 0
            }

            func nanCheck(_ v: Double) -> Bool {
                return v == .nan || v != Double.nan
            }

            func badMath(_ a: Int32, _ b: UInt32) -> Int32 {
                let c = a / 0
                let d = Int32.min / -1
                let e = b << 32
                return c &+ d &+ Int32(truncatingIfNeeded: e)
            }

            final class LockedService: @unchecked Sendable {
                let lock = NSLock()
                func work() async {}
                func deadlockClosure() async {
                    lock.withLock {
                        await work()
                    }
                }
                func deadlockManual() async {
                    lock.lock()
                    if true {
                        await work()
                    }
                    lock.unlock()
                }
            }
            """
        let findings = SafetyHazardAnalysis.analyze(sources: [("bad.swift", badSource)])
        let byRule = Dictionary(grouping: findings, by: \.rule)

        #expect(byRule[.unguardedFpToIntCast]?.count == 2)
        #expect(byRule[.unguardedFpToIntCast]?.contains { $0.message.contains("rounds up") } == true)
        #expect(byRule[.nanComparison]?.count == 2)
        #expect(byRule[.invalidShiftOrDiv]?.count == 3)
        #expect(byRule[.lockHeldAcrossAwait]?.count == 2)
    }

    @Test("Spawning Task / Task.detached with await inside withLock or lock()...unlock() is not flagged")
    func coalescingTaskInsideLockHasZeroFalsePositives() {
        let safeCoalescing = """
            import Foundation

            final class Renewal: @unchecked Sendable {
                let lock = NSLock()
                var running: Task<Bool, Never>?
                func renewNow() async -> Bool { true }
                func work() async {}

                func coalesceWithLock() async -> Bool {
                    let task = lock.withLock { () -> Task<Bool, Never> in
                        if let running { return running }
                        let started = Task { await self.renewNow() }
                        running = started
                        return started
                    }
                    return await task.value
                }

                func coalesceDetached() async {
                    let task = lock.withLock {
                        Task.detached { await self.work() }
                    }
                    await task.value
                }

                func coalesceManualLock() async {
                    lock.lock()
                    let t = Task { await self.work() }
                    lock.unlock()
                    await t.value
                }
            }
            """
        let findings = SafetyHazardAnalysis.analyze(sources: [("renewal.swift", safeCoalescing)])
        #expect(findings.isEmpty, "unexpected findings on safe Task-spawning lock patterns: \(findings)")
    }

    @Test("SafetyHazardAnalysis emits zero false positives on properly guarded code")
    func safeCodeHasZeroHazardFindings() {
        let goodSource = """
            import Foundation

            func guardedCast(_ x: Double) -> Int64? {
                guard x.isFinite, x >= -0x1p63, x < 0x1p63 else { return nil }
                return Int64(x)
            }

            func safeLabels(_ x: Double, _ y: Float) -> Int32 {
                let a = Int32(exactly: x) ?? 0
                let b = Int32(bitPattern: y.bitPattern)
                return a &+ b
            }

            func safeNaNAndShifts(_ v: Double, _ u: UInt32) -> UInt32 {
                if v.isNaN { return 0 }
                return (u &<< 32) ^ (u << 31)
            }

            final class GoodLockedService: @unchecked Sendable {
                let lock = NSLock()
                var count = 0
                func work() async {}
                func safeAsync() async {
                    let snapshot = lock.withLock { count }
                    await work()
                    lock.withLock { count = snapshot &+ 1 }
                }
            }
            """
        let findings = SafetyHazardAnalysis.analyze(sources: [("good.swift", goodSource)])
        #expect(findings.isEmpty, "unexpected findings on safe code: \(findings)")
    }
}
