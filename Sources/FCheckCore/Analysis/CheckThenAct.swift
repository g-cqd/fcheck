import Foundation
public import Summaries

/// A write that depends on a read of the same member made before a section boundary: a lock released, a block of a
/// serial queue ended, an `await`. Between the two, another thread or task may have changed the member, so the write
/// rests on a value that may no longer hold (ADR-0034 of analyzerkit: findings from causes).
///
/// Every link is proven or the write is not reported:
/// - the write depends on the read: it is inside a branch on it, after a `guard` on it, or its value is derived from
///   a local holding it (``Access/dependsOn``), and it does not also rest on a re-check of the same state in its own
///   section (``Access/currentDependencies``);
/// - a boundary separates them: a release of a lock or serial queue (`lock-gap`), or a suspension (`reentrancy`);
/// - the member is shared: across a suspension, the type is isolated (an actor or a global actor) so other calls run
///   between turns; across a release, the member is accessed with that lock held somewhere in the type;
/// - nothing serializes the read and the write: the function is not confined to one thread (an assertion on its
///   entry, directly or through a function it calls), and no lock is held across both;
/// - nothing claimed the member in between: a write of it after the read and before the first boundary, in the read's
///   section (`guard !isLoading; isLoading = true; await …`), takes it for this call, so a later write rests on the
///   claim, not on the read. A claimed member is still reported when another method of the type writes it without
///   backing off on a check of it first, which can undo the claim while this one is suspended
///   (``InterleavingKind/claimedAwait``); a deferred write that releases the call's own claim is not reported.
public enum CheckThenAct {
    public struct Result: Sendable {
        public let findings: [ReentrancyFinding]
        /// Functions with a dependent write the analysis could not decide, counted, never guessed: a call to nothing
        /// known between the read and the write (it may release a lock the walk cannot see), or before the method's
        /// first access (it may assert the method's confinement).
        public let inconclusive: Int
    }

    /// The findings of a program: every instance method of every type, in key order.
    public static func analyze(_ program: Program) -> Result {
        let summaries = Summaries(program)
        var findings: [ReentrancyFinding] = []
        var inconclusive = 0
        let types = program.typesWithMethods
        // Every method's accesses at once: each file is parsed again once.
        let all = summaries.accesses(of: types.flatMap { program.methods(of: $0) }, in: program)
        for type in types {
            let walked = program.methods(of: type).compactMap { all[$0] }
            // The methods that can undo a claim on each member: those with a write of it that does not back off on a
            // check of it (a `guard` or `if … { return }` on the member before the write).
            var writers: [String: Set<String>] = [:]
            for function in walked {
                for write in function.accesses where write.kind == .write {
                    let backsOff = write.guardedBy.contains { function.accesses[$0].overlaps(write) }
                    if !backsOff { writers[write.root, default: []].insert(Self.signature(function.key)) }
                }
            }
            // The locks each member is accessed under somewhere in the type: what makes it shared state.
            var guardedBy: [String: Set<Region>] = [:]
            for function in walked {
                for access in function.accesses where !access.held.isEmpty {
                    guardedBy[access.root, default: []].formUnion(access.held)
                }
            }
            let isolated = program.isolation[type] != nil
            for function in walked {
                guard function.confinement.isEmpty else { continue }
                let found = staleWrites(
                    in: function,
                    type: type,
                    isolated: isolated,
                    guardedBy: guardedBy,
                    writers: writers
                )
                let decided = Self.undecided(found: found, in: function)
                if decided.undecided { inconclusive += 1 }
                findings += decided.findings
            }
        }
        return Result(findings: findings.sorted(by: Self.order), inconclusive: inconclusive)
    }

