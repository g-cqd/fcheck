internal import SwiftSyntax

extension BitVecVCGen.Builder {
    mutating func lowerBinaryExpr(
        op: String,
        lhsExpr: ExprSyntax,
        rhsExpr: ExprSyntax,
        env: [String: BitVecVCGen.TypedTerm],
        pathCond: String,
        checkTraps: Bool,
        expectedType: SpecType?,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        if op == "&&" || op == "||" {
            let lhs = try lowerExpr(
                lhsExpr,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: .bool,
                depth: depth + 1
            )
            let rhsPath =
                op == "&&"
                ? BitVecVCGen.smtAnd([pathCond, lhs.smt]) : BitVecVCGen.smtAnd([pathCond, "(not \(lhs.smt))"])
            let rhs = try lowerExpr(
                rhsExpr,
                env: env,
                pathCond: rhsPath,
                checkTraps: checkTraps,
                expectedType: .bool,
                depth: depth + 1
            )
            guard lhs.type == .bool && rhs.type == .bool else { throw .unsupported("`\(op)` requires Bool operands") }
            return .init(smt: "(\(op == "&&" ? "and" : "or") \(lhs.smt) \(rhs.smt))", type: .bool)
        }
        let isComparison = ["==", "!=", "<", "<=", ">", ">="].contains(op)
        let lhsHint = isComparison ? inferType(rhsExpr, env: env) : expectedType
        let lhs = try lowerExpr(
            lhsExpr,
            env: env,
            pathCond: pathCond,
            checkTraps: checkTraps,
            expectedType: lhsHint,
            depth: depth + 1
        )
        let rhs = try lowerExpr(
            rhsExpr,
            env: env,
            pathCond: pathCond,
            checkTraps: checkTraps,
            expectedType: lhs.type,
            depth: depth + 1
        )
        return try applyBinary(op: op, lhs: lhs, rhs: rhs, pathCond: pathCond, checkTraps: checkTraps)
    }

    private func inferType(_ expr: ExprSyntax, env: [String: BitVecVCGen.TypedTerm]) -> SpecType? {
        if let ref = expr.as(DeclReferenceExprSyntax.self) { return env[ref.baseName.text]?.type }
        if let member = expr.as(MemberAccessExprSyntax.self) { return lowerTypeConstant(member)?.type }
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
        switch op {
        case "<": return .init(smt: "(\(signed ? "bvslt" : "bvult") \(lhs.smt) \(rhs.smt))", type: .bool)
        case "<=": return .init(smt: "(\(signed ? "bvsle" : "bvule") \(lhs.smt) \(rhs.smt))", type: .bool)
        case ">": return .init(smt: "(\(signed ? "bvsgt" : "bvugt") \(lhs.smt) \(rhs.smt))", type: .bool)
        case ">=": return .init(smt: "(\(signed ? "bvsge" : "bvuge") \(lhs.smt) \(rhs.smt))", type: .bool)
        case "&+": return .init(smt: "(bvadd \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "&-": return .init(smt: "(bvsub \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "&*": return .init(smt: "(bvmul \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "+", "-":
            let bvOp = op == "+" ? "bvadd" : "bvsub"
            if checkTraps {
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "checked `\(op)` does not overflow",
                        pathCond: pathCond,
                        condition: Self.exactRangeCheck(
                            op: bvOp,
                            lhs: lhs.smt,
                            rhs: rhs.smt,
                            bits: bits,
                            signed: signed
                        )
                    )
                )
            }
            return .init(smt: "(\(bvOp) \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "*":
            if checkTraps {
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "checked multiplication does not overflow",
                        pathCond: pathCond,
                        condition: Self.exactMulRangeCheck(lhs: lhs.smt, rhs: rhs.smt, bits: bits, signed: signed)
                    )
                )
            }
            return .init(smt: "(bvmul \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "/", "%":
            if checkTraps {
                var guardCond = "(not (= \(rhs.smt) (_ bv0 \(bits))))"
                if signed {
                    guardCond =
                        "(and \(guardCond) (not (and (= \(lhs.smt) \(Self.signedMinBitVec(bits: bits))) (= \(rhs.smt) (bvneg (_ bv1 \(bits)))))))"
                }
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "checked `\(op)` has non-zero divisor and no signed MIN / -1 overflow",
                        pathCond: pathCond,
                        condition: guardCond
                    )
                )
            }
            let smtOp = op == "/" ? (signed ? "bvsdiv" : "bvudiv") : (signed ? "bvsrem" : "bvurem")
            return .init(smt: "(\(smtOp) \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "&": return .init(smt: "(bvand \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "|": return .init(smt: "(bvor \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "^": return .init(smt: "(bvxor \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "<<", ">>":
            if checkTraps {
                let inRange =
                    signed
                    ? "(and (bvsge \(rhs.smt) (_ bv0 \(bits))) (bvslt \(rhs.smt) (_ bv\(bits) \(bits))))"
                    : "(bvult \(rhs.smt) (_ bv\(bits) \(bits)))"
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "shift amount is within 0..<\(bits)",
                        pathCond: pathCond,
                        condition: inRange
                    )
                )
            }
            let shiftOp = op == "<<" ? "bvshl" : (signed ? "bvashr" : "bvlshr")
            return .init(smt: "(\(shiftOp) \(lhs.smt) \(rhs.smt))", type: lhs.type)
        case "&<<", "&>>":
            let shiftOp = op == "&<<" ? "bvshl" : (signed ? "bvashr" : "bvlshr")
            return .init(smt: "(\(shiftOp) \(lhs.smt) (bvand \(rhs.smt) (_ bv\(bits - 1) \(bits))))", type: lhs.type)
        default:
            throw .unsupported("unsupported binary operator `\(op)`")
        }
    }

    func lowerIntLiteral(_ raw: String, type: SpecType) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard case .int(let bits, let signed) = type else {
            throw .unsupported("integer literal `\(raw)` used where \(type) is expected")
        }
        let cleaned = raw.replacing("_", with: "")
        let isNeg = cleaned.hasPrefix("-")
        let magStr = isNeg ? String(cleaned.dropFirst()) : cleaned
        let magnitude: UInt64? =
            if magStr.hasPrefix("0x") || magStr.hasPrefix("0X") {
                UInt64(magStr.dropFirst(2), radix: 16)
            } else if magStr.hasPrefix("0b") || magStr.hasPrefix("0B") {
                UInt64(magStr.dropFirst(2), radix: 2)
            } else if magStr.hasPrefix("0o") || magStr.hasPrefix("0O") { UInt64(magStr.dropFirst(2), radix: 8) } else {
                UInt64(magStr, radix: 10)
            }
        guard let mag = magnitude else { throw .unsupported("integer literal `\(raw)` out of 64-bit range") }
        if isNeg {
            guard signed else { throw .unsupported("negative literal `\(raw)` cannot have unsigned type") }
            let maxNeg: UInt64 = bits == 64 ? (1 << 63) : (1 << (bits - 1))
            guard mag <= maxNeg else { throw .unsupported("literal `\(raw)` overflows \(type.swiftType)") }
            if mag == maxNeg { return .init(smt: Self.signedMinBitVec(bits: bits), type: type) }
            return .init(smt: "(bvneg (_ bv\(mag) \(bits)))", type: type)
        }
        let maxPos: UInt64 =
            signed
            ? (bits == 64 ? UInt64(Int64.max) : ((1 << (bits - 1)) - 1))
            : (bits == 64 ? UInt64.max : ((1 << bits) - 1))
        guard mag <= maxPos else { throw .unsupported("literal `\(raw)` overflows \(type.swiftType)") }
        return .init(smt: "(_ bv\(mag) \(bits))", type: type)
    }

