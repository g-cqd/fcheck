/// In-process bounded actor interleaving checker: **Source-DPOR with sleep sets** (Abdulla, Aronis, Jonsson & Sagonas,
/// *Optimal Dynamic Partial Order Reduction*, POPL 2014, Algorithm 1; Flanagan & Godefroid, POPL 2005, for the
/// dynamic race detection it refines).
///
/// Swift actors run atomically between `await` suspension points. Each task is a sequence of atomic segments
/// (`Segment`, with the actor properties it reads and writes); two segments of different tasks conflict when one
/// writes what the other reads or writes. The explorer runs one complete trace per Mazurkiewicz class (orders that
/// differ only in independent segments are one class) and checks each against the invariant, so a violation reachable
/// in any interleaving is found.
///
/// Every race is handled, not only the latest conflict: a step `e` races with the next one when they conflict and `e`
/// happens before it directly; `backtrack(pre(e))` then gets an initial of `notdep(e).p` (lines 5-9 of Algorithm 1).
/// `ActorDPORDifferentialTests` checks this against brute force on random programs: every class reached, each once.
/// Sleep sets leave some explorations blocked before a complete trace (`ExplorationResult.sleepBlocked`, about 0.2% of
/// the classes measured); Optimal-DPOR's wakeup trees (Algorithm 2) would remove them, and are not implemented.
public enum ActorDPORExplorer {
    /// One atomic non-suspending segment of a Swift actor task between two `await` suspension points.
    public struct Segment: Sendable, Equatable {
        /// Bitmask of actor properties read by this segment (up to 64 properties).
        public let reads: UInt64
        /// Bitmask of actor properties written by this segment.
        public let writes: UInt64
        /// Optional label for counterexample trace reporting.
        public let label: String

        public init(reads: UInt64 = 0, writes: UInt64 = 0, label: String = "") {
            self.reads = reads
            self.writes = writes
            self.label = label
        }

        /// Two segments conflict (are dependent in the Mazurkiewicz sense) iff at least one writes a
        /// property that the other reads or writes.
        @inline(__always)
        public func conflicts(with other: Segment) -> Bool {
            let shared = (writes & (other.reads | other.writes)) | (other.writes & reads)
            return shared != 0
        }
    }

    /// One executed step in a counterexample schedule.
    public struct Step: Sendable, Equatable {
        public let task: Int
        public let segmentIndex: Int

        public init(task: Int, segmentIndex: Int) {
            self.task = task
            self.segmentIndex = segmentIndex
        }
    }

    /// Summary of one bounded DPOR exploration run.
    public struct ExplorationResult: Sendable, Equatable {
        /// Number of complete maximal traces explored (1 per Mazurkiewicz equivalence class!).
        public let tracesExplored: Int
        /// Total transition steps executed across the exploration tree.
        public let stepsExecuted: Int
        /// First counterexample trace violating `invariant`, or `nil` if all equivalence classes hold.
        public let counterexample: [Step]?
        /// Explorations that stopped short of a complete trace because every enabled task was asleep: the work
        /// source sets leave and Optimal-DPOR's wakeup trees remove.
        public var sleepBlocked: Int = 0
    }

