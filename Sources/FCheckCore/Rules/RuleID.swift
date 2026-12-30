public import ProjectModel

/// fcheck's model and safety rules: what `check` reports.
public enum RuleID: String, CaseIterable, Codable, Sendable {
    case reentrancy
    case lockGap = "lock-gap"
    case staleIndex = "stale-index"
    case unguardedFpToIntCast = "unguarded-fp-to-int-cast"
    case nanComparison = "nan-comparison"
    case invalidShiftOrDiv = "invalid-shift-or-div"
    case lockHeldAcrossAwait = "lock-held-across-await"

    /// A finding that traps or deadlocks is an error; interleavings and unguarded casts are warnings.
    public var defaultSeverity: Severity {
        switch self {
        case .reentrancy, .lockGap, .unguardedFpToIntCast: .warning
        case .staleIndex, .nanComparison, .invalidShiftOrDiv, .lockHeldAcrossAwait: .error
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
        case .unguardedFpToIntCast:
            "A floating-point value is converted to an integer without a finiteness and exact power-of-two range guard."
        case .nanComparison:
            "A value is compared to `.nan` with `==` or `!=`, which is always false or true under IEEE-754."
        case .invalidShiftOrDiv:
            "A constant division/remainder by zero, signed `MIN / -1`, or out-of-width shift will trap at runtime."
        case .lockHeldAcrossAwait:
            "An `await` suspension point executes while a synchronous lock is held, risking thread-pool deadlock."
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
        case .unguardedFpToIntCast:
            """
            Swift's `Int(x)`, `Int64(x)`, `UInt64(x)`, `Int32(x)`, etc. trap at runtime if `x` is `NaN`, infinite, or \
            outside the target integer's range—including IEEE-754 rounding-up boundaries like `Double(Int64.max)` \
            (`9223372036854775808.0 == 2^63`), which rounds up past `Int64.max` and still traps.

            Use `CheckedFloatCast.toInt64(x)` (from `Contracts`), `Int(exactly:)`, or guard `x.isFinite` with an \
            exclusive power-of-two upper bound (`x >= -0x1p63 && x < 0x1p63`) before converting.
            """
        case .nanComparison:
            """
            Under IEEE-754 floating-point semantics, `x == .nan` is always `false` and `x != .nan` is always `true`, \
            even when `x` is `NaN`.

            Replace direct `.nan` comparisons with `x.isNaN` or `!x.isNaN`.
            """
        case .invalidShiftOrDiv:
            """
            Dividing or taking remainder by `0`, dividing a signed integer's `.min` by `-1`, or shifting by a negative \
            amount or an amount greater than or equal to the integer's bit width traps or silently zeroes values.

            Guard divisors and shift counts before the operation, or use masking shifts (`&<<`, `&>>`) when wraparound \
            shift semantics are intended.
            """
        case .lockHeldAcrossAwait:
            """
            Holding a synchronous lock (`NSLock`, `OSAllocatedUnfairLock`, `Mutex`, `os_unfair_lock`, `pthread_mutex`) \
            across an `await` violates Swift Concurrency's forward-progress contract: the suspended task can resume on \
            another thread (breaking thread-affine locks) or starve the cooperative thread pool into a deadlock.

            Copy or snapshot the needed values under the lock, release the lock, then perform the `await`.
            """
        }
    }
}
