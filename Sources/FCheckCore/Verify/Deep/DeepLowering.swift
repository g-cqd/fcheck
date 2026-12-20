/// Value type of a deep-engine expression.
enum DeepType: Equatable, Sendable {
    case bool
    case int(bits: Int, signed: Bool)

    var smtSort: String {
        switch self {
        case .bool: "Bool"
        case .int(let bits, _): "(_ BitVec \(bits))"
        }
    }

    static func parse(_ spelling: String) -> DeepType? {
        switch spelling {
        case "Bool": .bool
        case "Int", "Int64": .int(bits: 64, signed: true)
        case "Int32": .int(bits: 32, signed: true)
        case "Int16": .int(bits: 16, signed: true)
        case "Int8": .int(bits: 8, signed: true)
        case "UInt", "UInt64": .int(bits: 64, signed: false)
        case "UInt32": .int(bits: 32, signed: false)
        case "UInt16": .int(bits: 16, signed: false)
        case "UInt8": .int(bits: 8, signed: false)
        default: nil
        }
    }
}

/// A trap condition collected while lowering: `guardName ∧ ¬ok` must be unsatisfiable.
struct DeepCheck: Sendable {
    var guardTerm: String
    var ok: String
}

/// Lowers deep-engine arenas to SMT-LIB `define-fun` chains (one flat definition per operator node, depth 1), so
/// neither this pass nor the solver's parser ever sees a nested term deeper than a single application.
struct DeepLowering {
    private(set) var defs: [String] = []
    private var counter = 0

    mutating func fresh() -> String {
        counter += 1
        return "|$\(counter)|"
    }

    mutating func define(_ sort: String, _ body: String) -> String {
        let name = fresh()
        defs.append("(define-fun \(name) () \(sort) \(body))")
        return name
    }

    /// Resets the definition list (keeping the name counter so names stay unique across a function).
    mutating func takeDefs() -> [String] {
        let out = defs
        defs = []
        return out
    }

    struct Lowered: Sendable {
        var term: String
        var type: DeepType
        var checks: [DeepCheck]
        var checkNotes: [String]
    }