    /// Explores all Mazurkiewicz trace equivalence classes of `tasks` (each a sequence of atomic
    /// segments) via conflict-driven DPOR + sleep sets, checking `checkTrace` on each maximal trace
    /// (return `false` to flag a violation and stop immediately with the minimal counterexample).
    public static func explore(
        tasks: [[Segment]],
        maxTraces: Int = 50_000,
        checkTrace: ([Step]) -> Bool
    ) -> ExplorationResult {
        let taskCount = tasks.count
        precondition(taskCount <= 64, "ActorDPORExplorer models at most 64 tasks (one bit each)")
        guard taskCount > 0 else {
            return ExplorationResult(tracesExplored: 1, stepsExecuted: 0, counterexample: nil)
        }
        let totalSteps = tasks.reduce(0) { $0 + $1.count }
        guard totalSteps > 0 else {
            return ExplorationResult(tracesExplored: 1, stepsExecuted: 0, counterexample: nil)
        }

        var pc = [Int](repeating: 0, count: taskCount)
        var trace: [Step] = []
        trace.reserveCapacity(totalSteps)
        var tracesExplored = 0
        var stepsExecuted = 0
        var counterexample: [Step]?
        var sleepBlocked = 0

        // Per-depth DPOR state: backtrack set (`UInt64` task bitmask) and the tasks already explored there.
        var backtrack = [UInt64](repeating: 0, count: totalSteps + 1)
        var done = [UInt64](repeating: 0, count: totalSteps + 1)
        // Happens-before over the current trace: bit `j` of `before[k]` is set when step `j` happens before step `k`
        // (same task, or a conflict, closed transitively).
        let words = (totalSteps + 63) / 64
        var before = [[UInt64]](repeating: [UInt64](repeating: 0, count: words), count: totalSteps)

        func segment(_ step: Step) -> Segment { tasks[step.task][step.segmentIndex] }
        func has(_ set: [UInt64], _ bit: Int) -> Bool { set[bit >> 6] & (1 &<< UInt64(bit & 63)) != 0 }

        /// The steps of the trace that happen before task `task` running `seg` next.
        func predecessors(task: Int, seg: Segment) -> [UInt64] {
            var set = [UInt64](repeating: 0, count: words)
            for j in stride(from: trace.count - 1, through: 0, by: -1) where !has(set, j) {
                guard trace[j].task == task || seg.conflicts(with: segment(trace[j])) else { continue }
                set[j >> 6] |= 1 &<< UInt64(j & 63)
                for w in 0..<words { set[w] |= before[j][w] }
            }
            return set
        }

        /// Source-DPOR's race step (Abdulla et al. 2014, Algorithm 1, lines 5-9): for every step `e` in a race with
        /// `task`'s next segment (they conflict and `e` happens before it directly, through no step in between),
        /// makes sure `backtrack(pre(e))` holds an initial of `notdep(e).task`: a task that can run first among the
        /// steps that do not depend on `e`, so the race's other order is explored.
        func addRaces(task: Int, seg: Segment) {
            let predecessorSet = predecessors(task: task, seg: seg)
            var indirect = [UInt64](repeating: 0, count: words)
            for k in trace.indices where has(predecessorSet, k) {
                for w in 0..<words { indirect[w] |= before[k][w] }
            }
            for i in trace.indices where has(predecessorSet, i) && !has(indirect, i) {
                guard trace[i].task != task, seg.conflicts(with: segment(trace[i])) else { continue }
                // v = notdep(e, E).p: the later steps that do not happen after `e`, then the new step.
                var initials: UInt64 = 0
                var seen: UInt64 = 0
                var inV: [Int] = []
                for k in (i + 1)..<trace.count where !has(before[k], i) {
                    let bit: UInt64 = 1 &<< UInt64(trace[k].task)
                    if seen & bit == 0, !inV.contains(where: { has(before[k], $0) }) { initials |= bit }
                    seen |= bit
                    inV.append(k)
                }
                let bit: UInt64 = 1 &<< UInt64(task)
                if seen & bit == 0, !inV.contains(where: { has(predecessorSet, $0) }) { initials |= bit }
                if initials & backtrack[i] == 0 {
                    backtrack[i] |= 1 &<< UInt64(initials.trailingZeroBitCount)
                }
            }
        }

        func dfs(depth: Int, sleep: UInt64) {
            guard counterexample == nil, tracesExplored < maxTraces else { return }
            if depth == totalSteps {
                tracesExplored += 1
                if !checkTrace(trace) {
                    counterexample = trace
                }
                return
            }

            // Pick the first enabled task not in `sleep`.
            var enabledMask: UInt64 = 0
            var initialTask = -1
            for t in 0..<taskCount where pc[t] < tasks[t].count {
                let bit: UInt64 = 1 &<< UInt64(t)
                enabledMask |= bit
                if initialTask == -1, (sleep & bit) == 0 {
                    initialTask = t
                }
            }
            guard initialTask >= 0 else {
                sleepBlocked += 1
                return
            }

            backtrack[depth] = 1 &<< UInt64(initialTask)
            done[depth] = 0
            var localSleep = sleep

            while true {
                let pending = (backtrack[depth] & enabledMask) & ~done[depth] & ~localSleep
                guard pending != 0 else { break }
                let t = pending.trailingZeroBitCount
                let bit: UInt64 = 1 &<< UInt64(t)
                done[depth] |= bit

                let segIdx = pc[t]
                let seg = tasks[t][segIdx]
                addRaces(task: t, seg: seg)

                // Compute child sleep set: keep sleeping tasks whose next segment is independent of `seg`.
                var childSleep: UInt64 = 0
                var sBits = localSleep
                while sBits != 0 {
                    let st = sBits.trailingZeroBitCount
                    sBits &= sBits &- 1
                    if pc[st] < tasks[st].count, !seg.conflicts(with: tasks[st][pc[st]]) {
                        childSleep |= (1 &<< UInt64(st))
                    }
                }

                before[depth] = predecessors(task: t, seg: seg)
                pc[t] += 1
                trace.append(Step(task: t, segmentIndex: segIdx))
                stepsExecuted += 1
                dfs(depth: depth + 1, sleep: childSleep)
                trace.removeLast()
                pc[t] -= 1

                if counterexample != nil || tracesExplored >= maxTraces { return }
                localSleep |= bit
            }
        }

        dfs(depth: 0, sleep: 0)
        var result = ExplorationResult(
            tracesExplored: tracesExplored,
            stepsExecuted: stepsExecuted,
            counterexample: counterexample
        )
        result.sleepBlocked = sleepBlocked
        return result
    }
}
