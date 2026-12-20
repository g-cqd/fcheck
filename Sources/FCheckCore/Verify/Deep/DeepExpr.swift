/// Binary operators of the deep engine's expression subset (Swift spelling → semantics of `BitVecVCGen`).
enum DeepOp: UInt8, Sendable {
    case add, sub, mul, div, rem
    case wrapAdd, wrapSub, wrapMul
    case bitAnd, bitOr, bitXor
    case shl, shr, maskShl, maskShr
    case eq, ne, lt, le, gt, ge
    case and, or

    var spelling: String {
        switch self {
        case .add: "+"
        case .sub: "-"
        case .mul: "*"
        case .div: "/"
        case .rem: "%"
        case .wrapAdd: "&+"
        case .wrapSub: "&-"
        case .wrapMul: "&*"
        case .bitAnd: "&"
        case .bitOr: "|"
        case .bitXor: "^"
        case .shl: "<<"
        case .shr: ">>"
        case .maskShl: "&<<"
        case .maskShr: "&>>"
        case .eq: "=="
        case .ne: "!="
        case .lt: "<"
        case .le: "<="
        case .gt: ">"
        case .ge: ">="
        case .and: "&&"
        case .or: "||"
        }
    }

    var isComparison: Bool {
        switch self {
        case .eq, .ne, .lt, .le, .gt, .ge: true
        default: false
        }
    }

    var isShift: Bool {
        switch self {
        case .shl, .shr, .maskShl, .maskShr: true
        default: false
        }
    }

    var isLogical: Bool { self == .and || self == .or }

    /// Swift precedence group level (higher binds tighter) and whether chaining is allowed (left associative).
    var precedence: Int {
        switch self {
        case .shl, .shr, .maskShl, .maskShr: 8
        case .mul, .div, .rem, .wrapMul, .bitAnd: 7
        case .add, .sub, .wrapAdd, .wrapSub, .bitOr, .bitXor: 6
        case .eq, .ne, .lt, .le, .gt, .ge: 4
        case .and: 3
        case .or: 2
        }
    }

    var isLeftAssociative: Bool { !(isComparison || isShift) }

    init?(spelling: String) {
        let all: [DeepOp] = [
            .add, .sub, .mul, .div, .rem, .wrapAdd, .wrapSub, .wrapMul, .bitAnd, .bitOr, .bitXor, .shl, .shr,
            .maskShl, .maskShr, .eq, .ne, .lt, .le, .gt, .ge, .and, .or,
        ]
        guard let match = all.first(where: { $0.spelling == spelling }) else { return nil }
        self = match
    }
}

/// A flat, index-based expression tree: a node's children always have smaller indices, so a forward loop is a
/// post-order walk and a backward loop is a pre-order walk, with no recursion and no pointer chasing.
struct DeepArena: Sendable {
    enum Kind: UInt8, Sendable { case intLit, boolLit, name, typeConst, neg, not, bitNot, binary, ternary, implies }

    var kind: [Kind] = []
    var op: [DeepOp] = []
    var a: [Int] = []
    var b: [Int] = []
    var c: [Int] = []
    /// Leaf text: the literal spelling or the identifier; for `typeConst` the type name, and `min` / `max` in `member`.
    var text: [String] = []
    var member: [String] = []

    var count: Int { kind.count }

    @discardableResult
    mutating func add(
        _ k: Kind,
        op o: DeepOp = .add,
        a x: Int = -1,
        b y: Int = -1,
        c z: Int = -1,
        text t: String = "",
        member m: String = ""
    ) -> Int {
        kind.append(k)
        op.append(o)
        a.append(x)
        b.append(y)
        c.append(z)
        text.append(t)
        member.append(m)
        return kind.count - 1
    }
}

/// Parses the deep engine's expression subset with an explicit operator stack (shunting-yard): any depth of
/// parentheses, prefix operators or nested ternaries costs only heap memory, never call stack.
enum DeepExprParser {
    private enum Pending {
        case prefix(DeepArena.Kind)
        case binary(DeepOp)
        case paren
        case call(name: String, args: Int)
        case ternaryQuestion
        case ternaryColon
    }

    private static let typeNames: Set<String> = [
        "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64",
    ]