    func lowerTypeConstant(_ member: MemberAccessExprSyntax) -> BitVecVCGen.TypedTerm? {
        guard let base = member.base?.trimmedDescription,
            let type = SpecType.parse(base),
            case .int(let bits, let signed) = type
        else { return nil }
        switch member.declName.baseName.text {
        case "min":
            return .init(smt: signed ? Self.signedMinBitVec(bits: bits) : "(_ bv0 \(bits))", type: type)
        case "max":
            return .init(
                smt: signed ? Self.signedMaxBitVec(bits: bits) : Self.unsignedMaxBitVec(bits: bits),
                type: type
            )
        default:
            return nil
        }
    }

    static func signedMinBitVec(bits: Int) -> String { "#x8" + String(repeating: "0", count: (bits / 4) - 1) }
    private static func signedMaxBitVec(bits: Int) -> String { "#x7" + String(repeating: "f", count: (bits / 4) - 1) }
    private static func unsignedMaxBitVec(bits: Int) -> String { "#x" + String(repeating: "f", count: bits / 4) }

    private static func exactRangeCheck(op: String, lhs: String, rhs: String, bits: Int, signed: Bool) -> String {
        let ext = signed ? "sign_extend" : "zero_extend"
        let wide = "(\(op) ((_ \(ext) 1) \(lhs)) ((_ \(ext) 1) \(rhs)))"
        return "(= \(wide) ((_ \(ext) 1) ((_ extract \(bits - 1) 0) \(wide))))"
    }

    private static func exactMulRangeCheck(lhs: String, rhs: String, bits: Int, signed: Bool) -> String {
        let ext = signed ? "sign_extend" : "zero_extend"
        let wide = "(bvmul ((_ \(ext) \(bits)) \(lhs)) ((_ \(ext) \(bits)) \(rhs)))"
        return "(= \(wide) ((_ \(ext) \(bits)) ((_ extract \(bits - 1) 0) \(wide))))"
    }
}
