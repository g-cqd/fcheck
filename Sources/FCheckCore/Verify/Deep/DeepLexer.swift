/// A token of the deep verification engine's lexer: a byte range of the source plus its line.
struct DeepToken: Sendable {
    enum Kind: UInt8, Sendable { case ident, int, float, string, op, punct }

    var kind: Kind
    var start: Int
    var end: Int
    var line: Int
    /// `true` for a string literal that contains an interpolation (`\(...)`): never a static clause.
    var interpolated = false
}

/// The tokens of one source text, plus what the engine must refuse to ignore.
struct DeepLexed: Sendable {
    var bytes: [UInt8]
    var tokens: [DeepToken] = []
    /// Lines of `@fc:spec` / `@fcheck:spec` comment directives (comment-form specs are not handled by the deep engine).
    var commentSpecLines: [Int] = []
    /// `true` when a string, comment or character sequence was left open at the end of the text.
    var malformed = false

    func text(_ index: Int) -> String {
        String(decoding: bytes[tokens[index].start..<tokens[index].end], as: UTF8.self)
    }

    func isPunct(_ index: Int, _ byte: UInt8) -> Bool {
        let t = tokens[index]
        return t.kind == .punct && t.end - t.start == 1 && bytes[t.start] == byte
    }

    func isIdent(_ index: Int, _ word: String) -> Bool {
        let t = tokens[index]
        return t.kind == .ident && t.end - t.start == word.utf8.count && text(index) == word
    }
}

/// Iterative, linear-time tokenizer for Swift source. It never recurses and never builds a syntax tree, so
/// nesting depth (parentheses, braces, comments, string interpolation) is bounded by memory only.
enum DeepLexer {
    private struct StringContext {
        var hashes: Int
        var multiline: Bool
        var start: Int
        var line: Int
        var emit: Bool
        var interpolated: Bool
    }

