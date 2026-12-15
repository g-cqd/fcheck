public import ProjectModel

/// The `proofs` object of `.fcheck.json`: where the formal statements are, which ones the code must cite, and which
/// axioms a cited statement may rest on.
///
/// ```json
/// "proofs": {
///   "lean": { "project": "proofs", "imports": ["Litmus"] },
///   "tla": { "paths": ["docs/formal"] },
///   "require": ["lean:Litmus.Covering.close_exact"],
///   "axioms": ["propext", "Classical.choice", "Quot.sound"]
/// }
/// ```
public struct ProofConfiguration: Codable, Sendable, Equatable {
    public struct Lean: Codable, Sendable, Equatable {
        /// The Lake project's directory (the one holding `lakefile.toml` or `lakefile.lean`), relative to the
        /// configuration file.
        public var project: String
        /// The modules to import: every cited name must be reachable from them.
        public var imports: [String]
        /// The `lake` executable; `lake` on the `PATH` by default.
        public var lake: String?
        /// How long each `lake` run may take, in seconds, before its process group is stopped (default 1800).
        public var timeoutSeconds: Int?
        /// Environment variables passed to `lake` beyond the scrubbed set (`PATH`, `HOME`, the locale, `TMPDIR`,
        /// `TERM`, and `ELAN_HOME`): nothing else of the runner's environment reaches the prover.
        public var environment: [String]?

        /// Each `lake` run's deadline.
        public var timeout: Duration { .seconds(max(1, timeoutSeconds ?? 1800)) }

        public init(
            project: String,
            imports: [String],
            lake: String? = nil,
            timeoutSeconds: Int? = nil,
            environment: [String]? = nil
        ) {
            self.project = project
            self.imports = imports
            self.lake = lake
            self.timeoutSeconds = timeoutSeconds
            self.environment = environment
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case project, imports, lake, timeoutSeconds, environment
        }

        /// The keys as written, decoded by the compiler once the unknown ones are refused.
        private struct Fields: Decodable {
            var project: String
            var imports: [String]
            var lake: String?
            var timeoutSeconds: Int?
            var environment: [String]?
        }

        public init(from decoder: any Decoder) throws {
            try UnknownKeys.reject(in: decoder, known: CodingKeys.allCases.map(\.rawValue), within: "proofs.lean")
            let fields = try Fields(from: decoder)
            self.init(
                project: fields.project,
                imports: fields.imports,
                lake: fields.lake,
                timeoutSeconds: fields.timeoutSeconds,
                environment: fields.environment
            )
        }

