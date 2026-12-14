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
            if requireNonVacuity && !header.hasNonVacuityWitness {
                return .failed(
                    reason:
                        "missing non-vacuity `sat` witness in `; expect:` (add a reachable `sat` query to prove premises are satisfiable)"
                )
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
}

private extension String {
    func trimmingHorizontal() -> String {
        let start = drop(while: { $0 == " " || $0 == "\t" })
        return String(start.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
    }
}
