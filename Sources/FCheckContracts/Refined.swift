/// A predicate over values of type `Value`, used to construct boundary-validated ``Refined``
/// values ("parse, don't validate").
public protocol RefinementPredicate<Value>: Sendable {
    associatedtype Value: Sendable
    /// Returns `true` iff `value` satisfies the refinement predicate.
    static func holds(_ value: Value) -> Bool
    /// Human-readable description of the predicate for diagnostics.
    static var description: String { get }
}

extension RefinementPredicate {
    public static var description: String { String(describing: Self.self) }
}

/// Error thrown when a value fails a ``RefinementPredicate`` at a runtime trust boundary.
public struct RefinementError: Error, Sendable, Equatable, CustomStringConvertible {
    public let predicate: String

    public init(predicate: String) {
        self.predicate = predicate
    }

    public var description: String {
        "value failed refinement predicate `\(predicate)`"
    }
}

/// A value of type `Value` validated against `Predicate` at construction time.
///
/// Use `Refined` at untrusted runtime boundaries (parsing, decoding, external inputs); prefer
/// zero-cost `@Spec` / `@Proof` macros for internal static verification.
public struct Refined<Value: Sendable, Predicate: RefinementPredicate>: Sendable
where Predicate.Value == Value {
    public let rawValue: Value

    /// Returns `nil` when `Predicate.holds(value)` is `false`.
    public init?(_ value: Value) {
        guard Predicate.holds(value) else { return nil }
        self.rawValue = value
    }

    /// Throws ``RefinementError`` when `Predicate.holds(value)` is `false`.
    public init(validating value: Value) throws(RefinementError) {
        guard Predicate.holds(value) else {
            throw RefinementError(predicate: Predicate.description)
        }
        self.rawValue = value
    }
}

extension Refined: Equatable where Value: Equatable {}
extension Refined: Hashable where Value: Hashable {}

/// Runtime-checked property wrapper for stored properties that enforce a ``RefinementPredicate``
/// on initialization and every mutation.
///
/// Property wrappers carry runtime storage and precondition checks; for zero-cost static
/// verification of functions and invariants, prefer `@Spec` and `@Invariant`.
@propertyWrapper
public struct CheckedRefined<Value: Sendable, Predicate: RefinementPredicate>: Sendable
where Predicate.Value == Value {
    private var storage: Refined<Value, Predicate>

    public init(wrappedValue: Value) {
        guard let validated = Refined<Value, Predicate>(wrappedValue) else {
            preconditionFailure("CheckedRefined violated `\(Predicate.description)`")
        }
        self.storage = validated
    }

    public init(refined: Refined<Value, Predicate>) {
        self.storage = refined
    }

    public var wrappedValue: Value {
        get { storage.rawValue }
        set {
            guard let validated = Refined<Value, Predicate>(newValue) else {
                preconditionFailure("CheckedRefined violated `\(Predicate.description)`")
            }
            storage = validated
        }
    }

    /// Projects the already-validated ``Refined`` witness value.
    public var projectedValue: Refined<Value, Predicate> {
        storage
    }
}

extension CheckedRefined: Equatable where Value: Equatable {}
extension CheckedRefined: Hashable where Value: Hashable {}