        /// The exact Lean release a `lean-toolchain` file names (`leanprover/lean4:v4.21.0`, `v4.22.0-rc3`), or nil
        /// for a channel (`stable`, `nightly`, `leanprover/lean4:stable`) or anything else: a proof checked by
        /// whichever Lean is current is not reproducible.
        public static func pinnedRelease(toolchain text: String) -> String? {
            let trimmed = text.drop { $0.isWhitespace }.reversed().drop { $0.isWhitespace }.reversed()
            let value = String(trimmed)
            guard !value.isEmpty, !value.contains(where: \.isWhitespace) else { return nil }
            let release = value.split(separator: ":").last.map(String.init) ?? value
            guard release.hasPrefix("v") else { return nil }
            let parts = release.dropFirst().split(separator: "-", maxSplits: 1)
            let numbers = parts.first?.split(separator: ".", omittingEmptySubsequences: false) ?? []
            guard numbers.count == 3, numbers.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
                return nil
            }
            if parts.count == 2 {
                let suffix = parts[1]
                guard suffix.hasPrefix("rc"), suffix.count > 2, suffix.dropFirst(2).allSatisfy(\.isNumber) else {
                    return nil
                }
            }
            return value
        }
    }

    public struct TLA: Codable, Sendable, Equatable {
        /// Directories or `.tla` files, relative to the configuration file; each directory's `.tla` and `.cfg` files
        /// are read.
        public var paths: [String]
        /// Optional pure-Swift TLA+ checker command on `PATH` (default `aemiformal`).
        public var checker: String?
        /// Whether `fcheck proofs` executes the TLA+ model checker on `.tla` + `.cfg` pairs (default false).
        public var verify: Bool?
        /// Parallel worker count for `aemiformal tlc` (default 2).
        public var workers: Int?
        /// Whether to disable deadlock checking (matching TLC `-deadlock`).
        public var noDeadlock: Bool?
        /// Per-model timeout in seconds (default 60).
        public var timeoutSeconds: Int?

        public var timeout: Duration { .seconds(max(1, timeoutSeconds ?? 60)) }

        public init(
            paths: [String],
            checker: String? = nil,
            verify: Bool? = nil,
            workers: Int? = nil,
            noDeadlock: Bool? = nil,
            timeoutSeconds: Int? = nil
        ) {
            self.paths = paths
            self.checker = checker
            self.verify = verify
            self.workers = workers
            self.noDeadlock = noDeadlock
            self.timeoutSeconds = timeoutSeconds
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case paths, checker, verify, workers, noDeadlock, timeoutSeconds
        }

        private struct Fields: Decodable {
            var paths: [String]
            var checker: String?
            var verify: Bool?
            var workers: Int?
            var noDeadlock: Bool?
            var timeoutSeconds: Int?
        }

        public init(from decoder: any Decoder) throws {
            try UnknownKeys.reject(in: decoder, known: CodingKeys.allCases.map(\.rawValue), within: "proofs.tla")
            let fields = try Fields(from: decoder)
            self.init(
                paths: fields.paths,
                checker: fields.checker,
                verify: fields.verify,
                workers: fields.workers,
                noDeadlock: fields.noDeadlock,
                timeoutSeconds: fields.timeoutSeconds
            )
        }
    }

    public struct Rocq: Codable, Sendable, Equatable {
        /// Directories or `.v` files, relative to the configuration file.
        public var paths: [String]
        /// Optional `rocq` / `coqtop` command name on `PATH` (reserved for live checking).
        public var command: String?
        /// Timeout in seconds for external Rocq execution (default 1800).
        public var timeoutSeconds: Int?

        public var timeout: Duration { .seconds(max(1, timeoutSeconds ?? 1800)) }

        public init(paths: [String], command: String? = nil, timeoutSeconds: Int? = nil) {
            self.paths = paths
            self.command = command
            self.timeoutSeconds = timeoutSeconds
        }

        private enum CodingKeys: String, CodingKey, CaseIterable { case paths, command, timeoutSeconds }

        private struct Fields: Decodable {
            var paths: [String]
            var command: String?
            var timeoutSeconds: Int?
        }

        public init(from decoder: any Decoder) throws {
            try UnknownKeys.reject(in: decoder, known: CodingKeys.allCases.map(\.rawValue), within: "proofs.rocq")
            let fields = try Fields(from: decoder)
            self.init(paths: fields.paths, command: fields.command, timeoutSeconds: fields.timeoutSeconds)
        }
    }

    public struct SMT2: Codable, Sendable, Equatable {
        /// Directories or `.smt2` files, relative to the configuration file.
        public var paths: [String]
        /// Optional SMT solver command name on `PATH` (e.g. `z3`, `cvc5`).
        public var solver: String?
        /// Whether `fcheck proofs` executes the SMT solver on every cited `.smt2` file (default false).
        public var verify: Bool?
        /// Per-file solver timeout in seconds (default 60).
        public var timeoutSeconds: Int?

        public var timeout: Duration { .seconds(max(1, timeoutSeconds ?? 60)) }

        public init(
            paths: [String],
            solver: String? = nil,
            verify: Bool? = nil,
            timeoutSeconds: Int? = nil
        ) {
            self.paths = paths
            self.solver = solver
            self.verify = verify
            self.timeoutSeconds = timeoutSeconds
        }

        private enum CodingKeys: String, CodingKey, CaseIterable { case paths, solver, verify, timeoutSeconds }

        private struct Fields: Decodable {
            var paths: [String]
            var solver: String?
            var verify: Bool?
            var timeoutSeconds: Int?
        }

        public init(from decoder: any Decoder) throws {
            try UnknownKeys.reject(in: decoder, known: CodingKeys.allCases.map(\.rawValue), within: "proofs.smt2")
            let fields = try Fields(from: decoder)
            self.init(
                paths: fields.paths,
                solver: fields.solver,
                verify: fields.verify,
                timeoutSeconds: fields.timeoutSeconds
            )
        }
    }

    public var lean: Lean?
    public var rocq: Rocq?
    public var tla: TLA?
    public var smt2: SMT2?
    /// `prover:name` statements that some code must cite: the headline theorems.
    public var require: [String]
    /// The axioms a cited Lean or Rocq statement may rest on; Lean's standard three by default. `sorryAx` and `Admitted` are never allowed.
    public var axioms: [String]

    public static let standardAxioms = ["Classical.choice", "Quot.sound", "propext"]

    public init(
        lean: Lean? = nil,
        rocq: Rocq? = nil,
        tla: TLA? = nil,
        smt2: SMT2? = nil,
        require: [String] = [],
        axioms: [String] = standardAxioms
    ) {
        self.lean = lean
        self.rocq = rocq
        self.tla = tla
        self.smt2 = smt2
        self.require = require
        self.axioms = axioms
    }

    private enum CodingKeys: String, CodingKey, CaseIterable { case lean, rocq, tla, smt2, require, axioms }

    public init(from decoder: any Decoder) throws {
        try UnknownKeys.reject(in: decoder, known: CodingKeys.allCases.map(\.rawValue), within: "proofs")
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lean = try values.decodeIfPresent(Lean.self, forKey: .lean)
        rocq = try values.decodeIfPresent(Rocq.self, forKey: .rocq)
        tla = try values.decodeIfPresent(TLA.self, forKey: .tla)
        smt2 = try values.decodeIfPresent(SMT2.self, forKey: .smt2)
        require = try values.decodeIfPresent([String].self, forKey: .require) ?? []
        axioms = try values.decodeIfPresent([String].self, forKey: .axioms) ?? Self.standardAxioms
    }

    /// The provers configured, by the name annotations use.
    public var provers: Set<String> {
        var names: Set<String> = []
        if lean != nil { names.insert("lean") }
        if rocq != nil { names.insert("rocq") }
        if tla != nil { names.insert("tla") }
        if smt2 != nil { names.insert("smt2") }
        return names
    }
}

