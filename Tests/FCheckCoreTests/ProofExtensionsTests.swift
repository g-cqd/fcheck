import FCheckCore
import Foundation
import SwiftParser
import Testing

@Suite struct ProofExtensionsTests {
    static func scan(_ source: String) -> ProofAnnotationScan {
        ProofAnnotationScan(path: "Sample.swift", source: Parser.parse(source: source))
    }

    @Test func `ProofAnnotationScan reads @Proof macro attributes alongside @fc:proof comments`() {
        let scan = Self.scan(
            """
            struct Codec {
                @Proof(.realizes, .lean("Codec.encode_roundtrip"), note: "via macro")
                @Proof(.relies, .rocq("Codec.bounds"))
                // @fc:proof checked smt2:codec_limits!max_len
                func encode(_ value: UInt64) -> UInt64 { value }
            }
            """
        )
        #expect(scan.problems.isEmpty)
        #expect(
            scan.annotations.map { "\($0.role.rawValue) \($0.reference) \($0.declaration ?? "-")" } == [
                "realizes lean:Codec.encode_roundtrip Codec.encode(_:)",
                "relies rocq:Codec.bounds Codec.encode(_:)",
                "checked smt2:codec_limits!max_len Codec.encode(_:)",
            ]
        )
        #expect(scan.annotations[0].note == "via macro")
    }

    @Test func `ProofFingerprint ignores @Proof note changes but detects @Spec and code edits`() {
        let a = Self.scan(
            """
            @Proof(.realizes, .lean("M.f"), note: "first note")
            @Spec(requires: "x > 0", ensures: "result >= 1")
            func f(_ x: Int) -> Int { x }
            """
        )
        let b = Self.scan(
            """
            @Proof(.realizes, .lean("M.f"), note: "edited note")
            @Spec(requires: "x > 0", ensures: "result >= 1")
            func f(_ x: Int) -> Int { x }
            """
        )
        let c = Self.scan(
            """
            @Proof(.realizes, .lean("M.f"), note: "edited note")
            @Spec(requires: "x >= 0", ensures: "result >= 1")
            func f(_ x: Int) -> Int { x }
            """
        )
        #expect(a.annotations.first?.codeFingerprint == b.annotations.first?.codeFingerprint)
        #expect(b.annotations.first?.codeFingerprint != c.annotations.first?.codeFingerprint)
    }

    @Test func `RocqNames indexes theorems, definitions, nested comments, and catches Admitted and Axiom`() {
        let source = """
            (* Outer (* nested comment with Theorem Fake : True. *) comment *)
            Definition add_one (x : nat) : nat := x + 1.

            Theorem add_one_gt : forall x, add_one x > x.
            Proof. intros x. unfold add_one. lia. Qed.

            Lemma unfinished : forall x, x = x.
            Proof. Admitted.

            Axiom trusted_oracle : False.
            """
        let facts = RocqNames.facts(modules: [("Arith", source)])
        #expect(facts.declarations["Arith.add_one"]?.kind == "def")
        #expect(facts.declarations["Arith.add_one_gt"]?.kind == "theorem")
        #expect(facts.declarations["Arith.add_one_gt"]?.axioms == [])
        #expect(facts.declarations["Arith.unfinished"]?.axioms == ["Admitted"])
        #expect(facts.declarations["Arith.trusted_oracle"]?.kind == "axiom")
        #expect(facts.declarations["Arith.trusted_oracle"]?.axioms == ["Axiom:Arith.trusted_oracle"])
        #expect(facts.declarations["Arith.Fake"] == nil)

        let cfg = ProofConfiguration(rocq: .init(paths: ["proofs"]))
        let findings = ProofCheck.findings(
            annotations: [
                ProofAnnotation(
                    role: .relies,
                    prover: "rocq",
                    name: "Arith.add_one_gt",
                    path: "A.swift",
                    line: 1,
                    column: 1,
                    declaration: "f()"
                ),
                ProofAnnotation(
                    role: .relies,
                    prover: "rocq",
                    name: "Arith.unfinished",
                    path: "A.swift",
                    line: 2,
                    column: 1,
                    declaration: "g()"
                ),
            ],
            problems: [],
            configuration: cfg,
            facts: ["rocq": facts],
            lock: nil
        )
        #expect(findings.count == 1)
        #expect(findings.first?.rule == .proofAdmitted)
        #expect(findings.first?.message.contains("Admitted") == true)
    }

    @Test func `RocqReport parses closed and axiom-bearing Print Assumptions output`() {
        #expect(RocqReport.parseAssumptions("Closed under the global context\n") == [])
        let output = """
            Axioms:
            Classical_Prop.classic : forall P : Prop, P \\/ ~ P
            unproven_lemma : True

            """
        #expect(RocqReport.parseAssumptions(output) == ["Classical_Prop.classic", "unproven_lemma"])
    }

    @Test func `SMT2SpecHeader and SMT2Verdict enforce expected verdicts and non-vacuity`() {
        let spec = """
            ; id: bounds
            ; claim: addition stays nonnegative
            ; expect: unsat sat
            (check-sat)
            (check-sat)
            """
        let header = SMT2SpecHeader.parse(spec)
        #expect(header.id == "bounds")
        #expect(header.expected == ["unsat", "sat"])
        #expect(header.hasNonVacuityWitness)

        #expect(
            SMT2Verdict.evaluate(output: "unsat\nsat\n", exitStatus: 0, header: header)
                == .passed(answers: ["unsat", "sat"], nonVacuous: true)
        )
        if case .failed(let reason) = SMT2Verdict.evaluate(output: "unsat\nunsat\n", exitStatus: 0, header: header) {
            #expect(reason.contains("expected verdicts"))
        } else {
            Issue.record("expected mismatch failure when sat witness turned unsat (vacuous)")
        }
        if case .failed(let reason) = SMT2Verdict.evaluate(output: "sat\n", exitStatus: 0, header: SMT2SpecHeader()) {
            #expect(reason.contains("counterexample"))
        } else {
            Issue.record("expected counterexample failure when no ; expect: header is declared")
        }
    }

    @Test func `VerificationReceipt marks syntax-only runs as tainted and full solver/kernel runs as verified`() {
        let cfg = ProofConfiguration(smt2: .init(paths: ["proofs"], solver: "z3", verify: true))
        let ann = ProofAnnotation(
            role: .realizes,
            prover: "smt2",
            name: "bounds",
            path: "A.swift",
            line: 3,
            column: 1,
            declaration: "add(_:_:)",
            codeFingerprint: "abc"
        )
        let facts: [String: ProofFacts] = [
            "smt2": ProofFacts(declarations: ["bounds": .init(kind: "spec", statement: "def")])
        ]
        let verified = VerificationReceipt.make(
            annotations: [ann],
            configuration: cfg,
            facts: facts,
            provers: [
                .init(prover: "smt2", mode: "solver", toolchain: "z3", statementsChecked: 1, solverChecksPassed: 1)
            ],
            findings: []
        )
        #expect(verified.status == .verified)
        #expect(verified.tcbAssumptions.contains { $0.contains("z3") })

        let tainted = VerificationReceipt.make(
            annotations: [ann],
            configuration: cfg,
            facts: facts,
            provers: [.init(prover: "smt2", mode: "syntax", statementsChecked: 1)],
            findings: []
        )
        #expect(tainted.status == .tainted)

        let modelAndReplay = VerificationReceipt.make(
            annotations: [ann],
            configuration: cfg,
            facts: facts,
            provers: [
                .init(
                    prover: "tla",
                    mode: "model-checker",
                    toolchain: "aemiformal",
                    statementsChecked: 2,
                    solverChecksPassed: 2
                ),
                .init(
                    prover: "lean-replay",
                    mode: "independent-kernel",
                    toolchain: "aemiformal",
                    statementsChecked: 1,
                    solverChecksPassed: 1
                ),
            ],
            findings: []
        )
        #expect(modelAndReplay.status == .verified)
        #expect(modelAndReplay.tcbAssumptions.contains { $0.contains("model checker") })
        #expect(modelAndReplay.tcbAssumptions.contains { $0.contains("proof kernel") })
    }
}