    private enum Flex: Equatable {
        case flex
        case typed(DeepType)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    mutating func lower(
        _ arena: DeepArena,
        expected rootExpected: DeepType,
        env: [String: (term: String, type: DeepType)],
        rootGuard: String,
        checkTraps: Bool
    ) throws(VCGenError) -> Lowered {
        let n = arena.count
        // Pass 1 (children before parents): the type of each node, `flex` for pure integer-literal subtrees.
        var shape = [Flex](repeating: .flex, count: n)
        for i in 0..<n {
            switch arena.kind[i] {
            case .intLit: shape[i] = .flex
            case .boolLit: shape[i] = .typed(.bool)
            case .name:
                guard let bound = env[arena.text[i]] else {
                    throw .unsupported("unknown identifier `\(arena.text[i])`")
                }
                shape[i] = .typed(bound.type)
            case .typeConst:
                guard let t = DeepType.parse(arena.text[i]) else { throw .unsupported("unknown type") }
                shape[i] = .typed(t)
            case .neg:
                switch shape[arena.a[i]] {
                case .flex: shape[i] = .flex
                case .typed(.int(_, true)): shape[i] = shape[arena.a[i]]
                default: throw .unsupported("unary `-` requires a signed integer operand")
                }
            case .bitNot:
                if case .typed(.bool) = shape[arena.a[i]] { throw .unsupported("`~` requires an integer operand") }
                shape[i] = shape[arena.a[i]]
            case .not:
                guard shape[arena.a[i]] == .typed(.bool) else { throw .unsupported("`!` requires a Bool operand") }
                shape[i] = .typed(.bool)
            case .implies:
                guard shape[arena.a[i]] == .typed(.bool), shape[arena.b[i]] == .typed(.bool) else {
                    throw .unsupported("`implies` requires Bool arguments")
                }
                shape[i] = .typed(.bool)
            case .ternary:
                guard shape[arena.a[i]] == .typed(.bool) else { throw .unsupported("ternary condition must be Bool") }
                shape[i] = try Self.unify(shape[arena.b[i]], shape[arena.c[i]], "ternary branch types disagree")
            case .binary:
                let op = arena.op[i]
                let l = shape[arena.a[i]]
                let r = shape[arena.b[i]]
                if op.isLogical {
                    guard l == .typed(.bool), r == .typed(.bool) else {
                        throw .unsupported("`\(op.spelling)` requires Bool operands")
                    }
                    shape[i] = .typed(.bool)
                } else if op.isComparison {
                    let u = try Self.unify(l, r, "`\(op.spelling)` operands have different types")
                    if u == .typed(.bool), op != .eq, op != .ne {
                        throw .unsupported("operator `\(op.spelling)` requires fixed-width integer operands")
                    }
                    shape[i] = .typed(.bool)
                } else if op.isShift {
                    switch (l, r) {
                    case (.flex, .flex): shape[i] = .flex
                    case (.typed(let lt), .flex): shape[i] = try Self.requireInt(lt, op)
                    case (.typed(let lt), .typed(let rt)) where lt == rt: shape[i] = try Self.requireInt(lt, op)
                    default: throw .unsupported("`\(op.spelling)` operands must have the same type")
                    }
                } else {
                    let u = try Self.unify(l, r, "operator `\(op.spelling)` requires matching integer operands")
                    if case .typed(.bool) = u {
                        throw .unsupported("operator `\(op.spelling)` requires integer operands")
                    }
                    shape[i] = u
                }
            }
        }

        // Pass 2 (parents before children): resolve literal types from the expected type of the parent.
        var resolved = [DeepType?](repeating: nil, count: n)
        var wanted = [DeepType?](repeating: nil, count: n)
        wanted[n - 1] = rootExpected
        for i in stride(from: n - 1, through: 0, by: -1) {
            let own: DeepType
            switch shape[i] {
            case .typed(let t): own = t
            case .flex:
                guard let w = wanted[i], case .int = w else {
                    throw .unsupported("integer literal where Bool is expected")
                }
                own = w
            }
            if case .typed(let t) = shape[i], let w = wanted[i], w != t {
                throw .unsupported("expression has type \(t) where \(w) is expected")
            }
            resolved[i] = own
            switch arena.kind[i] {
            case .neg, .bitNot: wanted[arena.a[i]] = own
            case .not: wanted[arena.a[i]] = .bool
            case .implies:
                wanted[arena.a[i]] = .bool
                wanted[arena.b[i]] = .bool
            case .ternary:
                wanted[arena.a[i]] = .bool
                wanted[arena.b[i]] = own
                wanted[arena.c[i]] = own
            case .binary:
                let op = arena.op[i]
                if op.isLogical {
                    wanted[arena.a[i]] = .bool
                    wanted[arena.b[i]] = .bool
                } else if op.isComparison {
                    var operand: DeepType = .int(bits: 64, signed: true)
                    if case .typed(let t) = shape[arena.a[i]] { operand = t }
                    if case .typed(let t) = shape[arena.b[i]] { operand = t }
                    wanted[arena.a[i]] = operand
                    wanted[arena.b[i]] = operand
                } else {
                    wanted[arena.a[i]] = own
                    wanted[arena.b[i]] = own
                }
            default: break
            }
        }

        // Pass 3 (children before parents): SMT terms and trap conditions.
        var term = [String](repeating: "", count: n)
        var okOf = [String?](repeating: nil, count: n)
        var skipLiteral = [Bool](repeating: false, count: n)
        for i in 0..<n where arena.kind[i] == .neg && arena.kind[arena.a[i]] == .intLit {
            skipLiteral[arena.a[i]] = true
        }
        for i in 0..<n {
            guard let ty = resolved[i] else { throw .unsupported("untyped node") }
            let sort = ty.smtSort
            switch arena.kind[i] {
            case .intLit:
                if skipLiteral[i] { continue }
                term[i] = try Self.literal(arena.text[i], negative: false, type: ty)
            case .boolLit: term[i] = arena.text[i]
            case .name: term[i] = env[arena.text[i]]?.term ?? ""
            case .typeConst:
                guard case .int(let bits, let signed) = ty else { throw .unsupported("bad constant") }
                let isMax = arena.member[i] == "max"
                if isMax {
                    term[i] =
                        signed
                        ? "#x7" + String(repeating: "f", count: bits / 4 - 1)
                        : "#x" + String(repeating: "f", count: bits / 4)
                } else {
                    term[i] = signed ? Self.signedMin(bits) : "(_ bv0 \(bits))"
                }
            case .neg:
                guard case .int(let bits, true) = ty else { throw .unsupported("unary `-` requires a signed integer") }
                if arena.kind[arena.a[i]] == .intLit {
                    term[i] = try Self.literal(arena.text[arena.a[i]], negative: true, type: ty)
                } else {
                    let x = term[arena.a[i]]
                    okOf[i] = "(not (= \(x) \(Self.signedMin(bits))))"
                    term[i] = define(sort, "(bvneg \(x))")
                }
            case .bitNot: term[i] = define(sort, "(bvnot \(term[arena.a[i]]))")
            case .not: term[i] = define(sort, "(not \(term[arena.a[i]]))")
            case .implies: term[i] = define(sort, "(=> \(term[arena.a[i]]) \(term[arena.b[i]]))")
            case .ternary:
                term[i] = define(sort, "(ite \(term[arena.a[i]]) \(term[arena.b[i]]) \(term[arena.c[i]]))")
            case .binary:
                let op = arena.op[i]
                let l = term[arena.a[i]]
                let r = term[arena.b[i]]
                if op.isLogical {
                    term[i] = define(sort, "(\(op == .and ? "and" : "or") \(l) \(r))")
                } else if op.isComparison {
                    var operand: DeepType = .int(bits: 64, signed: true)
                    if let t = resolved[arena.a[i]] { operand = t }
                    term[i] = define(sort, Self.comparison(op, l, r, operand))
                } else {
                    guard case .int(let bits, let signed) = ty else { throw .unsupported("integer operator on Bool") }
                    let (body, ok) = Self.arith(op, l, r, bits: bits, signed: signed)
                    if checkTraps, let ok { okOf[i] = ok }
                    term[i] = define(sort, body)
                }
            }
        }

        // Pass 4 (parents before children): path guards, so a trap in a branch not taken is not a violation.
        var guards = [String](repeating: rootGuard, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            let g = guards[i]
            switch arena.kind[i] {
            case .ternary:
                let c = term[arena.a[i]]
                guards[arena.a[i]] = g
                guards[arena.b[i]] = define("Bool", "(and \(g) \(c))")
                guards[arena.c[i]] = define("Bool", "(and \(g) (not \(c)))")
            case .binary where arena.op[i].isLogical, .implies:
                let l = term[arena.a[i]]
                let rhsCond = arena.kind[i] == .binary && arena.op[i] == .or ? "(not \(l))" : l
                guards[arena.a[i]] = g
                guards[arena.b[i]] = define("Bool", "(and \(g) \(rhsCond))")
            case .neg, .bitNot, .not, .binary:
                guards[arena.a[i]] = g
                if arena.b[i] >= 0 { guards[arena.b[i]] = g }
            default: break
            }
        }
        var checks: [DeepCheck] = []
        var notes: [String] = []
        if checkTraps {
            for i in 0..<n {
                if let ok = okOf[i] {
                    checks.append(DeepCheck(guardTerm: guards[i], ok: ok))
                    notes.append(arena.kind[i] == .binary ? "`\(arena.op[i].spelling)`" : "unary `-`")
                }
            }
        }
        return Lowered(term: term[n - 1], type: resolved[n - 1] ?? rootExpected, checks: checks, checkNotes: notes)
    }

