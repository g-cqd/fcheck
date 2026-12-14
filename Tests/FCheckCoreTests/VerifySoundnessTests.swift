import FCheckCore
import Foundation
import SwiftParser
import Testing

@Suite("fcheck verify Soundness Regressions (Audit F06–F11, F19–F23)")
struct VerifySoundnessTests {
    private static func verifySource(_ source: String) throws -> (proved: Int, failed: Int, errors: [String]) {
        let scan = SpecScan(path: "test.swift", source: Parser.parse(source: source))
        let catalog = SpecScan.catalog(from: [scan])
        var proved = 0
        var failed = 0
        var errors: [String] = []
        for contract in catalog.contracts where contract.hasExplicitSpec {
            do {
                let unit = try BitVecVCGen.generate(for: contract, catalog: catalog)
                var allOk = true
                for ob in unit.obligations {
                    let out = AemiFormalEngine.checkSMT(source: ob.smt2)
                    let verdict = out.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if verdict != ob.expected {
                        allOk = false
                        errors.append(
                            "\(contract.qualifiedName) [\(ob.kind.rawValue)]: expected \(ob.expected), got \(verdict)"
                        )
                    }
                }
                if allOk { proved += 1 } else { failed += 1 }
            } catch {
                failed += 1
                errors.append("\(contract.qualifiedName): \(error)")
            }
        }
        return (proved, failed, errors)
    }

    @Test("F06: block-scoped bindings and local shadowing of self fields never leak or spoof invariants")
    func f06LexicalScopesAndSelfFields() throws {
        let blockLeak = """
            @Spec(ensures: "result == 1")
            func c09(_ cond: Bool) -> Int {
                let x = 0
                if cond {
                    let x = 1
                    precondition(x == 1)
                }
                return x
            }
            """
        #expect(try Self.verifySource(blockLeak).failed == 1)

        let localShadowsField = """
            @Invariant("count >= 0")
            struct C10 {
                private(set) var count: Int
                @Spec(requires: "count >= 0")
                init(count: Int) { self.count = count }
                @Spec()
                mutating func f() {
                    self.count = -1
                    let count = 5
                    precondition(count == 5)
                }
            }
            """
        let r10 = try Self.verifySource(localShadowsField)
        #expect(r10.failed >= 1)
    }

    @Test("F07: effects .mayTrap still checks callee requires preconditions")
    func f07MayTrapChecksCalleeRequires() throws {
        let src = """
            @Spec(requires: "x > 0", ensures: "result > 0")
            func pos(_ x: Int) -> Int { return x }

            @Spec(ensures: "result > 0", effects: .mayTrap)
            func c01(_ x: Int) -> Int { return pos(x) }
            """
        let res = try Self.verifySource(src)
        #expect(res.failed == 1)
        #expect(res.errors.contains { $0.contains("[precondition]") })
    }

    @Test("F08: mutating callee and inout parameters havoc mutated state instead of preserving pre-call values")
    func f08MutatingCalleeAndInoutHavoc() throws {
        let mutatingCallee = """
            struct C16 {
                private(set) var n: Int
                @Spec(requires: "n >= 0")
                init(n: Int) { self.n = n }
                @Spec(ensures: "result == 1")
                mutating func bump() -> Int { self.n &+= 1; return 1 }
                @Spec(ensures: "n == old(n)")
                mutating func twice() -> Int { let a = bump(); return a }
            }
            """
        let r1 = try Self.verifySource(mutatingCallee)
        #expect(r1.failed == 1)

        let inoutStruct = """
            struct S { var n: Int }
            @Spec(ensures: "result == 1")
            func mutS(_ s: inout S) -> Int { s.n = 99; return 1 }
            @Spec(requires: "s.n == 0", ensures: "result == 0")
            func c25(_ s: inout S) -> Int { _ = mutS(&s); return s.n }
            """
        let r2 = try Self.verifySource(inoutStruct)
        #expect(r2.failed >= 1)
    }

    @Test("F09 & F21: rejects unencapsulated @Invariant structs, property observers, wrappers, and computed setters")
    func f09AndF21StructEncapsulationAndObservers() throws {
        let noEncap = """
            @Invariant("n >= 0")
            struct C15 { var n: Int }
            @Spec(ensures: "result >= 0")
            func c15(_ s: C15) -> Int { return s.n }
            """
        #expect(try Self.verifySource(noEncap).failed == 1)

        let didSet = """
            struct C11 {
                var a: Int = 0 { didSet { a = -1 } }
                @Spec(ensures: "a == 5")
                mutating func f() { a = 5 }
            }
            """
        #expect(try Self.verifySource(didSet).failed == 1)

        let computedSet = """
            struct C22 {
                var raw: Int
                var alias: Int { get { raw } set { raw = newValue &+ 8 } }
                @Spec(ensures: "raw == old(raw)")
                mutating func f() { alias = 1 }
            }
            """
        #expect(try Self.verifySource(computedSet).failed == 1)
    }

