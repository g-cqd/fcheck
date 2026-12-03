import FCheckCore
import Testing

/// The explorer against brute force: on random small programs, every interleaving is enumerated and grouped into its
/// Mazurkiewicz class (the order of each pair of conflicting segments); DPOR must reach every class (soundness: a
/// violation in any class is found) and, with sleep sets, complete each class at most once.
struct ActorDPORDifferentialTests {
    typealias Segment = ActorDPORExplorer.Segment
    typealias Step = ActorDPORExplorer.Step

    /// A class's key: for every pair of conflicting segments of different tasks, which ran first.
    static func classKey(_ trace: [Step], _ tasks: [[Segment]]) -> [Int] {
        var key: [Int] = []
        for i in trace.indices {
            for j in (i + 1)..<trace.count where trace[i].task != trace[j].task {
                let a = tasks[trace[i].task][trace[i].segmentIndex]
                let b = tasks[trace[j].task][trace[j].segmentIndex]
                guard a.conflicts(with: b) else { continue }
                key.append(
                    (trace[i].task << 24) | (trace[i].segmentIndex << 16) | (trace[j].task << 8) | trace[j].segmentIndex
                )
            }
        }
        return key.sorted()
    }

    static func allInterleavings(_ tasks: [[Segment]]) -> [[Step]] {
        var result: [[Step]] = []
        var pc = [Int](repeating: 0, count: tasks.count)
        var trace: [Step] = []
        let total = tasks.reduce(0) { $0 + $1.count }
        func go() {
            if trace.count == total { return result.append(trace) }
            for t in tasks.indices where pc[t] < tasks[t].count {
                trace.append(Step(task: t, segmentIndex: pc[t]))
                pc[t] += 1
                go()
                pc[t] -= 1
                trace.removeLast()
            }
        }
        go()
        return result
    }

    struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    static func randomProgram(_ seed: UInt64) -> [[Segment]] {
        var random = Generator(state: seed)
        let taskCount = 2 + random.next(3)  // 2...4
        return (0..<taskCount).map { t in
            (0..<(1 + random.next(3))).map { s in  // 1...3 segments
                // Three shared properties: mostly reads, some writes, so classes vary from 1 to many.
                let reads = UInt64(random.next(8))
                let writes = random.next(3) == 0 ? UInt64(1 << random.next(3)) : 0
                return Segment(reads: reads, writes: writes, label: "t\(t)s\(s)")
            }
        }
    }

    @Test(arguments: 0..<300)
    func `DPOR reaches every Mazurkiewicz class brute force finds, each once`(seed: Int) {
        let tasks = Self.randomProgram(UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1)
        let brute = Set(Self.allInterleavings(tasks).map { Self.classKey($0, tasks) })
        var explored: [[Int]] = []
        let result = ActorDPORExplorer.explore(tasks: tasks) { trace in
            explored.append(Self.classKey(trace, tasks))
            return true
        }
        let reached = Set(explored)
        #expect(reached == brute, "missed \(brute.subtracting(reached).count) of \(brute.count) classes in \(tasks)")
        #expect(
            explored.count == reached.count,
            "a class completed twice: \(explored.count) traces, \(reached.count) classes"
        )
        #expect(result.tracesExplored == explored.count)
    }

    @Test(arguments: 0..<300)
    func `a violation in any one class is found, as brute force finds it`(seed: Int) {
        let tasks = Self.randomProgram(UInt64(seed) &* 0xD1B5_4A32_D192_ED03 &+ 7)
        let classes = Array(Set(Self.allInterleavings(tasks).map { Self.classKey($0, tasks) })).sorted {
            $0.lexicographicallyPrecedes($1)
        }
        // The violation: one class chosen by the seed, the rarest kind of bug an explorer can miss.
        let bad = classes[seed % classes.count]
        let result = ActorDPORExplorer.explore(tasks: tasks) { Self.classKey($0, tasks) != bad }
        #expect(result.counterexample.map { Self.classKey($0, tasks) } == bad)
    }

    /// The reduction, counted rather than timed: over the same random programs, the interleavings a naive explorer
    /// runs, the classes there are, the complete traces DPOR runs (one per class) and the explorations sleep sets
    /// block, which only Optimal-DPOR's wakeup trees would avoid (`docs/research.md` records the decision).
    @Test func `DPOR runs one trace per class, and few explorations are sleep-blocked`() {
        var naive = 0
        var classes = 0
        var traces = 0
        var blocked = 0
        for seed in 0..<300 {
            let tasks = Self.randomProgram(UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1)
            let all = Self.allInterleavings(tasks)
            naive += all.count
            classes += Set(all.map { Self.classKey($0, tasks) }).count
            let result = ActorDPORExplorer.explore(tasks: tasks) { _ in true }
            traces += result.tracesExplored
            blocked += result.sleepBlocked
        }
        print(
            "DPOR over 300 programs: \(naive) interleavings, \(classes) classes, \(traces) traces, \(blocked) sleep-blocked"
        )
        #expect(traces == classes)
        #expect(blocked * 100 <= classes, "sleep-blocked explorations above 1% of the classes: wakeup trees would pay")
    }
}
