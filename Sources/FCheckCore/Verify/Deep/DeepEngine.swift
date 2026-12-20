/// A public projection of the deep engine's per-function results for the `fcheck verify` command.
public struct DeepContractReport: Sendable {
    public var name: String
    public var qualifiedName: String
    public var line: Int
    public var unit: BitVecVCGen.GeneratedUnit?
    public var error: String?
}

/// Corpus-wide shadows and callable declarations extracted iteratively from a file routed to ``DeepEngine``.
public struct DeepCorpusShadows: Sendable {
    public var shadowedBuiltins: Set<String>
    public var unannotatedCallables: [UnannotatedCallable]
}

extension DeepEngine {
    /// Returns whether `name` is a primitive type, operator, or `implies` built-in modeled by the deep engine.
    public static func isRelevantShadow(_ name: String) -> Bool {
        name == "implies" || name == "!" || name == "~" || DeepType.parse(name) != nil || DeepOp(spelling: name) != nil
    }

    private static let extraCorpusBuiltins: Set<String> = Set(
        "min max precondition assert old Void Array Span MutableSpan InlineArray".split(separator: " ").map(String.init)
    )

    private static let stmtBoundaryKeywords: Set<String> = Set(
        "let var func struct class enum actor protocol extension typealias associatedtype return if guard while for switch"
            .split(separator: " ").map(String.init)
    )

    private static func isCorpusBuiltin(_ name: String) -> Bool {
        isRelevantShadow(name) || extraCorpusBuiltins.contains(name)
    }

    /// Iteratively scans `source` for declarations shadowing primitive types, operators, or `implies` (F20).
    public static func scanShadows(in source: String) -> Set<String> {
        let lexed = DeepLexer.lex(Array(source.utf8))
        return scanShadows(in: lexed)
    }

    /// Iteratively scans `source` for ALL F20 corpus shadows (including `min`/`max`/`precondition`/`assert`,
    /// `associatedtype`, generic type parameters, and unannotated callables) so deep-routed files cannot hide
    /// shadows from `SwiftSyntax`-verified sibling files (RT-17.1–17.3).
    public static func scanCorpusShadows(in source: String) -> DeepCorpusShadows {
        let lexed = DeepLexer.lex(Array(source.utf8))
        return scanCorpusShadows(in: lexed)
    }

    public static func contractsForCLI(
        in source: String,
        extraShadows: Set<String> = []
    ) -> [DeepContractReport] {
        contracts(in: source, extraShadows: extraShadows).map {
            DeepContractReport(
                name: $0.name,
                qualifiedName: $0.qualifiedName,
                line: $0.line,
                unit: $0.unit,
                error: $0.error
            )
        }
    }
}

/// The result of verifying one `@Spec` function with the deep engine.
struct DeepContractResult: Sendable {
    var name: String
    var qualifiedName: String
    var line: Int
    var unit: BitVecVCGen.GeneratedUnit?
    var error: String?
}

/// A verification engine for the integer / Bool expression subset that never recurses and never builds a Swift
/// syntax tree: an iterative lexer, a shunting-yard parser over a flat arena, and a `define-fun` lowering. Its cost
/// is linear in the text and its nesting depth is bounded by memory only, so a file that `swift-syntax` cannot
/// safely parse is still verified exactly (or reported, per function, as outside the subset: it never skips a
/// `@Spec` silently).
public enum DeepEngine {
    private struct Signature {
        var name: String
        var labels: [String]
        var params: [(name: String, type: DeepType)]
        var returnType: DeepType
        var bodyLo: Int
        var bodyHi: Int
    }

