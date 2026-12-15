/// Machine-readable metadata parsed from `.smt2` header comments (`; id:`, `; claim:`, `; expect:`).
///
/// Mirrors the non-vacuity discipline from `AemiFX` / `AemiSDR`: proofs can declare both `unsat`
/// safety obligations and `sat` non-vacuity witnesses in `; expect: unsat ... sat`.
public struct SMT2SpecHeader: Sendable, Equatable {
    public var id: String?
    public var claim: String?
    /// Expected `(check-sat)` answers in order (`sat` / `unsat`), or empty if unspecified.
    public var expected: [String]

    public init(id: String? = nil, claim: String? = nil, expected: [String] = []) {
        self.id = id
        self.claim = claim
        self.expected = expected
    }

    /// Parses `; key: value` lines from an `.smt2` file.
    public static func parse(_ text: String) -> Self {
        var header = Self()
        for raw in text.split(whereSeparator: \.isNewline) {
            let trimmed = raw.drop(while: { $0 == " " || $0 == "\t" })
            guard trimmed.hasPrefix(";") else { continue }
            let body = trimmed.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            if body.hasPrefix("id:") {
                header.id = String(body.dropFirst(3)).trimmingHorizontal()
            } else if body.hasPrefix("claim:") {
                header.claim = String(body.dropFirst(6)).trimmingHorizontal()
            } else if body.hasPrefix("expect:") {
                header.expected = body.dropFirst(7)
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
            }
        }
        return header
    }

    /// Whether the spec explicitly includes at least one `sat` non-vacuity witness alongside `unsat`.
    public var hasNonVacuityWitness: Bool {
        expected.contains("unsat") && expected.contains("sat")
    }
}

/// Validates SMT solver output (`z3`, `cvc5`) against an `.smt2` file's expected verdicts.
public enum SMT2Verdict {
    public enum Outcome: Sendable, Equatable {
        case passed(answers: [String], nonVacuous: Bool)
        case failed(reason: String)
    }

