internal import SwiftSyntax

extension BitVecVCGen.Builder {
    mutating func lowerBinaryExpr(
        op: String,
        lhsExpr: ExprSyntax,
        rhsExpr: ExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        expectedType: SpecType?
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        if catalog.isBuiltinShadowed(op, in: ctx.enclosingType) {
            throw .unsupported("operator `\(op)` is shadowed by a user declaration in corpus")
        }
        if op == "&&" || op == "||" {
            let lhs = try lower(lhsExpr, in: ctx, expectedType: .bool)
            let rhsPath =
                op == "&&"
                ? BitVecVCGen.smtAnd([ctx.pathCond, lhs.smt]) : BitVecVCGen.smtAnd([ctx.pathCond, "(not \(lhs.smt))"])
            let rhs = try lower(rhsExpr, in: ctx.nested(pathCond: rhsPath), expectedType: .bool)
            guard lhs.type == .bool && rhs.type == .bool else { throw .unsupported("`\(op)` requires Bool operands") }
            return .init(smt: "(\(op == "&&" ? "and" : "or") \(lhs.smt) \(rhs.smt))", type: .bool)
        }
        let isComparison = ["==", "!=", "<", "<=", ">", ">="].contains(op)
        let lhsHint = isComparison ? inferType(rhsExpr, env: ctx.env) : expectedType
        let lhs = try lower(lhsExpr, in: ctx, expectedType: lhsHint)
        let rhs = try lower(rhsExpr, in: ctx, expectedType: lhs.type)
        return try applyBinary(op: op, lhs: lhs, rhs: rhs, pathCond: ctx.pathCond, checkTraps: ctx.checkTraps)
    }

    private func inferType(_ expr: ExprSyntax, env: [String: BitVecVCGen.TypedTerm]) -> SpecType? {
        if let ref = expr.as(DeclReferenceExprSyntax.self) { return env[ref.baseName.text]?.type }
        if let member = expr.as(MemberAccessExprSyntax.self) {
            if let constant = lowerTypeConstant(member)?.type { return constant }
            let base = member.base?.trimmedDescription ?? ""
            let prop = member.declName.baseName.text
            if let field = env["\(base).\(prop)"]?.type { return field }
            if let slice = env[base], case .slice = slice.type {
                if prop == "count" { return .int(bits: 64, signed: true) }
                if prop == "isEmpty" { return .bool }
            }
        }
        if expr.is(BooleanLiteralExprSyntax.self) { return .bool }
        return nil
    }

    mutating func applyBinary(
        op: String,
        lhs: BitVecVCGen.TypedTerm,
        rhs: BitVecVCGen.TypedTerm,
        pathCond: String,
        checkTraps: Bool
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        if op == "==" || op == "!=" {
            guard lhs.type == rhs.type else { throw .unsupported("`\(op)` operands have different types") }
            let eq = "(= \(lhs.smt) \(rhs.smt))"
            return .init(smt: op == "==" ? eq : "(not \(eq))", type: .bool)
        }
        guard case .int(let bits, let signed) = lhs.type, lhs.type == rhs.type else {
            throw .unsupported("operator `\(op)` requires matching fixed-width integer operands")
        }
        if let cmp = comparisonOp(op, signed: signed) {
            return .init(smt: "(\(cmp) \(lhs.smt) \(rhs.smt))", type: .bool)
        }
        return try applyIntOp(
            op,
            lhs: lhs.smt,
            rhs: rhs.smt,
            type: lhs.type,
            bits: bits,
            signed: signed,
            pathCond: pathCond,
            checkTraps: checkTraps
        )
    }

    private func comparisonOp(_ op: String, signed: Bool) -> String? {
        switch op {
        case "<": signed ? "bvslt" : "bvult"
        case "<=": signed ? "bvsle" : "bvule"
        case ">": signed ? "bvsgt" : "bvugt"
        case ">=": signed ? "bvsge" : "bvuge"
        default: nil
        }
    }