    /// Verifies every `@Spec` function of `source`; an empty array means the text declares none.
    static func contracts(in source: String, extraShadows: Set<String> = []) -> [DeepContractResult] {
        let lexed = DeepLexer.lex(Array(source.utf8))
        var results: [DeepContractResult] = []
        if lexed.malformed {
            return [
                DeepContractResult(
                    name: "<file>",
                    qualifiedName: "<file>",
                    line: 1,
                    unit: nil,
                    error: "unterminated string, comment or backtick: the deep engine cannot read this file"
                )
            ]
        }
        for line in lexed.commentSpecLines {
            results.append(
                DeepContractResult(
                    name: "<comment-spec>",
                    qualifiedName: "<comment-spec>",
                    line: line,
                    unit: nil,
                    error: "comment-form `@fc:spec` is not supported by the deep engine; use `@Spec(...)`"
                )
            )
        }
        guard let partner = matchBrackets(lexed) else {
            results.append(
                DeepContractResult(
                    name: "<file>",
                    qualifiedName: "<file>",
                    line: 1,
                    unit: nil,
                    error: "unbalanced brackets: the deep engine cannot read this file"
                )
            )
            return results
        }
        let shadows = scanShadows(in: lexed).union(extraShadows.filter(Self.isRelevantShadow))
        let (scopes, genericScopes) = typeScopes(lexed, partner)
        var scopeStack: [(close: Int, name: String, isGeneric: Bool)] = []
        var k = 0
        let n = lexed.tokens.count
        while k < n {
            while let top = scopeStack.last, top.close < k { scopeStack.removeLast() }
            if let name = scopes[k] { scopeStack.append((partner[k], name, genericScopes.contains(k))) }
            if lexed.isPunct(k, 0x40), k + 1 < n, lexed.tokens[k + 1].kind == .ident {
                var last = k + 1
                while last + 2 < n, lexed.isPunct(last + 1, 0x2E), lexed.tokens[last + 2].kind == .ident { last += 2 }
                let attrName = stripBackticks(lexed.text(last))
                if attrName == "Spec" {
                    let (result, nextK) = handleSpec(
                        lexed,
                        partner,
                        at: k,
                        nameEnd: last,
                        scope: scopeStack.map(\.name),
                        inGenericScope: scopeStack.contains(where: \.isGeneric),
                        shadows: shadows
                    )
                    results.append(result)
                    if nextK > k {
                        k = nextK
                        continue
                    }
                } else if attrName == "Invariant" {
                    results.append(
                        DeepContractResult(
                            name: "<invariant>",
                            qualifiedName: "<invariant>",
                            line: lexed.tokens[k].line,
                            unit: nil,
                            error: "`@Invariant` is not supported by the deep engine"
                        )
                    )
                }
            }
            k += 1
        }
        return results
    }

    private static func stripBackticks(_ name: String) -> String {
        if name.count >= 2, name.first == "`", name.last == "`" {
            return String(name.dropFirst().dropLast())
        }
        return name
    }

    private static func scanShadows(in lexed: DeepLexed) -> Set<String> {
        scanCorpusShadows(in: lexed).shadowedBuiltins.filter(Self.isRelevantShadow)
    }