    private static func staleWrites(
        in function: FunctionAccesses,
        type: String,
        isolated: Bool,
        guardedBy: [String: Set<Region>],
        writers: [String: Set<String>]
    ) -> [ReentrancyFinding] {
        let signature = Self.signature(function.key)
        var found: [ReentrancyFinding] = []
        var reported: Set<String> = []
        for write in function.accesses where write.kind == .write {
            // The latest read of the same state the write depends on, with a boundary on the path between them.
            // A re-check of the same state where the write is (`if let x = dict[k] { return x }; dict[k] = v` under
            // the lock): the write rests on that current read.
            if write.currentDependencies.contains(where: { function.accesses[$0].overlaps(write) }) { continue }
            let candidates = write.dependsOn.map { function.accesses[$0] }.filter { $0.overlaps(write) }
            guard let read = candidates.max(by: { $0.id < $1.id }),
                let crossed = function.boundaries(from: read, to: write), !crossed.isEmpty
            else { continue }
            let suspended = crossed.contains { $0.kind == .suspension }
            let released = crossed.contains { $0.kind == .release }
            let shared = (suspended && isolated) || (released && !(guardedBy[write.root] ?? []).isEmpty)
            guard shared else { continue }
            // A claim: a write, after a read the write depends on and in that read's section, of the state that read
            // checked (`guard !isLoading && hasMore; isLoading = true`). Reentrant calls stop at the check, so the
            // dependent write rests on the claim, unless another method writes the claimed state and can undo it.
            let dependencies = write.dependsOn.map { function.accesses[$0] }
            let claim = function.accesses.first { claim in
                claim.kind == .write
                    && dependencies.contains { checked in
                        checked.overlaps(claim) && claim.section == checked.section && claim.id > checked.id
                    }
            }
            let others = claim.map { (writers[$0.root] ?? []).subtracting([signature]).sorted() } ?? []
            if claim != nil, others.isEmpty { continue }
            // A deferred write of the claimed state releases this call's own claim when it leaves.
            if let claim, write.isDeferred, claim.overlaps(write) { continue }
            guard reported.insert(write.member).inserted else { continue }
            let boundary = crossed.first { suspended ? $0.kind == .suspension : $0.kind == .release }
            found.append(
                ReentrancyFinding(
                    type: type,
                    file: function.path,
                    method: signature,
                    property: write.member,
                    kind: suspended && isolated ? (claim == nil ? .await : .claimedAwait) : .lockGap,
                    checkLine: read.line,
                    suspendLine: boundary?.line ?? read.line,
                    writeLine: write.line,
                    awaited: boundary?.detail ?? (suspended ? "await" : "lock released"),
                    claimLine: claim?.line,
                    writers: claim == nil ? nil : others
                )
            )
        }
        return found
    }

    /// Whether a call to nothing known leaves a dependent write undecided, and the findings that stay proven: a finding
    /// preceded by such a call before the first access is withheld, since that call may confine the method.
    private static func undecided(
        found: [ReentrancyFinding],
        in function: FunctionAccesses
    ) -> (findings: [ReentrancyFinding], undecided: Bool) {
        let confinementUnproven = function.opaqueCalls.contains { $0.after == 0 }
        if confinementUnproven, !found.isEmpty { return ([], true) }
        // A read made under a lock, a write of the same member later in the same section, and an opaque call between
        // them: that call may release the lock, opening a gap the walk cannot see.
        for write in function.accesses where write.kind == .write {
            for read in function.accesses
            where read.kind == .read && read.overlaps(write) && read.id < write.id
                && read.section == write.section && !read.held.isEmpty
            {
                if function.opaqueCalls.contains(where: { $0.after > read.id && $0.after <= write.id }) {
                    return (found, true)
                }
            }
        }
        return (found, false)
    }

    static func signature(_ key: FunctionKey) -> String {
        key.name + "(" + key.labels.map { $0 + ":" }.joined() + ")"
    }

    private static func order(_ lhs: ReentrancyFinding, _ rhs: ReentrancyFinding) -> Bool {
        (lhs.file, lhs.writeLine, lhs.property) < (rhs.file, rhs.writeLine, rhs.property)
    }
}
