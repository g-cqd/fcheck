import Foundation
import Summaries
import Testing

@testable import FCheckCore

/// The causal check-then-act rule (`reentrancy`, `lock-gap` in `check`), on the shapes it must find and the ones it
/// must not, most of them reduced from large open-source projects.
@Suite struct CheckThenActTests {
    private func findings(_ source: String, executorTests: [ExecutorTest] = []) -> [ReentrancyFinding] {
        CheckThenAct.analyze(Program(sources: [("F.swift", source)], executorTests: executorTests)).findings
    }

    // MARK: - Found

    @Test func `a check under one manual acquisition and a write under another`() {
        let found = findings(
            """
            final class Cache {
                private let lock = NSLock()
                private var value: Int?
                func load() -> Int {
                    lock.lock()
                    let cached = value
                    lock.unlock()
                    if let cached { return cached }
                    lock.lock()
                    value = 42
                    lock.unlock()
                    return 42
                }
            }
            """
        )
        #expect(found.map(\.kind) == [.lockGap])
        #expect(found.first?.property == "value")
    }

    @Test func `two blocks on a serial queue, and os_unfair_lock regions`() {
        let queue = findings(
            """
            final class Store {
                private let queue = DispatchQueue(label: "store")
                private var items: [Int] = []
                func addIfMissing(_ x: Int) {
                    let present = queue.sync { items.contains(x) }
                    if !present { queue.sync { items.append(x) } }
                }
            }
            """
        )
        #expect(queue.map(\.property) == ["items"])
        let concurrent = findings(
            """
            final class Store {
                private let queue = DispatchQueue(label: "store", attributes: .concurrent)
                private var items: [Int] = []
                func addIfMissing(_ x: Int) {
                    let present = queue.sync { items.contains(x) }
                    if !present { queue.sync { items.append(x) } }
                }
            }
            """
        )
        #expect(concurrent.isEmpty, "a concurrent queue is no lock: the state is not proven shared through it")
        let unfair = findings(
            """
            final class Counter {
                private var lock = os_unfair_lock()
                private var count = 0
                func incrementIfBelow(_ limit: Int) {
                    os_unfair_lock_lock(&lock); let current = count; os_unfair_lock_unlock(&lock)
                    if current < limit { os_unfair_lock_lock(&lock); count = current + 1; os_unfair_lock_unlock(&lock) }
                }
            }
            """
        )
        #expect(unfair.map(\.property) == ["count"])
    }

    @Test func `actor and main-actor checks across an await`() {
        let actor = findings(
            """
            actor Downloader {
                private var cache: [String: Int] = [:]
                func fetch(_ key: String) async -> Int {
                    if let hit = cache[key] { return hit }
                    let value = await download(key)
                    cache[key] = value
                    return value
                }
                private func download(_ key: String) async -> Int { 1 }
            }
            """
        )
        #expect(actor.map(\.kind) == [.await])
        let main = findings(
            """
            @MainActor final class Model {
                private var step = 0
                func advance() async {
                    guard step == 1 else { return }
                    await work()
                    step = 2
                }
                private func work() async {}
            }
            """
        )
        #expect(main.map(\.property) == ["step"])
    }

    @Test func `a project's own lock helper and a lock that carries its value`() {
        let helper = findings(
            """
            extension NSLock {
                func withLock<T>(_ body: () throws -> T) rethrows -> T {
                    lock()
                    defer { unlock() }
                    return try body()
                }
            }
            final class Repository {
                private let lock = NSLock()
                private var tags: [String: Int] = [:]
                func tag(_ name: String) throws {
                    guard (lock.withLock { tags[name] }) == nil else { return }
                    lock.withLock { tags[name] = 1 }
                }
            }
            """
        )
        #expect(helper.map(\.property) == ["tags"])
        let carried = findings(
            """
            final class Manager {
                struct State { var tasks: [Int: Int] = [:] }
                private let state = OSAllocatedUnfairLock(initialState: State())
                func prefetch(_ key: Int) {
                    let start = state.withLock { state -> Bool in state.tasks[key] == nil }
                    guard start else { return }
                    state.withLock { state in state.tasks[key] = 1 }
                }
            }
            """
        )
        #expect(carried.map(\.property) == ["state.tasks"])
    }

