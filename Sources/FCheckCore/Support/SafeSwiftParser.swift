import Foundation
import SwiftParser
public import SwiftSyntax

/// O(N) strictly iterative, zero-recursion Swift source pre-scanner and stack-safe parser wrapper
/// (Report #13: eliminates `SIGBUS` cooperative-thread stack overflow AND exponential `[` lookahead
/// blowup in `SwiftParser.Parser.parse`, and detects parser nesting-limit truncation!).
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

    /// Maximum safe nesting depth before invoking `SwiftParser`.
    /// `SwiftParser` caps structure nesting at 256 (truncating the rest of the file into unexpected
    /// tokens), and nested `[` triggers O(2^d) lookahead past ~14 levels.
    public static let maxSafeStructureDepth = 200
    public static let maxSafeBracketDepth = 14
    /// Nesting threshold above which `SwiftParser` / `SyntaxVisitor` needs a dedicated 8 MB stack
    /// thread rather than running inline on a 512 KB cooperative-pool thread (avoids thread churn
    /// on ordinary shallow files while guaranteeing zero `SIGBUS` on deeply nested files!).
    public static let inlineStackSafeDepth = 40

    /// Strictly iterative, single-pass O(N) delimiter & nesting scanner (zero recursion, handles
    /// comments, strings, raw strings, and character literals cleanly).
    /// Returns `(maxDelimiterDepth, maxBracketDepth, maxParenDepth)`.
    public static func scanMaxDepths(utf8 bytes: [UInt8]) -> (total: Int, bracket: Int, paren: Int) {
        let n = bytes.count
        var i = 0
        var totalDepth = 0
        var maxTotal = 0
        var bracketDepth = 0
        var maxBracket = 0
        var parenDepth = 0
        var maxParen = 0

        // Explicit stack for nested block comments & string interpolation depth (zero recursion!)
        var blockCommentDepth = 0
        var interpBraceStack: [Int] = []
        var inLineComment = false
        var inString = false
        var stringHashes = 0
        var isMultilineString = false

        while i < n {
            let b = bytes[i]
            if inLineComment {
                if b == 0x0A { inLineComment = false }
                i += 1
                continue
            }
            if blockCommentDepth > 0 {
                if b == 0x2F, i + 1 < n, bytes[i + 1] == 0x2A {
                    blockCommentDepth += 1
                    i += 2
                } else if b == 0x2A, i + 1 < n, bytes[i + 1] == 0x2F {
                    blockCommentDepth -= 1
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if inString {
                if b == 0x5C {  // backslash
                    // Check `\#...(` interpolation
                    var h = 0
                    while i + 1 + h < n && bytes[i + 1 + h] == 0x23 { h += 1 }
                    if h == stringHashes, i + 1 + h < n, bytes[i + 1 + h] == 0x28 {
                        inString = false
                        interpBraceStack.append(parenDepth)
                        parenDepth += 1
                        totalDepth += 1
                        if parenDepth > maxParen { maxParen = parenDepth }
                        if totalDepth > maxTotal { maxTotal = totalDepth }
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
                            i += quoteLen + h
                            continue
                        }
                    }
                }
                i += 1
                continue
            }

            // Comments
            if b == 0x2F, i + 1 < n {
                if bytes[i + 1] == 0x2F {
                    inLineComment = true
                    i += 2
                    continue
                }
                if bytes[i + 1] == 0x2A {
                    blockCommentDepth = 1
                    i += 2
                    continue
                }
            }
            // Raw or regular string literals: `#"..."#` or `"""..."""`
            if b == 0x23 {
                var h = 0
                while i + h < n && bytes[i + h] == 0x23 { h += 1 }
                if i + h < n && bytes[i + h] == 0x22 {
                    stringHashes = h
                    if i + h + 2 < n && bytes[i + h + 1] == 0x22 && bytes[i + h + 2] == 0x22 {
                        isMultilineString = true
                        inString = true
                        i += h + 3
                        continue
                    } else {
                        isMultilineString = false
                        inString = true
                        i += h + 1
                        continue
                    }
                }
            } else if b == 0x22 {
                stringHashes = 0
                if i + 2 < n && bytes[i + 1] == 0x22 && bytes[i + 2] == 0x22 {
                    isMultilineString = true
                    inString = true
                    i += 3
                    continue
                } else {
                    isMultilineString = false
                    inString = true
                    i += 1
                    continue
                }
            }

            switch b {
            case 0x28:  // (
                parenDepth += 1
                totalDepth += 1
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
                bracketDepth += 1
                totalDepth += 1
                if bracketDepth > maxBracket { maxBracket = bracketDepth }
                if totalDepth > maxTotal { maxTotal = totalDepth }
            case 0x5D:  // ]
                if bracketDepth > 0 { bracketDepth -= 1 }
                if totalDepth > 0 { totalDepth -= 1 }
            case 0x7B:  // {
                totalDepth += 1
                if totalDepth > maxTotal { maxTotal = totalDepth }
            case 0x7D:  // }
                if totalDepth > 0 { totalDepth -= 1 }
            default:
                break
            }
            i += 1
        }
        return (maxTotal, maxBracket, maxParen)
    }

    /// Parses Swift source safely after O(N) iterative depth/bracket screening.
    /// Ordinary shallow files (`total <= 40`) parse inline with zero thread overhead; deeper files
    /// (`41...200`) run on a dedicated 8 MB stack thread so cooperative async threads (512 KB stack)
    /// can NEVER hit `SIGBUS`, and files past 200 (or bracket depth > 14) fail closed in O(N) time!
    public static func parse(source: String) -> ParseOutcome {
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
        let tree =
            depths.total > inlineStackSafeDepth ? parseOnLargeStack(source: source) : Parser.parse(source: source)
        // Report #13: reject parser truncation when swift-syntax hits its internal nesting cap
        // (25 in debug builds, 256 in release) so `@Spec` declarations after deep nests are never skipped!
        if depths.total > 20 && tree.hasError {
            return .nestingLimitExceeded(
                reason:
                    "parser truncated deeply nested syntax (depth \(depths.total)); split expression to keep verification sound"
            )
        }
        return .parsed(tree)
    }

    private final class StackResultBox<T: Sendable>: @unchecked Sendable {
        var value: T?
        var done = false
        let cond = NSCondition()
        init() {}
    }

    /// Runs a SwiftSyntax-walking closure on a dedicated 8 MB stack `Thread` when `depth > inlineStackSafeDepth`,
    /// or inline for shallow files (zero pthread explosion under parallel scans!).
    public static func runOnLargeStack<T: Sendable>(
        ifDepthExceedsInline needsLargeStack: Bool = true,
        _ body: @escaping @Sendable () -> T
    ) -> T {
        guard needsLargeStack else { return body() }
        let box = StackResultBox<T>()
        let thread = Thread {
            let result = body()
            box.cond.lock()
            box.value = result
            box.done = true
            box.cond.signal()
            box.cond.unlock()
        }
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
        box.cond.lock()
        while !box.done { box.cond.wait() }
        let out = box.value!
        box.cond.unlock()
        return out
    }

    private static func parseOnLargeStack(source: String) -> SourceFileSyntax {
        runOnLargeStack { Parser.parse(source: source) }
    }
}