    /// Parses `tokens[lo..<hi]` of `lexed` into an arena; returns the arena (its last node is the root).
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func parse(
        _ lexed: DeepLexed,
        from lo: Int,
        to hi: Int,
        allowSpecBuiltins: Bool = false
    ) throws(VCGenError) -> DeepArena {
        var arena = DeepArena()
        var operands: [Int] = []
        var pending: [Pending] = []
        var expectOperand = true
        var i = lo

        func reduceTop() throws(VCGenError) {
            guard let top = pending.popLast() else { return }
            switch top {
            case .prefix(let kind):
                guard let x = operands.popLast() else { throw .unsupported("missing operand") }
                operands.append(arena.add(kind, a: x))
            case .binary(let op):
                guard let y = operands.popLast(), let x = operands.popLast() else {
                    throw .unsupported("missing operand for `\(op.spelling)`")
                }
                operands.append(arena.add(.binary, op: op, a: x, b: y))
            case .ternaryColon:
                guard let z = operands.popLast(), let y = operands.popLast(), let x = operands.popLast() else {
                    throw .unsupported("incomplete ternary expression")
                }
                operands.append(arena.add(.ternary, a: x, b: y, c: z))
            case .paren, .call, .ternaryQuestion:
                throw .unsupported("unbalanced expression")
            }
        }

        func precedence(of p: Pending) -> Int {
            switch p {
            case .prefix: 100
            case .binary(let op): op.precedence
            case .ternaryColon: 1
            case .paren, .call, .ternaryQuestion: -1
            }
        }

        while i < hi {
            let t = lexed.tokens[i]
            let text = lexed.text(i)
            if expectOperand {
                switch t.kind {
                case .int:
                    operands.append(arena.add(.intLit, text: text))
                    expectOperand = false
                case .ident:
                    let clean =
                        text.count >= 2 && text.first == "`" && text.last == "`"
                        ? String(text.dropFirst().dropLast()) : text
                    if text == "true" || text == "false" {
                        operands.append(arena.add(.boolLit, text: text))
                        expectOperand = false
                    } else if i + 1 < hi, lexed.isPunct(i + 1, 0x28) {
                        guard allowSpecBuiltins, clean == "implies" else {
                            throw .unsupported("call to `\(clean)` is unsupported")
                        }
                        pending.append(.call(name: clean, args: 0))
                        i += 1  // consume the `(`
                    } else if typeNames.contains(clean), i + 2 < hi, lexed.isPunct(i + 1, 0x2E) {
                        let rawMember = lexed.text(i + 2)
                        let member =
                            rawMember.count >= 2 && rawMember.first == "`" && rawMember.last == "`"
                            ? String(rawMember.dropFirst().dropLast()) : rawMember
                        guard member == "min" || member == "max" else {
                            throw .unsupported("`\(clean).\(member)` is unsupported")
                        }
                        operands.append(arena.add(.typeConst, text: clean, member: member))
                        i += 2
                        expectOperand = false
                    } else if i + 1 < hi, lexed.isPunct(i + 1, 0x2E) {
                        throw .unsupported("member access `\(clean).…` is unsupported")
                    } else {
                        operands.append(arena.add(.name, text: clean))
                        expectOperand = false
                    }
                case .op:
                    switch text {
                    case "-": pending.append(.prefix(.neg))
                    case "!": pending.append(.prefix(.not))
                    case "~": pending.append(.prefix(.bitNot))
                    default: throw .unsupported("unsupported prefix operator `\(text)`")
                    }
                case .punct:
                    guard lexed.isPunct(i, 0x28) else { throw .unsupported("unexpected `\(text)` in expression") }
                    pending.append(.paren)
                case .float, .string:
                    throw .unsupported("unsupported literal `\(text)`")
                }
            } else {
                switch t.kind {
                case .op:
                    guard let op = DeepOp(spelling: text) else {
                        throw .unsupported("unsupported binary operator `\(text)`")
                    }
                    while let top = pending.last {
                        let p = precedence(of: top)
                        if p > op.precedence || (p == op.precedence && op.isLeftAssociative) {
                            try reduceTop()
                        } else if p == op.precedence, case .binary = top {
                            throw .unsupported("non-associative operator `\(op.spelling)` cannot be chained")
                        } else {
                            break
                        }
                    }
                    pending.append(.binary(op))
                    expectOperand = true
                case .punct:
                    if lexed.isPunct(i, 0x3F) {  // ?
                        while let top = pending.last, precedence(of: top) >= 2 { try reduceTop() }
                        pending.append(.ternaryQuestion)
                        expectOperand = true
                    } else if lexed.isPunct(i, 0x3A) {  // :
                        while let top = pending.last {
                            if case .ternaryQuestion = top { break }
                            if case .paren = top { throw .unsupported("`:` without `?`") }
                            if case .call = top { throw .unsupported("`:` without `?`") }
                            try reduceTop()
                        }
                        guard case .ternaryQuestion? = pending.last else { throw .unsupported("`:` without `?`") }
                        pending.removeLast()
                        pending.append(.ternaryColon)
                        expectOperand = true
                    } else if lexed.isPunct(i, 0x29) {  // )
                        while let top = pending.last {
                            if case .paren = top { break }
                            if case .call = top { break }
                            try reduceTop()
                        }
                        guard let open = pending.popLast() else { throw .unsupported("unbalanced `)`") }
                        switch open {
                        case .paren:
                            break
                        case .call(let name, let args):
                            guard name == "implies", args == 1, let y = operands.popLast(),
                                let x = operands.popLast()
                            else { throw .unsupported("`implies` takes exactly two arguments") }
                            operands.append(arena.add(.implies, a: x, b: y))
                        default:
                            throw .unsupported("unbalanced `)`")
                        }
                    } else if lexed.isPunct(i, 0x2C) {  // ,
                        while let top = pending.last {
                            if case .call = top { break }
                            try reduceTop()
                        }
                        guard case .call(let name, let args)? = pending.last else { throw .unsupported("stray `,`") }
                        pending[pending.count - 1] = .call(name: name, args: args + 1)
                        expectOperand = true
                    } else {
                        throw .unsupported("unexpected `\(text)` in expression")
                    }
                default:
                    throw .unsupported("unexpected `\(text)` in expression")
                }
            }
            i += 1
        }
        guard !expectOperand, !operands.isEmpty else { throw .unsupported("incomplete expression") }
        while !pending.isEmpty {
            if case .paren = pending[pending.count - 1] { throw .unsupported("unbalanced `(`") }
            if case .call = pending[pending.count - 1] { throw .unsupported("unbalanced `(`") }
            if case .ternaryQuestion = pending[pending.count - 1] { throw .unsupported("`?` without `:`") }
            try reduceTop()
        }
        guard operands.count == 1, operands[0] == arena.count - 1 else { throw .unsupported("malformed expression") }
        return arena
    }
}
