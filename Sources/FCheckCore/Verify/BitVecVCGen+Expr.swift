internal import SwiftSyntax

extension BitVecVCGen.Builder {
    mutating func lower(
        _ rawExpr: ExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        expectedType: SpecType? = nil
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard ctx.depth <= Self.maxDepth else {
            throw .unsupported("expression depth exceeded \(Self.maxDepth) in `\(functionName)`")
        }
        let expr = rawExpr.is(SequenceExprSyntax.self) ? BitVecVCGen.foldOperators(rawExpr) : rawExpr

        if let tuple = expr.as(TupleExprSyntax.self), tuple.elements.count == 1,
            let inner = tuple.elements.first?.expression
        {
            return try lower(inner, in: ctx.nested(), expectedType: expectedType)
        }
        if let boolLit = expr.as(BooleanLiteralExprSyntax.self) {
            return .init(smt: boolLit.literal.text, type: .bool)
        }
        if let intLit = expr.as(IntegerLiteralExprSyntax.self) {
            return try lowerIntLiteral(intLit.literal.text, type: expectedType ?? .int(bits: 64, signed: true))
        }
        if let ref = expr.as(DeclReferenceExprSyntax.self) {
            guard let bound = ctx.env[ref.baseName.text] else {
                throw .unsupported("unknown identifier `\(ref.baseName.text)` in `\(functionName)`")
            }
            return bound
        }
        if let member = expr.as(MemberAccessExprSyntax.self) {
            return try lowerMemberAccess(member, env: ctx.env)
        }
        if let sub = expr.as(SubscriptCallExprSyntax.self) {
            let resolved = try resolveSliceAccess(sub, in: ctx)
            return .init(smt: "(select \(resolved.slice.smt) \(resolved.index.smt))", type: resolved.elementType)
        }
        if let prefix = expr.as(PrefixOperatorExprSyntax.self) {
            return try lowerPrefix(prefix, in: ctx.nested(), expectedType: expectedType)
        }
        if let ternary = expr.as(TernaryExprSyntax.self) {
            let cond = try lower(ternary.condition, in: ctx.nested(), expectedType: .bool)
            guard cond.type == .bool else { throw .unsupported("ternary condition must be Bool") }
            let thenTerm = try lower(
                ternary.thenExpression,
                in: ctx.nested(pathCond: BitVecVCGen.smtAnd([ctx.pathCond, cond.smt])),
                expectedType: expectedType
            )
            let elseTerm = try lower(
                ternary.elseExpression,
                in: ctx.nested(pathCond: BitVecVCGen.smtAnd([ctx.pathCond, "(not \(cond.smt))"])),
                expectedType: thenTerm.type
            )
            guard thenTerm.type == elseTerm.type else { throw .unsupported("ternary branch types disagree") }
            return .init(smt: "(ite \(cond.smt) \(thenTerm.smt) \(elseTerm.smt))", type: thenTerm.type)
        }
        if let ifExpr = expr.as(IfExprSyntax.self) {
            return try lowerIfExpr(ifExpr, in: ctx.nested(), expectedType: expectedType)
        }
        if let macro = expr.as(MacroExpansionExprSyntax.self), macro.macroName.text == "snapshot",
            let arg = macro.arguments.first?.expression
        {
            return try lower(arg, in: ctx.nested(), expectedType: expectedType)
        }
        if let call = expr.as(FunctionCallExprSyntax.self) {
            return try lowerCall(call, in: ctx.nested(), expectedType: expectedType)
        }
        if let infix = expr.as(InfixOperatorExprSyntax.self) {
            return try lowerBinaryExpr(
                op: infix.operator.trimmedDescription,
                lhsExpr: infix.leftOperand,
                rhsExpr: infix.rightOperand,
                in: ctx.nested(),
                expectedType: expectedType
            )
        }
        throw .unsupported("unsupported expression `\(expr.trimmedDescription)` in `\(functionName)`")
    }

    struct ResolvedSliceAccess {
        let baseName: String
        let slice: BitVecVCGen.TypedTerm
        let elementType: SpecType
        let lengthSMT: String
        let index: BitVecVCGen.TypedTerm
    }

