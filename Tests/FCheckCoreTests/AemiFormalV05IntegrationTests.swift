import FCheckCore
import Foundation
import Testing

@Suite("AemiFormal v0.5.0 Integration & fcheck Self-Proofs")
struct AemiFormalV05IntegrationTests {
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func loadModel(_ name: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent("Proofs/models/\(name)"), encoding: .utf8)
    }

    @Test("VerifyPipeline TLA+ self-model passes TLC + unbounded Symbolic IC3 and catches mutated status downgrade")
    func verifyPipelineSelfModelAndMutation() async throws {
        let spec = try Self.loadModel("VerifyPipeline.tla")
        let cfg = try Self.loadModel("VerifyPipeline.cfg")

        let tlc = await AemiFormalEngine.checkTLA(specText: spec, cfgText: cfg, workers: 2)
        #expect(tlc.passed)
        #expect(tlc.distinctStates > 5)

        let frontier = await AemiFormalEngine.checkTLA(specText: spec, cfgText: cfg, workers: 2, frontierOnly: true)
        #expect(frontier.passed)
        #expect(frontier.distinctStates == tlc.distinctStates)

        let sym = AemiFormalEngine.checkTLASymbolic(
            specText: spec,
            invariantName: "Safe",
            mode: "ic3",
            bitWidth: 8,
            maxDepth: 12
        )
        #expect(sym.proved)
        #expect(!sym.counterexampleFound)

        // Mutate FailFn so status stays 0 even when failed > 0: IC3 must catch it!
        let mutated = spec.replacingOccurrences(of: "status' = 2", with: "status' = 0")
        let mSym = AemiFormalEngine.checkTLASymbolic(
            specText: mutated,
            invariantName: "Safe",
            mode: "ic3",
            bitWidth: 8,
            maxDepth: 12
        )
        #expect(mSym.counterexampleFound)
    }

    @Test("WorkerPool TLA+ self-model passes ample-set POR with state reduction and catches mutant")
    func workerPoolPORSelfModelAndMutation() async throws {
        let spec = try Self.loadModel("WorkerPool.tla")
        let cfg = try Self.loadModel("WorkerPool.cfg")

        let full = await AemiFormalEngine.checkTLA(
            specText: spec,
            cfgText: cfg,
            workers: 1,
            checkDeadlock: false,
            usePOR: false
        )
        #expect(full.passed)
        #expect(full.distinctStates == 27)

        let por = await AemiFormalEngine.checkTLA(
            specText: spec,
            cfgText: cfg,
            workers: 1,
            checkDeadlock: false,
            usePOR: true
        )
        #expect(por.passed)
        #expect(por.ampleReductions > 0)
        #expect(por.distinctStates < full.distinctStates)

        let mutated = spec.replacingOccurrences(of: "Step2 == w2 < 2", with: "Step2 == w2 <= 2")
        let mPor = await AemiFormalEngine.checkTLA(
            specText: mutated,
            cfgText: cfg,
            workers: 1,
            checkDeadlock: false,
            usePOR: true
        )
        #expect(!mPor.passed)
    }

    @Test("ReceiptInductive TLAPS structured proof discharges all steps and rejects mutant")
    func receiptInductiveTLAPSSelfProofAndMutation() async throws {
        let src = try Self.loadModel("ReceiptInductive.tlaps.tla")
        let res = AemiFormalEngine.checkTLAPS(source: src, bitWidth: 8)
        #expect(res.allProved)
        #expect(res.provedCount == 3)
        #expect(res.failedCount == 0)

        let parRes = await AemiFormalEngine.checkTLAPSParallel(source: src, bitWidth: 8, workers: 2)
        #expect(parRes == res)

        let mutated = src.replacingOccurrences(
            of: "errs' = errs + 1 /\\ rank' = 2",
            with: "errs' = errs + 1 /\\ rank' = 0"
        )
        let mRes = AemiFormalEngine.checkTLAPS(source: mutated, bitWidth: 8)
        #expect(!mRes.allProved)
        #expect(mRes.failedCount >= 1)
    }

    @Test("PlusCal translator, FormalPlugin registry & FormalLSP server work in-process")
    func plusCalPluginAndLSPIntegration() throws {
        let pcal = """
            ---- MODULE MiniCounter ----
            EXTENDS Integers, TLC
            (* --algorithm MiniCounter
            variables x = 0;
            begin
              Inc:
                while x < 2 do
                  x := x + 1;
                end while;
            end algorithm; *)
            Safe == x >= 0 /\\ x <= 2
            ====
            """
        let tla = try AemiFormalEngine.translatePlusCal(source: pcal)
        #expect(tla.contains("Init =="))
        #expect(tla.contains("Next =="))

        let plugins = AemiFormalEngine.standardPluginIDs()
        #expect(plugins.contains("aformal.smt"))
        #expect(plugins.contains("aformal.tlc"))
        #expect(plugins.contains("aformal.symbolic"))
        #expect(plugins.contains("aformal.pluscal"))
        #expect(plugins.contains("aformal.tlaps"))

        let initReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let responses = AemiFormalEngine.runLSPMessages([initReq])
        #expect(responses.count == 1)
        let body = String(decoding: responses[0], as: UTF8.self)
        #expect(body.contains("documentSymbolProvider"))
    }
}