    // MARK: - Not found

    @Test func `a claim before the await, unless another method can undo it`() {
        let claimed = """
            actor Runner {
                private var isFetching = false
                func fetchIfNeeded() async {
                    guard !isFetching else { return }
                    isFetching = true
                    defer { isFetching = false }
                    await work()
                    isFetching = false
                }
                private func work() async {}
            }
            """
        #expect(findings(claimed).isEmpty)
        let undone = claimed.replacingOccurrences(
            of: "private func work() async {}",
            with: "private func work() async {}\n    func reset() { isFetching = false }"
        )
        #expect(findings(undone).map(\.kind) == [.claimedAwait])
    }

    @Test func `a sibling claim in the same check guards the dependent write`() {
        // WordPress's WebServerLogsViewModel.
        #expect(
            findings(
                """
                @MainActor final class Logs {
                    private var isLoading = false
                    private var hasMore = true
                    func load() async {
                        guard !isLoading && hasMore else { return }
                        isLoading = true
                        defer { isLoading = false }
                        let total = await fetch()
                        hasMore = total > 10
                    }
                    private func fetch() async -> Int { 1 }
                }
                """
            ).isEmpty
        )
    }

    @Test func `coalescing on an in-flight task, and a re-check where the write is`() {
        #expect(
            findings(
                """
                actor Saliency {
                    private var inflight: [String: Task<Int, Never>] = [:]
                    func rect(_ url: String) async -> Int {
                        if let existing = inflight[url] { return await existing.value }
                        let task = Task { 1 }
                        inflight[url] = task
                        return await task.value
                    }
                }
                """
            ).isEmpty
        )
        #expect(
            findings(
                """
                final class Factory {
                    private let instances = Mutex([Int: Int]())
                    func make(_ key: Int) -> Int {
                        if let cached = instances.withLock({ $0[key] }) { return cached }
                        return instances.withLock { dict in
                            if let existing = dict[key] { return existing }
                            dict[key] = 1
                            return 1
                        }
                    }
                }
                """
            ).isEmpty
        )
    }

    @Test func `different fields of one stored struct, and each switch case on its own path`() {
        #expect(
            findings(
                """
                actor Coordinator {
                    struct State { var marked = false; var reglock = false }
                    private var state = State()
                    func run() async {
                        if !state.marked {
                            await work()
                            state.reglock = true
                        }
                    }
                    private func work() async {}
                }
                """
            ).isEmpty
        )
        #expect(
            findings(
                """
                final class Process {
                    enum State { case idle, done, ready }
                    private let stateLock = NSLock()
                    private var state = State.idle
                    func wait() {
                        self.stateLock.lock()
                        switch self.state {
                        case .done:
                            self.stateLock.unlock()
                        case .ready:
                            defer { self.stateLock.unlock() }
                            self.state = .done
                        case .idle:
                            self.stateLock.unlock()
                        }
                    }
                }
                """
            ).isEmpty
        )
    }

    @Test func `a method confined to its event loop, by a declared executor test`() {
        let source = """
            public protocol EventLoop: AnyObject { var inEventLoop: Bool { get } }
            extension EventLoop {
                func assertInEventLoop() { precondition(self.inEventLoop) }
            }
            final class Selector {
                let eventLoop: EventLoop
                private let lock = NSLock()
                private var registrations: [Int: Int] = [:]
                init(eventLoop: EventLoop) { self.eventLoop = eventLoop }
                func add(_ fd: Int) { lock.withLock { registrations[fd] = 1 } }
                func remove(_ fd: Int) {
                    self.eventLoop.assertInEventLoop()
                    guard (lock.withLock { registrations[fd] }) != nil else { return }
                    lock.withLock { registrations[fd] = nil }
                }
            }
            """
        let declared = [
            ExecutorTest(protocol: "EventLoop", requirement: "inEventLoop", citation: "https://example.com/inEventLoop")
        ]
        #expect(findings(source, executorTests: declared).isEmpty)
        // Undeclared, nothing is inferred from the name: the gap is reported.
        #expect(findings(source).map(\.property) == ["registrations"])
    }

    @Test func `a call to nothing known before the first access withholds the finding`() {
        let result = CheckThenAct.analyze(
            Program(sources: [
                (
                    "F.swift",
                    """
                    actor Runner {
                        private var step = 0
                        func run() async {
                            somethingUnknown()
                            guard step == 0 else { return }
                            await work()
                            step = 1
                        }
                        private func work() async {}
                    }
                    """
                )
            ])
        )
        #expect(result.findings.isEmpty)
        #expect(result.inconclusive == 1)
    }
    @Test func `a write inside an early-return branch is never mistaken for a claim (Issue 5)`() {
        // Even with NO other writer (`resetAll` absent), the write in `if let hit { ... return }` runs on a mutually
        // exclusive path from the `await` below, so the real reentrancy bug MUST still be reported as `.await`.
        let found = findings(
            """
            actor IconCache {
                private var items: [String: Int] = [:]
                func fetch(_ key: String) async -> Int {
                    if let hit = items[key] {
                        items[key] = hit
                        return hit
                    }
                    let value = await load(key)
                    items[key] = value
                    return value
                }
                private func load(_ key: String) async -> Int { 1 }
            }
            """
        )
        #expect(found.count == 1)
        #expect(found.first?.kind == .await)
        #expect(found.first?.claimLine == nil)
    }

    @Test func `a write to a different member in a branch is not a claim on the target (Issue 6)`() {
        let found = findings(
            """
            actor Pager {
                private var lastPage = 0
                private var maxPages = 10
                func load(_ page: Int) async {
                    if page < maxPages {
                        lastPage = page
                        await fetch(page)
                        maxPages = page + 1
                    }
                }
                private func fetch(_ page: Int) async {}
            }
            """
        )
        #expect(found.count == 1)
        #expect(found.first?.property == "maxPages")
        #expect(found.first?.kind == .await)
        #expect(found.first?.claimLine == nil)
    }

    @Test func `a post-await re-check via a synchronous helper predicate suppresses reentrancy (Issue 4)`() {
        let found = findings(
            """
            actor UploadQueue {
                private var pending: Set<Int> = []
                private func isStillPending(_ id: Int) -> Bool { pending.contains(id) }
                func run(_ id: Int) async {
                    guard isStillPending(id) else { return }
                    await upload(id)
                    guard isStillPending(id) else { return }
                    pending.remove(id)
                }
                private func upload(_ id: Int) async {}
            }
            """
        )
        #expect(found.isEmpty)
    }

    @Test func `a generation-token guard suppresses reentrancy iff every other writer bumps the token (Issue 3)`() {
        let safe = """
            @MainActor final class Pagination {
                private var seq = 0
                private var items: [Int] = []
                func loadMore() async {
                    guard items.count < 100 else { return }
                    seq += 1
                    let token = seq
                    let page = await fetch()
                    guard token == seq else { return }
                    items.append(contentsOf: page)
                }
                func reset() {
                    seq += 1
                    items.removeAll()
                }
                private func fetch() async -> [Int] { [] }
            }
            """
        #expect(findings(safe).isEmpty)

        // If `reset()` forgets to bump `seq`, the generation guard does NOT protect against it.
        let unsafe = safe.replacingOccurrences(of: "seq += 1\n        items.removeAll()", with: "items.removeAll()")
        #expect(findings(unsafe).map(\.property) == ["items"])
    }

}
