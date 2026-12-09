internal import AemiText

/// What a prover says about one declaration.
public struct ProofDeclaration: Sendable, Equatable, Codable {
    /// `theorem`, `def`, `axiom`, `inductive`, `constructor`, `opaque`, `other` (Lean); `definition`, `theorem`,
    /// `invariant`, `property` (TLA+).
    public var kind: String
    /// A fingerprint of the statement: it changes when the statement does. Nil where the prover gives none.
    public var statement: String?
    /// The axioms the declaration rests on (Lean's `#print axioms`); nil where the prover gives none.
    public var axioms: [String]?

    public init(kind: String, statement: String? = nil, axioms: [String]? = nil) {
        self.kind = kind
        self.statement = statement
        self.axioms = axioms
    }
}

/// What one prover says about the names the code cites: each declared one, keyed by name; a name absent is not
/// declared.
public struct ProofFacts: Sendable, Equatable {
    public var declarations: [String: ProofDeclaration] = [:]

    public init(declarations: [String: ProofDeclaration] = [:]) {
        self.declarations = declarations
    }
}

/// The Lean side: a generated Lean file asks the project's own environment, so names, axioms and statements are
/// Lean's, not a reading of the source.
public enum LeanReport {
    /// The line prefix of the generated program's output.
    static let marker = "FCHECK\t"

    /// The Lean file that reports on `names`, importing `imports` (the project's modules).
    public static func program(imports: [String], names: [String]) -> String {
        var text = "import Lean\n"
        for module in imports { text += "import \(module)\n" }
        text += """
            open Lean Elab Command

            /-- fcheck: for each name, whether it is declared, its kind, a fingerprint of its statement, and the axioms
            it rests on. Generated; not part of the project. -/
            elab "#fcheck_report " ids:ident* : command => do
              let env ← getEnv
              for id in ids do
                let n := id.getId
                match env.find? n with
                | none => IO.println s!"FCHECK\\t{n}\\tmissing\\t\\t"
                | some info =>
                  let kind := match info with
                    | .thmInfo _ => "theorem" | .defnInfo _ => "def" | .axiomInfo _ => "axiom"
                    | .inductInfo _ => "inductive" | .ctorInfo _ => "constructor" | .opaqueInfo _ => "opaque"
                    | _ => "other"
                  let axioms ← liftCoreM (Lean.collectAxioms n)
                  let sorted := axioms.toList.map toString |>.toArray.qsort (· < ·) |>.toList
                  IO.println s!"FCHECK\\t{n}\\t{kind}\\t{hash info.type}\\t{",".intercalate sorted}"

            """
        // One name per line: a name Lean cannot even parse fails that line only.
        for name in names { text += "#fcheck_report \(name)\n" }
        return text
    }

    /// The facts in the program's output; lines that are not its own are ignored.
    public static func facts(_ output: String) -> ProofFacts {
        var facts = ProofFacts()
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix(marker) {
            let fields = line.dropFirst(marker.count).split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 4 else { continue }
            let name = String(fields[0])
            let kind = String(fields[1])
            guard kind != "missing" else { continue }
            let axioms = fields[3].isEmpty ? [] : fields[3].split(separator: ",").map(String.init)
            facts.declarations[name] = ProofDeclaration(kind: kind, statement: String(fields[2]), axioms: axioms)
        }
        return facts
    }
}

