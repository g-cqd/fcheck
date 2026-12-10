/// How a Swift declaration relates to a formal statement.
///
/// Mirrors the roles checked by `fcheck proofs` (`realizes`, `establishes`, `relies`, `checked`).
public enum ProofRole: String, Sendable, Hashable, CaseIterable {
    /// The code implements the algorithm or state transition the formal statement models.
    case realizes
    /// The code establishes a hypothesis the formal statement depends on.
    case establishes
    /// The code relies on the formal statement holding (e.g. skips a fallback or narrows work).
    case relies
    /// The code tests or differentially checks the implementation against the formal statement.
    case checked
}

/// The prover or specification formalism declaring a cited formal statement.
public enum ProofProver: String, Sendable, Hashable, CaseIterable {
    case lean
    case rocq
    case tla
    case smt2
}

/// A typed reference to a formal statement in a configured prover.
public struct ProofRef: Sendable, Hashable {
    public let prover: ProofProver
    public let name: String

    public init(prover: ProofProver, name: String) {
        self.prover = prover
        self.name = name
    }

    /// Reference a Lean 4 declaration (`Litmus.Covering.close_exact`).
    public static func lean(_ name: String) -> Self { Self(prover: .lean, name: name) }

    /// Reference a Rocq (Coq) theorem or definition (`Module.theorem_name`).
    public static func rocq(_ name: String) -> Self { Self(prover: .rocq, name: name) }

    /// Reference a TLA+ definition, invariant, or theorem (`Module!Name`).
    public static func tla(_ name: String) -> Self { Self(prover: .tla, name: name) }

    /// Reference an SMT-LIB2 specification (`spec_stem` or `spec_stem!define_name`).
    public static func smt2(_ name: String) -> Self { Self(prover: .smt2, name: name) }
}

/// Allowed effects of a specified function beyond total, trap-free normal return.
///
/// Following SPARK Silver and Google Anneal, `.total` (no traps, no overflow, no divergence) is
/// the default contract unless explicitly opted out.
public struct SpecEffects: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Total, trap-free, non-diverging normal return (the default).
    public static let total: Self = []
    /// Permits runtime traps (arithmetic overflow, division by zero, precondition failure).
    public static let mayTrap = Self(rawValue: 1 << 0)
    /// Permits non-termination / divergence.
    public static let mayDiverge = Self(rawValue: 1 << 1)
    /// Permits throwing a Swift error.
    public static let mayThrow = Self(rawValue: 1 << 2)
}

/// Attaches a machine-checked citation between a Swift declaration and a formal statement.
///
/// Expands to nothing at compile time (zero runtime and ABI cost), validates reference syntax
/// in the compiler, and is scanned by `fcheck proofs` alongside `// @fc:proof` comments.
@attached(peer)
public macro Proof(
    _ role: ProofRole,
    _ reference: ProofRef,
    note: String? = nil
) = #externalMacro(module: "FCheckMacros", type: "ProofMacro")

/// Attaches a formal behavioral contract (`requires`, `ensures`, `decreases`) to a function.
///
/// At compile time, `FCheckMacros` validates each clause's Swift syntax and emits a dead-stripped
/// `#if DEBUG` signature type-check peer so `swiftc` catches parameter renames and type errors
/// immediately while Release builds emit zero instructions. `fcheck verify` lowers and verifies
/// the contract with SMT/Lean/Rocq backends and can emit Swift Testing harnesses.
@attached(peer, names: prefixed(__fcheck_spec_))
public macro Spec(
    requires: String? = nil,
    ensures: String? = nil,
    decreases: String? = nil,
    effects: SpecEffects = .total
) = #externalMacro(module: "FCheckMacros", type: "SpecMacro")

/// Multi-clause form of ``Spec(requires:ensures:decreases:effects:)``.
@attached(peer, names: prefixed(__fcheck_spec_))
public macro Spec(
    requires: [String] = [],
    ensures: [String] = [],
    decreases: String? = nil,
    effects: SpecEffects = .total
) = #externalMacro(module: "FCheckMacros", type: "SpecMacro")

/// Declares a type invariant that must hold after initialization and across mutating methods.
///
/// Expands to nothing at runtime; syntax-checked at compile time and verified by `fcheck verify`.
@attached(peer)
public macro Invariant(_ condition: String) = #externalMacro(module: "FCheckMacros", type: "InvariantMacro")

/// Marks a side-effect-free, deterministic function usable inside `@Spec` clauses and lowerable
/// to SMT-LIB2, Lean 4, and Rocq definitions.
@attached(peer)
public macro Pure() = #externalMacro(module: "FCheckMacros", type: "PureMacro")

/// Records a loop invariant (and optional termination measure) inside a function body.
///
/// Type-checked natively in parameter scope by `swiftc`, expanding to `()` (zero runtime cost).
@freestanding(expression)
public macro loopInvariant(_ condition: Bool, decreases: Int? = nil) =
    #externalMacro(module: "FCheckMacros", type: "ProofHintMacro")

/// Records an intermediate assertion hint inside a function body for the verifier.
///
/// Type-checked natively in parameter scope by `swiftc`, expanding to `()` (zero runtime cost).
@freestanding(expression)
public macro proofAssert(_ condition: Bool) =
    #externalMacro(module: "FCheckMacros", type: "ProofHintMacro")

/// Captures an immutable logical snapshot of a value inside a function body for proof hints.
///
/// Evaluates to `value` in debug/verification tools and is trivially inlined by the optimizer.
@freestanding(expression)
public macro snapshot<T>(_ value: T) -> T =
    #externalMacro(module: "FCheckMacros", type: "SnapshotMacro")