    // swiftlint:disable:next cyclomatic_complexity
    private static func scanCorpusShadows(in lexed: DeepLexed) -> DeepCorpusShadows {
        let typeDeclKeywords: Set<String> = [
            "typealias", "associatedtype", "struct", "class", "enum", "actor", "protocol",
        ]
        let operatorFixity: Set<String> = ["infix", "prefix", "postfix"]
        var shadows: Set<String> = []
        var unannotated: [UnannotatedCallable] = []
        let n = lexed.tokens.count

        func scanGenericClause(from start: Int) {
            guard start < n, lexed.tokens[start].kind == .op, lexed.text(start).hasPrefix("<") else { return }
            var depth = 0
            var j = start
            while j < n {
                if lexed.tokens[j].kind == .op {
                    let opText = lexed.text(j)
                    for ch in opText {
                        if ch == "<" { depth += 1 } else if ch == ">" { depth -= 1 }
                    }
                    if depth <= 0 { break }
                } else if lexed.tokens[j].kind == .ident {
                    let clean = stripBackticks(lexed.text(j))
                    if isCorpusBuiltin(clean) { shadows.insert(clean) }
                } else if lexed.isPunct(j, 0x7B) || lexed.isPunct(j, 0x3B) || lexed.isPunct(j, 0x28) {
                    break
                }
                j += 1
            }
        }

        var i = 0
        while i + 1 < n {
            let precededByDot = i > 0 && lexed.isPunct(i - 1, 0x2E)
            if !precededByDot, lexed.tokens[i].kind == .ident {
                let word = lexed.text(i)
                if typeDeclKeywords.contains(word), lexed.tokens[i + 1].kind == .ident {
                    let declared = stripBackticks(lexed.text(i + 1))
                    if isCorpusBuiltin(declared) { shadows.insert(declared) }
                    scanGenericClause(from: i + 2)
                } else if word == "func" {
                    if lexed.tokens[i + 1].kind == .op {
                        let op = lexed.text(i + 1)
                        if isRelevantShadow(op) { shadows.insert(op) }
                    } else if lexed.tokens[i + 1].kind == .ident {
                        let declared = stripBackticks(lexed.text(i + 1))
                        if isCorpusBuiltin(declared) { shadows.insert(declared) }
                        unannotated.append(
                            UnannotatedCallable(name: declared, labels: [], enclosingType: nil, hasDefaultArg: true)
                        )
                        scanGenericClause(from: i + 2)
                    }
                } else if word == "let" || word == "var" {
                    var j = i + 1
                    while j < n {
                        if lexed.tokens[j].kind == .ident {
                            let clean = stripBackticks(lexed.text(j))
                            if isCorpusBuiltin(clean) { shadows.insert(clean) }
                            j += 1
                        } else if lexed.isPunct(j, 0x28) {
                            var pdepth = 0
                            while j < n {
                                if lexed.isPunct(j, 0x28) {
                                    pdepth += 1
                                } else if lexed.isPunct(j, 0x29) {
                                    pdepth -= 1
                                    if pdepth <= 0 { j += 1; break }
                                } else if lexed.tokens[j].kind == .ident {
                                    let clean = stripBackticks(lexed.text(j))
                                    if isCorpusBuiltin(clean) { shadows.insert(clean) }
                                }
                                j += 1
                            }
                        } else {
                            break
                        }
                        // Skip optional `: Type` and `= initExpr` across balanced brackets to handle `, nextBinding`.
                        var bdepth = 0
                        var sawComma = false
                        while j < n {
                            let tok = lexed.tokens[j]
                            if tok.kind == .punct {
                                let ch = lexed.bytes[tok.start]
                                if ch == 0x28 || ch == 0x5B || ch == 0x7B {
                                    bdepth += 1
                                } else if ch == 0x29 || ch == 0x5D || ch == 0x7D {
                                    if bdepth == 0 { break }
                                    bdepth -= 1
                                } else if bdepth == 0, ch == 0x2C {
                                    sawComma = true
                                    j += 1
                                    break
                                } else if bdepth == 0, ch == 0x3B || ch == 0x40 {
                                    break
                                }
                            } else if bdepth == 0, tok.kind == .ident,
                                Self.stmtBoundaryKeywords.contains(lexed.text(j))
                            {
                                break
                            }
                            j += 1
                        }
                        if !sawComma { break }
                    }
                } else if word == "case", lexed.tokens[i + 1].kind == .ident {
                    let clean = stripBackticks(lexed.text(i + 1))
                    if isCorpusBuiltin(clean) { shadows.insert(clean) }
                } else if operatorFixity.contains(word), i + 2 < n, lexed.isIdent(i + 1, "operator"),
                    lexed.tokens[i + 2].kind == .op
                {
                    let op = lexed.text(i + 2)
                    if isRelevantShadow(op) { shadows.insert(op) }
                }
            }
            i += 1
        }
        return DeepCorpusShadows(shadowedBuiltins: shadows, unannotatedCallables: unannotated)
    }

    // MARK: - Token structure

    /// For each `(` `[` `{`, the index of its closing partner (and back); `nil` when the brackets do not balance.
    private static func matchBrackets(_ lexed: DeepLexed) -> [Int]? {
        var partner = [Int](repeating: -1, count: lexed.tokens.count)
        var stack: [(index: Int, byte: UInt8)] = []
        for i in lexed.tokens.indices where lexed.tokens[i].kind == .punct {
            let b = lexed.bytes[lexed.tokens[i].start]
            switch b {
            case 0x28, 0x5B, 0x7B: stack.append((i, b))
            case 0x29, 0x5D, 0x7D:
                guard let open = stack.popLast() else { return nil }
                let expected: UInt8 = b == 0x29 ? 0x28 : (b == 0x5D ? 0x5B : 0x7B)
                guard open.byte == expected else { return nil }
                partner[open.index] = i
                partner[i] = open.index
            default: break
            }
        }
        return stack.isEmpty ? partner : nil
    }

