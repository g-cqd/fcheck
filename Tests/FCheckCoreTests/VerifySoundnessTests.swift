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

    @Test(
        "RT-FV1..5 & RT-FP1..2: mutual recursion, localShadowed block exit, loop mutating/inout havoc, same-expr side effects, structural SMT non-vacuity, Rocq #[local] Axiom"
    )
    func redTeamReport7VerifyAndProofsRegressions() throws {
        // RT-FV1: mutual recursion in total functions must fail
        let mutualRec = """
            @Spec(ensures: "false")
            func ping(_ x: Int32) -> Int32 { return pong(x) }
            @Spec(ensures: "false")
            func pong(_ x: Int32) -> Int32 { return ping(x) }
            """
        let r1 = try Self.verifySource(mutualRec)
        #expect(r1.proved == 0 && r1.failed == 2)

        // RT-FV2: `localShadowed` must not leak past nested `if` block exit
        let shadowLeak = """
            @Invariant("n >= 0")
            struct Vault {
                private var n: Int32
                @Spec(requires: "n >= 0")
                init(_ n: Int32) { self.n = n }
                @Spec(requires: "flag == true", ensures: "self.n >= 0")
                mutating func corrupt(_ flag: Bool) {
                    if flag { let n: Int32 = 1 }
                    n = -5
                }
            }
            """
        let r2 = try Self.verifySource(shadowLeak)
        #expect(r2.failed >= 1)

        // RT-FV3: mutating callee inside `while` loop must havoc `self.*`
        let loopMut = """
            struct Box {
                var x: Int32
                @Spec(ensures: "true")
                mutating func smash() -> Int32 { self.x = -99; return 0 }
                @Spec(requires: "self.x == 1", ensures: "self.x == 1")
                mutating func callInLoop() {
                    var i: Int32 = 0
                    while i < 1 {
                        #loopInvariant(i >= 0 && i <= 1)
                        #decreases(1 - i)
                        let _ = smash()
                        i = i + 1
                    }
                }
            }
            """
        let r3 = try Self.verifySource(loopMut)
        #expect(r3.failed >= 1)

        // RT-FV4: `inout` callee inside `while` loop must havoc mutated variable
        let loopInout = """
            @Spec(ensures: "result == 0")
            func smashVar(_ v: inout Int32) -> Int32 { v = -99; return 0 }
            @Spec(ensures: "result == 1")
            func loopInout() -> Int32 {
                var x: Int32 = 1
                var i: Int32 = 0
                while i < 1 {
                    #loopInvariant(i >= 0 && i <= 1)
                    #decreases(1 - i)
                    let _ = smashVar(&x)
                    i = i + 1
                }
                return x
            }
            """
        let r4 = try Self.verifySource(loopInout)
        #expect(r4.failed >= 1)

        // RT-FV5: side-effecting mutating / `inout` call inside compound expression must fail closed
        let sameExprMut = """
            struct Box2 {
                var x: Int32
                @Spec(ensures: "result == 0")
                mutating func smash() -> Int32 { self.x = -99; return 0 }
                @Spec(requires: "self.x == 1", ensures: "result == 1")
                mutating func bad() -> Int32 { return (smash() &* 0) &+ self.x }
            }
            """
        #expect(try Self.verifySource(sameExprMut).failed >= 1)

        let sameExprInout = """
            @Spec(ensures: "result == 0")
            func smashVar(_ v: inout Int32) -> Int32 { v = -99; return 0 }
            @Spec(ensures: "result == 1")
            func bad() -> Int32 {
                var x: Int32 = 1
                return smashVar(&x) &+ x
            }
            """
        #expect(try Self.verifySource(sameExprInout).failed >= 1)

        // RT-FP1: disconnected empty `sat` + `(assert false)` must fail structural non-vacuity
        let vacuousSMT = """
            ; expect: sat unsat
            (push 1)
            (check-sat)
            (pop 1)
            (assert false)
            (check-sat)
            """
        let vacHeader = SMT2SpecHeader.parse(vacuousSMT)
        if case .failed = SMT2Verdict.evaluate(
            output: "sat\nunsat\n",
            exitStatus: 0,
            header: vacHeader,
            source: vacuousSMT,
            requireNonVacuity: true
        ) {
            // expected
        } else {
            Issue.record("disconnected empty sat + (assert false) must fail structural non-vacuity")
        }

        // RT-FP2: `#[local] Axiom` and `admit.` tactic must be flagged by offline Rocq scanner
        let rocqAttrSrc = """
            #[local] Axiom boom : False.
            Theorem cheat : False.
            Proof. exact boom. Qed.
            Theorem admit_thm : False.
            Proof. admit. Qed.
            """
        let rFacts = RocqNames.facts(modules: [("R", rocqAttrSrc)])
        #expect(rFacts.declarations["R.boom"]?.kind == "axiom")
        #expect(rFacts.declarations["R.cheat"]?.axioms?.contains("Axiom:R.boom") == true)
        #expect(rFacts.declarations["R.admit_thm"]?.axioms?.contains("Admitted:tactic") == true)
    }

    @Test(
        "RT2-FV1, RT2-FV2 & RT2-FP1: effect subsumption (.mayDiverge / .mayTrap) and whitespace/tautology SMT2 non-vacuity"
    )
    func redTeamReport8Regressions() throws {
        // RT2-FV1: total function calling `.mayDiverge` callee must fail
        let callsDiverge = """
            @Spec(ensures: "false", effects: .mayDiverge)
            func spin(_ x: Int32) -> Int32 { return spin(x) }
            @Spec(ensures: "false")
            func totalLie(_ x: Int32) -> Int32 { return spin(x) }
            """
        let r1 = try Self.verifySource(callsDiverge)
        #expect(r1.failed >= 1)

        // RT2-FV2: trap-free function calling `.mayTrap` callee must fail
        let callsTrap = """
            @Spec(ensures: "result == 1", effects: .mayTrap)
            func boom(_ x: Int32) -> Int32 { precondition(x > 100); return 1 }
            @Spec(ensures: "result == 1")
            func claimsTrapFree(_ x: Int32) -> Int32 { return boom(x) }
            """
        let r2 = try Self.verifySource(callsTrap)
        #expect(r2.failed >= 1)

        // RT2-FP1: 3 structural non-vacuity bypasses must ALL fail
        let bypasses: [String] = [
            "; expect: sat unsat\n(push 1)\n( check-sat )\n(pop 1)\n(assert false)\n( check-sat )\n",
            "; expect: sat unsat\n(push 1)\n(assert true)\n(check-sat)\n(pop 1)\n(assert (and true false))\n(check-sat)\n",
            "; expect: sat unsat\n(declare-const x Int)\n(push 1)\n(assert (= x x))\n(check-sat)\n(pop 1)\n(assert (and (= x x) (not (= x x))))\n(check-sat)\n",
        ]
        for (i, src) in bypasses.enumerated() {
            let hdr = SMT2SpecHeader.parse(src)
            if case .failed = SMT2Verdict.evaluate(
                output: "sat\nunsat\n",
                exitStatus: 0,
                header: hdr,
                source: src,
                requireNonVacuity: true
            ) {
                // expected
            } else {
                Issue.record("RT2-FP1 bypass #\(i + 1) unexpectedly passed")
            }
        }
    }
}
