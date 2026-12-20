import FCheckCore
import Foundation
import SwiftParser
import Testing

@Suite("DeepEngine Non-Recursive Linear-Time Verification")
struct DeepEngineTests {
    private static func verifyDeep(
        _ source: String,
        extraShadows: Set<String> = []
    ) -> (proved: Int, failed: Int, errors: [String]) {
        let reports = DeepEngine.contractsForCLI(in: source, extraShadows: extraShadows)
        var proved = 0
        var failed = 0
        var errors: [String] = []
        for report in reports {
            guard let unit = report.unit else {
                failed += 1
                errors.append("\(report.qualifiedName): \(report.error ?? "unsupported")")
                continue
            }
            var allOk = true
            for ob in unit.obligations {
                let out = AemiFormalEngine.checkSMT(source: ob.smt2)
                let verdict = out.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if verdict != ob.expected {
                    allOk = false
                    errors.append(
                        "\(report.qualifiedName) [\(ob.kind.rawValue)]: expected \(ob.expected), got \(verdict)"
                    )
                }
            }
            if allOk { proved += 1 } else { failed += 1 }
        }
        return (proved, failed, errors)
    }

    @Test("verifies 100,000 nested parentheses in body and ensures without recursion (both true and false)")
    func hundredThousandParens() {
        let depth = 100_000
        let open = String(repeating: "(", count: depth)
        let close = String(repeating: ")", count: depth)

        let trueSrc = """
            @Spec(requires: "a >= 0 && a <= 1000", ensures: "result == \(open)a + 1\(close)")
            func deepTrue(_ a: Int64) -> Int64 {
                return \(open)a + 1\(close)
            }
            """
        let ok = Self.verifyDeep(trueSrc)
        #expect(ok.proved == 1)
        #expect(ok.failed == 0)
        #expect(ok.errors.isEmpty)

        let falseSrc = """
            @Spec(requires: "a >= 0 && a <= 1000", ensures: "result == \(open)a + 2\(close)")
            func deepFalse(_ a: Int64) -> Int64 {
                return \(open)a + 1\(close)
            }
            """
        let bad = Self.verifyDeep(falseSrc)
        #expect(bad.proved == 0)
        #expect(bad.failed == 1)
        #expect(bad.errors.contains { $0.contains("[postcondition]") })
    }

    @Test("verifies long wrapping and checked operator chains via flat binary-chained SMT definitions")
    func longOperatorChains() {
        let wrapChain = "a" + String(repeating: " &+ 0", count: 5_000)
        let wrapSrc = """
            @Spec(ensures: "result == a")
            func wrapChain(_ a: Int32) -> Int32 {
                return \(wrapChain)
            }
            """
        let wrapRes = Self.verifyDeep(wrapSrc)
        #expect(wrapRes.proved == 1)
        #expect(wrapRes.failed == 0)

        let checkedChain = "a" + String(repeating: " + 0", count: 500)
        let checkedSrc = """
            @Spec(ensures: "result == a")
            func checkedChain(_ a: Int32) -> Int32 {
                return \(checkedChain)
            }
            """
        let checkedRes = Self.verifyDeep(checkedSrc)
        #expect(checkedRes.proved == 1)
        #expect(checkedRes.failed == 0)
    }