    /// Maps the index of each type-declaration `{` to the declared type's name and whether it is generic.
    private static func typeScopes(_ lexed: DeepLexed, _ partner: [Int]) -> ([Int: String], Set<Int>) {
        var out: [Int: String] = [:]
        var generic: Set<Int> = []
        let keywords: Set<String> = ["struct", "class", "enum", "actor", "extension", "protocol"]
        let n = lexed.tokens.count
        var i = 0
        while i + 1 < n {
            if lexed.tokens[i].kind == .ident, keywords.contains(lexed.text(i)),
                !(i > 0 && lexed.isPunct(i - 1, 0x2E)), lexed.tokens[i + 1].kind == .ident
            {
                var sawGeneric = false
                var j = i + 2
                while j < n {
                    if lexed.isPunct(j, 0x7B) {
                        out[j] = stripBackticks(lexed.text(i + 1))
                        if sawGeneric { generic.insert(j) }
                        break
                    }
                    if lexed.tokens[j].kind == .op, lexed.text(j).contains("<") { sawGeneric = true }
                    if lexed.isPunct(j, 0x28) || lexed.isPunct(j, 0x5B) { j = partner[j] }
                    if lexed.isPunct(j, 0x7D) || lexed.isPunct(j, 0x3B) { break }
                    j += 1
                }
            }
            i += 1
        }
        return (out, generic)
    }

