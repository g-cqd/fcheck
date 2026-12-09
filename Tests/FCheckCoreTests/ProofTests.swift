import FCheckCore
import Foundation
import SwiftParser
import Testing

/// `fcheck proofs`: citations read from Swift, what the provers say, and the checks between them.
@Suite struct ProofTests {
    static func scan(_ source: String) -> ProofAnnotationScan {
        ProofAnnotationScan(path: "A.swift", source: Parser.parse(source: source))
    }

    @Test func `a directive before a declaration cites it, with the enclosing types and argument labels`() {
        let scan = Self.scan(
            """
            struct Judge {
                /// Picks the runs.
                // @fc:proof realizes lean:Litmus.Narrowing.runFails -- the stages
                // @fcheck:proof establishes lean:Litmus.Narrowing.narrowed_kill_genuine
                @inlinable public func stages(_ site: Int, name: String) -> Int { 0 }
            }
            extension Judge {
                /// @fc:proof relies lean:Litmus.Narrowing.no_lost_kill
                var flag: Bool { true }
            }
            // @fc:proof realizes tla:Model!Next
            enum Model {}
            """
        )
        #expect(scan.problems.isEmpty)
        #expect(
            scan.annotations.map { "\($0.role.rawValue) \($0.reference) \($0.declaration ?? "-")" } == [
                "realizes lean:Litmus.Narrowing.runFails Judge.stages(_:name:)",
                "establishes lean:Litmus.Narrowing.narrowed_kill_genuine Judge.stages(_:name:)",
                "relies lean:Litmus.Narrowing.no_lost_kill Judge.flag",
                "realizes tla:Model!Next Model",
            ]
        )
        #expect(scan.annotations.first?.note == "the stages")
        #expect(scan.annotations.first?.line == 3)
    }

    @Test func `a directive inside a body, or a malformed one, is a problem rather than a citation`() {
        let scan = Self.scan(
            """
            func f() {
                // @fc:proof realizes lean:X
                let y = 1
                _ = y
            }
            // @fc:proof proves lean:X
            func g() {}
            // @fc:proof realizes X
            func h() {}
            // @fc:proof realizes
            func i() {}
            // @fc:proofs is another word
            func j() {}
            """
        )
        // The local `let` is a declaration: its citation is attached, as a variable.
        #expect(scan.annotations.map(\.declaration) == ["y"])
        #expect(scan.problems.map(\.line) == [6, 8, 10])
        #expect(scan.problems[0].message.contains("unknown role `proves`"))
    }

    @Test func `the Lean report's output gives each declared name its kind, statement and axioms`() {
        let output = """
            FCHECK\tLitmus.Covering.close_exact\ttheorem\t2320339133\tClassical.choice,Quot.sound,propext
            FCHECK\tLitmus.Narrowing.no_lost_kill\ttheorem\t3245256117\t
            FCHECK\tLitmus.Nope\tmissing\t\t
            /tmp/x.lean:9:0: error: unknown identifier
            """
        let facts = LeanReport.facts(output)
        #expect(facts.declarations.keys.sorted() == ["Litmus.Covering.close_exact", "Litmus.Narrowing.no_lost_kill"])
        #expect(
            facts.declarations["Litmus.Covering.close_exact"]?.axioms == ["Classical.choice", "Quot.sound", "propext"]
        )
        #expect(facts.declarations["Litmus.Narrowing.no_lost_kill"]?.axioms == [])
        #expect(facts.declarations["Litmus.Covering.close_exact"]?.statement == "2320339133")
        let program = LeanReport.program(imports: ["Litmus"], names: ["A.b", "C"])
        #expect(program.hasPrefix("import Lean\nimport Litmus\n"))
        #expect(program.hasSuffix("#fcheck_report A.b\n#fcheck_report C\n"))
    }

    @Test func `TLA+ names are the module's top-level definitions and theorems, invariants from its configurations`() {
        let module = """
            ---- MODULE Refresh ----
            EXTENDS Naturals
            VARIABLES token
            Init == token = 0
            Next(x) == token' = x
            TypeOK == token \\in Nat
            THEOREM Safety == Spec => []TypeOK
              Indented == 1
            ====
            """
        let facts = TLANames.facts(
            modules: [("Refresh", module)],
            configurations: ["INVARIANT\n  TypeOK\nSPECIFICATION Spec"]
        )
        #expect(
            facts.declarations.keys.sorted() == ["Refresh!Init", "Refresh!Next", "Refresh!Safety", "Refresh!TypeOK"]
        )
        #expect(facts.declarations["Refresh!TypeOK"]?.kind == "invariant")
        #expect(facts.declarations["Refresh!Safety"]?.kind == "theorem")
    }

    static let configuration = ProofConfiguration(
        lean: .init(project: "proofs", imports: ["Litmus"]),
        require: ["lean:Litmus.A.headline", "lean:Litmus.A.uncited"]
    )

    static func cite(_ name: String, prover: String = "lean", line: Int = 1) -> ProofAnnotation {
        ProofAnnotation(
            role: .relies,
            prover: prover,
            name: name,
            path: "A.swift",
            line: line,
            column: 1,
            declaration: "f()"
        )
    }

    @Test func `each rule: missing, admitted, uncited, changed, unknown prover, unattached`() {
        let facts = [
            "lean": ProofFacts(declarations: [
                "Litmus.A.headline": ProofDeclaration(kind: "theorem", statement: "1", axioms: ["propext"]),
                "Litmus.A.sorry": ProofDeclaration(kind: "theorem", statement: "2", axioms: ["propext", "sorryAx"]),
                "Litmus.A.changed": ProofDeclaration(kind: "theorem", statement: "new", axioms: []),
            ])
        ]
        let findings = ProofCheck.findings(
            annotations: [
                Self.cite("Litmus.A.headline", line: 1), Self.cite("Litmus.A.sorry", line: 2),
                Self.cite("Litmus.A.changed", line: 3), Self.cite("Litmus.A.gone", line: 4),
                Self.cite("M!Next", prover: "tla", line: 5),
            ],
            problems: [("A.swift", 6, 1, "`@fc:proof` is not directly before a declaration")],
            configuration: Self.configuration,
            facts: facts,
            lock: ProofLock(statements: ["lean:Litmus.A.changed": "old", "lean:Litmus.A.headline": "1"])
        )
        #expect(
            findings.map { "\($0.line.map(String.init) ?? "-") \($0.rule.rawValue)" } == [
                "- proof-uncited", "2 proof-admitted", "3 proof-changed", "4 proof-missing",
                "5 proof-unknown-prover", "6 proof-unattached",
            ]
        )
        #expect(findings.first { $0.rule == .proofAdmitted }?.message.contains("sorryAx") == true)
        #expect(findings.first { $0.rule == .proofUncited }?.message.contains("Litmus.A.uncited") == true)
        // Without a lock nothing has changed; with every citation sound, nothing is reported but what is uncited.
        let clean = ProofCheck.findings(
            annotations: [Self.cite("Litmus.A.headline")],
            problems: [],
            configuration: ProofConfiguration(lean: Self.configuration.lean, require: ["lean:Litmus.A.headline"]),
            facts: facts,
            lock: nil
        )
        #expect(clean.isEmpty)
    }

    @Test func `the lock records each cited statement's fingerprint`() {
        let facts = [
            "lean": ProofFacts(declarations: ["X": ProofDeclaration(kind: "theorem", statement: "9", axioms: [])])
        ]
        #expect(
            ProofCheck.lock(annotations: [Self.cite("X"), Self.cite("Y")], facts: facts).statements == ["lean:X": "9"]
        )
    }

    @Test func `an unknown key under proofs fails, so a typo never turns the check off`() throws {
        let decoder = JSONDecoder()
        #expect(throws: (any Error).self) {
            try decoder.decode(ProofConfiguration.self, from: Data(#"{"lean": {"projekt": "p", "imports": []}}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try decoder.decode(ProofConfiguration.self, from: Data(#"{"leen": {}}"#.utf8))
        }
        let read = try decoder.decode(
            ProofConfiguration.self,
            from: Data(#"{"lean": {"project": "p", "imports": ["M"]}, "require": ["lean:M.t"]}"#.utf8)
        )
        #expect(read.axioms == ProofConfiguration.standardAxioms && read.provers == ["lean"])
    }

    @Test func `a lean-toolchain pins an exact release; a channel or anything else does not`() {
        let pinned = ProofConfiguration.Lean.pinnedRelease
        #expect(pinned("leanprover/lean4:v4.21.0\n") == "leanprover/lean4:v4.21.0")
        #expect(pinned("leanprover/lean4:v4.22.0-rc3") == "leanprover/lean4:v4.22.0-rc3")
        #expect(pinned("v4.21.0") == "v4.21.0")
        for unpinned in [
            "stable", "nightly", "leanprover/lean4:stable", "leanprover/lean4:nightly-2026-11-01", "v4.21",
            "leanprover/lean4:v4.21.0 extra", "v4.21.0-beta", "", "leanprover/lean4:v4.x.0",
        ] {
            #expect(pinned(unpinned) == nil, "\(unpinned)")
        }
    }

    @Test func `lake runs get a deadline and only the variables the configuration names`() throws {
        let decoder = JSONDecoder()
        let plain = try decoder.decode(
            ProofConfiguration.Lean.self,
            from: Data(#"{"project": "p", "imports": []}"#.utf8)
        )
        #expect(plain.timeout == .seconds(1800) && plain.environment == nil)
        let set = try decoder.decode(
            ProofConfiguration.Lean.self,
            from: Data(#"{"project": "p", "imports": [], "timeoutSeconds": 60, "environment": ["LEAN_CC"]}"#.utf8)
        )
        #expect(set.timeout == .seconds(60) && set.environment == ["LEAN_CC"])
        let zero = try decoder.decode(
            ProofConfiguration.Lean.self,
            from: Data(#"{"project": "p", "imports": [], "timeoutSeconds": 0}"#.utf8)
        )
        #expect(zero.timeout == .seconds(1))
    }

    @Test func `SMT-LIB2 specs expose whole-file and top-level definitions with trivia-insensitive fingerprints`() {
        let specA = """
            ; comment one
            (set-logic QF_BV)
            (declare-const pn (_ BitVec 64))
            (define-fun max_pn () (_ BitVec 64) (_ bv4611686018427387903 64))
            (check-sat)
            """
        let specSame = """
            ; completely different comment!
            (set-logic   QF_BV)
            (declare-const pn (_ BitVec 64))
            (define-fun max_pn () (_ BitVec 64)
                (_ bv4611686018427387903 64))
            (check-sat)
            """
        let specChanged = specA.replacing("4611686018427387903", with: "4611686018427387902")

        let fA = SMT2Names.facts(modules: [("quic_pn", specA)])
        let fSame = SMT2Names.facts(modules: [("quic_pn", specSame)])
        let fChanged = SMT2Names.facts(modules: [("quic_pn", specChanged)])

        #expect(fA.declarations.keys.sorted() == ["quic_pn", "quic_pn!max_pn", "quic_pn!pn"])
        #expect(fA.declarations["quic_pn"]?.kind == "spec")
        #expect(fA.declarations["quic_pn!max_pn"]?.kind == "definition")
        #expect(fA.declarations["quic_pn!pn"]?.kind == "declaration")
        #expect(fA.declarations["quic_pn"]?.statement == fSame.declarations["quic_pn"]?.statement)
        #expect(fA.declarations["quic_pn!max_pn"]?.statement == fSame.declarations["quic_pn!max_pn"]?.statement)
        #expect(fA.declarations["quic_pn"]?.statement != fChanged.declarations["quic_pn"]?.statement)
        #expect(fA.declarations["quic_pn!max_pn"]?.statement != fChanged.declarations["quic_pn!max_pn"]?.statement)
    }

    @Test func `bidirectional lock flags Swift declaration body drift as proof-code-changed while ignoring comments`() {
        let swiftV1 = """
            struct Limiter {
                // @fc:proof realizes smt2:quic_pn!max_pn
                func check(_ pn: UInt64) -> Bool {
                    pn <= 4611686018427387903
                }
            }
            """
        let swiftReformatted = """
            struct Limiter {
                /// Updated doc comment only.
                // @fc:proof realizes smt2:quic_pn!max_pn
                func check(_ pn: UInt64) -> Bool {
                    // inline comment
                    pn <= 4611686018427387903
                }
            }
            """
        let swiftDrifted = """
            struct Limiter {
                // @fc:proof realizes smt2:quic_pn!max_pn
                func check(_ pn: UInt64) -> Bool {
                    pn < 4611686018427387903
                }
            }
            """
        let smtFacts = [
            "smt2": SMT2Names.facts(modules: [
                ("quic_pn", "(define-fun max_pn () (_ BitVec 64) (_ bv4611686018427387903 64))")
            ])
        ]
        let cfg = ProofConfiguration(smt2: .init(paths: ["docs/formal"]), require: ["smt2:quic_pn!max_pn"])
        let scanV1 = Self.scan(swiftV1)
        let lock = ProofCheck.lock(annotations: scanV1.annotations, facts: smtFacts)

        // Comment/whitespace edit -> zero findings
        let scanReformatted = Self.scan(swiftReformatted)
        #expect(
            ProofCheck.findings(
                annotations: scanReformatted.annotations,
                problems: [],
                configuration: cfg,
                facts: smtFacts,
                lock: lock
            ).isEmpty
        )

        // Semantic edit (`<=` -> `<`) -> proof-code-changed!
        let scanDrifted = Self.scan(swiftDrifted)
        let driftedFindings = ProofCheck.findings(
            annotations: scanDrifted.annotations,
            problems: [],
            configuration: cfg,
            facts: smtFacts,
            lock: lock
        )
        #expect(driftedFindings.map(\.rule) == [.proofCodeChanged])
        #expect(driftedFindings.first?.message.contains("Limiter.check(_:)") == true)
    }

    @Test func `unknown keys under proofs.smt2 are rejected`() throws {
        let decoder = JSONDecoder()
        #expect(throws: (any Error).self) {
            try decoder.decode(ProofConfiguration.self, from: Data(#"{"smt2": {"path": ["docs/formal"]}}"#.utf8))
        }
        let ok = try decoder.decode(ProofConfiguration.self, from: Data(#"{"smt2": {"paths": ["docs/formal"]}}"#.utf8))
        #expect(ok.provers == ["smt2"])
    }
}
