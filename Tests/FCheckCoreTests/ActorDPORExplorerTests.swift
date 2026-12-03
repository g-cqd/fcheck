import FCheckCore
import Testing

@Suite("Optimal DPOR zero-JVM actor interleaving explorer (Abdulla et al., POPL 2014)")
struct ActorDPORExplorerTests {
    @Test func `DPOR collapses 4 independent actor tasks from 369600 naive schedules to 1 trace`() {
        // 4 tasks × 3 atomic segments touching disjoint actor properties (bits 0, 1, 2, 3).
        // Naive interleavings = 12! / (3!^4) = 369,600; Optimal DPOR explores EXACTLY 1 trace!
        let tasks: [[ActorDPORExplorer.Segment]] = (0..<4).map { t in
            let bit: UInt64 = 1 << UInt64(t)
            return [
                .init(reads: bit, writes: bit, label: "t\(t)_s0"),
                .init(reads: bit, writes: bit, label: "t\(t)_s1"),
                .init(reads: bit, writes: bit, label: "t\(t)_s2"),
            ]
        }
        let result = ActorDPORExplorer.explore(tasks: tasks) { _ in true }
        #expect(result.counterexample == nil)
        #expect(result.tracesExplored == 1)
    }

    @Test func `DPOR catches actor check-then-act reentrancy race in minimal equivalence classes`() {
        // Two tasks execute classic TOCTOU check-then-act across an `await` on shared property bit 0:
        // seg 0: read balance (bit 0); suspend; seg 1: write balance (bit 0).
        // Race occurs when BOTH tasks run seg 0 before either runs seg 1!
        let prop0: UInt64 = 1
        let toctou: [ActorDPORExplorer.Segment] = [
            .init(reads: prop0, writes: 0, label: "check"),
            .init(reads: 0, writes: prop0, label: "act"),
        ]
        // Add 2 completely independent background tasks (each 2 segments on bits 1 and 2) to verify
        // DPOR still finds the race immediately without exploding on independent tasks!
        let bg1: [ActorDPORExplorer.Segment] = [
            .init(reads: 2, writes: 2, label: "bg1_0"),
            .init(reads: 2, writes: 2, label: "bg1_1"),
        ]
        let bg2: [ActorDPORExplorer.Segment] = [
            .init(reads: 4, writes: 4, label: "bg2_0"),
            .init(reads: 4, writes: 4, label: "bg2_1"),
        ]

        let result = ActorDPORExplorer.explore(tasks: [toctou, toctou, bg1, bg2]) { trace in
            // Invariant: task 0 and task 1 must never both complete `check` before the first `act`.
            var checksBeforeFirstAct = 0
            for step in trace where step.task == 0 || step.task == 1 {
                if step.segmentIndex == 0 {
                    checksBeforeFirstAct += 1
                } else {
                    break
                }
            }
            return checksBeforeFirstAct < 2
        }
        #expect(result.counterexample != nil)
        #expect(result.tracesExplored <= 4, "DPOR should find race in <= 4 traces, took \(result.tracesExplored)")
    }
}
