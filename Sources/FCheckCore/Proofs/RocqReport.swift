internal import AemiText

/// The Rocq (formerly Coq) side: supports both offline source inspection of `.v` files (detecting
/// declarations, statement fingerprints, `Admitted.`, and `Axiom`s) and live `rocq`/`coqtop`
/// `Print Assumptions` reporting (analogous to ``LeanReport``).
public enum RocqNames {
    /// Extracts top-level Rocq/Coq theorems, lemmas, definitions, fixpoints, inductives, and
    /// axioms from `.v` source texts.
    ///
    /// Statements are fingerprinted after stripping nested `(* ... *)` comments and normalizing
    /// whitespace. Any theorem closed with `Admitted.` or declared as `Axiom`/`Parameter`/`Conjecture`
    /// records a non-empty `axioms` array so `fcheck proofs` flags it under `proof-admitted`.
    public static func facts(modules: [(name: String, text: String)]) -> ProofFacts {
        var facts = ProofFacts()
        for module in modules {
            let stripped = stripComments(module.text)
            let sentences = splitSentences(stripped)
            // H5: track Axiom/Parameter/Hypothesis/Variable/Conjecture declarations introduced
            // BEFORE each theorem in the same module (so earlier postulates taint theorems that
            // can invoke them, without spuriously tainting earlier closed theorems!).
            var priorAxioms: [String] = []
            var index = 0
            while index < sentences.count {
                let sentence = sentences[index]
                defer { index += 1 }
                guard let header = parseDeclarationHeader(sentence) else { continue }
                let fullName = "\(module.name).\(header.name)"
                let normalizedStmt = normalizeWhitespace(sentence)
                let fingerprint = ProofFingerprint.sha256Hex([UInt8](normalizedStmt.utf8))

                var axioms: [String] = []
                if header.isAxiom {
                    let axTag = "Axiom:\(fullName)"
                    axioms.append(axTag)
                    priorAxioms.append(axTag)
                } else if header.isProofBearing {
                    axioms.append(contentsOf: priorAxioms)
                    // Scan forward until `Qed`, `Defined`, or `Admitted` (and catch inline `admit` / `give_up`, RT-FP2).
                    var cursor = index + 1
                    while cursor < sentences.count {
                        let bodySentence = sentences[cursor]
                        let word = firstWord(of: bodySentence)
                        if word == "Admitted" {
                            axioms.append("Admitted")
                            break
                        }
                        if containsAdmitTactic(bodySentence) {
                            axioms.append("Admitted:tactic")
                        }
                        if word == "Qed" || word == "Defined" || word == "Save" {
                            break
                        }
                        if parseDeclarationHeader(bodySentence) != nil {
                            break
                        }
                        cursor += 1
                    }
                }
                facts.declarations[fullName] = ProofDeclaration(
                    kind: header.kind,
                    statement: fingerprint,
                    axioms: axioms
                )
            }
        }
        return facts
    }

    private struct Header {
        let kind: String
        let name: String
        let isAxiom: Bool
        let isProofBearing: Bool
    }

    private static func stripLeadingAttributes(_ sentence: String) -> String {
        var s = sentence.drop(while: \.isWhitespace)
        while s.hasPrefix("#[") {
            s = s.dropFirst(2)
            var depth = 1
            while let ch = s.first, depth > 0 {
                s = s.dropFirst()
                if ch == "[" { depth += 1 } else if ch == "]" { depth -= 1 }
            }
            s = s.drop(while: \.isWhitespace)
        }
        return String(s)
    }

    private static func containsAdmitTactic(_ sentence: String) -> Bool {
        let tokens = sentence.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
        return tokens.contains("admit") || tokens.contains("give_up")
    }