    private mutating func applyIntOp(
        _ op: String,
        lhs: String,
        rhs: String,
        type: SpecType,
        bits: Int,
        signed: Bool,
        pathCond: String,
        checkTraps: Bool
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        switch op {
        case "&+", "&-", "&*", "&", "|", "^":
            let map: [String: String] = [
                "&+": "bvadd", "&-": "bvsub", "&*": "bvmul", "&": "bvand", "|": "bvor", "^": "bvxor",
            ]
            return .init(smt: "(\(map[op]!) \(lhs) \(rhs))", type: type)
        case "+", "-", "*":
            let bvOp = op == "+" ? "bvadd" : (op == "-" ? "bvsub" : "bvmul")
            if checkTraps {
                let extraBits = op == "*" ? bits : 1
                let cond = Self.overflowCheck(
                    bvOp: bvOp,
                    lhs: lhs,
                    rhs: rhs,
                    bits: bits,
                    extraBits: extraBits,
                    signed: signed
                )
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "checked `\(op)` does not overflow",
                        pathCond: pathCond,
                        condition: cond
                    )
                )
            }
            return .init(smt: "(\(bvOp) \(lhs) \(rhs))", type: type)
        case "/", "%":
            if checkTraps {
                var guardCond = "(not (= \(rhs) (_ bv0 \(bits))))"
                if signed {
                    guardCond =
                        "(and \(guardCond) (not (and (= \(lhs) \(Self.signedMinBitVec(bits: bits))) (= \(rhs) (bvneg (_ bv1 \(bits)))))))"
                }
                addTrapCheck(
                    "checked `\(op)` has non-zero divisor and no MIN / -1 overflow",
                    pathCond: pathCond,
                    condition: guardCond
                )
            }
            let smtOp = Self.divRemSMTOp(isDiv: op == "/", signed: signed)
            return .init(smt: "(\(smtOp) \(lhs) \(rhs))", type: type)
        case "<<", ">>":
            if checkTraps {
                let inRange =
                    signed
                    ? "(and (bvsge \(rhs) (_ bv0 \(bits))) (bvslt \(rhs) (_ bv\(bits) \(bits))))"
                    : "(bvult \(rhs) (_ bv\(bits) \(bits)))"
                addTrapCheck("shift amount is within 0..<\(bits)", pathCond: pathCond, condition: inRange)
            }
            // G4 (`a9_neg_shift_maytrap`, `a10_requires_shift`): emit EXACT Swift smart-shift semantics
            // (handling negative shift amounts by reversing direction, and overshifts `|rhs| >= bits`
            // by zeroing / sign-filling), so `.mayTrap` and `requires` clauses are 100% bit-exact!
            let isLeft = op == "<<"
            return .init(
                smt: Self.swiftSmartShiftSMT(lhs: lhs, rhs: rhs, bits: bits, signed: signed, isLeft: isLeft),
                type: type
            )
        case "&<<", "&>>":
            let shiftOp = Self.shiftSMTOp(isLeft: op == "&<<", signed: signed)
            return .init(smt: "(\(shiftOp) \(lhs) (bvand \(rhs) (_ bv\(bits - 1) \(bits))))", type: type)
        default:
            throw .unsupported("unsupported binary operator `\(op)`")
        }
    }

    private mutating func addTrapCheck(_ description: String, pathCond: String, condition: String) {
        checks.append(.init(kind: .trapFreedom, description: description, pathCond: pathCond, condition: condition))
    }

    static func minMaxCompareOp(isMin: Bool, signed: Bool) -> String {
        switch (isMin, signed) {
        case (true, true): "bvslt"
        case (true, false): "bvult"
        case (false, true): "bvsgt"
        case (false, false): "bvugt"
        }
    }

    static func divRemSMTOp(isDiv: Bool, signed: Bool) -> String {
        switch (isDiv, signed) {
        case (true, true): "bvsdiv"
        case (true, false): "bvudiv"
        case (false, true): "bvsrem"
        case (false, false): "bvurem"
        }
    }

    static func shiftSMTOp(isLeft: Bool, signed: Bool) -> String {
        if isLeft { return "bvshl" }
        return signed ? "bvashr" : "bvlshr"
    }

    static func swiftSmartShiftSMT(lhs: String, rhs: String, bits: Int, signed: Bool, isLeft: Bool) -> String {
        let zero = "(_ bv0 \(bits))"
        let widthBV = "(_ bv\(bits) \(bits))"
        let signFill = signed ? "(ite (bvslt \(lhs) \(zero)) (bvnot \(zero)) \(zero))" : zero
        let fwdOp = shiftSMTOp(isLeft: isLeft, signed: signed)
        let fwdOvershift = isLeft ? zero : signFill
        if !signed {
            return "(ite (bvult \(rhs) \(widthBV)) (\(fwdOp) \(lhs) \(rhs)) \(fwdOvershift))"
        }
        let revOp = shiftSMTOp(isLeft: !isLeft, signed: true)
        let revOvershift = isLeft ? signFill : zero
        let negRhs = "(bvneg \(rhs))"
        let posBranch = "(ite (bvslt \(rhs) \(widthBV)) (\(fwdOp) \(lhs) \(rhs)) \(fwdOvershift))"
        let negBranch = "(ite (bvult \(negRhs) \(widthBV)) (\(revOp) \(lhs) \(negRhs)) \(revOvershift))"
        return "(ite (bvsge \(rhs) \(zero)) \(posBranch) \(negBranch))"
    }

    func lowerIntLiteral(_ raw: String, type: SpecType) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard case .int(let bits, let signed) = type else {
            throw .unsupported("integer literal `\(raw)` used where \(type) is expected")
        }
        let cleaned = raw.replacing("_", with: "")
        let isNeg = cleaned.hasPrefix("-")
        let magStr = isNeg ? String(cleaned.dropFirst()) : cleaned
        let prefixes: [(String, Int)] = [("0x", 16), ("0X", 16), ("0b", 2), ("0B", 2), ("0o", 8), ("0O", 8)]
        let parsed: UInt64? =
            prefixes.first(where: { magStr.hasPrefix($0.0) })
            .map { UInt64(magStr.dropFirst(2), radix: $0.1) } ?? UInt64(magStr, radix: 10)
        guard let mag = parsed else { throw .unsupported("integer literal `\(raw)` out of 64-bit range") }
        if isNeg {
            guard signed else { throw .unsupported("negative literal `\(raw)` cannot have unsigned type") }
            let maxNeg: UInt64 = bits == 64 ? (1 << 63) : (1 << (bits - 1))
            guard mag <= maxNeg else { throw .unsupported("literal `\(raw)` overflows \(type.swiftType)") }
            return .init(
                smt: mag == maxNeg ? Self.signedMinBitVec(bits: bits) : "(bvneg (_ bv\(mag) \(bits)))",
                type: type
            )
        }
        let maxPos: UInt64 =
            signed
            ? (bits == 64 ? UInt64(Int64.max) : ((1 << (bits - 1)) - 1)) : (bits == 64 ? UInt64.max : ((1 << bits) - 1))
        guard mag <= maxPos else { throw .unsupported("literal `\(raw)` overflows \(type.swiftType)") }
        return .init(smt: "(_ bv\(mag) \(bits))", type: type)
    }

    func lowerTypeConstant(_ member: MemberAccessExprSyntax) -> BitVecVCGen.TypedTerm? {
        guard let base = member.base?.trimmedDescription,
            let type = SpecType.parse(base),
            case .int(let bits, let signed) = type
        else { return nil }
        switch member.declName.baseName.text {
        case "min": return .init(smt: signed ? Self.signedMinBitVec(bits: bits) : "(_ bv0 \(bits))", type: type)
        case "max":
            return .init(
                smt: signed
                    ? "#x7" + String(repeating: "f", count: (bits / 4) - 1)
                    : "#x" + String(repeating: "f", count: bits / 4),
                type: type
            )
        default: return nil
        }
    }

    static func signedMinBitVec(bits: Int) -> String { "#x8" + String(repeating: "0", count: (bits / 4) - 1) }

    private static func overflowCheck(bvOp: String, lhs: String, rhs: String, bits: Int, extraBits: Int, signed: Bool)
        -> String
    {
        let ext = signed ? "sign_extend" : "zero_extend"
        let wide = "(\(bvOp) ((_ \(ext) \(extraBits)) \(lhs)) ((_ \(ext) \(extraBits)) \(rhs)))"
        return "(= \(wide) ((_ \(ext) \(extraBits)) ((_ extract \(bits - 1) 0) \(wide))))"
    }
}
