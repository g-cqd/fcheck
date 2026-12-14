internal import FCheckContracts
internal import ProjectModel

/// An auditable, deterministic receipt of a `fcheck proofs` or `fcheck verify` run.
///
/// Follows Google Anneal's receipt discipline: every report states explicitly what was proved,
/// what was checked only syntactically, which axioms were permitted, and what remains in the
/// Trusted Computing Base (TCB).
@Proof(.realizes, .tla("VerifyPipeline!Safe"))
public struct VerificationReceipt: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// Every obligation was checked by a kernel or solver and passed with zero findings.
        case verified
        /// Checks passed, but at least one prover ran in syntax-only mode or warnings were present.
        case tainted
        /// One or more errors or failed proof obligations were reported.
        case failed
    }

    public struct ProverSummary: Codable, Sendable, Equatable {
        /// `lean`, `rocq`, `smt2`, `tla`.
        public var prover: String
        /// `kernel` (Lean/Rocq kernel), `solver` (Z3/CVC5/AemiFormal), `model-checker`, or `syntax` (source-only index).
        public var mode: String
        /// Pinned toolchain string or solver name when available (e.g. `leanprover/lean4:v4.21.0`, `aemiformal`).
        public var toolchain: String?
        /// Exact verification path (`fast`, `certified-rup`, `external`, `explicit-bfs`, `por`, `syntax-only`) (H8).
        public var verificationPath: String?
        /// Effective bit-width when bounded bit-vector arithmetic is used (`nil` when unbounded) (H8).
        public var bitWidth: Int?
        /// Reductions enabled (e.g. `["POR"]`) (H8).
        public var reductions: [String]?
        /// Number of declared statements indexed or verified.
        public var statementsChecked: Int
        /// Number of specs whose solver checks passed (SMT2/TLA).
        public var solverChecksPassed: Int?

        public init(
            prover: String,
            mode: String,
            toolchain: String? = nil,
            verificationPath: String? = nil,
            bitWidth: Int? = nil,
            reductions: [String]? = nil,
            statementsChecked: Int,
            solverChecksPassed: Int? = nil
        ) {
            self.prover = prover
            self.mode = mode
            self.toolchain = toolchain
            self.verificationPath = verificationPath
            self.bitWidth = bitWidth
            self.reductions = reductions
            self.statementsChecked = statementsChecked
            self.solverChecksPassed = solverChecksPassed
        }
    }

    public struct CitationSummary: Codable, Sendable, Equatable {
        public var role: ProofAnnotation.Role
        public var reference: String
        public var declaration: String
        public var path: String
        public var line: Int
        public var codeFingerprint: String?
        public var statementFingerprint: String?
        public var axioms: [String]?

        public init(
            role: ProofAnnotation.Role,
            reference: String,
            declaration: String,
            path: String,
            line: Int,
            codeFingerprint: String?,
            statementFingerprint: String?,
            axioms: [String]?
        ) {
            self.role = role
            self.reference = reference
            self.declaration = declaration
            self.path = path
            self.line = line
            self.codeFingerprint = codeFingerprint
            self.statementFingerprint = statementFingerprint
            self.axioms = axioms
        }
    }

    public var schemaVersion: Int = 1
    public var tool: String = ToolInfo.name
    public var version: String = ToolInfo.version
    public var status: Status
    public var allowedAxioms: [String]
    public var provers: [ProverSummary]
    public var citations: [CitationSummary]
    public var findings: [ProofFinding]
    public var tcbAssumptions: [String]

    public init(
        status: Status,
        allowedAxioms: [String],
        provers: [ProverSummary],
        citations: [CitationSummary],
        findings: [ProofFinding],
        tcbAssumptions: [String]
    ) {
        self.status = status
        self.allowedAxioms = allowedAxioms
        self.provers = provers
        self.citations = citations
        self.findings = findings
        self.tcbAssumptions = tcbAssumptions
    }

    /// Returns `true` iff a receipt status rank represents a fully verified (non-tainted, non-failed) run.
    @Proof(.realizes, .smt2("isReceiptVerifiedRank"))
    @Spec(
        requires: ["rank >= 0", "rank <= 2"],
        ensures: ["implies(result, rank == 0)", "implies(rank > 0, !result)"]
    )
    static func isReceiptVerifiedRank(_ rank: Int) -> Bool {
        rank == 0
    }

    /// Computes the receipt status lattice rank (`0` = verified, `1` = tainted, `2` = failed),
    /// ensuring errors can never be downgraded and syntax-only provers can never claim `verified`.
    @Proof(.realizes, .smt2("receiptStatusRank"))
    @Spec(
        ensures: [
            "result >= 0",
            "result <= 2",
            "implies(hasError, result == 2)",
            "implies(!hasError && (hasWarning || hasSyntaxOnly), result == 1)",
            "implies(!hasError && !hasWarning && !hasSyntaxOnly, result == 0)",
        ]
    )
    static func receiptStatusRank(hasError: Bool, hasWarning: Bool, hasSyntaxOnly: Bool) -> Int {
        if hasError {
            return 2
        }
        if hasWarning || hasSyntaxOnly {
            return 1
        }
        return 0
    }

    /// Builds a receipt from citations, prover facts, findings, and prover execution modes.
    public static func make(
        annotations: [ProofAnnotation],
        configuration: ProofConfiguration,
        facts: [String: ProofFacts],
        provers: [ProverSummary],
        findings: [ProofFinding],
        rootPath: String? = nil
    ) -> Self {
        let hasError = findings.contains { $0.severity == .error }
        let hasWarning = findings.contains { $0.severity == .warning }
        let hasSyntaxOnly = provers.contains { $0.mode == "syntax" }
        let rank = receiptStatusRank(hasError: hasError, hasWarning: hasWarning, hasSyntaxOnly: hasSyntaxOnly)
        let status: Status =
            if isReceiptVerifiedRank(rank) { .verified } else if rank == 1 { .tainted } else { .failed }

        let prefix = rootPath.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let relativize: (String) -> String = { path in
            if let prefix, path.hasPrefix(prefix) {
                return String(path.dropFirst(prefix.count))
            }
            return path
        }
        let citations = annotations.map { ann in
            let decl = facts[ann.prover]?.declarations[ann.name]
            return CitationSummary(
                role: ann.role,
                reference: ann.reference,
                declaration: ann.declaration ?? "?",
                path: relativize(ann.path),
                line: ann.line,
                codeFingerprint: ann.codeFingerprint,
                statementFingerprint: decl?.statement,
                axioms: decl?.axioms
            )
        }
        var assumptions = [
            "Swift compiler (swiftc) and target platform semantics",
            "SwiftSyntax source parser and AST token fingerprinting",
        ]
        for prover in provers {
            switch prover.mode {
            case "kernel", "independent-kernel":
                assumptions.append("\(prover.prover) proof kernel (\(prover.toolchain ?? "unpinned"))")
            case "solver":
                assumptions.append("\(prover.prover) SMT solver (\(prover.toolchain ?? "PATH"))")
            case "model-checker":
                assumptions.append("\(prover.prover) explicit-state model checker (\(prover.toolchain ?? "PATH"))")
            default:
                assumptions.append(
                    "\(prover.prover) checked in syntax-only mode (external model/prover execution not verified by fcheck)"
                )
            }
        }
        return Self(
            status: status,
            allowedAxioms: configuration.axioms.sorted(),
            provers: provers.sorted { $0.prover < $1.prover },
            citations: citations,
            findings: findings,
            tcbAssumptions: assumptions
        )
    }
}
