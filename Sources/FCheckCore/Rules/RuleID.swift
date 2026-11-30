public import ProjectModel

/// fcheck's model rules: what `check` reports.
public enum RuleID: String, CaseIterable, Codable, Sendable {
    case reentrancy
    case lockGap = "lock-gap"
    case staleIndex = "stale-index"

    /// A finding that traps is an error; the interleavings are warnings.
    public var defaultSeverity: Severity {
        switch self {
        case .reentrancy, .lockGap: .warning
        case .staleIndex: .error
        }
    }

    /// One line, for the catalogue.
    public var summary: String {
        switch self {
        case .reentrancy:
            "An actor or global-actor method writes a member on the strength of a check made before an await."
        case .lockGap:
            "A method writes lock-guarded state on the strength of a check made under an earlier acquisition."
        case .staleIndex:
            "An actor method takes an index into a member collection, awaits, then uses the index on that member."
        }
    }

    /// What the rule requires and how to satisfy it.
    public var explanation: String {
        switch self {
        case .reentrancy:
            """
            An actor (or a global-actor type) runs a method without interruption only between suspension points. \
            When an `await` returns, other calls may have run and changed the member the method checked before it. \
            Reported when the write depends on that check: it is inside a branch on it, after a `guard` on it, or \
            computed from a value it read; and nothing claimed the state before the `await` (a write of the checked \
            member right after the check, which another method does not undo without checking it first).

            Check the member again where you write it, move the check and the write to the same side of the \
            `await`, or claim the state before suspending (set a phase, then await).
            """
        case .lockGap:
            """
            A type guards a member with a lock (`NSLock`, `os_unfair_lock`, `OSAllocatedUnfairLock`, `Mutex`, a \
            pthread mutex, a serial `DispatchQueue`, or a helper of the project's built on one) and checks it under one \
            acquisition, then writes it under another. Between the two, another thread may take the lock and change \
            the member. Not reported in a method confined to one thread (an assertion at its entry, directly or \
            through the functions it calls) or when the write re-checks the member under its own acquisition.

            Hold one lock across the check and the write (`lock.withLock { if !ready { ready = true } }`), or check \
            again inside the scope that writes.
            """
        case .staleIndex:
            """
            An index found before an `await` (`firstIndex`, `lastIndex`, `indices`, or arithmetic on one) says where \
            an element was. While the method is suspended, other calls may insert, remove or replace elements, so \
            after the `await` the index may name another element, or none: a subscript or `replaceSubrange` with it \
            then changes the wrong element or traps.

            Look the index up again by identity after the `await` (`firstIndex(where: { $0.id == id })`), and leave \
            when it is gone.
            """
        }
    }
}