    /// Checks raw solver stdout/stderr and exit code against `header.expected`.
    ///
    /// - When `header.expected` is empty, every `(check-sat)` answer must be `unsat`, AND if
    ///   `requireNonVacuity` is true (default for `fcheck proofs --verify-smt`), at least one
    ///   `sat` non-vacuity witness must be declared via `; expect:` (H4 / FP-1).
    /// - When `header.expected` is non-empty, answers must match it element-for-element, AND
    ///   `header.expected` must contain at least one `unsat` safety obligation (a pure `; expect: sat`
    ///   file proves nothing!).
    public static func evaluate(
        output: String,
        exitStatus: Int32,
        header: SMT2SpecHeader,
        source: String? = nil,
        requireNonVacuity: Bool = false
    ) -> Outcome {
        guard exitStatus == 0 else {
            let snippet = output.split(whereSeparator: \.isNewline).prefix(3).joined(separator: " | ")
            return .failed(reason: "solver exited with status \(exitStatus)\(snippet.isEmpty ? "" : ": \(snippet)")")
        }
        let answers =
            output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingHorizontal() }
            .filter { !$0.isEmpty }
        guard !answers.isEmpty else {
            return .failed(reason: "solver produced no `(check-sat)` verdicts")
        }
        if let invalid = answers.first(where: { $0 != "sat" && $0 != "unsat" }) {
            return .failed(reason: "solver returned undecided or error output: `\(invalid)`")
        }
        if !header.expected.isEmpty {
            guard header.expected.contains("unsat") else {
                return .failed(
                    reason:
                        "`; expect: \(header.expected.joined(separator: " "))` declares no `unsat` safety obligation (pure `sat` proves nothing)"
                )
            }
            guard answers == header.expected else {
                return .failed(
                    reason:
                        "expected verdicts [\(header.expected.joined(separator: ", "))], got [\(answers.joined(separator: ", "))]"
                )
            }
            if requireNonVacuity {
                if !header.hasNonVacuityWitness {
                    return .failed(
                        reason:
                            "missing non-vacuity `sat` witness in `; expect:` (add a reachable `sat` query to prove premises are satisfiable)"
                    )
                }
                if let source, let vacuityIssue = checkStructuralNonVacuity(source: source, expected: header.expected) {
                    return .failed(reason: vacuityIssue)
                }
            }
            return .passed(answers: answers, nonVacuous: header.hasNonVacuityWitness)
        }
        if let counterexampleIndex = answers.firstIndex(of: "sat") {
            return .failed(
                reason:
                    "query #\(counterexampleIndex + 1) returned `sat` (counterexample found; if intentional non-vacuity witness, declare `; expect:`)"
            )
        }
        if requireNonVacuity {
            return .failed(
                reason:
                    "specification has no `; expect:` non-vacuity `sat` witness (vacuous `(assert false)` cannot be distinguished from a valid proof)"
            )
        }
        return .passed(answers: answers, nonVacuous: false)
    }

    /// Structural non-vacuity check (RT-FP1): ensures every `sat` witness has at least one active
    /// `(assert ...)` in scope AND no `unsat` query relies on a trivial `(assert false)` or an
    /// assertion set completely disjoint from the `sat` witness.
    static func checkStructuralNonVacuity(source: String, expected: [String]) -> String? {
        let queries = collectScopedAssertions(in: source)
        guard queries.count == expected.count else { return nil }
        var satAssertions: [String] = []
        for (idx, exp) in expected.enumerated() where exp == "sat" {
            let asserts = queries[idx]
            if asserts.isEmpty {
                return "non-vacuity `sat` query #\(idx + 1) has zero active `(assert ...)` statements in scope"
            }
            satAssertions.append(contentsOf: asserts)
        }
        for (idx, exp) in expected.enumerated() where exp == "unsat" {
            let asserts = queries[idx]
            for a in asserts {
                let norm = normalizeSpaces(a)
                if norm == "(assert false)" || norm == "(assert (not true))" {
                    return "unsat query #\(idx + 1) contains trivial contradictory assertion `\(norm)`"
                }
            }
            // If all `sat` witness assertions are non-trivial (`!= "(assert true)"`), require every
            // `unsat` query to reference at least one premise expression from the `sat` witness.
            let nonTrivialPremises = satAssertions.map(extractAssertBody).filter { !$0.isEmpty && $0 != "true" }
            if !nonTrivialPremises.isEmpty {
                let joinedUnsat = asserts.map(normalizeSpaces).joined(separator: " ")
                let sharesPremise = nonTrivialPremises.contains { joinedUnsat.contains($0) }
                if !sharesPremise {
                    return "unsat query #\(idx + 1) does not share any premise with the non-vacuity `sat` witness"
                }
            }
        }
        return nil
    }

    private static func collectScopedAssertions(in source: String) -> [[String]] {
        let forms = splitTopLevelSExprs(source)
        var stack: [[String]] = [[]]
        var out: [[String]] = []
        for form in forms {
            let norm = normalizeSpaces(form)
            if norm == "(push)" || norm.hasPrefix("(push ") {
                let n = Int(String(norm.dropFirst(6).dropLast()).trimmingHorizontal()) ?? 1
                for _ in 0..<max(1, n) { stack.append([]) }
            } else if norm == "(pop)" || norm.hasPrefix("(pop ") {
                let n = Int(String(norm.dropFirst(5).dropLast()).trimmingHorizontal()) ?? 1
                for _ in 0..<min(n, stack.count - 1) { stack.removeLast() }
            } else if norm.hasPrefix("(assert ") || norm.hasPrefix("(assert(") {
                stack[stack.count - 1].append(norm)
            } else if norm == "(check-sat)" {
                out.append(stack.flatMap { $0 })
            }
        }
        return out
    }

    private static func splitTopLevelSExprs(_ source: String) -> [String] {
        var forms: [String] = []
        var cur = ""
        var depth = 0
        var inComment = false
        var inString = false
        var inQuoted = false
        for ch in source {
            if inComment {
                if ch == "\n" { inComment = false }
                continue
            }
            if !inString && !inQuoted && ch == ";" {
                inComment = true
                continue
            }
            if !inQuoted && ch == "\"" { inString.toggle() }
            if !inString && ch == "|" { inQuoted.toggle() }
            if !inString && !inQuoted {
                if ch == "(" {
                    if depth == 0 { cur = "" }
                    depth += 1
                    cur.append(ch)
                } else if ch == ")" {
                    if depth > 0 {
                        cur.append(ch)
                        depth -= 1
                        if depth == 0 { forms.append(cur) }
                    }
                } else if depth > 0 {
                    cur.append(ch)
                }
            } else if depth > 0 {
                cur.append(ch)
            }
        }
        return forms
    }

    private static func normalizeSpaces(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func extractAssertBody(_ assertForm: String) -> String {
        let norm = normalizeSpaces(assertForm)
        guard norm.hasPrefix("(assert ") && norm.hasSuffix(")") else { return "" }
        return String(norm.dropFirst(8).dropLast()).trimmingHorizontal()
    }
}

private extension String {
    func trimmingHorizontal() -> String {
        let start = drop(while: { $0 == " " || $0 == "\t" })
        return String(start.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
    }
}
