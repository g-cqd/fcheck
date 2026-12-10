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

    @Test("AemiFormalEngine runs TLC model checking in-process for valid and buggy specs")
    func inProcessTLCVerification() async {
        let spec = """
            ---- MODULE Counter ----
            EXTENDS Naturals
            VARIABLE x
            Init == x = 0
            Next == x < 3 /\\ x' = x + 1 \\/ x = 3 /\\ x' = 3
            InvOK == x <= 3
            InvBad == x < 2
            ====
            """
        let ok = await AemiFormalEngine.checkTLA(
            specText: spec,
            cfgText: "INIT Init\nNEXT Next\nINVARIANT InvOK\n",
            workers: 2
        )
        #expect(ok.passed)
        #expect(ok.distinctStates == 4)

        let bad = await AemiFormalEngine.checkTLA(
            specText: spec,
            cfgText: "INIT Init\nNEXT Next\nINVARIANT InvBad\n",
            workers: 2
        )
        #expect(!bad.passed)
        #expect(bad.detail.contains("InvBad"))
    }

    @Test("AemiFormalEngine runs Lean 4 NDJSON v3.1 kernel checking in-process and rejects ProjFromProp")
    func inProcessLeanKernelVerification() async {
        let validNDJSON = """
            {"meta":{"exporter":{"name":"lean4export","version":"3.1.0"},"format":{"version":"3.1.0"}}}
            {"in":1,"str":{"pre":0,"str":"u"}}
            {"in":2,"str":{"pre":0,"str":"A"}}
            {"in":3,"str":{"pre":0,"str":"x"}}
            {"in":4,"str":{"pre":0,"str":"id"}}
            {"il":1,"param":1}
            {"ie":0,"sort":1}
            {"ie":1,"bvar":0}
            {"ie":2,"bvar":1}
            {"ie":3,"forallE":{"binderInfo":"default","name":3,"type":1,"body":2}}
            {"ie":4,"forallE":{"binderInfo":"default","name":2,"type":0,"body":3}}
            {"ie":5,"lam":{"binderInfo":"default","name":3,"type":1,"body":1}}
            {"ie":6,"lam":{"binderInfo":"default","name":2,"type":0,"body":5}}
            {"def":{"name":4,"levelParams":[1],"type":4,"value":6,"hints":{"regular":1},"safety":"safe","all":[4]}}
            """
        let ok = await AemiFormalEngine.checkLeanExport(bytes: [UInt8](validNDJSON.utf8))
        #expect(ok.passed)
        #expect(ok.checkedDeclarations == 1)

        let projFromProp = """
            {"meta":{"exporter":{"name":"lean4export","version":"3.1.0"},"format":{"version":"3.1.0"}}}
            {"in":1,"str":{"pre":0,"str":"Wrap"}}
            {"in":2,"str":{"pre":1,"str":"mk"}}
            {"in":3,"str":{"pre":0,"str":"unwrap"}}
            {"in":4,"str":{"pre":0,"str":"w"}}
            {"in":5,"str":{"pre":0,"str":"bad"}}
            {"ie":0,"sort":0}
            {"ie":1,"const":{"name":1,"us":[]}}
            {"ie":2,"forallE":{"binderInfo":"default","body":1,"name":3,"type":0}}
            {"inductive":{"ctors":[{"cidx":0,"induct":1,"isUnsafe":false,"levelParams":[],"name":2,"numFields":1,"numParams":0,"type":2}],"recs":[],"types":[{"all":[1],"ctors":[2],"isRec":false,"isReflexive":false,"isUnsafe":false,"levelParams":[],"name":1,"numIndices":0,"numNested":0,"numParams":0,"type":0}]}}
            {"ie":3,"bvar":0}
            {"ie":4,"proj":{"idx":0,"struct":3,"typeName":1}}
            {"ie":5,"forallE":{"binderInfo":"default","body":0,"name":4,"type":1}}
            {"ie":6,"lam":{"binderInfo":"default","body":4,"name":4,"type":1}}
            {"def":{"all":[5],"hints":"opaque","levelParams":[],"name":5,"safety":"safe","type":5,"value":6}}
            """
        let bad = await AemiFormalEngine.checkLeanExport(bytes: [UInt8](projFromProp.utf8))
        #expect(!bad.passed)
        #expect(bad.detail.contains("Prop"))
    }
}
