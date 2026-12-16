import Foundation
import SwiftParser
public import SwiftSyntax

/// O(N) strictly iterative, zero-recursion Swift source pre-scanner and stack-safe parser wrapper
/// (Reports #13–#19):
/// - Eliminates `SIGBUS` cooperative-thread (512 KB) stack overflow permanently by ALWAYS running
///   `SwiftParser.Parser.parse` and `SyntaxVisitor` walks on a dedicated 32 MB stack thread pool
///   (zero heuristic guesswork on whether an expression continues across comments/closures/`&`!).
/// - Rejects pathological exponential `[` lookahead and extreme nesting/chains in O(N) linear time
///   before invoking `SwiftParser`.
public enum SafeSwiftParser {
    /// Outcome of scanning & parsing a Swift source file.
    public enum ParseOutcome: Sendable {
        /// Parsed cleanly with no nesting-limit truncation.
        case parsed(SourceFileSyntax)
        /// Source exceeded safe bracket/paren/brace nesting limits for `SwiftParser` (exponential
        /// lookahead on nested `[` or stack-exhausting nesting depth), returned in O(N) linear time
        /// without invoking recursive `SwiftParser`.
        case nestingLimitExceeded(reason: String)
    }

    /// Maximum safe nesting/chain limits before invoking `SwiftParser`.
    public static let maxSafeStructureDepth = 200
    public static let maxSafeBracketDepth = 14
    public static let maxSafeAngleDepth = 150
    public static let maxSafePreprocessorDepth = 150
    public static let maxSafeChainRun = 4_000
    /// Threshold retained for API compatibility; `needsLargeStack` is unconditionally `true` so no
    /// 512 KB cooperative pool thread ever runs recursive `SwiftParser` or `SyntaxVisitor` (Report #19 §1).
    public static let inlineStackSafeDepth = 24

    public struct DepthMetrics: Sendable {
        public var total: Int
        public var bracket: Int
        public var paren: Int
        public var angle: Int
        public var preprocessor: Int
        public var maxChain: Int

        /// Always `true`: every SwiftSyntax parse & tree walk executes on the dedicated 32 MB
        /// large-stack worker thread so byte-level heuristics can NEVER misclassify a file onto a
        /// 512 KB cooperative thread (Report #19 §1).
        public var needsLargeStack: Bool { true }
    }