    // MARK: - One @Spec function

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func handleSpec(
        _ lexed: DeepLexed,
        _ partner: [Int],
        at atIndex: Int,
        nameEnd: Int,
        scope: [String],
        inGenericScope: Bool,
        shadows: Set<String>
    ) -> (DeepContractResult, Int) {
        let line = lexed.tokens[atIndex].line
        func failure(_ message: String, name: String = "<spec>", next: Int = -1) -> (DeepContractResult, Int) {
            (DeepContractResult(name: name, qualifiedName: name, line: line, unit: nil, error: message), next)
        }
        let n = lexed.tokens.count
        var requires: [String] = []
        var ensures: [String] = []
        var cursor = nameEnd + 1
        if cursor < n, lexed.isPunct(cursor, 0x28) {
            let close = partner[cursor]
            var j = cursor + 1
            while j < close {
                guard lexed.tokens[j].kind == .ident, j + 1 < close, lexed.isPunct(j + 1, 0x3A) else {
                    return failure("unsupported `@Spec` argument list")
                }
                let label = stripBackticks(lexed.text(j))
                j += 2
                var values: [String] = []
                if j < close, lexed.tokens[j].kind == .string {
                    guard let s = stringValue(lexed, j) else {
                        return failure("`@Spec(\(label):)` needs a static string")
                    }
                    values = [s]
                    j += 1
                } else if j < close, lexed.isPunct(j, 0x5B) {
                    let end = partner[j]
                    var m = j + 1
                    while m < end {
                        guard lexed.tokens[m].kind == .string, let s = stringValue(lexed, m) else {
                            return failure("`@Spec(\(label):)` must use static string literals")
                        }
                        values.append(s)
                        m += 1
                        if m < end, lexed.isPunct(m, 0x2C) { m += 1 }
                    }
                    j = end + 1
                } else {
                    return failure("`@Spec(\(label):)` must use static string literal(s)")
                }
                switch label {
                case "requires": requires += values
                case "ensures": ensures += values
                default: return failure("`@Spec(\(label):)` is not supported by the deep engine")
                }
                if j < close, lexed.isPunct(j, 0x2C) { j += 1 }
            }
            cursor = close + 1
        }
        // Skip further attributes and modifiers up to `func`.
        var modifiers: [String] = []
        var duplicateSpec = false
        var guardCount = 0
        while cursor < n, !lexed.isIdent(cursor, "func") {
            guardCount += 1
            if guardCount > 64 { return failure("`@Spec` is not followed by a function declaration") }
            if lexed.isPunct(cursor, 0x40) {
                guard cursor + 1 < n, lexed.tokens[cursor + 1].kind == .ident else {
                    return failure("`@Spec` is not followed by a function declaration")
                }
                var attrLast = cursor + 1
                while attrLast + 2 < n, lexed.isPunct(attrLast + 1, 0x2E), lexed.tokens[attrLast + 2].kind == .ident {
                    attrLast += 2
                }
                if stripBackticks(lexed.text(attrLast)) == "Spec" { duplicateSpec = true }
                cursor = attrLast + 1
                if cursor < n, lexed.isPunct(cursor, 0x28) { cursor = partner[cursor] + 1 }
                continue
            }
            guard lexed.tokens[cursor].kind == .ident else {
                return failure("`@Spec` is not followed by a function declaration")
            }
            let word = lexed.text(cursor)
            if ["init", "var", "let", "struct", "class", "enum", "subscript", "extension", "protocol"].contains(word)
                && word != "class"
            {
                return failure("`@Spec` on `\(word)` is not supported by the deep engine")
            }
            if word == "mutating" { return failure("`mutating` functions are not supported by the deep engine") }
            modifiers.append(word)
            cursor += 1
        }
        guard cursor + 1 < n, lexed.tokens[cursor + 1].kind == .ident else {
            return failure("`@Spec` is not followed by a function declaration")
        }
        let name = stripBackticks(lexed.text(cursor + 1))
        if inGenericScope {
            return failure(
                "`@Spec` inside a generic type declaration is not supported by the deep engine",
                name: name,
                next: cursor + 1
            )
        }
        if duplicateSpec {
            return failure(
                "multiple `@Spec` attributes on `\(name)` are not supported by the deep engine",
                name: name,
                next: cursor + 1
            )
        }
        if !shadows.isEmpty {
            let list = shadows.sorted().joined(separator: ", ")
            return failure(
                "corpus shadows built-in type, operator, or `implies` (\(list)); deep engine refuses verification",
                name: name,
                next: cursor + 1
            )
        }
        guard let sig = signature(lexed, partner, funcIndex: cursor) else {
            return failure("function `\(name)` is outside the deep engine's subset", name: name, next: cursor + 1)
        }
        let labels = sig.labels.map { "\($0):" }.joined()
        let qualified = (scope + ["\(name)(\(labels))"]).joined(separator: ".")
        _ = modifiers
        do throws(VCGenError) {
            let body = try DeepExprParser.parse(lexed, from: sig.bodyLo, to: sig.bodyHi, allowSpecBuiltins: false)
            let unit = try makeUnit(
                name: name,
                qualified: qualified,
                params: sig.params,
                returnType: sig.returnType,
                requires: requires,
                ensures: ensures,
                body: body
            )
            return (
                DeepContractResult(name: name, qualifiedName: qualified, line: line, unit: unit, error: nil),
                cursor + 1
            )
        } catch {
            return (
                DeepContractResult(
                    name: name,
                    qualifiedName: qualified,
                    line: line,
                    unit: nil,
                    error: error.description
                ),
                cursor + 1
            )
        }
    }