    @Test("F10 & F22: loop self.field havoc and mandatory decreases for total functions")
    func f10AndF22LoopsAndTermination() throws {
        let loopSelfWrite = """
            struct C13 {
                private(set) var n: Int
                @Spec(ensures: "n == old(n)", effects: .mayDiverge)
                mutating func f() {
                    var i = 0
                    while i < 3 {
                        #loopInvariant(i >= 0 && i <= 3)
                        self.n = 7
                        i &+= 1
                    }
                }
            }
            """
        #expect(try Self.verifySource(loopSelfWrite).failed == 1)

        let totalNoDecreases = """
            @Spec(ensures: "result == 0")
            func c14(_ x: Int) -> Int {
                var i = x
                while i > 0 {
                    #loopInvariant(i >= 0)
                    i = i
                }
                return i
            }
            """
        #expect(try Self.verifySource(totalNoDecreases).failed == 1)

        let totalRecursion = """
            @Spec(ensures: "result == 0")
            func c14rec(_ x: Int) -> Int { return c14rec(x) }
            """
        #expect(try Self.verifySource(totalRecursion).failed == 1)
    }

    @Test("F11 & F19: assert always generates obligation and call assumptions stay path-guarded")
    func f11AssertAndF19PathGuardedCalls() throws {
        let assertMayTrap = """
            @Spec(ensures: "result >= 0", effects: .mayTrap)
            func c12(_ x: Int) -> Int {
                assert(x >= 0)
                return x
            }
            """
        let r11 = try Self.verifySource(assertMayTrap)
        #expect(r11.failed == 1)
        #expect(r11.errors.contains { $0.contains("[proof-assert]") })

        let callLeak = """
            @Spec(ensures: "result == 1")
            func one() -> Int { return 1 }
            @Spec(ensures: "result > 0")
            func c06(_ x: Int) -> Int {
                let b = (x > 0) && (one() == 1)
                if b { return x }
                return x
            }
            """
        #expect(try Self.verifySource(callLeak).failed == 1)
    }

    @Test("F20: name shadowing, cross-struct capture, operator overload, typealias, and raw identifiers")
    func f20ShadowingAndRawIdentifiers() throws {
        let crossStruct = """
            struct A {
                var dummy: Int
                @Spec(ensures: "result == 1")
                func helper(_ x: Int) -> Int { return 1 }
            }
            func helper(_ x: Int) -> Int { return -1 }
            @Spec(ensures: "result == 1")
            func c03(_ x: Int) -> Int { return helper(x) }
            """
        let rCross = try Self.verifySource(crossStruct)
        #expect(rCross.failed >= 1)
        #expect(rCross.errors.contains { $0.contains("c03") })

        let shadowMin = """
            func min(_ a: Int, _ b: Int) -> Int { return a > b ? a : b }
            @Spec(ensures: "result <= a && result <= b")
            func c18(_ a: Int, _ b: Int) -> Int { return min(a, b) }
            """
        #expect(try Self.verifySource(shadowMin).failed == 1)

        let shadowPlus = """
            func &+ (a: Int, b: Int) -> Int { return a &- b }
            @Spec(ensures: "result == 5")
            func c18b() -> Int { return 2 &+ 3 }
            """
        #expect(try Self.verifySource(shadowPlus).failed == 1)

        let shadowType = """
            typealias Int = Int8
            @Spec(ensures: "result == 200")
            func c19(_ x: Int) -> Int { return x }
            """
        #expect(try Self.verifySource(shadowType).failed == 1)

        let rawIdent = """
            @Spec(ensures: "result == 0")
            func c20(_ `a|) (assert false) (declare-const |b`: Int) -> Int {
                return `a|) (assert false) (declare-const |b`
            }
            """
        #expect(try Self.verifySource(rawIdent).failed == 1)
    }

    @Test("H4 & H5: SMT2Verdict rejects pure expect:sat and missing non-vacuity; Rocq flags Parameter/Variable")
    func h4AndH5ProofsAndRocqHardening() {
        let pureSat = SMT2SpecHeader.parse("; expect: sat\n(check-sat)")
        if case .failed = SMT2Verdict.evaluate(output: "sat\n", exitStatus: 0, header: pureSat, requireNonVacuity: true)
        {
            // expected
        } else {
            Issue.record("pure `; expect: sat` must be rejected")
        }

        let noWitness = SMT2SpecHeader.parse("; id: vacuous\n(assert false)\n(check-sat)")
        if case .failed = SMT2Verdict.evaluate(
            output: "unsat\n",
            exitStatus: 0,
            header: noWitness,
            requireNonVacuity: true
        ) {
            // expected
        } else {
            Issue.record("missing non-vacuity witness must be rejected when requireNonVacuity == true")
        }

        let valid = SMT2SpecHeader.parse("; expect: unsat sat\n")
        if case .passed(_, let nonVacuous) = SMT2Verdict.evaluate(
            output: "unsat\nsat\n",
            exitStatus: 0,
            header: valid,
            requireNonVacuity: true
        ) {
            #expect(nonVacuous)
        } else {
            Issue.record("unsat + sat witness should pass")
        }

        let rocqSrc = """
            Parameter cheat : forall A : Prop, A.
            Theorem zero_eq_one : 0 = 1.
            Proof. apply cheat. Qed.
            """
        let facts = RocqNames.facts(modules: [("Thm", rocqSrc)])
        let thm = facts.declarations["Thm.zero_eq_one"]
        #expect(thm?.axioms?.contains("Axiom:Thm.cheat") == true)
    }
}
