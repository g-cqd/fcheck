internal import SwiftSyntax

extension BitVecVCGen.Builder {
    mutating func lowerExpr(
        _ rawExpr: ExprSyntax,
        env: [String: BitVecVCGen.TypedTerm],
        pathCond: String,
        checkTraps: Bool,
        expectedType: SpecType? = nil,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard depth <= Self.maxDepth else {
            throw .unsupported("expression depth exceeded \(Self.maxDepth) in `\(functionName)`")
        }
        let expr = rawExpr.is(SequenceExprSyntax.self) ? BitVecVCGen.foldOperators(rawExpr) : rawExpr

        if let tuple = expr.as(TupleExprSyntax.self), tuple.elements.count == 1,
            let inner = tuple.elements.first?.expression
        {
            return try lowerExpr(
                inner,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
        }
        if let boolLit = expr.as(BooleanLiteralExprSyntax.self) {
            return .init(smt: boolLit.literal.text, type: .bool)
        }
        if let intLit = expr.as(IntegerLiteralExprSyntax.self) {
            return try lowerIntLiteral(intLit.literal.text, type: expectedType ?? .int(bits: 64, signed: true))
        }
        if let ref = expr.as(DeclReferenceExprSyntax.self) {
            guard let bound = env[ref.baseName.text] else {
                throw .unsupported("unknown identifier `\(ref.baseName.text)` in `\(functionName)`")
            }
            return bound
        }
        if let member = expr.as(MemberAccessExprSyntax.self) {
            if let constant = lowerTypeConstant(member) { return constant }
            throw .unsupported("unsupported member access `\(member.trimmedDescription)` in `\(functionName)`")
        }
        if let prefix = expr.as(PrefixOperatorExprSyntax.self) {
            return try lowerPrefix(
                prefix,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
        }
        if let ternary = expr.as(TernaryExprSyntax.self) {
            let cond = try lowerExpr(
                ternary.condition,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: .bool,
                depth: depth + 1
            )
            guard cond.type == .bool else { throw .unsupported("ternary condition must be Bool") }
            let thenTerm = try lowerExpr(
                ternary.thenExpression,
                env: env,
                pathCond: BitVecVCGen.smtAnd([pathCond, cond.smt]),
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
            let elseTerm = try lowerExpr(
                ternary.elseExpression,
                env: env,
                pathCond: BitVecVCGen.smtAnd([pathCond, "(not \(cond.smt))"]),
                checkTraps: checkTraps,
                expectedType: thenTerm.type,
                depth: depth + 1
            )
            guard thenTerm.type == elseTerm.type else { throw .unsupported("ternary branch types disagree") }
            return .init(smt: "(ite \(cond.smt) \(thenTerm.smt) \(elseTerm.smt))", type: thenTerm.type)
        }
        if let ifExpr = expr.as(IfExprSyntax.self) {
            return try lowerIfExpr(
                ifExpr,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
        }
        if let macro = expr.as(MacroExpansionExprSyntax.self), macro.macroName.text == "snapshot",
            let arg = macro.arguments.first?.expression
        {
            return try lowerExpr(
                arg,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
        }
        if let call = expr.as(FunctionCallExprSyntax.self) {
            return try lowerCall(
                call,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
        }
        if let infix = expr.as(InfixOperatorExprSyntax.self) {
            return try lowerBinaryExpr(
                op: infix.operator.trimmedDescription,
                lhsExpr: infix.leftOperand,
                rhsExpr: infix.rightOperand,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
        }
        throw .unsupported("unsupported expression `\(expr.trimmedDescription)` in `\(functionName)`")
    }

    private mutating func lowerIfExpr(
        _ ifExpr: IfExprSyntax,
        env: [String: BitVecVCGen.TypedTerm],
        pathCond: String,
        checkTraps: Bool,
        expectedType: SpecType?,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        guard ifExpr.body.statements.count == 1,
            case .expr(let thenBody) = ifExpr.body.statements.first?.item,
            let elseBody = ifExpr.elseBody
        else {
            throw .unsupported("unsupported `if` expression `\(ifExpr.trimmedDescription)` in `\(functionName)`")
        }
        let cond = try lowerConditions(ifExpr.conditions, env: env, pathCond: pathCond, depth: depth + 1)
        let thenTerm = try lowerExpr(
            thenBody,
            env: env,
            pathCond: BitVecVCGen.smtAnd([pathCond, cond]),
            checkTraps: checkTraps,
            expectedType: expectedType,
            depth: depth + 1
        )
        let elseTerm: BitVecVCGen.TypedTerm
        switch elseBody {
        case .codeBlock(let block):
            guard block.statements.count == 1, case .expr(let e) = block.statements.first?.item else {
                throw .unsupported("unsupported `else` expression in `\(functionName)`")
            }
            elseTerm = try lowerExpr(
                e,
                env: env,
                pathCond: BitVecVCGen.smtAnd([pathCond, "(not \(cond))"]),
                checkTraps: checkTraps,
                expectedType: thenTerm.type,
                depth: depth + 1
            )
        case .ifExpr(let nested):
            elseTerm = try lowerIfExpr(
                nested,
                env: env,
                pathCond: BitVecVCGen.smtAnd([pathCond, "(not \(cond))"]),
                checkTraps: checkTraps,
                expectedType: thenTerm.type,
                depth: depth + 1
            )
        }
        guard thenTerm.type == elseTerm.type else { throw .unsupported("`if` expression branch types disagree") }
        return .init(smt: "(ite \(cond) \(thenTerm.smt) \(elseTerm.smt))", type: thenTerm.type)
    }

    private mutating func lowerPrefix(
        _ prefix: PrefixOperatorExprSyntax,
        env: [String: BitVecVCGen.TypedTerm],
        pathCond: String,
        checkTraps: Bool,
        expectedType: SpecType?,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        let op = prefix.operator.text
        if op == "-", let intLit = prefix.expression.as(IntegerLiteralExprSyntax.self) {
            return try lowerIntLiteral("-\(intLit.literal.text)", type: expectedType ?? .int(bits: 64, signed: true))
        }
        let operand = try lowerExpr(
            prefix.expression,
            env: env,
            pathCond: pathCond,
            checkTraps: checkTraps,
            expectedType: expectedType,
            depth: depth + 1
        )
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
            if checkTraps {
                checks.append(
                    .init(
                        kind: .trapFreedom,
                        description: "unary negation `-\(prefix.expression.trimmedDescription)` does not overflow",
                        pathCond: pathCond,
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
        env: [String: BitVecVCGen.TypedTerm],
        pathCond: String,
        checkTraps: Bool,
        expectedType: SpecType?,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm {
        let callee = call.calledExpression.trimmedDescription
        if callee == "old", let arg = call.arguments.first?.expression.as(DeclReferenceExprSyntax.self) {
            guard let initial = initialValues[arg.baseName.text] else {
                throw .unsupported("`old(\(arg.baseName.text))` refers to non-parameter name")
            }
            return initial
        }
        if callee == "implies", call.arguments.count == 2 {
            let args = Array(call.arguments)
            let lhs = try lowerExpr(
                args[0].expression,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: .bool,
                depth: depth + 1
            )
            let rhs = try lowerExpr(
                args[1].expression,
                env: env,
                pathCond: BitVecVCGen.smtAnd([pathCond, lhs.smt]),
                checkTraps: checkTraps,
                expectedType: .bool,
                depth: depth + 1
            )
            guard lhs.type == .bool && rhs.type == .bool else {
                throw .unsupported("`implies` requires Bool arguments")
            }
            return .init(smt: "(=> \(lhs.smt) \(rhs.smt))", type: .bool)
        }
        if callee == "min" || callee == "max", call.arguments.count == 2 {
            let args = Array(call.arguments)
            let lhs = try lowerExpr(
                args[0].expression,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: expectedType,
                depth: depth + 1
            )
            let rhs = try lowerExpr(
                args[1].expression,
                env: env,
                pathCond: pathCond,
                checkTraps: checkTraps,
                expectedType: lhs.type,
                depth: depth + 1
            )
            guard case .int(_, let signed) = lhs.type, lhs.type == rhs.type else {
                throw .unsupported("`\(callee)` requires matching integer arguments")
            }
            let cmp = callee == "min" ? (signed ? "bvslt" : "bvult") : (signed ? "bvsgt" : "bvugt")
            return .init(smt: "(ite (\(cmp) \(lhs.smt) \(rhs.smt)) \(lhs.smt) \(rhs.smt))", type: lhs.type)
        }
        throw .unsupported("unsupported function call `\(call.trimmedDescription)` in `\(functionName)`")
    }
}
