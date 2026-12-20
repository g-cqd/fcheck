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
        // F22: total functions (without `effects: .mayDiverge`) MUST provide a `decreases:` variant!
        if !contract.mayDiverge && decreasesExpr == nil {
            throw .unsupported(
                "`while` loop in total function `\(functionName)` requires `#loopInvariant(..., decreases: <rank>)` (or `effects: .mayDiverge`)"
            )
        }
        let remainingBody = CodeBlockItemListSyntax(Array(whileStmt.body.statements.dropFirst()))

        _ = try lowerAndCheckCondition(
            invExpr,
            kind: .loopInvariant,
            description: "loop invariant `\(invExpr.trimmedDescription)` holds on entry",
            in: .init(
                env: state.env,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: state.pathCond,
                checkTraps: false,
                depth: depth + 1,
                inSpecClause: true
            ),
            context: "#loopInvariant"
        )

        // F10, RT-FV3, RT-FV4: collect ALL modified state keys — unqualified identifiers,
        // `self.field` writes, `s.field` writes, subscript writes `buf[i] = ...`, `inout` call
        // arguments `&x`, and mutating method calls `smash()` / `self.smash()` / `s.bump()`,
        // plus mirror keys (`self.x` <-> `x`)!
        var modifiedSet = Self.assignedTargets(
            in: remainingBody,
            catalog: catalog,
            enclosingType: contract.enclosingType,
            envKeys: Set(state.env.keys)
        )
        for key in Array(modifiedSet) {
            if key.hasPrefix("self.") {
                let bare = String(key.dropFirst(5))
                if !state.localShadowed.contains(bare) { modifiedSet.insert(bare) }
            } else if !state.localShadowed.contains(key), state.env["self.\(key)"] != nil {
                modifiedSet.insert("self.\(key)")
            }
        }
        let modified = modifiedSet.intersection(state.env.keys).sorted()
        let stepEnv = havoc(modified, from: state.env, localShadowed: state.localShadowed, suffix: "loop")
        let stepInv = try lowerBoolCondition(
            invExpr,
            in: .init(
                env: stepEnv,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: "true",
                checkTraps: false,
                depth: depth + 1,
                inSpecClause: true
            ),
            context: "#loopInvariant"
        )
        let stepCond = try lowerConditions(
            whileStmt.conditions,
            in: .init(
                env: stepEnv,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: stepInv,
                checkTraps: !mayTrap,
                depth: depth + 1
            )
        )
        let loopStepGuard = BitVecVCGen.smtAnd([stepInv, stepCond])

        let entryRank = try lowerLoopRank(
            decreasesExpr,
            in: .init(
                env: stepEnv,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: loopStepGuard,
                checkTraps: false,
                depth: depth + 1
            ),
            checkNonNegative: true
        )

        // G3 (`a14_loop_shadow_mirror`): preserve `state.localShadowed` inside loop body!
        let bodyExits = try execBlock(
            remainingBody,
            states: [.init(env: stepEnv, pathCond: loopStepGuard, returned: nil, localShadowed: state.localShadowed)],
            asReturn: false,
            depth: depth + 1
        )
        var earlyReturns: [BitVecVCGen.ExecState] = []
        for exit in bodyExits {
            if exit.returned != nil { earlyReturns.append(exit); continue }
            let exitCtx = BitVecVCGen.LowerContext(
                env: exit.env,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: exit.pathCond,
                checkTraps: false,
                depth: depth + 1,
                inSpecClause: true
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

        let afterEnv = havoc(modified, from: state.env, localShadowed: state.localShadowed, suffix: "after")
        let afterInv = try lowerBoolCondition(
            invExpr,
            in: .init(
                env: afterEnv,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: state.pathCond,
                checkTraps: false,
                depth: depth + 1
            ),
            context: "#loopInvariant"
        )
        let afterCond = try lowerConditions(
            whileStmt.conditions,
            in: .init(
                env: afterEnv,
                oldEnv: initialValues,
                enclosingType: contract.enclosingType,
                pathCond: BitVecVCGen.smtAnd([state.pathCond, afterInv]),
                checkTraps: !mayTrap,
                depth: depth + 1
            )
        )
        // G3 (`a15_after_loop_shadow_lost`): preserve `state.localShadowed` after loop exit!
        return earlyReturns + [
            .init(
                env: afterEnv,
                pathCond: BitVecVCGen.smtAnd([state.pathCond, afterInv, "(not \(afterCond))"]),
                returned: nil,
                localShadowed: state.localShadowed
            )
        ]
    }

    private mutating func havoc(
        _ names: [String],
        from base: [String: BitVecVCGen.TypedTerm],
        localShadowed: Set<String>,
        suffix: String
    ) -> [String: BitVecVCGen.TypedTerm] {
        var out = base
        // Share one fresh symbol between `self.f` and its UNSHADOWED alias `f` so they remain equal (G3)!
        var pairFresh: [String: BitVecVCGen.TypedTerm] = [:]
        for name in names {
            guard let existing = base[name] else { continue }
            let canonical = name.hasPrefix("self.") ? String(name.dropFirst(5)) : name
            let isFieldAlias =
                !localShadowed.contains(canonical)
                && ((name.hasPrefix("self.") && base[canonical] != nil)
                    || (!name.hasPrefix("self.") && base["self.\(name)"] != nil))
            if isFieldAlias, let shared = pairFresh[canonical] {
                out[name] = shared
                continue
            }
            let term = freshHavocTerm(prefix: "\(name)_\(suffix)", type: existing.type)
            out[name] = term
            if isFieldAlias { pairFresh[canonical] = term }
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

    private static func assignedTargets(
        in items: CodeBlockItemListSyntax,
        catalog: VerificationCatalog,
        enclosingType: String?,
        envKeys: Set<String>
    ) -> Set<String> {
        final class Collector: SyntaxVisitor {
            let catalog: VerificationCatalog
            let enclosingType: String?
            let envKeys: Set<String>
            var names: Set<String> = []

            init(catalog: VerificationCatalog, enclosingType: String?, envKeys: Set<String>) {
                self.catalog = catalog
                self.enclosingType = enclosingType
                self.envKeys = envKeys
                super.init(viewMode: .sourceAccurate)
            }

            private func recordLHS(_ expr: ExprSyntax) {
                if let ident = expr.as(DeclReferenceExprSyntax.self)?.baseName.text {
                    names.insert(ident)
                } else if let member = expr.as(MemberAccessExprSyntax.self) {
                    let base = member.base?.trimmedDescription ?? ""
                    let prop = member.declName.baseName.text
                    if !base.isEmpty { names.insert("\(base).\(prop)") }
                } else if let sub = expr.as(SubscriptCallExprSyntax.self) {
                    let base = sub.calledExpression.trimmedDescription
                    if !base.isEmpty { names.insert(base) }
                }
            }

            private func havocStructFields(prefix: String) {
                for key in envKeys where key.hasPrefix("\(prefix).") {
                    names.insert(key)
                }
            }

            override func visit(_ node: InOutExprSyntax) -> SyntaxVisitorContinueKind {
                // RT-FV4: any `&x` / `&self.x` / `&s.field` inside a loop mutates that target!
                recordLHS(node.expression)
                return .visitChildren
            }

            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                // RT-FV3: mutating method calls inside a loop mutate `self.*` (or receiver `s.*`)!
                if let member = node.calledExpression.as(MemberAccessExprSyntax.self) {
                    let base = member.base?.trimmedDescription ?? ""
                    let methodName = member.declName.baseName.text
                    let argLabels = node.arguments.map { $0.label?.text ?? "_" }
                    if base == "self" {
                        if let target = catalog.lookup(
                            callee: methodName,
                            labels: argLabels,
                            enclosingType: enclosingType
                        ) {
                            if target.memberKind == .mutatingMethod { havocStructFields(prefix: "self") }
                        } else {
                            havocStructFields(prefix: "self")
                        }
                    } else if !base.isEmpty {
                        havocStructFields(prefix: base)
                    }
                } else if let ref = node.calledExpression.as(DeclReferenceExprSyntax.self) {
                    let argLabels = node.arguments.map { $0.label?.text ?? "_" }
                    if let target = catalog.lookup(
                        callee: ref.baseName.text,
                        labels: argLabels,
                        enclosingType: enclosingType
                    ), target.memberKind == .mutatingMethod {
                        havocStructFields(prefix: "self")
                    }
                }
                return .visitChildren
            }

            override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
                let elems = Array(node.elements)
                if elems.count >= 3,
                    elems[1].is(AssignmentExprSyntax.self)
                        || (elems[1].as(BinaryOperatorExprSyntax.self)?.operator.text.hasSuffix("=") == true)
                {
                    recordLHS(elems[0])
                }
                return .visitChildren
            }

            override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
                let op = node.operator.trimmedDescription
                if op == "=" || (op.hasSuffix("=") && !["==", "!=", "<=", ">="].contains(op)) {
                    recordLHS(node.leftOperand)
                }
                return .visitChildren
            }
        }
        let collector = Collector(catalog: catalog, enclosingType: enclosingType, envKeys: envKeys)
        collector.walk(items)
        return collector.names
    }
}
