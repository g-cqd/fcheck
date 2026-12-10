internal import SwiftSyntax

extension BitVecVCGen.Builder {
    /// Inductive Hoare-logic verification of `while cond { #loopInvariant(inv, decreases: rank); ... }`.
    mutating func execWhile(
        _ whileStmt: WhileStmtSyntax,
        state: BitVecVCGen.ExecState,
        depth: Int
    ) throws(VCGenError) -> [BitVecVCGen.ExecState] {
        guard let firstItem = whileStmt.body.statements.first,
            case .expr(let expr) = firstItem.item,
            let macro = expr.as(MacroExpansionExprSyntax.self),
            macro.macroName.text == "loopInvariant",
            let invExpr = macro.arguments.first?.expression
        else {
            throw .unsupported(
                "`while` loop in `\(functionName)` requires `#loopInvariant(...)` as its first statement"
            )
        }
        let decreasesExpr = macro.arguments.first { $0.label?.text == "decreases" }?.expression
        let remainingBody = CodeBlockItemListSyntax(Array(whileStmt.body.statements.dropFirst()))

        let entryInv = try lowerBoolCondition(
            invExpr,
            in: .init(env: state.env, pathCond: state.pathCond, checkTraps: false, depth: depth + 1),
            context: "#loopInvariant"
        )
        checks.append(
            .init(
                kind: .loopInvariant,
                description: "loop invariant `\(invExpr.trimmedDescription)` holds on entry",
                pathCond: state.pathCond,
                condition: entryInv
            )
        )

        let modified = Self.assignedIdentifiers(in: remainingBody).intersection(state.env.keys).sorted()
        let stepEnv = havoc(modified, from: state.env, suffix: "loop")
        let stepInv = try lowerBoolCondition(
            invExpr,
            in: .init(env: stepEnv, pathCond: "true", checkTraps: false, depth: depth + 1),
            context: "#loopInvariant"
        )
        let stepCond = try lowerConditions(
            whileStmt.conditions,
            in: .init(env: stepEnv, pathCond: stepInv, checkTraps: !mayTrap, depth: depth + 1)
        )
        let loopStepGuard = BitVecVCGen.smtAnd([stepInv, stepCond])

        let entryRank = try lowerLoopRank(
            decreasesExpr,
            in: .init(env: stepEnv, pathCond: loopStepGuard, checkTraps: false, depth: depth + 1),
            checkNonNegative: true
        )

        let bodyExits = try execBlock(
            remainingBody,
            states: [.init(env: stepEnv, pathCond: loopStepGuard, returned: nil)],
            asReturn: false,
            depth: depth + 1
        )
        var earlyReturns: [BitVecVCGen.ExecState] = []
        for exit in bodyExits {
            if exit.returned != nil { earlyReturns.append(exit); continue }
            let exitCtx = BitVecVCGen.LowerContext(
                env: exit.env,
                pathCond: exit.pathCond,
                checkTraps: false,
                depth: depth + 1
            )
            let nextInv = try lowerBoolCondition(invExpr, in: exitCtx, context: "#loopInvariant")
            checks.append(
                .init(
                    kind: .loopInvariant,
                    description: "loop invariant `\(invExpr.trimmedDescription)` is preserved by loop body",
                    pathCond: exit.pathCond,
                    condition: nextInv
                )
            )
            if let startRank = entryRank,
                let endRank = try lowerLoopRank(
                    decreasesExpr,
                    in: exitCtx,
                    checkNonNegative: false,
                    expectedType: startRank.type
                )
            {
                guard case .int(_, let signed) = startRank.type, endRank.type == startRank.type else {
                    throw .unsupported("`decreases:` type changed across loop body")
                }
                checks.append(
                    .init(
                        kind: .termination,
                        description: "loop variant `\(decreasesExpr?.trimmedDescription ?? "")` strictly decreases",
                        pathCond: exit.pathCond,
                        condition: "(\(signed ? "bvslt" : "bvult") \(endRank.smt) \(startRank.smt))"
                    )
                )
            }
        }

        let afterEnv = havoc(modified, from: state.env, suffix: "after")
        let afterInv = try lowerBoolCondition(
            invExpr,
            in: .init(env: afterEnv, pathCond: state.pathCond, checkTraps: false, depth: depth + 1),
            context: "#loopInvariant"
        )
        let afterCond = try lowerConditions(
            whileStmt.conditions,
            in: .init(
                env: afterEnv,
                pathCond: BitVecVCGen.smtAnd([state.pathCond, afterInv]),
                checkTraps: !mayTrap,
                depth: depth + 1
            )
        )
        return earlyReturns + [
            .init(
                env: afterEnv,
                pathCond: BitVecVCGen.smtAnd([state.pathCond, afterInv, "(not \(afterCond))"]),
                returned: nil
            )
        ]
    }

    private mutating func havoc(
        _ names: [String],
        from base: [String: BitVecVCGen.TypedTerm],
        suffix: String
    ) -> [String: BitVecVCGen.TypedTerm] {
        var out = base
        for name in names {
            if let existing = base[name] {
                let fresh = freshConst(prefix: "\(name)_\(suffix)", type: existing.type)
                out[name] = BitVecVCGen.TypedTerm(smt: fresh.smt, type: existing.type, lengthSMT: existing.lengthSMT)
            }
        }
        return out
    }

    private mutating func lowerLoopRank(
        _ expr: ExprSyntax?,
        in ctx: BitVecVCGen.LowerContext,
        checkNonNegative: Bool,
        expectedType: SpecType? = nil
    ) throws(VCGenError) -> BitVecVCGen.TypedTerm? {
        guard let expr else { return nil }
        let rank = try lower(BitVecVCGen.foldOperators(expr), in: ctx, expectedType: expectedType)
        guard case .int(let bits, let signed) = rank.type else {
            throw .unsupported("`decreases:` measure must have integer type")
        }
        if checkNonNegative && signed {
            checks.append(
                .init(
                    kind: .termination,
                    description: "loop variant `\(expr.trimmedDescription)` is non-negative",
                    pathCond: ctx.pathCond,
                    condition: "(bvsge \(rank.smt) (_ bv0 \(bits)))"
                )
            )
        }
        return rank
    }

    private static func assignedIdentifiers(in items: CodeBlockItemListSyntax) -> Set<String> {
        final class Collector: SyntaxVisitor {
            var names: Set<String> = []
            override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
                let elems = Array(node.elements)
                if elems.count >= 3, let ident = elems[0].as(DeclReferenceExprSyntax.self)?.baseName.text,
                    elems[1].is(AssignmentExprSyntax.self)
                        || (elems[1].as(BinaryOperatorExprSyntax.self)?.operator.text.hasSuffix("=") == true)
                {
                    names.insert(ident)
                }
                return .visitChildren
            }
            override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
                let op = node.operator.trimmedDescription
                if op == "=" || (op.hasSuffix("=") && !["==", "!=", "<=", ">="].contains(op)),
                    let ident = node.leftOperand.as(DeclReferenceExprSyntax.self)?.baseName.text
                {
                    names.insert(ident)
                }
                return .visitChildren
            }
        }
        let collector = Collector(viewMode: .sourceAccurate)
        collector.walk(items)
        return collector.names
    }
}