    /// Strictly iterative, single-pass O(N) lexical nesting & chain scanner (zero recursion).
    /// Measures `(`, `[`, `{`, `<` (generics), `#if` preprocessor depth, and long syntactic chains
    /// (`->`, `else if`, `try`, `await`, `.`, `?`, `][`, `)(`).
    public static func scanMaxDepths(utf8 bytes: [UInt8]) -> DepthMetrics {
        let n = bytes.count
        var i = 0
        var totalDepth = 0
        var maxTotal = 0
        var bracketDepth = 0
        var maxBracket = 0
        var parenDepth = 0
        var maxParen = 0
        var angleDepth = 0
        var maxAngle = 0
        var ppDepth = 0
        var maxPP = 0
        var curChain = 0
        var maxChain = 0

        var blockCommentDepth = 0
        var interpBraceStack: [Int] = []
        var inLineComment = false
        var inString = false
        var stringHashes = 0
        var isMultilineString = false
        var atLineStart = true
        var lastNonSpaceByte: UInt8 = 0

        while i < n {
            let b = bytes[i]
            if inLineComment {
                if b == 0x0A {
                    inLineComment = false; atLineStart = true; angleDepth = 0
                }
                i += 1
                continue
            }
            if blockCommentDepth > 0 {
                if b == 0x2F, i + 1 < n, bytes[i + 1] == 0x2A {
                    blockCommentDepth += 1; i += 2
                } else if b == 0x2A, i + 1 < n, bytes[i + 1] == 0x2F {
                    blockCommentDepth -= 1; i += 2
                } else {
                    if b == 0x0A { atLineStart = true; angleDepth = 0 }
                    i += 1
                }
                continue
            }
            if inString {
                if b == 0x5C {
                    var h = 0
                    while i + 1 + h < n && bytes[i + 1 + h] == 0x23 { h += 1 }
                    if h == stringHashes, i + 1 + h < n, bytes[i + 1 + h] == 0x28 {
                        inString = false
                        interpBraceStack.append(parenDepth)
                        parenDepth += 1; totalDepth += 1
                        if parenDepth > maxParen { maxParen = parenDepth }
                        if totalDepth > maxTotal { maxTotal = totalDepth }
                        lastNonSpaceByte = 0x28
                        i += 2 + h
                        continue
                    }
                    i += min(2, n - i)
                    continue
                }
                if b == 0x22 {
                    let quoteLen =
                        isMultilineString && i + 2 < n && bytes[i + 1] == 0x22 && bytes[i + 2] == 0x22
                        ? 3 : (isMultilineString ? 0 : 1)
                    if quoteLen > 0 {
                        var h = 0
                        while h < stringHashes, i + quoteLen + h < n, bytes[i + quoteLen + h] == 0x23 { h += 1 }
                        if h == stringHashes {
                            inString = false
                            lastNonSpaceByte = 0x22
                            i += quoteLen + h
                            continue
                        }
                    }
                }
                i += 1
                continue
            }

            if b == 0x0A {
                atLineStart = true
                angleDepth = 0
                i += 1
                continue
            }
            if b == 0x20 || b == 0x09 || b == 0x0D {
                i += 1
                continue
            }
            if b == 0x2F, i + 1 < n {
                if bytes[i + 1] == 0x2F { inLineComment = true; i += 2; continue }
                if bytes[i + 1] == 0x2A { blockCommentDepth = 1; i += 2; continue }
            }

            // `#if` / `#endif` preprocessor nesting (Report #15 §1)
            if atLineStart && b == 0x23 {
                if matchesASCII(bytes, at: i, "#if") {
                    ppDepth += 1
                    if ppDepth > maxPP { maxPP = ppDepth }
                } else if matchesASCII(bytes, at: i, "#endif") {
                    if ppDepth > 0 { ppDepth -= 1 }
                }
            }

            // Raw or regular string literals
            if b == 0x23 {
                var h = 0
                while i + h < n && bytes[i + h] == 0x23 { h += 1 }
                if i + h < n && bytes[i + h] == 0x22 {
                    atLineStart = false
                    stringHashes = h
                    if i + h + 2 < n && bytes[i + h + 1] == 0x22 && bytes[i + h + 2] == 0x22 {
                        isMultilineString = true; inString = true; i += h + 3; continue
                    }
                    isMultilineString = false; inString = true; i += h + 1; continue
                }
            } else if b == 0x22 {
                atLineStart = false
                stringHashes = 0
                if i + 2 < n && bytes[i + 1] == 0x22 && bytes[i + 2] == 0x22 {
                    isMultilineString = true; inString = true; i += 3; continue
                }
                isMultilineString = false; inString = true; i += 1; continue
            }

            // Report #19 §1: only reset `curChain` at top-level declaration keywords when at line
            // start (or after `;`/`}`), NEVER after `.` (so `a.func.func...` never resets `curChain`!).
            let wasAtStmtBoundary =
                atLineStart || lastNonSpaceByte == 0x3B || lastNonSpaceByte == 0x7D || lastNonSpaceByte == 0x7B
            if totalDepth == 0 && (atLineStart || lastNonSpaceByte == 0x3B || lastNonSpaceByte == 0x7D)
                && (matchesKeyword(bytes, at: i, "func") || matchesKeyword(bytes, at: i, "struct")
                    || matchesKeyword(bytes, at: i, "class") || matchesKeyword(bytes, at: i, "enum")
                    || matchesKeyword(bytes, at: i, "actor") || matchesKeyword(bytes, at: i, "protocol")
                    || matchesKeyword(bytes, at: i, "extension") || matchesKeyword(bytes, at: i, "import")
                    || matchesKeyword(bytes, at: i, "typealias"))
            {
                curChain = 0
                angleDepth = 0
            }
            atLineStart = false

            // Chain operators (`->`, `.`, `?`, `!`) and chained prefix/control keywords
            // (`else`, `try`, `await`, `repeat`, `consume`, `copy`, non-statement `let`) (Reports #15–#20)
            if b == 0x2D, i + 1 < n, bytes[i + 1] == 0x3E {  // ->
                curChain += 1
                if curChain > maxChain { maxChain = curChain }
                lastNonSpaceByte = 0x3E
                i += 2
                continue
            }
            if b == 0x2E || b == 0x3F {  // . or ?
                curChain += 1
                if curChain > maxChain { maxChain = curChain }
                lastNonSpaceByte = b
                i += 1
                continue
            }
            if b == 0x21 {  // ! (postfix force-unwrap / IUO / prefix !, unless !=)
                angleDepth = 0
                if i + 1 < n && bytes[i + 1] == 0x3D {
                    lastNonSpaceByte = 0x3D
                    i += 2
                    continue
                }
                curChain += 1
                if curChain > maxChain { maxChain = curChain }
                lastNonSpaceByte = 0x21
                i += 1
                continue
            }
            if matchesKeyword(bytes, at: i, "try") || matchesKeyword(bytes, at: i, "await")
                || matchesKeyword(bytes, at: i, "else")
                || matchesKeyword(bytes, at: i, "repeat")
                || matchesKeyword(bytes, at: i, "consume")
                || matchesKeyword(bytes, at: i, "copy")
                || (!wasAtStmtBoundary && matchesKeyword(bytes, at: i, "let"))
            {
                curChain += 1
                if curChain > maxChain { maxChain = curChain }
                lastNonSpaceByte = 0x65
                i += 3
                continue
            }
            if b == 0x3B {  // ; resets expression chain & angle depth
                curChain = 0
                angleDepth = 0
            }

            switch b {
            case 0x28:  // (
                if lastNonSpaceByte == 0x29 || lastNonSpaceByte == 0x5D {
                    curChain += 1
                    if curChain > maxChain { maxChain = curChain }
                }
                parenDepth += 1; totalDepth += 1
                if parenDepth > maxParen { maxParen = parenDepth }
                if totalDepth > maxTotal { maxTotal = totalDepth }
            case 0x29:  // )
                if parenDepth > 0 { parenDepth -= 1 }
                if totalDepth > 0 { totalDepth -= 1 }
                if let saved = interpBraceStack.last, parenDepth == saved {
                    interpBraceStack.removeLast()
                    inString = true
                }
            case 0x5B:  // [
                if lastNonSpaceByte == 0x5D || lastNonSpaceByte == 0x29 {
                    curChain += 1
                    if curChain > maxChain { maxChain = curChain }
                }
                bracketDepth += 1; totalDepth += 1
                if bracketDepth > maxBracket { maxBracket = bracketDepth }
                if totalDepth > maxTotal { maxTotal = totalDepth }
            case 0x5D:  // ]
                if bracketDepth > 0 { bracketDepth -= 1 }
                if totalDepth > 0 { totalDepth -= 1 }
            case 0x7B:  // {
                angleDepth = 0
                totalDepth += 1
                if totalDepth > maxTotal { maxTotal = totalDepth }
            case 0x7D:  // }
                angleDepth = 0
                if totalDepth > 0 { totalDepth -= 1 }
                // Report #19 §1: ONLY reset `curChain` when closing a top-level declaration
                // (`totalDepth == 0`) AND the next non-whitespace/non-comment token is NOT a
                // continuation (`.`, `?`, `(`, `[`, `)`, `]`, `,`, `->`, `else`).
                if totalDepth == 0 {
                    let k = skipWhitespaceAndComments(bytes, from: i + 1)
                    let continuesAfterBrace =
                        k < n
                        && (bytes[k] == 0x2E || bytes[k] == 0x3F || bytes[k] == 0x28 || bytes[k] == 0x5B
                            || bytes[k] == 0x29 || bytes[k] == 0x5D || bytes[k] == 0x2C
                            || (bytes[k] == 0x2D && k + 1 < n && bytes[k + 1] == 0x3E)
                            || matchesKeyword(bytes, at: k, "else"))
                    if !continuesAfterBrace {
                        curChain = 0
                    }
                }
            case 0x26:  // &
                // Report #19 §1: single `&` IS valid inside generic protocol compositions `A<P & Q>`!
                // Only `&&` is a boolean expression operator that resets generic `angleDepth`.
                if i + 1 < n && bytes[i + 1] == 0x26 {
                    angleDepth = 0
                    lastNonSpaceByte = 0x26
                    i += 2
                    continue
                }
            case 0x7C, 0x3D, 0x2B, 0x2D, 0x2A, 0x2F, 0x25, 0x21, 0x5E:  // | = + - * / % ! ^
                angleDepth = 0
            case 0x3C:  // <
                // Report #20 §2 (`min9-generic_spaced.swift`): count `<` immediately after a type
                // name/`]`/`)` even when followed by whitespace (`A< A< ... > >`), while still
                // ignoring spaced `a < b`, `a <= b`, `0..<n`, and `a << 1`!
                let prevIsTypeEnd = i > 0 && (isIdentByte(bytes[i - 1]) || bytes[i - 1] == 0x5D || bytes[i - 1] == 0x29)
                let nextByte = (i + 1 < n) ? bytes[i + 1] : 0
                let nextIsGenericStart = nextByte != 0 && nextByte != 0x3D && nextByte != 0x3C
                if prevIsTypeEnd && nextIsGenericStart {
                    angleDepth += 1
                    if angleDepth > maxAngle { maxAngle = angleDepth }
                }
            case 0x3E:  // >
                if angleDepth > 0 { angleDepth -= 1 }
            default:
                break
            }
            lastNonSpaceByte = b
            i += 1
        }

        return DepthMetrics(
            total: maxTotal,
            bracket: maxBracket,
            paren: maxParen,
            angle: maxAngle,
            preprocessor: maxPP,
            maxChain: maxChain
        )
    }

