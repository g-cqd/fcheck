internal import SwiftSyntax

extension BitVecVCGen.Builder {
    /// Inductive Hoare-logic verification of `while cond { #loopInvariant(inv, decreases: rank); ... }`.
    ///
    /// Proves initiation (`entry => inv`), preservation (`inv && cond => inv'`), optional termination
    /// (`inv && cond => rank >= 0 && rank' < rank`), and continues post-loop with havoced loop targets
    /// constrained by `inv && !cond`. Sound for unbounded iteration counts.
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

        let entryInv = try lowerExpr(
            BitVecVCGen.foldOperators(invExpr),
            env: state.env,
            pathCond: state.pathCond,
            checkTraps: false,
            expectedType: .bool,
            depth: depth + 1
        )
        guard entryInv.type == .bool else { throw .unsupported("`#loopInvariant` condition must be Bool") }
        checks.append(
            .init(
                kind: .loopInvariant,
                description: "loop invariant `\(invExpr.trimmedDescription)` holds on entry",
                pathCond: state.pathCond,
                condition: entryInv.smt
            )
        )

        let modified = Self.assignedIdentifiers(in: remainingBody).intersection(state.env.keys).sorted()
        var stepEnv = state.env
        for name in modified {
            if let existing = state.env[name] {
                stepEnv[name] = freshConst(prefix: "\(name)_loop", type: existing.type)
            }
        }
        let stepInv = try lowerExpr(
            BitVecVCGen.foldOperators(invExpr),
            env: stepEnv,
            pathCond: "true",
            checkTraps: false,
            expectedType: .bool,
            depth: depth + 1
        )
        let stepCond = try lowerConditions(whileStmt.conditions, env: stepEnv, pathCond: stepInv.smt, depth: depth + 1)
        let loopStepGuard = BitVecVCGen.smtAnd([stepInv.smt, stepCond])

        let entryRank: BitVecVCGen.TypedTerm?
        if let decreasesExpr {
            let rank = try lowerExpr(
                BitVecVCGen.foldOperators(decreasesExpr),
                env: stepEnv,
                pathCond: loopStepGuard,
                checkTraps: false,
                depth: depth + 1
            )
            guard case .int(let bits, let signed) = rank.type else {
                throw .unsupported("`decreases:` measure must have integer type")
            }
            if signed {
                checks.append(
                    .init(
                        kind: .termination,
                        description: "loop variant `\(decreasesExpr.trimmedDescription)` is non-negative",
                        pathCond: loopStepGuard,
                        condition: "(bvsge \(rank.smt) (_ bv0 \(bits)))"
                    )
                )
            }
            entryRank = rank
        } else {
            entryRank = nil
        }

        let bodyStart = BitVecVCGen.ExecState(env: stepEnv, pathCond: loopStepGuard, returned: nil)
        let bodyExits = try execBlock(remainingBody, states: [bodyStart], asReturn: false, depth: depth + 1)
        var earlyReturns: [BitVecVCGen.ExecState] = []
        for exit in bodyExits {
            if exit.returned != nil {
                earlyReturns.append(exit)
                continue
            }
            let nextInv = try lowerExpr(
                BitVecVCGen.foldOperators(invExpr),
                env: exit.env,
                pathCond: exit.pathCond,
                checkTraps: false,
                expectedType: .bool,
                depth: depth + 1
            )
            checks.append(
                .init(
                    kind: .loopInvariant,
                    description: "loop invariant `\(invExpr.trimmedDescription)` is preserved by loop body",
                    pathCond: exit.pathCond,
                    condition: nextInv.smt
                )
            )
            if let decreasesExpr, let startRank = entryRank {
                let endRank = try lowerExpr(
                    BitVecVCGen.foldOperators(decreasesExpr),
                    env: exit.env,
                    pathCond: exit.pathCond,
                    checkTraps: false,
                    expectedType: startRank.type,
                    depth: depth + 1
                )
                guard case .int(_, let signed) = startRank.type, endRank.type == startRank.type else {
                    throw .unsupported("`decreases:` type changed across loop body")
                }
                let lt = signed ? "bvslt" : "bvult"
                checks.append(
                    .init(
                        kind: .termination,
                        description: "loop variant `\(decreasesExpr.trimmedDescription)` strictly decreases",
                        pathCond: exit.pathCond,
                        condition: "(\(lt) \(endRank.smt) \(startRank.smt))"
                    )
                )
            }
        }

        var afterEnv = state.env
        for name in modified {
            if let existing = state.env[name] {
                afterEnv[name] = freshConst(prefix: "\(name)_after", type: existing.type)
            }
        }
        let afterInv = try lowerExpr(
            BitVecVCGen.foldOperators(invExpr),
            env: afterEnv,
            pathCond: state.pathCond,
            checkTraps: false,
            expectedType: .bool,
            depth: depth + 1
        )
        let afterCond = try lowerConditions(
            whileStmt.conditions,
            env: afterEnv,
            pathCond: BitVecVCGen.smtAnd([state.pathCond, afterInv.smt]),
            depth: depth + 1
        )
        let postState = BitVecVCGen.ExecState(
            env: afterEnv,
            pathCond: BitVecVCGen.smtAnd([state.pathCond, afterInv.smt, "(not \(afterCond))"]),
            returned: nil
        )
        return earlyReturns + [postState]
    }

    private static func assignedIdentifiers(in items: CodeBlockItemListSyntax) -> Set<String> {
        final class Collector: SyntaxVisitor {
            var names: Set<String> = []
            override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
                let elems = Array(node.elements)
                if elems.count >= 3,
                    let ident = elems[0].as(DeclReferenceExprSyntax.self)?.baseName.text,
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
