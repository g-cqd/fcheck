public import Summaries

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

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
    public struct Result: Sendable, Codable {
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
            // Every method that writes each root at all, and which roots each method writes (for generation-token
            // verification: every concurrent writer of `target` must also mutate `seq`).
            var allWriters: [String: Set<String>] = [:]
            var methodWrites: [String: Set<String>] = [:]
            for function in walked {
                let sig = Self.signature(function.key)
                for write in function.accesses where write.kind == .write {
                    allWriters[write.root, default: []].insert(sig)
                    methodWrites[sig, default: []].insert(write.root)
                    let backsOff = write.guardedBy.contains { function.accesses[$0].overlaps(write) }
                    if !backsOff { writers[write.root, default: []].insert(sig) }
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
                    writers: writers,
                    allWriters: allWriters,
                    methodWrites: methodWrites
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
        writers: [String: Set<String>],
        allWriters: [String: Set<String>],
        methodWrites: [String: Set<String>]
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
            // Ignore `.release` boundaries of an inner lock (`nextID.withLock`) when an outer lock held at both
            // `read` and `write` (`state.withLock`) was never released across the path between them.
            let sharedHeld = read.held.intersection(write.held)
            let releasedRegions = crossed.reduce(into: Set<Region>()) { acc, b in
                if b.kind == .release { acc.formUnion(b.releasedRegions) }
            }
            let continuouslyProtected =
                !suspended
                && !sharedHeld.isEmpty
                && !crossed.contains { $0.kind == .release && $0.releasedRegions.isEmpty }
                && !sharedHeld.subtracting(releasedRegions).isEmpty
            let released = !continuouslyProtected && crossed.contains { $0.kind == .release }
            let shared = (suspended && isolated) || (released && !(guardedBy[write.root] ?? []).isEmpty)
            guard shared else { continue }
            // Generation-token / sequence-number guard (Issue 3):
            // Before the boundary, this method writes a monotonic token (`seq += 1`) and captures it into a local;
            // after the boundary (in `write.section`), a guard/branch checks `seq` (`guard token == seq`) so any
            // interleaving writer invalidates the token. Valid iff every other writer of `write.root` also mutates
            // `seq` (otherwise another method can change `write.root` without invalidating the token).
            let currentGuardRoots = Set(
                write.currentDependencies.compactMap { idx -> String? in
                    let dep = function.accesses[idx]
                    return write.guardedBy.contains(idx) || dep.section == write.section ? dep.root : nil
                }
            )
            let tokenGuarded = currentGuardRoots.contains { seqRoot in
                guard seqRoot != write.root else { return false }
                let bumpedBeforeBoundary = function.accesses.contains { acc in
                    acc.kind == .write && !acc.inExitingBranch && acc.root == seqRoot
                        && acc.section == read.section && acc.id < write.id
                }
                let readBeforeBoundary = write.dependsOn.contains { idx in
                    let dep = function.accesses[idx]
                    return dep.root == seqRoot && dep.section == read.section
                }
                guard bumpedBeforeBoundary && readBeforeBoundary else { return false }
                let concurrentWriters = (allWriters[write.root] ?? []).subtracting([signature])
                return concurrentWriters.allSatisfy { other in
                    methodWrites[other]?.contains(seqRoot) == true
                }
            }
            if tokenGuarded { continue }

            // A claim (Issues 5 & 6): a write on the continuing path (NOT inside an exiting early-return branch, and
            // strictly before `write` and the first boundary), after a read the write depends on and in that read's
            // section. Prefer a direct claim on `write` itself; otherwise accept a sibling guard claim (e.g.
            // `guard !isLoading && hasMore; isLoading = true`) only when the claim's root is guarded by `write.guardedBy`
            // and check all unguarded writers of BOTH the claimed root and `write.root`.
            let boundary = crossed.first { suspended ? $0.kind == .suspension : $0.kind == .release }
            let boundaryLine = boundary?.line ?? write.line
            let dependencies = write.dependsOn.map { function.accesses[$0] }
            func isValidClaim(_ candidate: Access, matching deps: [Access]) -> Bool {
                candidate.kind == .write && !candidate.inExitingBranch && !candidate.isDeferred
                    && candidate.id < write.id && candidate.line <= boundaryLine
                    && deps.contains { checked in
                        checked.overlaps(candidate) && candidate.section == checked.section && candidate.id > checked.id
                    }
            }
            let directClaim = function.accesses.first { candidate in
                candidate.overlaps(write) && isValidClaim(candidate, matching: dependencies)
            }
            let siblingClaim: Access? =
                directClaim != nil
                ? nil
                : function.accesses.first { candidate in
                    !candidate.overlaps(write)
                        && dependencies.contains { checked in
                            write.guardedBy.contains(checked.id) && checked.overlaps(candidate)
                        }
                        && isValidClaim(candidate, matching: dependencies)
                }
            let claim = directClaim ?? siblingClaim
            let others: [String]
            if let claim {
                var hazards = writers[claim.root] ?? []
                if !claim.overlaps(write) {
                    // For a sibling guard (`isLoading` guarding `hasMore`), another method that writes `hasMore`
                    // without checking `isLoading` also breaks the claim.
                    hazards.formUnion(writers[write.root] ?? [])
                }
                others = hazards.subtracting([signature]).sorted()
            } else {
                others = []
            }
            if claim != nil, others.isEmpty { continue }
            // A deferred write of the claimed state releases this call's own claim when it leaves.
            if let claim, write.isDeferred, claim.overlaps(write) { continue }
            guard reported.insert(write.member).inserted else { continue }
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
                    claimProperty: claim?.member,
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