    private static func parseDeclarationHeader(_ sentence: String) -> Header? {
        let cleaned = stripLeadingAttributes(sentence)
        let words = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return nil }
        // Optional `Local` / `Global` / `Program` / `Polymorphic` / `Monomorphic` / `Cumulative` / `Private` prefix.
        var offset = 0
        let modifiers = Set(
            "Local Global Program Polymorphic Monomorphic Cumulative NonCumulative Private".split(separator: " ").map(
                String.init
            )
        )
        while offset < words.count && modifiers.contains(words[offset]) {
            offset += 1
        }
        guard offset + 1 < words.count else { return nil }
        let keyword = words[offset]
        let rawName = words[offset + 1]
        let name = String(rawName.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "'" })
        guard !name.isEmpty, name.first?.isLetter == true || name.first == "_" else { return nil }

        switch keyword {
        case "Theorem", "Lemma", "Proposition", "Corollary", "Fact", "Remark":
            return Header(kind: "theorem", name: name, isAxiom: false, isProofBearing: true)
        case "Definition", "Fixpoint", "CoFixpoint", "Record", "Inductive", "CoInductive":
            return Header(kind: "def", name: name, isAxiom: false, isProofBearing: false)
        case "Axiom", "Axioms", "Parameter", "Parameters", "Conjecture", "Hypothesis", "Hypotheses", "Variable",
            "Variables":
            return Header(kind: "axiom", name: name, isAxiom: true, isProofBearing: false)
        default:
            return nil
        }
    }

    private static func firstWord(of sentence: String) -> String {
        String(sentence.drop(while: \.isWhitespace).prefix { $0.isLetter || $0.isNumber || $0 == "_" })
    }

    /// Strips Rocq nested `(* ... *)` comments while preserving string literals.
    static func stripComments(_ text: String) -> String {
        let chars = Array(text)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        var depth = 0
        var inString = false
        while i < chars.count {
            if depth == 0 && chars[i] == "\"" {
                inString.toggle()
                out.append(chars[i])
                i += 1
            } else if !inString && i + 1 < chars.count && chars[i] == "(" && chars[i + 1] == "*" {
                depth += 1
                i += 2
            } else if !inString && depth > 0 && i + 1 < chars.count && chars[i] == "*" && chars[i + 1] == ")" {
                depth -= 1
                if depth == 0 { out.append(" ") }
                i += 2
            } else if depth == 0 {
                out.append(chars[i])
                i += 1
            } else {
                i += 1
            }
        }
        return String(out)
    }

    /// Splits Rocq source into vernacular sentences terminated by `.` followed by whitespace or EOF.
    private static func splitSentences(_ text: String) -> [String] {
        let chars = Array(text)
        var sentences: [String] = []
        var current: [Character] = []
        var inString = false
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                inString.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inString && ch == "." {
                let nextIsBoundary = (i + 1 == chars.count) || chars[i + 1].isWhitespace
                // Avoid splitting qualified names (`Nat.add`) or `..`.
                let prevIsDot = i > 0 && chars[i - 1] == "."
                if nextIsBoundary && !prevIsDot {
                    let sentence = String(current).trimmedHorizontalWhitespace
                    if !sentence.isEmpty { sentences.append(sentence) }
                    current.removeAll(keepingCapacity: true)
                    i += 1
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        let trailing = String(current).trimmedHorizontalWhitespace
        if !trailing.isEmpty { sentences.append(trailing) }
        return sentences
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Live Rocq/Coq environment reporting via `Check` and `Print Assumptions`.
public enum RocqReport {
    /// Generates a Rocq vernacular script querying each cited name.
    public static func program(imports: [String], names: [String]) -> String {
        var text = ""
        for module in imports {
            text += "Require Import \(module).\n"
        }
        for name in names {
            text += "Redirect \"/dev/stdout\" Check \(name).\n"
            text += "Print Assumptions \(name).\n"
        }
        return text
    }

    /// Parses `Print Assumptions <name>.` output lines into axiom names.
    public static func parseAssumptions(_ output: String) -> [String] {
        if output.contains("Closed under the global context") { return [] }
        var axioms: [String] = []
        var collecting = false
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmedHorizontalWhitespace
            if line == "Axioms:" || line == "Section Variables:" {
                collecting = true
                continue
            }
            if collecting {
                if line.isEmpty {
                    collecting = false
                    continue
                }
                if let colon = line.firstIndex(of: ":") {
                    let name = String(line[..<colon]).trimmedHorizontalWhitespace
                    if !name.isEmpty { axioms.append(name) }
                }
            }
        }
        return axioms.sorted()
    }
}