    // MARK: - Helpers

    private static func unify(_ l: Flex, _ r: Flex, _ message: String) throws(VCGenError) -> Flex {
        switch (l, r) {
        case (.flex, .flex): .flex
        case (.flex, .typed): r
        case (.typed, .flex): l
        case (.typed(let a), .typed(let b)):
            if a == b { l } else { throw .unsupported(message) }
        }
    }

    private static func requireInt(_ t: DeepType, _ op: DeepOp) throws(VCGenError) -> Flex {
        if case .bool = t { throw .unsupported("`\(op.spelling)` requires integer operands") }
        return .typed(t)
    }

    static func signedMin(_ bits: Int) -> String { "#x8" + String(repeating: "0", count: bits / 4 - 1) }

    static func literal(_ raw: String, negative: Bool, type: DeepType) throws(VCGenError) -> String {
        guard case .int(let bits, let signed) = type else {
            throw .unsupported("integer literal where Bool is expected")
        }
        let cleaned = raw.replacing("_", with: "")
        let prefixes: [(String, Int)] = [("0x", 16), ("0X", 16), ("0b", 2), ("0B", 2), ("0o", 8), ("0O", 8)]
        let parsed: UInt64? =
            prefixes.first(where: { cleaned.hasPrefix($0.0) }).map { UInt64(cleaned.dropFirst(2), radix: $0.1) }
            ?? UInt64(cleaned, radix: 10)
        guard let mag = parsed else { throw .unsupported("integer literal `\(raw)` out of 64-bit range") }
        if negative {
            guard signed else { throw .unsupported("negative literal `-\(raw)` cannot have an unsigned type") }
            let maxNeg: UInt64 = 1 << UInt64(bits - 1)
            guard mag <= maxNeg else { throw .unsupported("literal `-\(raw)` overflows Int\(bits)") }
            return mag == maxNeg ? signedMin(bits) : "(bvneg (_ bv\(mag) \(bits)))"
        }
        let maxPos: UInt64 =
            signed
            ? (bits == 64 ? UInt64(Int64.max) : (1 << UInt64(bits - 1)) - 1)
            : (bits == 64 ? UInt64.max : (1 << UInt64(bits)) - 1)
        guard mag <= maxPos else { throw .unsupported("literal `\(raw)` overflows \(signed ? "Int" : "UInt")\(bits)") }
        return "(_ bv\(mag) \(bits))"
    }

