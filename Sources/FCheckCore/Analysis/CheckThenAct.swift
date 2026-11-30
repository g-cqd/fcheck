import Foundation
public import Summaries

/// A write that depends on a read of the same member made before a section boundary: a lock released, a block of a
/// serial queue ended, an `await`. Between the two, another thread or task may have changed the member, so the write
/// rests on a value that may no longer hold (ADR-0034 of analyzerkit: findings from causes).
///
/// Every link is proven or the write is not reported:
/// - the write depends on the read: it is inside a branch on it, after a `guard` on it, or its value is derived from
///   a local holding it (``Access/dependsOn``), and no re-read in the write's own section is what it uses;
/// - a boundary separates them: a release of a lock or serial queue (`lock-gap`), or a suspension (`reentrancy`);
/// - the member is shared: across a suspension, the type is isolated (an actor or a global actor) so other calls run
///   between turns; across a release, the member is accessed with that lock held somewhere in the type;
/// - nothing serializes the read and the write: the function is not confined to one thread (an assertion on its
///   entry, directly or through a function it calls), and no lock is held across both;
/// - nothing claimed the member in between: a write of it after the read and before the first boundary, in the read's
///   section (`guard !isLoading; isLoading = true; await …`), takes it for this call, so a later write rests on the
///   claim, not on the read. A claimed member is still reported when another method of the type writes it, which can
///   undo the claim while this one is suspended (``InterleavingKind/claimedAwait``).
public enum CheckThenAct {
    public struct Result: Sendable {
        public let findings: [ReentrancyFinding]
        /// Functions whose accesses the walk could not decide (calls to nothing known before a write); counted, never
        /// guessed.
        public let inconclusive: Int
    }

    /// The findings of a program: every instance method of every type, in key order.
    public static func analyze(_ program: Program) -> Result {
        let summaries = Summaries(program)
        var findings: [ReentrancyFinding] = []
        var inconclusive = 0
        for type in program.typesWithMethods {
            let methods = program.methods(of: type)
            let walked = methods.compactMap { summaries.accesses(of: $0, in: program) }
            // The methods that write each member: who can undo a claim.
            var writers: [String: Set<String>] = [:]
            for function in walked {
                for access in function.accesses where access.kind == .write {
                    writers[access.member, default: []].insert(Self.signature(function.key))
                }
            }
            // The locks each member is accessed under somewhere in the type: what makes it shared state.
            var guardedBy: [String: Set<Region>] = [:]
            for function in walked {
                for access in function.accesses where !access.held.isEmpty {
                    guardedBy[access.member, default: []].formUnion(access.held)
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
                if found.isEmpty, function.unresolvedCalls > 0, !function.accesses.isEmpty { inconclusive += 1 }
                findings += found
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
            // The latest earlier read of the same member the write depends on.
            let reads = write.dependsOn.map { function.accesses[$0] }.filter { $0.member == write.member }
            guard let read = reads.max(by: { $0.id < $1.id }), read.section < write.section else { continue }
            let crossed = function.boundaries.filter { $0.section > read.section && $0.section <= write.section }
            // A region held at both and never released between them serializes them. Holding the same lock at both
            // after releasing it in between does not: that is the gap.
            let releasedBetween = !crossed.isEmpty
            if !releasedBetween, !read.held.intersection(write.held).isEmpty { continue }
            let suspended = crossed.contains { $0.kind == .suspension }
            let released = crossed.contains { $0.kind == .release }
            let shared =
                (suspended && isolated) || (released && !(guardedBy[write.member] ?? []).isEmpty)
            guard shared else { continue }
            // A write of the member after the read, in the read's section: the member was claimed before the boundary.
            let claim = function.accesses.first {
                $0.kind == .write && $0.member == write.member && $0.section == read.section && $0.id > read.id
            }
            let others = (writers[write.member] ?? []).subtracting([signature]).sorted()
            if claim != nil, others.isEmpty { continue }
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
                    awaited: suspended ? "await" : "lock released",
                    claimLine: claim?.line,
                    writers: claim == nil ? nil : others
                )
            )
        }
        return found
    }

    static func signature(_ key: FunctionKey) -> String {
        key.name + "(" + key.labels.map { $0 + ":" }.joined() + ")"
    }

    private static func order(_ lhs: ReentrancyFinding, _ rhs: ReentrancyFinding) -> Bool {
        (lhs.file, lhs.writeLine, lhs.property) < (rhs.file, rhs.writeLine, rhs.property)
    }
}
