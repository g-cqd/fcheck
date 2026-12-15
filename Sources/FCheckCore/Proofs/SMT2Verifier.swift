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

    /// Structural non-vacuity check (RT-FP1, RT2-FP1):
    /// - Parses SMT-LIB2 commands whitespace-independently (handling `( check-sat )`, `( push 1 )`, etc.)
    ///   and FAILS CLOSED if the `(check-sat)` count differs from `; expect:`.
    /// - Requires every `sat` witness to have at least one active `(assert ...)` in scope.
    /// - Rejects any `unsat` query containing literal `false` or `(not true)` or syntactic tautology
    ///   self-contradictions `(and P (not P))`, or failing to structurally tie its premises to a `sat` witness.
    static func checkStructuralNonVacuity(source: String, expected: [String]) -> String? {
        let queries = collectScopedAssertions(in: source)
        guard queries.count == expected.count else {
            return
                "structural non-vacuity check failed: found \(queries.count) `(check-sat)` command(s), expected \(expected.count)"
        }
        var satPremiseSets: [Set<String>] = []
        var hasUnconditionalSat = false
        for (idx, exp) in expected.enumerated() where exp == "sat" {
            let asserts = queries[idx]
            if asserts.isEmpty {
                return "non-vacuity `sat` query #\(idx + 1) has zero active `(assert ...)` statements in scope"
            }
            let bodies = asserts.map(extractAssertBody)
            if bodies == ["true"] {
                hasUnconditionalSat = true
                continue
            }
            if bodies.allSatisfy(isSyntacticTautology) {
                return
                    "non-vacuity `sat` query #\(idx + 1) asserts only a trivial tautology (`\(bodies.joined(separator: ", "))`)"
            }
            satPremiseSets.append(Set(bodies.filter { !$0.isEmpty && $0 != "true" }))
        }
        for (idx, exp) in expected.enumerated() where exp == "unsat" {
            let asserts = queries[idx]
            if asserts.isEmpty {
                return "unsat query #\(idx + 1) has zero active `(assert ...)` statements"
            }
            let bodies = asserts.map(extractAssertBody)
            for body in bodies {
                if containsTrivialFalse(body) {
                    return "unsat query #\(idx + 1) contains trivial contradictory assertion `false` / `(not true)`"
                }
                if isSelfContradiction(body) {
                    return "unsat query #\(idx + 1) contains syntactic self-contradiction `(and P (not P))`"
                }
            }
            if satPremiseSets.isEmpty {
                // Only valid when `sat` witness was literally `(assert true)` for an unconditional proof
                // (e.g., `fcheck verify` on a function with no `requires:`). Still require every `unsat`
                // query to contain a `(not ...)` obligation and no trivial `false` / `(not true)`.
                guard hasUnconditionalSat else {
                    return "no valid non-vacuity `sat` witness found for unsat query #\(idx + 1)"
                }
                let hasGoalNegation = bodies.contains { $0.contains("(not ") }
                if !hasGoalNegation {
                    return "unconditional unsat query #\(idx + 1) is not structured as a negated safety obligation"
                }
            } else {
                let unsatSet = Set(bodies)
                let joinedUnsat = bodies.joined(separator: " ")
                let tied = satPremiseSets.contains { premSet in
                    !premSet.isEmpty
                        && (premSet.isSubset(of: unsatSet)
                            || premSet.allSatisfy { prem in
                                joinedUnsat.contains("(and \(prem) ")
                                    || joinedUnsat.contains(" \(prem))")
                                    || unsatSet.contains(prem)
                            })
                }
                if !tied {
                    return "unsat query #\(idx + 1) does not share its premise set with any non-vacuity `sat` witness"
                }
            }
        }
        return nil
    }

    private static func isSyntacticTautology(_ body: String) -> Bool {
        if body == "true" { return true }
        let args = splitSExprChildren(body)
        if args.count == 3, args[0] == "=", args[1] == args[2] { return true }
        return false
    }

    private static func containsTrivialFalse(_ body: String) -> Bool {
        if body == "false" || body == "(not true)" { return true }
        let args = splitSExprChildren(body)
        if let head = args.first, head == "and" {
            return args.dropFirst().contains(where: containsTrivialFalse)
        }
        return false
    }

    private static func isSelfContradiction(_ body: String) -> Bool {
        let args = splitSExprChildren(body)
        guard args.first == "and", args.count >= 3 else { return false }
        let conjuncts = Set(args.dropFirst())
        for c in conjuncts {
            if conjuncts.contains("(not \(c))") { return true }
        }
        return false
    }

    private static func collectScopedAssertions(in source: String) -> [[String]] {
        let forms = splitTopLevelSExprs(source)
        var stack: [[String]] = [[]]
        var out: [[String]] = []
        for form in forms {
            let children = splitSExprChildren(form)
            guard let head = children.first else { continue }
            switch head {
            case "push":
                let n = children.count > 1 ? (Int(children[1]) ?? 1) : 1
                for _ in 0..<max(1, n) { stack.append([]) }
            case "pop":
                let n = children.count > 1 ? (Int(children[1]) ?? 1) : 1
                for _ in 0..<min(n, stack.count - 1) { stack.removeLast() }
            case "assert":
                if children.count >= 2 {
                    stack[stack.count - 1].append("(assert \(children[1]))")
                }
            case "check-sat":
                out.append(stack.flatMap { $0 })
            case "exit":
                return out
            default:
                break
            }
        }
        return out
    }

    /// Splits a canonicalized S-expression `(head a1 a2 ...)` into its top-level children,
    /// normalizing internal whitespace around parentheses so `( check-sat )` == `(check-sat)`.
    private static func splitSExprChildren(_ form: String) -> [String] {
        let trimmed = form.trimmingHorizontal()
        guard trimmed.hasPrefix("("), trimmed.hasSuffix(")") else { return [] }
        let inner = trimmed.dropFirst().dropLast()
        var out: [String] = []
        var cur = ""
        var depth = 0
        var inString = false
        var inQuoted = false
        func flush() {
            let norm = canonicalSExpr(cur)
            if !norm.isEmpty { out.append(norm) }
            cur = ""
        }
        for ch in inner {
            if !inQuoted && ch == "\"" { inString.toggle(); cur.append(ch); continue }
            if !inString && ch == "|" { inQuoted.toggle(); cur.append(ch); continue }
            if inString || inQuoted { cur.append(ch); continue }
            if ch == "(" {
                if depth == 0 && !cur.isEmpty { flush() }
                depth += 1
                cur.append(ch)
            } else if ch == ")" {
                cur.append(ch)
                depth -= 1
                if depth == 0 { flush() }
            } else if ch.isWhitespace && depth == 0 {
                if !cur.isEmpty { flush() }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { flush() }
        return out
    }

    private static func canonicalSExpr(_ s: String) -> String {
        var out = ""
        var pendingSpace = false
        var inString = false
        var inQuoted = false
        for ch in s {
            if !inQuoted && ch == "\"" {
                if pendingSpace && !out.isEmpty && !out.hasSuffix("(") { out.append(" ") }
                pendingSpace = false
                inString.toggle()
                out.append(ch)
                continue
            }
            if !inString && ch == "|" {
                if pendingSpace && !out.isEmpty && !out.hasSuffix("(") { out.append(" ") }
                pendingSpace = false
                inQuoted.toggle()
                out.append(ch)
                continue
            }
            if inString || inQuoted { out.append(ch); continue }
            if ch.isWhitespace {
                pendingSpace = true
            } else if ch == "(" {
                if pendingSpace && !out.isEmpty && !out.hasSuffix("(") { out.append(" ") }
                pendingSpace = false
                out.append("(")
            } else if ch == ")" {
                pendingSpace = false
                out.append(")")
            } else {
                if pendingSpace && !out.isEmpty && !out.hasSuffix("(") { out.append(" ") }
                pendingSpace = false
                out.append(ch)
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
