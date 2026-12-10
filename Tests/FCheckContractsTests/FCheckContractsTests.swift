import FCheckContracts
import FCheckMacros
import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing

// MARK: - Live compiled Swift code exercising every contract, macro, witness, and refinement

private enum NonZeroInt: RefinementPredicate {
    static func holds(_ value: Int) -> Bool { value != 0 }
}

private enum HandshakeVerified {}

@Invariant("count >= 0")
private struct Counter {
    var count: Int

    @Pure
    @Spec(requires: "count >= 0 && delta >= 0 && count <= Int.max - delta", ensures: "result >= count")
    func added(_ delta: Int) -> Int {
        count + delta
    }

    @Spec(
        requires: "divisor != 0 && !(dividend == Int.min && divisor == -1)",
        ensures: "implies(dividend >= 0 && divisor > 0, result >= 0)"
    )
    @Proof(.realizes, .lean("Math.safeDiv"))
    @Proof(.relies, .rocq("Math.div_bounds"), note: "checked in Rocq")
    static func safeDivide(_ dividend: Int, by divisor: Int) -> Int {
        let initial = #snapshot(dividend)
        #proofAssert(divisor != 0 && initial == dividend)
        return dividend / divisor
    }

    @Spec(requires: "x < Int.max", ensures: "x == old(x) + 1")
    static func bump(_ x: inout Int) {
        x += 1
    }

    @Spec(requires: "limit >= 0", ensures: "result == limit")
    static func countUp(to limit: Int) -> Int {
        var i = 0
        while i < limit {
            #loopInvariant(i >= 0 && i <= limit, decreases: limit - i)
            i += 1
        }
        return i
    }
}

private struct DivisorHolder {
    @CheckedRefined<Int, NonZeroInt> var divisor: Int = 1
}

private func completeHandshake(consuming witness: consuming ProofWitness<HandshakeVerified>) -> Bool {
    witness.consume()
    return true
}

@Suite struct FCheckContractsTests {
    private static let macros: [String: any Macro.Type] = [
        "Proof": ProofMacro.self,
        "Spec": SpecMacro.self,
        "Invariant": InvariantMacro.self,
        "Pure": PureMacro.self,
        "loopInvariant": ProofHintMacro.self,
        "proofAssert": ProofHintMacro.self,
        "snapshot": SnapshotMacro.self,
    ]

    private static func expand(_ source: String) -> (output: String, diagnostics: [String]) {
        let parsed = Parser.parse(source: source)
        let context = BasicMacroExpansionContext(
            lexicalContext: [],
            expansionDiscriminator: "",
            sourceFiles: [parsed: .init(moduleName: "TestModule", fullFilePath: "Test.swift")]
        )
        let expanded = parsed.expand(macros: macros) { syntax in
            BasicMacroExpansionContext(sharingWith: context, lexicalContext: syntax.allMacroLexicalContexts())
        }
        let messages = context.diagnostics.map(\.message)
        return (expanded.description, messages)
    }

    @Test func `live compiled functions with @Spec, @Proof, @Invariant, @Pure, and in-body hints work at zero cost`() {
        let counter = Counter(count: 10)
        #expect(counter.added(5) == 15)
        #expect(Counter.safeDivide(20, by: 4) == 5)
        var value = 41
        Counter.bump(&value)
        #expect(value == 42)
        #expect(Counter.countUp(to: 7) == 7)
    }

    @Test func `Refined, CheckedRefined, and noncopyable ProofWitness enforce boundary and linear invariants`() throws {
        #expect(Refined<Int, NonZeroInt>(0) == nil)
        let five = try Refined<Int, NonZeroInt>(validating: 5)
        #expect(five.rawValue == 5)
        #expect(throws: RefinementError.self) {
            _ = try Refined<Int, NonZeroInt>(validating: 0)
        }

        var holder = DivisorHolder()
        holder.divisor = 3
        #expect(holder.divisor == 3)
        #expect(holder.$divisor.rawValue == 3)

        let witness = ProofWitness<HandshakeVerified>.assumeValid()
        let completed = completeHandshake(consuming: witness)
        #expect(completed)
    }

    @Test func `SpecMacro emits a private type-checking peer stub and rejects malformed or impure clauses`() {
        let valid = Self.expand(
            """
            @Spec(requires: "b != 0", ensures: "result <= a")
            func divide(_ a: Int, by b: Int) -> Int { a / b }
            """
        )
        #expect(valid.diagnostics.isEmpty)
        #expect(valid.output.contains("private func __fcheck_spec_divide("))
        #expect(valid.output.contains("__fcheck_result result: Int"))
        #expect(valid.output.contains("let _: Bool = (b != 0)"))
        #expect(valid.output.contains("let _: Bool = (result <= a)"))

        let impure = Self.expand(
            """
            @Spec(requires: "a = 1")
            func bad(_ a: Int) -> Int { a }
            """
        )
        #expect(impure.diagnostics.contains { $0.contains("pure expression") })

        let empty = Self.expand(
            """
            @Spec(ensures: "   ")
            func bad(_ a: Int) -> Int { a }
            """
        )
        #expect(empty.diagnostics.contains { $0.contains("must not be empty") })
    }

    @Test func `ProofMacro, InvariantMacro, PureMacro, and hint macros validate syntax and expand cleanly`() {
        let ok = Self.expand(
            """
            @Proof(.realizes, .lean("Litmus.Covering.close"))
            func close() {}
            """
        )
        #expect(ok.diagnostics.isEmpty)
        #expect(!ok.output.contains("__fcheck"))

        let badProof = Self.expand(
            """
            @Proof(.proves, .lean("bad name"))
            func close() {}
            """
        )
        #expect(badProof.diagnostics.contains { $0.contains("role must be one of") })

        let badPure = Self.expand(
            """
            @Pure
            func fetch() async {}
            """
        )
        #expect(badPure.diagnostics.contains { $0.contains("must be synchronous") })

        let badInvariant = Self.expand(
            """
            @Invariant("x > 0")
            func notAType() {}
            """
        )
        #expect(badInvariant.diagnostics.contains { $0.contains("struct, class, enum, or actor") })

        let hint = Self.expand(
            """
            func f(_ x: Int) -> Int {
                #proofAssert(x > 0)
                return #snapshot(x)
            }
            """
        )
        #expect(hint.diagnostics.isEmpty)
        #expect(hint.output.contains("()"))
        #expect(hint.output.contains("(x)"))
    }
}