    private static func isOperatorByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x2F, 0x3D, 0x2D, 0x2B, 0x21, 0x2A, 0x25, 0x3C, 0x3E, 0x26, 0x7C, 0x5E, 0x7E: true
        default: false
        }
    }

    private static func isIdentStart(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b >= 0x80
    }

    private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    private static func isIdentByte(_ b: UInt8) -> Bool { isIdentStart(b) || isDigit(b) }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func lex(_ bytes: [UInt8]) -> DeepLexed {
        var out = DeepLexed(bytes: bytes)
        let n = bytes.count
        var i = 0
        var line = 1
        // Active string literal, and the suspended outer literals whose interpolation is being lexed.
        var current: StringContext?
        var suspended: [(context: StringContext, depth: Int)] = []

        func emit(_ kind: DeepToken.Kind, _ start: Int, _ end: Int, _ atLine: Int, interpolated: Bool = false) {
            guard suspended.isEmpty else { return }
            out.tokens.append(DeepToken(kind: kind, start: start, end: end, line: atLine, interpolated: interpolated))
        }

        while i < n {
            let b = bytes[i]
            if var ctx = current {
                // Inside a string literal.
                if b == 0x5C {  // backslash
                    var h = 0
                    while i + 1 + h < n && bytes[i + 1 + h] == 0x23 && h < ctx.hashes { h += 1 }
                    if h == ctx.hashes {
                        if i + 1 + h < n, bytes[i + 1 + h] == 0x28 {
                            ctx.interpolated = true
                            suspended.append((ctx, 1))
                            current = nil
                            i += 2 + h
                            continue
                        }
                        if i + 1 + h < n, bytes[i + 1 + h] == 0x0A { line += 1 }
                        i += min(2 + h, n - i)
                        continue
                    }
                    // In a raw string (`ctx.hashes > 0`), a `\` not followed by `ctx.hashes` `#` bytes
                    // is a plain literal character, never an escape (so `#"\"#` closes at `"#`).
                    i += 1
                    continue
                }
                if b == 0x0A {
                    line += 1
                    if !ctx.multiline { out.malformed = true; current = nil; i += 1; continue }
                    i += 1
                    continue
                }
                if b == 0x22 {
                    let need = ctx.multiline ? 3 : 1
                    var q = 0
                    while q < need && i + q < n && bytes[i + q] == 0x22 { q += 1 }
                    if q == need {
                        var h = 0
                        while h < ctx.hashes && i + q + h < n && bytes[i + q + h] == 0x23 { h += 1 }
                        if h == ctx.hashes {
                            let end = i + q + h
                            if ctx.emit {
                                out.tokens.append(
                                    DeepToken(
                                        kind: .string,
                                        start: ctx.start,
                                        end: end,
                                        line: ctx.line,
                                        interpolated: ctx.interpolated
                                    )
                                )
                            }
                            current = nil
                            i = end
                            continue
                        }
                    }
                }
                i += 1
                continue
            }

            // Normal mode.
            if b == 0x0A {
                line += 1
                i += 1
                continue
            }
            if b == 0x20 || b == 0x09 || b == 0x0D {
                i += 1
                continue
            }
            if b == 0x2F, i + 1 < n, bytes[i + 1] == 0x2F {  // line comment
                var j = i + 2
                while j < n && bytes[j] != 0x0A { j += 1 }
                if suspended.isEmpty, DeepLexer.containsSpecDirective(bytes, i, j) { out.commentSpecLines.append(line) }
                i = j
                continue
            }
            if b == 0x2F, i + 1 < n, bytes[i + 1] == 0x2A {  // block comment, nested
                var depth = 1
                var j = i + 2
                let commentLine = line
                while j < n && depth > 0 {
                    if bytes[j] == 0x2F, j + 1 < n, bytes[j + 1] == 0x2A {
                        depth += 1
                        j += 2
                    } else if bytes[j] == 0x2A, j + 1 < n, bytes[j + 1] == 0x2F {
                        depth -= 1
                        j += 2
                    } else {
                        if bytes[j] == 0x0A { line += 1 }
                        j += 1
                    }
                }
                if depth > 0 { out.malformed = true }
                if suspended.isEmpty, DeepLexer.containsSpecDirective(bytes, i, j) {
                    out.commentSpecLines.append(commentLine)
                }
                i = j
                continue
            }
            // String literal start: `"`, or `#`+ `"` (raw).
            if b == 0x22 || b == 0x23 {
                var h = 0
                while i + h < n && bytes[i + h] == 0x23 { h += 1 }
                if i + h < n, bytes[i + h] == 0x22 {
                    var q = 0
                    while q < 3 && i + h + q < n && bytes[i + h + q] == 0x22 { q += 1 }
                    let multiline = q == 3
                    let adv = multiline ? 3 : 1
                    current = StringContext(
                        hashes: h,
                        multiline: multiline,
                        start: i,
                        line: line,
                        emit: suspended.isEmpty,
                        interpolated: false
                    )
                    i += h + adv
                    continue
                }
            }
            if isDigit(b) {
                var j = i + 1
                var isFloat = false
                while j < n {
                    if isIdentByte(bytes[j]) { j += 1; continue }
                    if bytes[j] == 0x2E, j + 1 < n, isDigit(bytes[j + 1]) { isFloat = true; j += 1; continue }
                    break
                }
                emit(isFloat ? .float : .int, i, j, line)
                i = j
                continue
            }
            if isIdentStart(b) {
                var j = i + 1
                while j < n && isIdentByte(bytes[j]) { j += 1 }
                emit(.ident, i, j, line)
                i = j
                continue
            }
            if b == 0x60 {  // backtick identifier
                var j = i + 1
                while j < n && bytes[j] != 0x60 && bytes[j] != 0x0A { j += 1 }
                if j < n, bytes[j] == 0x60 { j += 1 } else { out.malformed = true }
                emit(.ident, i, j, line)
                i = j
                continue
            }
            if isOperatorByte(b) {
                var j = i + 1
                while j < n && isOperatorByte(bytes[j]) {
                    if bytes[j] == 0x2F, j + 1 < n, bytes[j + 1] == 0x2F || bytes[j + 1] == 0x2A { break }
                    j += 1
                }
                emit(.op, i, j, line)
                i = j
                continue
            }
            // Interpolation parenthesis tracking.
            if !suspended.isEmpty {
                if b == 0x28 { suspended[suspended.count - 1].depth += 1 }
                if b == 0x29 {
                    suspended[suspended.count - 1].depth -= 1
                    if suspended[suspended.count - 1].depth == 0 {
                        current = suspended.removeLast().context
                        i += 1
                        continue
                    }
                }
            }
            emit(.punct, i, i + 1, line)
            i += 1
        }
        if current != nil || !suspended.isEmpty { out.malformed = true }
        return out
    }

    private static func containsSpecDirective(_ bytes: [UInt8], _ from: Int, _ to: Int) -> Bool {
        let needles = [Array("@fc:spec".utf8), Array("@fcheck:spec".utf8)]
        for needle in needles where to - from >= needle.count {
            var k = from
            while k + needle.count <= to {
                if bytes[k] == needle[0], bytes[k..<k + needle.count].elementsEqual(needle) { return true }
                k += 1
            }
        }
        return false
    }
}