    private static func comparison(_ op: DeepOp, _ l: String, _ r: String, _ operand: DeepType) -> String {
        if op == .eq { return "(= \(l) \(r))" }
        if op == .ne { return "(not (= \(l) \(r)))" }
        var signed = true
        if case .int(_, let s) = operand { signed = s }
        let name: String
        switch op {
        case .lt: name = signed ? "bvslt" : "bvult"
        case .le: name = signed ? "bvsle" : "bvule"
        case .gt: name = signed ? "bvsgt" : "bvugt"
        default: name = signed ? "bvsge" : "bvuge"
        }
        return "(\(name) \(l) \(r))"
    }

    /// The term for an arithmetic/bitwise/shift operator plus, for checked operators, its trap-free condition.
    private static func arith(_ op: DeepOp, _ l: String, _ r: String, bits: Int, signed: Bool) -> (String, String?) {
        switch op {
        case .wrapAdd: return ("(bvadd \(l) \(r))", nil)
        case .wrapSub: return ("(bvsub \(l) \(r))", nil)
        case .wrapMul: return ("(bvmul \(l) \(r))", nil)
        case .bitAnd: return ("(bvand \(l) \(r))", nil)
        case .bitOr: return ("(bvor \(l) \(r))", nil)
        case .bitXor: return ("(bvxor \(l) \(r))", nil)
        case .add, .sub, .mul:
            let bvOp = op == .add ? "bvadd" : (op == .sub ? "bvsub" : "bvmul")
            let extra = op == .mul ? bits : 1
            let ext = signed ? "sign_extend" : "zero_extend"
            let wide = "(\(bvOp) ((_ \(ext) \(extra)) \(l)) ((_ \(ext) \(extra)) \(r)))"
            return ("(\(bvOp) \(l) \(r))", "(= \(wide) ((_ \(ext) \(extra)) ((_ extract \(bits - 1) 0) \(wide))))")
        case .div, .rem:
            var guardCond = "(not (= \(r) (_ bv0 \(bits))))"
            if signed {
                guardCond =
                    "(and \(guardCond) (not (and (= \(l) \(signedMin(bits))) (= \(r) (bvneg (_ bv1 \(bits)))))))"
            }
            let smt = op == .div ? (signed ? "bvsdiv" : "bvudiv") : (signed ? "bvsrem" : "bvurem")
            return ("(\(smt) \(l) \(r))", guardCond)
        case .shl, .shr:
            let inRange =
                signed
                ? "(and (bvsge \(r) (_ bv0 \(bits))) (bvslt \(r) (_ bv\(bits) \(bits))))"
                : "(bvult \(r) (_ bv\(bits) \(bits)))"
            return (smartShift(l, r, bits: bits, signed: signed, isLeft: op == .shl), inRange)
        case .maskShl, .maskShr:
            let smt = op == .maskShl ? "bvshl" : (signed ? "bvashr" : "bvlshr")
            return ("(\(smt) \(l) (bvand \(r) (_ bv\(bits - 1) \(bits))))", nil)
        default:
            return ("(= \(l) \(r))", nil)
        }
    }

    private static func shiftOp(isLeft: Bool, signed: Bool) -> String {
        isLeft ? "bvshl" : (signed ? "bvashr" : "bvlshr")
    }

    private static func smartShift(_ lhs: String, _ rhs: String, bits: Int, signed: Bool, isLeft: Bool) -> String {
        let zero = "(_ bv0 \(bits))"
        let widthBV = "(_ bv\(bits) \(bits))"
        let signFill = signed ? "(ite (bvslt \(lhs) \(zero)) (bvnot \(zero)) \(zero))" : zero
        let fwdOp = shiftOp(isLeft: isLeft, signed: signed)
        let fwdOvershift = isLeft ? zero : signFill
        if !signed { return "(ite (bvult \(rhs) \(widthBV)) (\(fwdOp) \(lhs) \(rhs)) \(fwdOvershift))" }
        let revOp = shiftOp(isLeft: !isLeft, signed: true)
        let revOvershift = isLeft ? signFill : zero
        let negRhs = "(bvneg \(rhs))"
        let pos = "(ite (bvslt \(rhs) \(widthBV)) (\(fwdOp) \(lhs) \(rhs)) \(fwdOvershift))"
        let neg = "(ite (bvult \(negRhs) \(widthBV)) (\(revOp) \(lhs) \(negRhs)) \(revOvershift))"
        return "(ite (bvsge \(rhs) \(zero)) \(pos) \(neg))"
    }
}
