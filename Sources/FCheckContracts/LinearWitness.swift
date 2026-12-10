/// Marker protocol for Swift 6 noncopyable (`~Copyable`) single-use typestate witnesses.
///
/// Analogous to Verus's `Tracked<T>` and Idris 2's multiplicity-1 linear values, a `LinearWitness`
/// lets the Swift compiler enforce protocol step ordering at zero runtime cost (for example,
/// requiring signature verification to mint a witness consumed by the next handshake transition).
public protocol LinearWitness: ~Copyable {}

/// A generic zero-size, single-use proof witness parameterized by a phantom `Claim` marker type.
///
/// Define a `Claim` enum in the establishing module and mint `ProofWitness<Claim>` only after
/// the required check succeeds; downstream APIs accept `consuming ProofWitness<Claim>` so the
/// compiler statically rejects bypassed or replayed transitions.
public struct ProofWitness<Claim>: LinearWitness, ~Copyable, Sendable {
    private init() {}

    /// Mints a linear witness inside a trusted establishing boundary.
    ///
    /// Prefer exposing a narrow domain-specific factory (e.g. `VerifiedSignature.verify(...)`)
    /// rather than calling `assumeValid` from untrusted callers.
    public static func assumeValid(establishedBy _: Claim.Type = Claim.self) -> Self {
        Self()
    }

    /// Explicitly consumes and discharges the witness.
    public consuming func consume() {}
}
