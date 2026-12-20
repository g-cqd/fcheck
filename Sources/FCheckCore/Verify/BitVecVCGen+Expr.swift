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
        var cur = rawExpr
        while true {
            if cur.is(SequenceExprSyntax.self) {
                let folded = BitVecVCGen.foldOperators(cur)
                if folded.is(SequenceExprSyntax.self) {
                    throw .unsupported("unfoldable operator sequence `\(cur.trimmedDescription)` in `\(functionName)`")
                }
                cur = folded
                continue
            }
            if let tuple = cur.as(TupleExprSyntax.self), tuple.elements.count == 1,
                let inner = tuple.elements.first?.expression
            {
                cur = inner
                continue
            }
            break
        }
        let expr = cur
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
            return try lowerCall(
                call,
                in: ctx.nested(allowSideEffectingCall: ctx.allowSideEffectingCall),
                expectedType: expectedType
            )
        }
        if let infix = expr.as(InfixOperatorExprSyntax.self) {
            return try lowerBinaryChain(infix, in: ctx.nested(), expectedType: expectedType)
        }
        throw .unsupported("unsupported expression `\(expr.trimmedDescription)` in `\(functionName)`")
    }

    /// Iteratively flattens left-associative binary operator chains (e.g. `0 &+ 0 &+ ... &+ 0` of
    /// 200+ terms) without host stack recursion (Report #13)!
    private mutating func lowerBinaryChain(
        _ root: InfixOperatorExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        expectedType: SpecType?
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        let rootOp = root.operator.trimmedDescription
        if rootOp == "&&" || rootOp == "||" {
            return try lowerBinaryExpr(
                op: rootOp,
                lhsExpr: root.leftOperand,
                rhsExpr: root.rightOperand,
                in: ctx,
                expectedType: expectedType
            )
        }
        var steps: [(op: String, rhs: ExprSyntax)] = []
        var cur: ExprSyntax = ExprSyntax(root)
        while let inf = cur.as(InfixOperatorExprSyntax.self) {
            let op = inf.operator.trimmedDescription
            if op == "&&" || op == "||" { break }
            steps.append((op: op, rhs: inf.rightOperand))
            cur = inf.leftOperand
            while let tuple = cur.as(TupleExprSyntax.self), tuple.elements.count == 1,
                let inner = tuple.elements.first?.expression
            {
                cur = inner
            }
        }
        if steps.count <= 1 {
            return try lowerBinaryExpr(
                op: rootOp,
                lhsExpr: root.leftOperand,
                rhsExpr: root.rightOperand,
                in: ctx,
                expectedType: expectedType
            )
        }
        let opHint: SpecType? =
            ["==", "!=", "<", "<=", ">", ">="].contains(steps[0].op) ? nil : expectedType
        var acc = try lower(cur, in: ctx.nested(), expectedType: opHint)
        for step in steps.reversed() {
            if catalog.isBuiltinShadowed(step.op, in: ctx.enclosingType) {
                throw .unsupported("operator `\(step.op)` is shadowed by a user declaration in corpus")
            }
            let rhs = try lower(step.rhs, in: ctx.nested(), expectedType: acc.type)
            acc = try applyBinary(op: step.op, lhs: acc, rhs: rhs, pathCond: ctx.pathCond, checkTraps: ctx.checkTraps)
        }
        return acc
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
        if catalog.isBuiltinShadowed(op, in: ctx.enclosingType) {
            throw .unsupported("prefix operator `\(op)` is shadowed by a user declaration in corpus")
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
        if ctx.inSpecClause, callee == "old", let first = args.first?.expression {
            let key = first.trimmedDescription
            // G2 (`a1_old_leak`): resolve `old(...)` strictly from `ctx.oldEnv` (callee's own pre-call
            // state at call sites, caller's `initialValues` at top-level) — NEVER leak caller state!
            guard let initial = ctx.oldEnv[key] else {
                throw .unsupported("`old(\(key))` refers to non-parameter / non-field name")
            }
            return initial
        }
        if ctx.inSpecClause, callee == "implies", args.count == 2 {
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
            // F20 & G1 (`a7_member_max_shadow`, `b9_static_member_min`): check global AND enclosing-scope shadowing!
            if catalog.isBuiltinShadowed(callee, in: ctx.enclosingType) {
                throw .unsupported("`\(callee)` is shadowed by a user declaration in corpus")
            }
            let lhs = try lower(args[0].expression, in: ctx, expectedType: expectedType)
            let rhs = try lower(args[1].expression, in: ctx, expectedType: lhs.type)
            guard case .int(_, let signed) = lhs.type, lhs.type == rhs.type else {
                throw .unsupported("`\(callee)` requires matching integers")
            }
            let cmp = Self.minMaxCompareOp(isMin: callee == "min", signed: signed)
            return .init(smt: "(ite (\(cmp) \(lhs.smt) \(rhs.smt)) \(lhs.smt) \(rhs.smt))", type: lhs.type)
        }
        // Fixed-width Swift integer conversions: `T(x)`, `T(truncatingIfNeeded: x)`, `T(bitPattern: x)`.
        if let targetType = SpecType.parse(callee), case .int = targetType, args.count == 1 {
            if catalog.isBuiltinShadowed(callee, in: ctx.enclosingType) {
                throw .unsupported("type `\(callee)` is shadowed by a user declaration in corpus")
            }
            return try lowerIntConversion(to: targetType, arg: args[0], in: ctx)
        }
        let lookupName = callee.hasPrefix("Self.") ? String(callee.dropFirst(5)) : callee
        let argLabels = args.map { $0.label?.text ?? "_" }
        if let target = catalog.lookup(callee: lookupName, labels: argLabels, enclosingType: ctx.enclosingType) {
            return try lowerCatalogCall(target, arguments: args, in: ctx)
        }
        throw .unsupported("unsupported function call `\(call.trimmedDescription)` in `\(functionName)`")
    }

    private mutating func lowerIntConversion(
        to targetType: SpecType,
        arg: LabeledExprSyntax,
        in ctx: BitVecVCGen.LowerContext
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard case .int(let dstBits, let dstSigned) = targetType else {
            throw .unsupported("expected integer target type")
        }
        let src = try lower(arg.expression, in: ctx)
        guard case .int(let srcBits, let srcSigned) = src.type else {
            throw .unsupported("integer conversion requires integer source expression")
        }
        let label = arg.label?.text ?? ""
        switch label {
        case "bitPattern":
            guard srcBits == dstBits else {
                throw .unsupported("`bitPattern:` conversion requires equal bit widths (\(srcBits) vs \(dstBits))")
            }
            return .init(smt: src.smt, type: targetType)

        case "truncatingIfNeeded":
            return .init(
                smt: Self.resizeBitVec(src.smt, from: srcBits, signed: srcSigned, to: dstBits),
                type: targetType
            )

        case "":
            if ctx.checkTraps {
                let inRange = Self.conversionRangeCheck(
                    src.smt,
                    srcBits: srcBits,
                    srcSigned: srcSigned,
                    dstBits: dstBits,
                    dstSigned: dstSigned
                )
                if inRange != "true" {
                    checks.append(
                        .init(
                            kind: .trapFreedom,
                            description:
                                "checked conversion `\(targetType.swiftType)(\(arg.expression.trimmedDescription))` is in range",
                            pathCond: ctx.pathCond,
                            condition: inRange
                        )
                    )
                }
            }
            return .init(
                smt: Self.resizeBitVec(src.smt, from: srcBits, signed: srcSigned, to: dstBits),
                type: targetType
            )

        default:
            throw .unsupported("unsupported integer initializer label `\(label):`")
        }
    }

    private static func resizeBitVec(_ term: String, from srcBits: Int, signed: Bool, to dstBits: Int) -> String {
        if srcBits == dstBits { return term }
        if dstBits < srcBits { return "((_ extract \(dstBits - 1) 0) \(term))" }
        let ext = signed ? "sign_extend" : "zero_extend"
        return "((_ \(ext) \(dstBits - srcBits)) \(term))"
    }

    private static func conversionRangeCheck(
        _ term: String,
        srcBits: Int,
        srcSigned: Bool,
        dstBits: Int,
        dstSigned: Bool
    ) -> String {
        let wideBits = max(srcBits, dstBits) + 1
        let wideSrc = resizeBitVec(term, from: srcBits, signed: srcSigned, to: wideBits)
        let lo = dstSigned ? signedMinBitVec(bits: dstBits) : "(_ bv0 \(dstBits))"
        let hi =
            dstSigned
            ? "#x7" + String(repeating: "f", count: (dstBits / 4) - 1)
            : "#x" + String(repeating: "f", count: dstBits / 4)
        let wideLo = resizeBitVec(lo, from: dstBits, signed: dstSigned, to: wideBits)
        let wideHi = resizeBitVec(hi, from: dstBits, signed: dstSigned, to: wideBits)
        return "(and (bvsge \(wideSrc) \(wideLo)) (bvsle \(wideSrc) \(wideHi)))"
    }

    private mutating func lowerCatalogCall(
        _ callee: FunctionContract,
        arguments: [LabeledExprSyntax],
        in ctx: BitVecVCGen.LowerContext
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        // F22, RT-FV1, RT2-FV1, RT2-FV2: enforce termination and effect subsumption on calls!
        if callee.mayDiverge && !contract.mayDiverge {
            throw .unsupported(
                "total function `\(contract.qualifiedName)` cannot call `.mayDiverge` callee `\(callee.qualifiedName)`"
            )
        }
        if callee.mayTrap && !contract.mayTrap {
            throw .unsupported(
                "trap-free function `\(contract.qualifiedName)` cannot call `.mayTrap` callee `\(callee.qualifiedName)`"
            )
        }
        if callee.mayThrow && !contract.mayThrow {
            throw .unsupported(
                "non-throwing function `\(contract.qualifiedName)` cannot call throwing callee `\(callee.qualifiedName)`"
            )
        }
        if !contract.mayDiverge
            && (callee.qualifiedName == contract.qualifiedName
                || catalog.cyclicFunctions.contains(contract.qualifiedName)
                || catalog.cyclicFunctions.contains(callee.qualifiedName))
        {
            throw .unsupported(
                "recursive or mutually recursive call involving total function `\(callee.qualifiedName)` requires termination proof (mark `effects: .mayDiverge` if non-total)"
            )
        }
        // RT-FV5: side-effecting mutating / `inout` calls cannot appear inside compound expressions
        // (e.g. `smash() + self.x` or `smashVar(&x) + x`) where sibling operands would read stale state.
        let isSideEffecting = callee.memberKind == .mutatingMethod || callee.parameters.contains(where: \.isInout)
        if isSideEffecting && !ctx.allowSideEffectingCall {
            throw .unsupported(
                "side-effecting call `\(callee.name)` cannot appear inside a compound expression; bind its result in a separate statement"
            )
        }
        let argCtx = ctx.nested()
        guard ctx.callDepth < Self.maxCallDepth else {
            throw .unsupported(
                "recursive or deeply nested call to `\(callee.qualifiedName)` exceeds depth \(Self.maxCallDepth)"
            )
        }
        guard let calleeRet = callee.returnType, calleeRet != .void, calleeRet.isScalar else {
            throw .unsupported("modular call to `\(callee.qualifiedName)` requires a scalar return type")
        }
        var preCallEnv: [String: BitVecVCGen.TypedTerm] = [:]
        // Pass enclosing `self.*` fields into instance/mutating callee environments
        if callee.memberKind == .instanceMethod || callee.memberKind == .mutatingMethod,
            let enc = callee.enclosingType, let structSpec = catalog.structs[enc]
        {
            BitVecVCGen.bindSelfFields(of: structSpec, from: ctx.env, into: &preCallEnv)
        }
        var postCallEnv = preCallEnv
        for (param, arg) in zip(callee.parameters, arguments) {
            if param.isInout {
                // F08, G2 (`a2_inout_ensures_pre`, `a18_inout_len_change`), G3 (`a17_inout_field_alias`):
                // bind `preCallEnv[param.name]` to pre-call value (for `requires` & `old(param)`),
                // allocate a FRESH post-call havoc term (with fresh dynamic slice length if non-fixed!),
                // and bind BOTH `postCallEnv[param.name]` AND the caller's target variable/field to it!
                guard let inoutExpr = arg.expression.as(InOutExprSyntax.self) else {
                    throw .unsupported(
                        "unsupported inout argument `\(arg.trimmedDescription)` in call to `\(callee.name)`"
                    )
                }
                let targetKey: String
                if let base = inoutExpr.expression.as(DeclReferenceExprSyntax.self)?.baseName.text {
                    targetKey = base
                } else if let member = inoutExpr.expression.as(MemberAccessExprSyntax.self),
                    let base = member.base?.trimmedDescription, base == "self"
                {
                    targetKey = "self.\(member.declName.baseName.text)"
                } else {
                    throw .unsupported(
                        "unsupported inout target `\(arg.trimmedDescription)` in call to `\(callee.name)`"
                    )
                }
                let preVal = try lower(inoutExpr.expression, in: argCtx, expectedType: param.type)
                preCallEnv[param.name] = preVal
                let freshPost = freshHavocTerm(prefix: "\(targetKey)_inout", type: preVal.type)
                postCallEnv[param.name] = freshPost
                pendingInoutUpdates.append((targetKey: targetKey, freshTerm: freshPost))
                if case .slice(_, nil) = freshPost.type, let newLen = freshPost.lengthSMT {
                    callAssumptions.append((pathCond: ctx.pathCond, condition: "(bvsge \(newLen) (_ bv0 64))"))
                }
            } else {
                let argVal = try lower(arg.expression, in: argCtx, expectedType: param.type)
                preCallEnv[param.name] = argVal
                postCallEnv[param.name] = argVal
            }
        }
        let calleePreSpecCtx = ctx.withCalleeScope(
            env: preCallEnv,
            oldEnv: preCallEnv,
            enclosingType: callee.enclosingType,
            checkTraps: false,
            stepCall: true,
            inSpecClause: true
        )
        // F07: ALWAYS verify callee `requires:` preconditions regardless of caller `effects: .mayTrap`!
        for req in callee.requires {
            let reqExpr = try BitVecVCGen.parseExpression(req, context: "callee requires")
            let cond = try lower(reqExpr, in: calleePreSpecCtx, expectedType: .bool)
            checks.append(
                .init(
                    kind: .precondition,
                    description: "call to `\(callee.name)` satisfies precondition `\(req)`",
                    pathCond: ctx.pathCond,
                    condition: cond.smt
                )
            )
        }
        // F08: mutating callee mutates `self.*` -> havoc all `self.*` fields (do NOT preserve pre-call values!)
        if callee.memberKind == .mutatingMethod {
            pendingMutatedSelf = true
        }
        if callee.isPure, callee.memberKind != .mutatingMethod, !callee.parameters.contains(where: \.isInout),
            let body = callee.body, let pureExpr = singleReturnExpr(in: body)
        {
            let pureBodyCtx = ctx.withCalleeScope(
                env: preCallEnv,
                oldEnv: preCallEnv,
                enclosingType: callee.enclosingType,
                checkTraps: false,
                stepCall: true,
                inSpecClause: false
            )
            return try lower(pureExpr, in: pureBodyCtx, expectedType: calleeRet)
        }
        let fresh = freshConst(prefix: "call_\(callee.name)", type: calleeRet)
        postCallEnv["result"] = fresh
        let calleePostCtx = ctx.withCalleeScope(
            env: postCallEnv,
            oldEnv: preCallEnv,
            enclosingType: callee.enclosingType,
            checkTraps: false,
            stepCall: true,
            inSpecClause: true
        )
        // F19 & G2: evaluate callee `ensures` against post-call `inout` terms & callee-scoped `old(...)`!
        for ens in callee.ensures {
            if callee.memberKind == .mutatingMethod { continue }
            let ensExpr = try BitVecVCGen.parseExpression(ens, context: "callee ensures")
            let post = try lower(ensExpr, in: calleePostCtx, expectedType: .bool)
            callAssumptions.append((pathCond: ctx.pathCond, condition: post.smt))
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