    private static func skipWhitespaceAndComments(_ bytes: [UInt8], from start: Int) -> Int {
        let n = bytes.count
        var k = start
        while k < n {
            let b = bytes[k]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                k += 1
            } else if b == 0x2F, k + 1 < n, bytes[k + 1] == 0x2F {
                k += 2
                while k < n && bytes[k] != 0x0A { k += 1 }
            } else if b == 0x2F, k + 1 < n, bytes[k + 1] == 0x2A {
                k += 2
                var depth = 1
                while k < n && depth > 0 {
                    if bytes[k] == 0x2F, k + 1 < n, bytes[k + 1] == 0x2A {
                        depth += 1; k += 2
                    } else if bytes[k] == 0x2A, k + 1 < n, bytes[k + 1] == 0x2F {
                        depth -= 1; k += 2
                    } else {
                        k += 1
                    }
                }
            } else {
                break
            }
        }
        return k
    }

    private static func matchesASCII(_ bytes: [UInt8], at idx: Int, _ prefix: StaticString) -> Bool {
        let pBytes = Array(prefix.description.utf8)
        guard idx + pBytes.count <= bytes.count else { return false }
        for j in 0..<pBytes.count where bytes[idx + j] != pBytes[j] { return false }
        if idx + pBytes.count < bytes.count, isIdentByte(bytes[idx + pBytes.count]) { return false }
        return true
    }

    private static func matchesKeyword(_ bytes: [UInt8], at idx: Int, _ kw: StaticString) -> Bool {
        if idx > 0, isIdentByte(bytes[idx - 1]) { return false }
        return matchesASCII(bytes, at: idx, kw)
    }

    private static func isIdentByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    /// Parses Swift source safely after O(N) iterative depth/bracket/chain screening.
    /// Always runs `SwiftParser.Parser.parse` on a dedicated 32 MB stack worker thread so
    /// cooperative async threads (512 KB stack) NEVER SIGBUS on any valid Swift file (Report #19 §1).
    public static func parse(source: String, rejectSyntaxErrors: Bool = false) -> ParseOutcome {
        let depths = scanMaxDepths(utf8: Array(source.utf8))
        if depths.bracket > maxSafeBracketDepth {
            return .nestingLimitExceeded(
                reason:
                    "bracket nesting depth \(depths.bracket) exceeds safe linear-time parse limit (\(maxSafeBracketDepth))"
            )
        }
        if depths.total > maxSafeStructureDepth {
            return .nestingLimitExceeded(
                reason:
                    "delimiter nesting depth \(depths.total) exceeds safe parser limit (\(maxSafeStructureDepth))"
            )
        }
        if depths.angle > maxSafeAngleDepth {
            return .nestingLimitExceeded(
                reason:
                    "generic angle-bracket depth \(depths.angle) exceeds safe parser limit (\(maxSafeAngleDepth))"
            )
        }
        if depths.preprocessor > maxSafePreprocessorDepth {
            return .nestingLimitExceeded(
                reason:
                    "`#if` nesting depth \(depths.preprocessor) exceeds safe parser limit (\(maxSafePreprocessorDepth))"
            )
        }
        if depths.maxChain > maxSafeChainRun {
            return .nestingLimitExceeded(
                reason:
                    "expression/statement chain length \(depths.maxChain) exceeds safe parser limit (\(maxSafeChainRun))"
            )
        }
        let tree = parseOnLargeStack(source: source)
        if depths.total > 20 && tree.hasError {
            return .nestingLimitExceeded(
                reason:
                    "parser truncated deeply nested syntax (depth \(depths.total)); split expression to keep verification sound"
            )
        }
        if rejectSyntaxErrors && tree.hasError {
            return .nestingLimitExceeded(reason: "source file contains Swift syntax errors")
        }
        return .parsed(tree)
    }

    /// Persistent pool of 32 MB stack worker threads so EVERY SwiftSyntax parse & AST walk runs
    /// safely off the 512 KB cooperative pool without per-file pthread spawn overhead (Report #19 §1).
    private final class LargeStackWorkerPool: @unchecked Sendable {
        static let shared = LargeStackWorkerPool(
            workerCount: max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        )

        private let cond = NSCondition()
        private var queue: [@Sendable () -> Void] = []

        init(workerCount: Int) {
            for idx in 0..<workerCount {
                let thread = Thread { [self] in self.workerLoop() }
                thread.name = "fcheck.large-stack-\(idx)"
                thread.stackSize = 32 * 1024 * 1024
                thread.start()
            }
        }

        private func workerLoop() {
            while true {
                cond.lock()
                while queue.isEmpty { cond.wait() }
                let task = queue.removeFirst()
                cond.unlock()
                task()
            }
        }

        func runSync<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
            // Re-entrancy guard: if we are ALREADY on one of our 32 MB worker threads, run inline
            // immediately (avoids thread-pool deadlock when a large-stack walk calls `parse`!).
            if Thread.current.name?.hasPrefix("fcheck.large-stack-") == true {
                return body()
            }
            let box = StackResultBox<T>()
            cond.lock()
            queue.append {
                let result = body()
                box.cond.lock()
                box.value = result
                box.done = true
                box.cond.signal()
                box.cond.unlock()
            }
            cond.signal()
            cond.unlock()
            box.cond.lock()
            while !box.done { box.cond.wait() }
            let out = box.value!
            box.cond.unlock()
            return out
        }
    }

    private final class StackResultBox<T: Sendable>: @unchecked Sendable {
        var value: T?
        var done = false
        let cond = NSCondition()
        init() {}
    }

    /// Runs a SwiftSyntax-walking closure on a dedicated 32 MB stack worker thread (re-entrant safe
    /// when already running on a worker thread).
    public static func runOnLargeStack<T: Sendable>(
        ifDepthExceedsInline _: Bool = true,
        _ body: @escaping @Sendable () -> T
    ) -> T {
        LargeStackWorkerPool.shared.runSync(body)
    }

    private static func parseOnLargeStack(source: String) -> SourceFileSyntax {
        runOnLargeStack { Parser.parse(source: source) }
    }
}
