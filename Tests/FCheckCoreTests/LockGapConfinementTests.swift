import Testing

@testable import FCheckCore

/// `lock-gap` on code the false positives came from in large projects (swift-nio, swift-package-manager).
@Suite struct LockGapConfinementTests {
    private func lockGaps(_ source: String) throws -> [ReentrancyFinding] {
        ReentrancyAnalysis.findings(in: modelFacts(source)).filter { $0.kind == .lockGap }
    }

    @Test func `a method that asserts its thread is confined, not locked`() throws {
        let source = """
            final class Loop {
                private let lock = NIOLock()
                private var count = 0
                private var pending = false
                func bump() { lock.withLock { count += 1 } }
                func tick() {
                    assertInEventLoop()
                    if pending { pending = false }
                }
                func other() {
                    assert(self.myThread == NIOThread.current)
                    if pending { pending = false }
                }
                func unconfined() {
                    if pending { pending = false }
                }
            }
            """
        #expect(try lockGaps(source).map(\.method) == ["unconfined()"])
    }

    @Test func `a project's own lock helper holds the lock for its closure`() throws {
        let source = """
            final class Storage {
                private let lock = NSLock()
                private var state = 0
                private func withStateLock<T>(_ body: () throws -> T) rethrows -> T { try body() }
                func close() {
                    withStateLock {
                        if state == 1 { state = 2 }
                    }
                    lock.withLockWaitingForWork {
                        if state == 2 { state = 3 }
                    }
                }
            }
            """
        #expect(try lockGaps(source).isEmpty)
    }

    @Test func `a check reached only around a loop does not pair with an earlier write`() throws {
        let source = """
            final class Pool {
                private let lock = NIOLock()
                private var items: [Int] = []
                func push(_ x: Int) { lock.withLock { items.append(x) } }
                func drain() {
                    while true {
                        items = []
                        if items.isEmpty { break }
                    }
                }
            }
            """
        #expect(try lockGaps(source).isEmpty)
    }

    @Test func `a method named for a held lock is its caller's concern`() throws {
        let source = """
            final class Socket {
                private let lock = NSLock()
                private var shouldReport = true
                func fail() { lock.withLock { reportErrorWithLock() } }
                private func reportErrorWithLock() {
                    guard shouldReport else { return }
                    shouldReport = false
                }
            }
            """
        #expect(try lockGaps(source).isEmpty)
        #expect(ReentrancyAnalysis.callerHoldsLock("_lockedUpdate"))
        #expect(!ReentrancyAnalysis.callerHoldsLock("unlock"))
    }
}