/// The TLA+ side: the names a module declares at its top level, and the invariants and properties its configurations
/// check. A reading of the source, not of SANY's tree: a definition is a line `Name ==` or `Name(args) ==` at the
/// start, a theorem `THEOREM Name ==`; a name is cited as `Module!Name`.
public enum TLANames {
    public static func facts(modules: [(name: String, text: String)], configurations: [String] = []) -> ProofFacts {
        var facts = ProofFacts()
        var checked: Set<String> = []
        for configuration in configurations {
            var keyword = ""
            for raw in configuration.split(whereSeparator: \.isNewline) {
                let words = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard let first = words.first, !first.hasPrefix("\\*") else { continue }
                if ["INVARIANT", "INVARIANTS", "PROPERTY", "PROPERTIES"].contains(first) {
                    keyword = first
                    checked.formUnion(words.dropFirst())
                } else if first.uppercased() == first, first.allSatisfy(\.isLetter) {
                    keyword = first
                } else if keyword.hasPrefix("INVARIANT") || keyword.hasPrefix("PROPERT") {
                    checked.formUnion(words)
                }
            }
        }
        for module in modules {
            for raw in module.text.split(whereSeparator: \.isNewline) {
                let line = String(raw)
                guard let first = line.first, first.isLetter else { continue }
                var name: String?
                var kind = "definition"
                if line.hasPrefix("THEOREM ") || line.hasPrefix("LEMMA ") {
                    let rest = line.split(separator: " ").dropFirst().first.map(String.init)
                    if let rest, line.contains("==") { name = rest }
                    kind = "theorem"
                } else if let range = line.firstRange(of: "==") {
                    let head = line[..<range.lowerBound].trimmedHorizontalWhitespace
                    let identifier = head.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                    let rest = head.dropFirst(identifier.count)
                    if !identifier.isEmpty, rest.isEmpty || rest.hasPrefix("(") || rest.hasPrefix("[") {
                        name = String(identifier)
                    }
                }
                guard let name else { continue }
                if checked.contains(name) { kind = "invariant" }
                facts.declarations["\(module.name)!\(name)"] = ProofDeclaration(kind: kind)
            }
        }
        return facts
    }
}

/// The SMT-LIB2 side: each `.smt2` file exposes both the whole specification (`<stem>`, kind `spec`)
/// and every top-level `define-fun`, `define-fun-rec`, `declare-const`, and `declare-fun`
/// (`<stem>!<name>`), each fingerprinted by SHA-256 of its comment/whitespace-normalized S-expression.
public enum SMT2Names {
    public static func facts(modules: [(name: String, text: String)]) -> ProofFacts {
        var facts = ProofFacts()
        for module in modules {
            facts.declarations[module.name] = ProofDeclaration(
                kind: "spec",
                statement: ProofFingerprint.smt2(module.text)
            )
            for expr in topLevelExpressions(in: module.text) {
                let normalized = ProofFingerprint.normalizeSMT2(expr)
                guard normalized.hasPrefix("("), normalized.hasSuffix(")") else { continue }
                let inner = normalized.dropFirst().dropLast()
                let tokens = inner.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard tokens.count >= 2 else { continue }
                let head = tokens[0]
                let kind: String
                switch head {
                case "define-fun", "define-fun-rec": kind = "definition"
                case "declare-const", "declare-fun": kind = "declaration"
                default: continue
                }
                let rawName = String(tokens[1])
                guard !rawName.isEmpty, !rawName.hasPrefix("(") else { continue }
                facts.declarations["\(module.name)!\(rawName)"] = ProofDeclaration(
                    kind: kind,
                    statement: ProofFingerprint.sha256Hex([UInt8](normalized.utf8))
                )
            }
        }
        return facts
    }

    private static func topLevelExpressions(in text: String) -> [String] {
        var expressions: [String] = []
        var depth = 0
        var inString = false
        var inComment = false
        var current: [Character] = []

        for ch in text {
            if inComment {
                if ch == "\n" || ch == "\r" {
                    inComment = false
                    if depth > 0 { current.append(" ") }
                }
                continue
            }
            if inString {
                if depth > 0 { current.append(ch) }
                if ch == "\"" { inString = false }
                continue
            }
            if ch == ";" {
                inComment = true
                continue
            }
            if ch == "\"" {
                inString = true
                if depth > 0 { current.append(ch) }
                continue
            }
            if ch == "(" {
                if depth == 0 { current.removeAll(keepingCapacity: true) }
                depth += 1
                current.append(ch)
            } else if ch == ")" {
                if depth > 0 {
                    current.append(ch)
                    depth -= 1
                    if depth == 0 {
                        expressions.append(String(current))
                    }
                }
            } else if depth > 0 {
                current.append(ch)
            }
        }
        return expressions
    }
}