/// The statements' fingerprints as last reviewed: `.fcheck-proofs.json`. A statement whose fingerprint differs has
/// changed since the code citing it was last read against it.
public struct ProofLock: Codable, Sendable, Equatable {
    public var version = 1
    /// `prover:name` → formal statement fingerprint.
    public var statements: [String: String]
    /// `<declaration>|<prover:name>` → normalized Swift declaration AST fingerprint (bidirectional drift check).
    public var declarations: [String: String]?

    public init(statements: [String: String] = [:], declarations: [String: String]? = nil) {
        self.statements = statements
        self.declarations = declarations
    }

    public static func declarationKey(declaration: String, reference: String) -> String {
        "\(declaration)|\(reference)"
    }

    public static let fileName = ".fcheck-proofs.json"
}

/// One problem `fcheck proofs` reports.
public struct ProofFinding: Sendable, Equatable, Codable {
    public enum Rule: String, Sendable, Codable, CaseIterable {
        /// A cited name the prover does not declare.
        case proofMissing = "proof-missing"
        /// A cited statement rests on an axiom outside the allowed ones (`sorryAx` among them).
        case proofAdmitted = "proof-admitted"
        /// A required statement no code cites.
        case proofUncited = "proof-uncited"
        /// A cited statement changed since the lock was written: read the citing code against it again.
        case proofChanged = "proof-changed"
        /// A cited Swift declaration's AST changed since the lock was written: re-verify it against the proof.
        case proofCodeChanged = "proof-code-changed"
        /// A directive that is malformed, or not directly before a declaration.
        case proofUnattached = "proof-unattached"
        /// A directive naming a prover the configuration does not set up.
        case proofUnknownProver = "proof-unknown-prover"
        /// An SMT/prover execution failed or returned an unexpected/counterexample verdict.
        case proofSolverFailed = "proof-solver-failed"