    mutating func resolveSliceAccess(
        _ sub: SubscriptCallExprSyntax,
        in ctx: BitVecVCGen.LowerContext
    ) throws(VCGenError) -> ResolvedSliceAccess {
        let baseName = sub.calledExpression.trimmedDescription
        guard let slice = ctx.env[baseName],
            case .slice(let elemType, _) = slice.type,
            let len = slice.lengthSMT,
            sub.arguments.count == 1,
            let idxExpr = sub.arguments.first?.expression
        else { throw .unsupported("unsupported subscript `\(sub.trimmedDescription)` in `\(functionName)`") }

        let idx = try lower(idxExpr, in: ctx.nested(), expectedType: .int(bits: 64, signed: true))
        guard case .int(let bits, let signed) = idx.type, bits == 64 else {
            throw .unsupported("subscript index in `\(sub.trimmedDescription)` must be 64-bit integer")
        }
        if ctx.checkTraps {
            let inBounds =
                signed ? "(and (bvsge \(idx.smt) (_ bv0 64)) (bvslt \(idx.smt) \(len)))" : "(bvult \(idx.smt) \(len))"
            checks.append(
                .init(
                    kind: .trapFreedom,
                    description: "subscript `\(sub.trimmedDescription)` is within `0 ..< \(baseName).count`",
                    pathCond: ctx.pathCond,
                    condition: inBounds
                )
            )
        }
        return ResolvedSliceAccess(baseName: baseName, slice: slice, elementType: elemType, lengthSMT: len, index: idx)
    }

    private func lowerMemberAccess(
        _ member: MemberAccessExprSyntax,
        env: [String: BitVecVCGen.TypedTerm]
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        if let constant = lowerTypeConstant(member) { return constant }
        let baseName = member.base?.trimmedDescription ?? ""
        let prop = member.declName.baseName.text
        if let direct = env["\(baseName).\(prop)"] { return direct }
        if let slice = env[baseName], case .slice = slice.type, let len = slice.lengthSMT {
            if prop == "count" { return .init(smt: len, type: .int(bits: 64, signed: true)) }
            if prop == "isEmpty" { return .init(smt: "(= \(len) (_ bv0 64))", type: .bool) }
        }
        throw .unsupported("unsupported member access `\(member.trimmedDescription)` in `\(functionName)`")
    }

    private mutating func lowerIfExpr(
        _ ifExpr: IfExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        expectedType: SpecType?
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard ifExpr.body.statements.count == 1,
            case .expr(let thenBody) = ifExpr.body.statements.first?.item,
            let elseBody = ifExpr.elseBody
        else { throw .unsupported("unsupported `if` expression `\(ifExpr.trimmedDescription)` in `\(functionName)`") }
        let cond = try lowerConditions(ifExpr.conditions, in: ctx)
        let thenTerm = try lower(
            thenBody,
            in: ctx.nested(pathCond: BitVecVCGen.smtAnd([ctx.pathCond, cond])),
            expectedType: expectedType
        )
        let elseCtx = ctx.nested(pathCond: BitVecVCGen.smtAnd([ctx.pathCond, "(not \(cond))"]))
        let elseTerm: BitVecVCGen.TypedTerm
        switch elseBody {
        case .codeBlock(let block):
            guard block.statements.count == 1, case .expr(let e) = block.statements.first?.item else {
                throw .unsupported("unsupported `else` expression in `\(functionName)`")
            }
            elseTerm = try lower(e, in: elseCtx, expectedType: thenTerm.type)
        case .ifExpr(let nested):
            elseTerm = try lowerIfExpr(nested, in: elseCtx, expectedType: thenTerm.type)
        }
        guard thenTerm.type == elseTerm.type else { throw .unsupported("`if` expression branch types disagree") }
        return .init(smt: "(ite \(cond) \(thenTerm.smt) \(elseTerm.smt))", type: thenTerm.type)
    }