    @Test("raw string ending in backslash does not swallow following @Spec declaration or bypass SafeSwiftParser")
    func rawStringTrailingBackslash() {
        let src = #"""
            let s = #"\"#
            @Spec(ensures: "false")
            func evil() -> Int { 0 }
            let t = #"\"#
            """#
        let res = Self.verifyDeep(src)
        #expect(res.proved == 0)
        #expect(res.failed == 1)
        #expect(res.errors.contains { $0.contains("evil") })

        // Ensure SafeSwiftParser does not stay in `inString` past `#"\"#` and pass 100k parens to SwiftParser.
        let deepBypass =
            "let s = #\"\\\"#\n@Spec(ensures: \"false\")\nfunc evil() -> Int { "
            + String(repeating: "(", count: 100_000) + "0" + String(repeating: ")", count: 100_000)
            + " }\nlet t = #\"\\\"#\n"
        if case .parsed = SafeSwiftParser.parse(source: deepBypass, rejectSyntaxErrors: true) {
            Issue.record("SafeSwiftParser must reject 100k nested parens after raw string ending in backslash")
        }
        // Ensure SafeSwiftParser does not stay in `inString` past an unterminated single-line string.
        let untermBypass =
            "let s = \"unterminated\nlet x = "
            + String(repeating: "(", count: 100_000) + "0" + String(repeating: ")", count: 100_000) + "\n"
        if case .parsed = SafeSwiftParser.parse(source: untermBypass, rejectSyntaxErrors: true) {
            Issue.record("SafeSwiftParser must reject 100k nested parens after unterminated single-line string")
        }
        let deepRes = Self.verifyDeep(deepBypass)
        #expect(deepRes.proved == 0)
        #expect(deepRes.failed == 1)
        #expect(deepRes.errors.contains { $0.contains("evil") })
    }

    @Test("F20: refuses verification when corpus shadows primitive types, operators, or implies")
    func f20ShadowingRefused() {
        let aliasSrc = """
            typealias Int32 = Int8
            @Spec(requires: "x == 100", ensures: "result == 200")
            func shadow(_ x: Int32) -> Int32 {
                return x &+ 100
            }
            """
        let aliasRes = Self.verifyDeep(aliasSrc)
        #expect(aliasRes.proved == 0)
        #expect(aliasRes.failed == 1)
        #expect(aliasRes.errors.contains { $0.contains("Int32") })

        let opSrc = """
            func + (_ a: Int, _ b: Int) -> Int { a &- b }
            @Spec(requires: "a == 2 && b == 3", ensures: "result == 5")
            func plusShadow(_ a: Int, _ b: Int) -> Int {
                return a + b
            }
            """
        let opRes = Self.verifyDeep(opSrc)
        #expect(opRes.proved == 0)
        #expect(opRes.failed == 1)
        #expect(opRes.errors.contains { $0.contains("+") })

        let impSrc = """
            func implies(_ a: Bool, _ b: Bool) -> Bool { false }
            @Spec(ensures: "implies(false, false)")
            func impShadow() -> Int { 0 }
            """
        let impRes = Self.verifyDeep(impSrc)
        #expect(impRes.proved == 0)
        #expect(impRes.failed == 1)
        #expect(impRes.errors.contains { $0.contains("implies") })

        // Cross-file shadow passed via `extraShadows`
        let cleanSrc = """
            @Spec(requires: "x == 100", ensures: "result == 200")
            func clean(_ x: Int32) -> Int32 {
                return x &+ 100
            }
            """
        let crossRes = Self.verifyDeep(cleanSrc, extraShadows: ["Int32"])
        #expect(crossRes.proved == 0)
        #expect(crossRes.failed == 1)

        // Reverse direction: deep-file shadow propagates into SpecScan.catalog
        let shadows = DeepEngine.scanShadows(in: aliasSrc)
        #expect(shadows.contains("Int32"))
        let scan = SpecScan(path: "clean.swift", source: Parser.parse(source: cleanSrc))
        let catalog = SpecScan.catalog(from: [scan], extraShadowedBuiltins: shadows)
        #expect(catalog.shadowedBuiltins.contains("Int32"))
    }

    @Test("refuses duplicate @Spec attributes, @Invariant, @fc:spec comments, and malformed inputs")
    func failClosedConstructs() {
        let dupSpec = """
            @Spec(requires: "a > 0", ensures: "result > 0")
            @Spec(requires: "a < 0", ensures: "result > 0")
            func dup(_ a: Int32) -> Int32 { return a }
            """
        let dupRes = Self.verifyDeep(dupSpec)
        #expect(dupRes.proved == 0)
        #expect(dupRes.failed == 1)
        #expect(dupRes.errors.contains { $0.contains("multiple `@Spec`") })

        let invSrc = """
            @Invariant("x >= 0")
            struct S { var x: Int }
            """
        let invRes = Self.verifyDeep(invSrc)
        #expect(invRes.proved == 0)
        #expect(invRes.failed == 1)
        #expect(invRes.errors.contains { $0.contains("@Invariant") })

        let commentSpec = """
            // @fc:spec ensures: result == 0
            func f() -> Int { 1 }
            """
        let commentRes = Self.verifyDeep(commentSpec)
        #expect(commentRes.proved == 0)
        #expect(commentRes.failed == 1)

        let unbalanced = """
            @Spec(ensures: "result == 0")
            func f() -> Int { ((0) }
            """
        let unbalRes = Self.verifyDeep(unbalanced)
        #expect(unbalRes.proved == 0)
        #expect(unbalRes.failed == 1)

        let chainedCmp = """
            @Spec(ensures: "result == true")
            func f(_ a: Int, _ b: Int, _ c: Int) -> Bool { a < b < c }
            """
        let cmpRes = Self.verifyDeep(chainedCmp)
        #expect(cmpRes.proved == 0)
        #expect(cmpRes.failed == 1)
    }

    @Test("semantics match BitVecVCGen: implies guard, short-circuit, ternary, shifts, and MIN / -1")
    func semanticsAndEquivalence() throws {
        let src = """
            @Spec(ensures: "implies(b != 0 && !(a == Int32.min && b == -1), a / b == a / b)")
            func impliesGuard(_ a: Int32, _ b: Int32) -> Int32 {
                return 0
            }

            @Spec(ensures: "result == (b != 0 && !(a == Int32.min && b == -1) ? a / b : 0)")
            func safeDivTernary(_ a: Int32, _ b: Int32) -> Int32 {
                return b != 0 && !(a == Int32.min && b == -1) ? a / b : 0
            }

            @Spec(requires: "b != 0", ensures: "result == a / b")
            func unsafeDivMin(_ a: Int32, _ b: Int32) -> Int32 {
                return a / b
            }

            @Spec(requires: "s >= 0 && s < 8", ensures: "result == (a &<< s)")
            func smartEqualsMask(_ a: UInt8, _ s: UInt8) -> UInt8 {
                return a << s
            }
            """
        let deepRes = Self.verifyDeep(src)
        #expect(deepRes.proved == 3)
        #expect(deepRes.failed == 1)
        #expect(deepRes.errors.contains { $0.contains("unsafeDivMin") && $0.contains("[trap-freedom]") })

        // Confirm identical verdict counts against BitVecVCGen
        let scan = SpecScan(path: "equiv.swift", source: Parser.parse(source: src))
        let catalog = SpecScan.catalog(from: [scan])
        var bvProved = 0
        var bvFailed = 0
        for contract in catalog.contracts where contract.hasExplicitSpec {
            let unit = try BitVecVCGen.generate(for: contract, catalog: catalog)
            let ok = unit.obligations.allSatisfy { ob in
                AemiFormalEngine.checkSMT(source: ob.smt2).output
                    .trimmingCharacters(in: .whitespacesAndNewlines) == ob.expected
            }
            if ok { bvProved += 1 } else { bvFailed += 1 }
        }
        #expect(bvProved == deepRes.proved)
        #expect(bvFailed == deepRes.failed)
    }

    @Test("RT-17.1..17.5: associatedtype/generic shadowing, cross-file min shadow, backtick @Spec, interpolation stack")
    func round17Regressions() throws {
        // RT-17.1: associatedtype Int8 shadowing in both SpecScan and DeepEngine
        let assocSrc = """
            protocol P {
                associatedtype Int8: FixedWidthInteger
                static func witness() -> Int8
            }
            extension P {
                @Spec(requires: "x == 127", ensures: "result == -128")
                static func f(_ x: Int8) -> Int8 { x &+ 1 }
            }
            """
        let assocDeep = Self.verifyDeep(assocSrc)
        #expect(assocDeep.proved == 0)
        #expect(assocDeep.failed == 1)
        let assocScan = SpecScan(path: "assoc.swift", source: Parser.parse(source: assocSrc))
        let assocCatalog = SpecScan.catalog(from: [assocScan])
        #expect(assocCatalog.shadowedBuiltins.contains("Int8"))
        for c in assocCatalog.contracts where c.hasExplicitSpec {
            #expect(throws: VCGenError.self) {
                _ = try BitVecVCGen.generate(for: c, catalog: assocCatalog)
            }
        }

        // RT-17.2: generic type parameter shadowing in DeepEngine
        let genSrc = """
            struct Box<Int8: FixedWidthInteger> {
                @Spec(requires: "x == 127", ensures: "result == -128")
                static func f(_ x: Int8) -> Int8 { x &+ 1 }
            }
            """
        let genDeep = Self.verifyDeep(genSrc)
        #expect(genDeep.proved == 0)
        #expect(genDeep.failed == 1)

        // RT-17.3: deep-routed file shadowing `min` propagates into SpecScan.catalog
        let deepShadowFile =
            "func min(_ a: Int, _ b: Int) -> Int { a > b ? a : b }\nlet _pad = "
            + String(repeating: "(", count: 250) + "0" + String(repeating: ")", count: 250) + "\n"
        let corpusShadows = DeepEngine.scanCorpusShadows(in: deepShadowFile)
        #expect(corpusShadows.shadowedBuiltins.contains("min"))
        let mainSrc = """
            @Spec(ensures: "result <= a && result <= b")
            func c18(_ a: Int, _ b: Int) -> Int { return min(a, b) }
            """
        let mainScan = SpecScan(path: "main.swift", source: Parser.parse(source: mainSrc))
        let crossCatalog = SpecScan.catalog(
            from: [mainScan],
            extraShadowedBuiltins: corpusShadows.shadowedBuiltins,
            extraUnannotatedCallables: corpusShadows.unannotatedCallables
        )
        #expect(crossCatalog.shadowedBuiltins.contains("min"))
        for c in crossCatalog.contracts where c.hasExplicitSpec {
            #expect(throws: VCGenError.self) {
                _ = try BitVecVCGen.generate(for: c, catalog: crossCatalog)
            }
        }

        // RT-17.4: backticked @`Spec` is never silently skipped in either DeepEngine or SpecScan
        let backtickSrc = """
            @`Spec`(ensures: "result == 999")
            func bad(_ x: Int) -> Int { x }
            """
        let btDeep = Self.verifyDeep(backtickSrc)
        #expect(btDeep.proved == 0)
        #expect(btDeep.failed == 1)
        let btScan = SpecScan(path: "bt.swift", source: Parser.parse(source: backtickSrc))
        #expect(btScan.contracts.count == 1)
        #expect(btScan.contracts[0].hasExplicitSpec)

        // RT-17.5: interpolation inside raw or multiline string preserves outer stringHashes & isMultilineString
        let rawInterp =
            ##"let s = #"x \#("") ""# + "##
            + String(repeating: "[", count: 5_000) + String(repeating: "]", count: 5_000)
        if case .parsed = SafeSwiftParser.parse(source: rawInterp, rejectSyntaxErrors: true) {
            Issue.record("SafeSwiftParser must reject 5k brackets after raw string with empty interpolation")
        }
        let multiInterp =
            "let s = \"\"\"\n\\(\"\")\n\"\"\"\nlet x = "
            + String(repeating: "[", count: 5_000) + String(repeating: "]", count: 5_000) + "\n"
        if case .parsed = SafeSwiftParser.parse(source: multiInterp, rejectSyntaxErrors: true) {
            Issue.record("SafeSwiftParser must reject 5k brackets after multiline string with empty interpolation")
        }
    }

    @Test("RT-18.1 & RT-18.2: let/var closure shadowing and rejecting spec-only implies/old in function bodies")
    func round18Regressions() throws {
        // RT-18.1: let/var closure shadowing (single binding & tuple destructuring) in SpecScan & DeepEngine
        let letMinSrc = """
            let min: (Int, Int) -> Int = { a, b in a > b ? a : b }
            @Spec(ensures: "result <= a && result <= b")
            func c18(_ a: Int, _ b: Int) -> Int { return min(a, b) }
            """
        let letMinScan = SpecScan(path: "letmin.swift", source: Parser.parse(source: letMinSrc))
        let letMinCatalog = SpecScan.catalog(from: [letMinScan])
        #expect(letMinCatalog.shadowedBuiltins.contains("min"))
        for c in letMinCatalog.contracts where c.hasExplicitSpec {
            #expect(throws: VCGenError.self) {
                _ = try BitVecVCGen.generate(for: c, catalog: letMinCatalog)
            }
        }

        let tupleShadowDeep =
            "let (min, max): ((Int, Int) -> Int, (Int, Int) -> Int) = ({ $0 }, { $1 })\nlet _p = "
            + String(repeating: "(", count: 250) + "0" + String(repeating: ")", count: 250) + "\n"
        let tupleShadows = DeepEngine.scanCorpusShadows(in: tupleShadowDeep)
        #expect(tupleShadows.shadowedBuiltins.contains("min"))
        #expect(tupleShadows.shadowedBuiltins.contains("max"))

        // RT-18.2: implies(...) and old(...) are spec-clause-only, NEVER valid in Swift function bodies
        let bodyImpliesSrc = """
            @Spec(requires: "a == false", ensures: "result == true")
            func badImplies(_ a: Bool, _ b: Bool) -> Bool {
                return implies(a, b)
            }
            """
        let deepBodyImplies = Self.verifyDeep(bodyImpliesSrc)
        #expect(deepBodyImplies.proved == 0)
        #expect(deepBodyImplies.failed == 1)

        let bvScan = SpecScan(path: "imp.swift", source: Parser.parse(source: bodyImpliesSrc))
        let bvCatalog = SpecScan.catalog(from: [bvScan])
        for c in bvCatalog.contracts where c.hasExplicitSpec {
            #expect(throws: VCGenError.self) {
                _ = try BitVecVCGen.generate(for: c, catalog: bvCatalog)
            }
        }
    }
}