        public var severity: Severity {
            switch self {
            case .proofChanged, .proofCodeChanged, .proofUnattached: .warning
            default: .error
            }
        }

        public var summary: String {
            switch self {
            case .proofMissing: "A cited name is not declared by its prover."
            case .proofAdmitted: "A cited statement rests on an axiom outside the allowed ones (or on sorry/Admitted)."
            case .proofUncited: "A required statement is not cited by any code."
            case .proofChanged:
                "A cited statement changed since the lock: re-read the code citing it, then --write-lock."
            case .proofCodeChanged:
                "A cited declaration changed since the lock: re-verify it against its proof, then --write-lock."
            case .proofUnattached: "A @fc:proof or @Proof directive is malformed or not directly before a declaration."
            case .proofUnknownProver: "A proof citation names a prover the configuration does not set up."
            case .proofSolverFailed:
                "The external solver failed to prove a cited specification or its non-vacuity check."
            }
        }
    }

    public var rule: Rule
    public var severity: Severity
    public var message: String
    /// Where: the annotation, or nil for a finding about the configuration (an uncited requirement).
    public var path: String?
    public var line: Int?
    public var column: Int?

    public init(rule: Rule, message: String, path: String? = nil, line: Int? = nil, column: Int? = nil) {
        self.rule = rule
        self.severity = rule.severity
        self.message = message
        self.path = path
        self.line = line
        self.column = column
    }
}

/// The checks of `fcheck proofs`: every citation resolves, rests on allowed axioms and has not changed since the lock,
/// and every required statement is cited. `Litmus`'s `proofs/` is the reference user.
public enum ProofCheck {
    public static func findings(
        annotations: [ProofAnnotation],
        problems: [(path: String, line: Int, column: Int, message: String)],
        configuration: ProofConfiguration,
        facts: [String: ProofFacts],
        lock: ProofLock?
    ) -> [ProofFinding] {
        var findings: [ProofFinding] = problems.map {
            ProofFinding(rule: .proofUnattached, message: $0.message, path: $0.path, line: $0.line, column: $0.column)
        }
        let allowed = Set(configuration.axioms).subtracting(["sorryAx", "Admitted"])
        for annotation in annotations {
            func finding(_ rule: ProofFinding.Rule, _ message: String) -> ProofFinding {
                ProofFinding(
                    rule: rule,
                    message: message,
                    path: annotation.path,
                    line: annotation.line,
                    column: annotation.column
                )
            }
            guard configuration.provers.contains(annotation.prover), let known = facts[annotation.prover] else {
                findings.append(
                    finding(
                        .proofUnknownProver,
                        "`\(annotation.prover)` is not set up under `proofs` in .fcheck.json (cited by \(annotation.declaration ?? "?"))"
                    )
                )
                continue
            }
            guard let declaration = known.declarations[annotation.name] else {
                findings.append(
                    finding(
                        .proofMissing,
                        "\(annotation.reference) is not declared (cited by \(annotation.declaration ?? "?"))"
                    )
                )
                continue
            }
            // Report #14 C (`proofs/lean1`, `proofs/tla1`): a proof citation MUST resolve to an
            // actually verified theorem/lemma (Lean/Rocq) or checked invariant/property (TLA+) —
            // never a plain `def`/`structure` statement or an unchecked TLA+ definition!
            if let invalidKindMsg = Self.validateCitedDeclarationKind(
                prover: annotation.prover,
                kind: declaration.kind,
                reference: annotation.reference
            ) {
                findings.append(finding(.proofAdmitted, invalidKindMsg))
            }
            let extra = (declaration.axioms ?? []).filter { !allowed.contains($0) }
            if !extra.isEmpty {
                findings.append(
                    finding(
                        .proofAdmitted,
                        "\(annotation.reference) rests on \(extra.joined(separator: ", ")), outside the allowed axioms"
                    )
                )
            }
            if let lock, let statement = declaration.statement, let locked = lock.statements[annotation.reference],
                locked != statement
            {
                findings.append(
                    finding(
                        .proofChanged,
                        "\(annotation.reference) changed since the lock: re-read \(annotation.declaration ?? "the code") against it, then run with --write-lock"
                    )
                )
            }
            if let lock, let declName = annotation.declaration, let currentCode = annotation.codeFingerprint,
                let lockedCode = lock.declarations?[
                    ProofLock.declarationKey(declaration: declName, reference: annotation.reference)
                ],
                lockedCode != currentCode
            {
                findings.append(
                    finding(
                        .proofCodeChanged,
                        "\(declName) changed since the lock for \(annotation.reference): re-verify the implementation against the proof, then run with --write-lock"
                    )
                )
            }
        }
        let cited = Set(annotations.map(\.reference))
        for required in configuration.require where !cited.contains(required) {
            findings.append(ProofFinding(rule: .proofUncited, message: "\(required) is required and no code cites it"))
        }
        return findings.sorted {
            ($0.path ?? "", $0.line ?? 0, $0.column ?? 0, $0.rule.rawValue) < (
                $1.path ?? "", $1.line ?? 0, $1.column ?? 0, $1.rule.rawValue
            )
        }
    }