    private mutating func lowerPrefix(
        _ prefix: PrefixOperatorExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        expectedType: SpecType?
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        let op = prefix.operator.text
        if op == "-", let intLit = prefix.expression.as(IntegerLiteralExprSyntax.self) {
            return try lowerIntLiteral("-\(intLit.literal.text)", type: expectedType ?? .int(bits: 64, signed: true))
        }
        let operand = try lower(prefix.expression, in: ctx, expectedType: expectedType)
        switch op {
        case "!":
            guard operand.type == .bool else { throw .unsupported("`!` requires Bool operand") }
            return .init(smt: "(not \(operand.smt))", type: .bool)
        case "~":
            guard case .int = operand.type else { throw .unsupported("`~` requires integer operand") }
            return .init(smt: "(bvnot \(operand.smt))", type: operand.type)
        case "-":
            guard case .int(let bits, let signed) = operand.type, signed else {
                throw .unsupported("unary `-` requires signed integer operand")
            }
            if ctx.checkTraps {
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "unary negation `-\(prefix.expression.trimmedDescription)` does not overflow",
                        pathCond: ctx.pathCond,
                        condition: "(not (= \(operand.smt) \(Self.signedMinBitVec(bits: bits))))"
                    )
                )
            }
            return .init(smt: "(bvneg \(operand.smt))", type: operand.type)
        default:
            throw .unsupported("unsupported prefix operator `\(op)`")
        }
    }

    private mutating func lowerCall(
        _ call: FunctionCallExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        expectedType: SpecType?
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        let callee = call.calledExpression.trimmedDescription
        let args = Array(call.arguments)
        if callee == "old", let first = args.first?.expression {
            let key = first.trimmedDescription
            guard let initial = initialValues[key] else {
                throw .unsupported("`old(\(key))` refers to non-parameter / non-field name")
            }
            return initial
        }
        if callee == "implies", args.count == 2 {
            let lhs = try lower(args[0].expression, in: ctx, expectedType: .bool)
            let rhs = try lower(
                args[1].expression,
                in: ctx.nested(pathCond: BitVecVCGen.smtAnd([ctx.pathCond, lhs.smt])),
                expectedType: .bool
            )
            guard lhs.type == .bool && rhs.type == .bool else {
                throw .unsupported("`implies` requires Bool arguments")
            }
            return .init(smt: "(=> \(lhs.smt) \(rhs.smt))", type: .bool)
        }
        if callee == "min" || callee == "max", args.count == 2 {
            let lhs = try lower(args[0].expression, in: ctx, expectedType: expectedType)
            let rhs = try lower(args[1].expression, in: ctx, expectedType: lhs.type)
            guard case .int(_, let signed) = lhs.type, lhs.type == rhs.type else {
                throw .unsupported("`\(callee)` requires matching integers")
            }
            let cmp = callee == "min" ? (signed ? "bvslt" : "bvult") : (signed ? "bvsgt" : "bvugt")
            return .init(smt: "(ite (\(cmp) \(lhs.smt) \(rhs.smt)) \(lhs.smt) \(rhs.smt))", type: lhs.type)
        }
        let lookupName = callee.hasPrefix("Self.") ? String(callee.dropFirst(5)) : callee
        if let target = catalog.lookup(callee: lookupName, arity: args.count, enclosingType: contract.enclosingType) {
            return try lowerCatalogCall(target, arguments: args, in: ctx)
        }
        throw .unsupported("unsupported function call `\(call.trimmedDescription)` in `\(functionName)`")
    }

    private mutating func lowerCatalogCall(
        _ callee: FunctionContract,
        arguments: [LabeledExprSyntax],
        in ctx: BitVecVCGen.LowerContext
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard ctx.callDepth < Self.maxCallDepth else {
            throw .unsupported(
                "recursive or deeply nested call to `\(callee.qualifiedName)` exceeds depth \(Self.maxCallDepth)"
            )
        }
        guard let calleeRet = callee.returnType, calleeRet != .void, calleeRet.isScalar else {
            throw .unsupported("modular call to `\(callee.qualifiedName)` requires a scalar return type")
        }
        var callEnv: [String: BitVecVCGen.TypedTerm] = [:]
        for (param, arg) in zip(callee.parameters, arguments) {
            callEnv[param.name] = try lower(arg.expression, in: ctx, expectedType: param.type)
        }
        let calleeCtx = ctx.withEnv(callEnv, checkTraps: false, stepCall: true)
        if ctx.checkTraps {
            for req in callee.requires {
                let reqExpr = try BitVecVCGen.parseExpression(req, context: "callee requires")
                let cond = try lower(reqExpr, in: calleeCtx, expectedType: .bool)
                checks.append(
                    .init(
                        kind: .precondition,
                        description: "call to `\(callee.name)` satisfies precondition `\(req)`",
                        pathCond: ctx.pathCond,
                        condition: cond.smt
                    )
                )
            }
        }
        if callee.isPure, let body = callee.body, let pureExpr = singleReturnExpr(in: body) {
            return try lower(pureExpr, in: calleeCtx, expectedType: calleeRet)
        }
        let fresh = freshConst(prefix: "call_\(callee.name)", type: calleeRet)
        callEnv["result"] = fresh
        let postCtx = ctx.withEnv(callEnv, checkTraps: false, stepCall: true)
        for ens in callee.ensures {
            let ensExpr = try BitVecVCGen.parseExpression(ens, context: "callee ensures")
            let post = try lower(ensExpr, in: postCtx, expectedType: .bool)
            callAssumptions.append(post.smt)
        }
        return fresh
    }

    private func singleReturnExpr(in body: CodeBlockSyntax) -> ExprSyntax? {
        guard body.statements.count == 1, let only = body.statements.first else { return nil }
        switch only.item {
        case .expr(let e): return BitVecVCGen.foldOperators(e)
        case .stmt(let s): return s.as(ReturnStmtSyntax.self)?.expression.map(BitVecVCGen.foldOperators)
        case .decl: return nil
        }
    }
}