    private static func stringValue(_ lexed: DeepLexed, _ index: Int) -> String? {
        let t = lexed.tokens[index]
        guard !t.interpolated else { return nil }
        var raw = Array(lexed.bytes[t.start..<t.end])
        // Only plain `"..."` literals with `\"` / `\\` escapes are static clauses here.
        guard raw.count >= 2, raw.first == 0x22, raw.last == 0x22, !(raw.count >= 6 && raw[1] == 0x22) else {
            return nil
        }
        raw.removeFirst()
        raw.removeLast()
        var out: [UInt8] = []
        var i = 0
        while i < raw.count {
            if raw[i] == 0x5C {
                guard i + 1 < raw.count, raw[i + 1] == 0x22 || raw[i + 1] == 0x5C else { return nil }
                out.append(raw[i + 1])
                i += 2
            } else {
                out.append(raw[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func signature(_ lexed: DeepLexed, _ partner: [Int], funcIndex f: Int) -> Signature? {
        let n = lexed.tokens.count
        guard f + 2 < n, lexed.isPunct(f + 2, 0x28) else { return nil }  // generics / operators are out of subset
        let open = f + 2
        let close = partner[open]
        var params: [(name: String, type: DeepType)] = []
        var labels: [String] = []
        var j = open + 1
        while j < close {
            guard lexed.tokens[j].kind == .ident else { return nil }
            var label = stripBackticks(lexed.text(j))
            var inner = label
            j += 1
            if j < close, lexed.tokens[j].kind == .ident {
                inner = stripBackticks(lexed.text(j))
                j += 1
            }
            guard j + 1 < close + 1, j < close, lexed.isPunct(j, 0x3A) else { return nil }
            j += 1
            guard j < close, lexed.tokens[j].kind == .ident, let type = DeepType.parse(stripBackticks(lexed.text(j)))
            else {
                return nil
            }
            j += 1
            if j < close {
                guard lexed.isPunct(j, 0x2C) else { return nil }
                j += 1
            }
            if label == "_" { label = "_" }
            labels.append(label)
            params.append((inner, type))
        }
        var after = close + 1
        guard after + 2 < n, lexed.tokens[after].kind == .op, lexed.text(after) == "->",
            lexed.tokens[after + 1].kind == .ident, let ret = DeepType.parse(stripBackticks(lexed.text(after + 1))),
            lexed.isPunct(after + 2, 0x7B)
        else { return nil }
        after += 2
        let bodyClose = partner[after]
        var lo = after + 1
        if lo < bodyClose, lexed.isIdent(lo, "return") { lo += 1 }
        guard lo < bodyClose else { return nil }
        return Signature(
            name: stripBackticks(lexed.text(f + 1)),
            labels: labels,
            params: params,
            returnType: ret,
            bodyLo: lo,
            bodyHi: bodyClose
        )
    }

    // MARK: - Obligations

    private static func clauseArena(_ clause: String) throws(VCGenError) -> DeepArena {
        let lexed = DeepLexer.lex(Array(clause.utf8))
        guard !lexed.malformed, !lexed.tokens.isEmpty else {
            throw .unsupported("malformed clause `\(clause.prefix(60))`")
        }
        return try DeepExprParser.parse(lexed, from: 0, to: lexed.tokens.count, allowSpecBuiltins: true)
    }

    private static func shorten(_ text: String) -> String {
        text.count <= 80 ? text : String(text.prefix(77)) + "..."
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func makeUnit(
        name: String,
        qualified: String,
        params: [(name: String, type: DeepType)],
        returnType: DeepType,
        requires: [String],
        ensures: [String],
        body: DeepArena
    ) throws(VCGenError) -> BitVecVCGen.GeneratedUnit {
        var seen = Set<String>()
        var decls: [String] = []
        var env: [String: (term: String, type: DeepType)] = [:]
        for p in params {
            guard seen.insert(p.name).inserted, p.name != "result" else {
                throw .unsupported("duplicate or reserved parameter name `\(p.name)`")
            }
            let ident = BitVecVCGen.smtIdent(p.name)
            decls.append("(declare-const \(ident) \(p.type.smtSort))")
            env[p.name] = (ident, p.type)
        }
        var lowering = DeepLowering()
        var reqTerms: [String] = []
        for clause in requires {
            let arena = try clauseArena(clause)
            let lowered = try lowering.lower(arena, expected: .bool, env: env, rootGuard: "true", checkTraps: false)
            reqTerms.append(lowered.term)
        }
        let preExpr: String
        if reqTerms.isEmpty {
            preExpr = "true"
        } else {
            var acc = reqTerms[0]
            for t in reqTerms.dropFirst() {
                acc = lowering.define("Bool", "(and \(acc) \(t))")
            }
            preExpr = acc
        }
        let pre = lowering.define("Bool", preExpr)
        let reqDefs = lowering.takeDefs()

        let lowBody = try lowering.lower(body, expected: returnType, env: env, rootGuard: pre, checkTraps: true)
        let resultName = "|$result|"
        var bodyDefs = lowering.takeDefs()
        bodyDefs.append("(define-fun \(resultName) () \(returnType.smtSort) \(lowBody.term))")

        var resultEnv = env
        resultEnv["result"] = (resultName, returnType)

        struct Plan {
            var id: String
            var kind: ProofObligation.Kind
            var description: String
            var defs: [String]
            var assertion: String
            var expected: String
        }
        var plans: [Plan] = [
            Plan(
                id: "\(name)_non_vacuity",
                kind: .nonVacuity,
                description: "preconditions of `\(qualified)` are satisfiable (non-vacuous)",
                defs: reqDefs,
                assertion: pre,
                expected: "sat"
            )
        ]
        func violation(_ checks: [DeepCheck]) -> (assertion: String, defs: [String]) {
            var acc = lowering.define("Bool", "(and \(checks[0].guardTerm) (not \(checks[0].ok)))")
            for c in checks.dropFirst() {
                let one = lowering.define("Bool", "(and \(c.guardTerm) (not \(c.ok)))")
                acc = lowering.define("Bool", "(or \(acc) \(one))")
            }
            return (acc, lowering.takeDefs())
        }
        if !lowBody.checks.isEmpty {
            let v = violation(lowBody.checks)
            plans.append(
                Plan(
                    id: "\(name)_trap-freedom_body",
                    kind: .trapFreedom,
                    description: "none of the \(lowBody.checks.count) checked operations in the body can trap",
                    defs: reqDefs + bodyDefs + v.defs,
                    assertion: v.assertion,
                    expected: "unsat"
                )
            )
        }
        for (index, clause) in ensures.enumerated() {
            let arena = try clauseArena(clause)
            let lowered = try lowering.lower(arena, expected: .bool, env: resultEnv, rootGuard: pre, checkTraps: true)
            let clauseDefs = lowering.takeDefs()
            plans.append(
                Plan(
                    id: "\(name)_ensures_\(index + 1)",
                    kind: .postcondition,
                    description: "postcondition `\(shorten(clause))` holds on all exit paths",
                    defs: reqDefs + bodyDefs + clauseDefs,
                    assertion: "(and \(pre) (not \(lowered.term)))",
                    expected: "unsat"
                )
            )
            if !lowered.checks.isEmpty {
                let v = violation(lowered.checks)
                plans.append(
                    Plan(
                        id: "\(name)_trap-freedom_ensures_\(index + 1)",
                        kind: .trapFreedom,
                        description:
                            "none of the \(lowered.checks.count) checked operations in postcondition \(index + 1) can trap",
                        defs: reqDefs + bodyDefs + clauseDefs + v.defs,
                        assertion: v.assertion,
                        expected: "unsat"
                    )
                )
            }
        }

        var obligations: [ProofObligation] = []
        var combined = [
            "; id: \(name)",
            "; claim: formal contract and trap-freedom proof for \(qualified) (deep engine)",
            "; expect: \(plans.map(\.expected).joined(separator: " "))",
            "(set-logic QF_BV)",
        ]
        combined += decls
        for plan in plans {
            var lines = ["; \(plan.kind.rawValue): \(plan.description)", "(set-logic QF_BV)"] + decls + plan.defs
            lines += ["(assert \(plan.assertion))", "(check-sat)"]
            if plan.expected == "unsat" { lines.append("(get-model)") }
            obligations.append(
                ProofObligation(
                    id: plan.id,
                    kind: plan.kind,
                    description: plan.description,
                    smt2: lines.joined(separator: "\n") + "\n",
                    expected: plan.expected
                )
            )
            combined += ["", "; obligation: \(plan.id) (\(plan.description))", "(push)"] + plan.defs
            combined += ["(assert \(plan.assertion))", "(check-sat)", "(pop)"]
        }
        return BitVecVCGen.GeneratedUnit(
            functionName: name,
            qualifiedName: qualified,
            obligations: obligations,
            combinedSMT2: combined.joined(separator: "\n") + "\n"
        )
    }
}