    private static func validateCitedDeclarationKind(prover: String, kind: String?, reference: String) -> String? {
        guard let kind else { return nil }
        switch prover {
        case "lean":
            let allowedLean: Set<String> = ["theorem", "lemma"]
            if !allowedLean.contains(kind) {
                return "\(reference) has Lean kind `\(kind)` (only proved `theorem`/`lemma` declarations may be cited)"
            }
        case "tla":
            let allowedTLA: Set<String> = ["invariant", "property", "theorem"]
            if !allowedTLA.contains(kind) {
                return
                    "\(reference) is a TLA+ `\(kind)` not listed as an INVARIANT/PROPERTY in the .cfg (unchecked definition)"
            }
        case "rocq":
            let allowedRocq: Set<String> = ["theorem", "lemma", "proposition", "corollary", "fact", "remark"]
            if !allowedRocq.contains(kind.lowercased()) {
                return "\(reference) has Rocq kind `\(kind)` (only proved theorem/lemma declarations may be cited)"
            }
        default:
            break
        }
        return nil
    }

    /// The lock for the cited statements and Swift declarations as they are now.
    public static func lock(annotations: [ProofAnnotation], facts: [String: ProofFacts]) -> ProofLock {
        var statements: [String: String] = [:]
        var declarations: [String: String] = [:]
        for annotation in annotations {
            if let statement = facts[annotation.prover]?.declarations[annotation.name]?.statement {
                statements[annotation.reference] = statement
            }
            if let declName = annotation.declaration, let code = annotation.codeFingerprint {
                declarations[ProofLock.declarationKey(declaration: declName, reference: annotation.reference)] = code
            }
        }
        return ProofLock(statements: statements, declarations: declarations.isEmpty ? nil : declarations)
    }
}

/// A key the configuration does not know fails the run: a typo never quietly turns a check off.
enum UnknownKeys {
    struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static func reject(in decoder: any Decoder, known: [String], within object: String) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        if let unknown = container.allKeys.map(\.stringValue).filter({ !known.contains($0) }).sorted().first {
            throw DecodingError.dataCorruptedError(
                forKey: AnyKey(stringValue: unknown),
                in: container,
                debugDescription: "unknown key \"\(object).\(unknown)\""
            )
        }
    }
}
