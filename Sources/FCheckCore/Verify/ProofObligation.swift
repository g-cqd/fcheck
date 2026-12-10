/// A single proof obligation generated for a `@Spec`-annotated Swift function.
public struct ProofObligation: Sendable, Equatable {
    public enum Kind: String, Sendable, Codable {
        /// Preconditions must be satisfiable (guards against vacuous proofs).
        case nonVacuity = "non-vacuity"
        /// Arithmetic overflow, division-by-zero, shift-range, bounds, or assertion trap freedom (SPARK Silver).
        case trapFreedom = "trap-freedom"
        /// Callee `@Spec(requires: ...)` precondition at a modular call site.
        case precondition = "precondition"
        /// Struct `@Invariant(...)` established by `init` or preserved by `mutating func`.
        case typeInvariant = "type-invariant"
        /// Loop invariant initiation (holds on entry) or preservation (holds across iterations).
        case loopInvariant = "loop-invariant"
        /// Loop termination variant (`decreases:` non-negative and strictly decreasing).
        case termination = "termination"
        /// Explicit `#proofAssert(...)` intermediate obligation.
        case proofAssert = "proof-assert"
        /// Declared `@Spec(ensures: ...)` postcondition (SPARK Gold/Platinum).
        case postcondition = "postcondition"
    }

    public var id: String
    public var kind: Kind
    public var description: String
    public var smt2: String
    public var expected: String

    public init(id: String, kind: Kind, description: String, smt2: String, expected: String) {
        self.id = id
        self.kind = kind
        self.description = description
        self.smt2 = smt2
        self.expected = expected
    }
}

/// Errors emitted when a Swift declaration falls outside Profile v1's fail-closed verification subset.
public enum VCGenError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsupported(String)

    public var description: String {
        switch self {
        case .unsupported(let message): message
        }
    }
}
