import Summaries
import Testing

@testable import FCheckCore

@Suite struct NestedLockTests {
    @Test func `nested withLock on a different mutex inside an outer lock is not a lock-gap`() {
        let source = """
            import Synchronization

            final class Socket {
                enum State: Equatable { case idle, connecting, connected(Int) }
                private let state = Mutex<State>(.idle)
                private let nextID = Mutex<Int>(0)

                func claimDialSuccess() -> Int? {
                    state.withLock { current -> Int? in
                        guard current == .connecting else { return nil }
                        let id = nextID.withLock { value -> Int in
                            value += 1
                            return value
                        }
                        current = .connected(id)
                        return id
                    }
                }

                func reset() {
                    state.withLock { $0 = .idle }
                }
            }
            """
        let found = CheckThenAct.analyze(Program(sources: [("Socket.swift", source)])).findings
        #expect(found.isEmpty)
    }

    @Test func `separate withLock blocks on the same mutex remain a lock-gap`() {
        let source = """
            import Synchronization

            final class Socket {
                enum State: Equatable { case idle, connecting, connected(Int) }
                private let state = Mutex<State>(.idle)

                func claim() {
                    let ok = state.withLock { $0 == .connecting }
                    guard ok else { return }
                    state.withLock { $0 = .connected(1) }
                }

                func reset() {
                    state.withLock { $0 = .idle }
                }
            }
            """
        let found = CheckThenAct.analyze(Program(sources: [("Socket.swift", source)])).findings
        #expect(found.count == 1)
        #expect(found[0].kind == .lockGap)
    }
}
