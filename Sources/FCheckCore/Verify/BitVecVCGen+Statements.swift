internal import SwiftSyntax

extension BitVecVCGen.Builder {
    mutating func execBlock(
        _ items: CodeBlockItemListSyntax,
        states: [BitVecVCGen.ExecState],
        asReturn: Bool,
        depth: Int
    ) throws(VCGenError) -> [BitVecVCGen.ExecState] {
        guard BitVecVCGen.canDescendDepth(depth: depth, maxDepth: Self.maxDepth + 1) else {
            throw .unsupported("nesting depth exceeded \(Self.maxDepth) in `\(functionName)`")
        }
        // F06 & RT-FV2: execute per entry state so each path restores its OWN outer `env`
        // AND `localShadowed` bindings on block exit (preventing `localShadowed` leakage!).
        let list = Array(items)
        var allFinished: [BitVecVCGen.ExecState] = []
        var allActive: [BitVecVCGen.ExecState] = []
        for entryState in states {
            if entryState.returned != nil {
                allFinished.append(entryState)
                continue
            }
            var declaredInBlock: Set<String> = []
            var current = [entryState]
            for (index, item) in list.enumerated() {
                if allActive.count + allFinished.count + current.count > Self.maxPaths {
                    throw .unsupported("path explosion in `\(functionName)` (> \(Self.maxPaths) paths)")
                }
                if case .decl(let decl) = item.item, let varDecl = decl.as(VariableDeclSyntax.self) {
                    for binding in varDecl.bindings {
                        if let pattern = binding.pattern.as(IdentifierPatternSyntax.self) {
                            declaredInBlock.insert(pattern.identifier.text)
                        }
                    }
                }
                let isLast = index == list.count - 1
                var next: [BitVecVCGen.ExecState] = []
                for state in current {
                    if state.returned != nil {
                        allFinished.append(state)
                        continue
                    }
                    for s in try execItem(item, state: state, isLast: isLast && asReturn, depth: depth + 1) {
                        if s.returned != nil { allFinished.append(s) } else { next.append(s) }
                    }
                }
                current = next
            }
            if depth > 0 && !declaredInBlock.isEmpty {
                for idx in current.indices {
                    for localName in declaredInBlock {
                        let wasShadowed = entryState.localShadowed.contains(localName)
                        if !wasShadowed, let currentField = current[idx].env["self.\(localName)"] {
                            // G3 (`a11_stale_unqualified_after_block`): if outer `localName` was an
                            // unshadowed `self` field, restore it to the CURRENT post-block `self.<f>`,
                            // NEVER the stale pre-block value!
                            current[idx].env[localName] = currentField
                        } else if let prev = entryState.env[localName] {
                            current[idx].env[localName] = prev
                        } else {
                            current[idx].env.removeValue(forKey: localName)
                        }
                        if wasShadowed {
                            current[idx].localShadowed.insert(localName)
                        } else {
                            current[idx].localShadowed.remove(localName)
                        }
                    }
                }
            }
            allActive.append(contentsOf: current)
        }
        return allFinished + allActive
    }

    mutating func drainCallAssumptions(into state: inout BitVecVCGen.ExecState) {
        if !callAssumptions.isEmpty {
            let guarded = callAssumptions.map { item -> String in
                item.pathCond == "true" ? item.condition : "(=> \(item.pathCond) \(item.condition))"
            }
            state.pathCond = BitVecVCGen.smtAnd([state.pathCond] + guarded)
            callAssumptions.removeAll(keepingCapacity: true)
        }
        if pendingMutatedSelf, let enc = contract.enclosingType, let structSpec = catalog.structs[enc] {
            for field in structSpec.fields {
                let fresh = freshConst(prefix: "self_\(field.name)_mut", type: field.type)
                state.env["self.\(field.name)"] = fresh
                // Only update unqualified `field.name` if it was NOT shadowed by a local variable
                // (or if unqualified name currently maps to the old field).
                if state.env[field.name] != nil && !state.localShadowed.contains(field.name) {
                    state.env[field.name] = fresh
                }
            }
            pendingMutatedSelf = false
        }
        if !pendingInoutUpdates.isEmpty {
            for update in pendingInoutUpdates {
                let name = update.targetKey
                let fresh = update.freshTerm
                state.env[name] = fresh
                // G3 (`a17_inout_field_alias`): mirror `&x` <-> `self.x` when `x` is an unshadowed field!
                if name.hasPrefix("self.") {
                    let short = String(name.dropFirst(5))
                    if !state.localShadowed.contains(short) && state.env[short] != nil {
                        state.env[short] = fresh
                    }
                } else if !state.localShadowed.contains(name) && state.env["self.\(name)"] != nil {
                    state.env["self.\(name)"] = fresh
                }
            }
            pendingInoutUpdates.removeAll(keepingCapacity: true)
        }
    }

    private func ctx(
        for state: BitVecVCGen.ExecState,
        checkTraps: Bool? = nil,
        depth: Int,
        allowSideEffectingCall: Bool = false,
        inSpecClause: Bool = false
    ) -> BitVecVCGen.LowerContext {
        .init(
            env: state.env,
            oldEnv: initialValues,
            enclosingType: contract.enclosingType,
            pathCond: state.pathCond,
            checkTraps: checkTraps ?? !mayTrap,
            depth: depth,
            allowSideEffectingCall: allowSideEffectingCall,
            inSpecClause: inSpecClause
        )
    }

    private mutating func execItem(
        _ item: CodeBlockItemSyntax,
        state: BitVecVCGen.ExecState,
        isLast: Bool,
        depth: Int
    ) throws(VCGenError) -> [BitVecVCGen.ExecState] {
        switch item.item {
        case .decl(let decl):
            guard let varDecl = decl.as(VariableDeclSyntax.self) else {
                throw .unsupported("unsupported declaration `\(decl.trimmedDescription)` in `\(functionName)`")
            }
            var updated = state
            for binding in varDecl.bindings {
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self),
                    let initializer = binding.initializer
                else {
                    throw .unsupported("unsupported variable binding `\(binding.trimmedDescription)`")
                }
                // G1 (`b5_local_alias_type`): fail closed on unknown or shadowed local type annotations!
                let hintType: SpecType?
                if let typeAnn = binding.typeAnnotation {
                    let spelling = trimSpaces(typeAnn.type.trimmedDescription)
                    if catalog.isBuiltinShadowed(spelling, in: contract.enclosingType) {
                        throw .unsupported("local type `\(spelling)` is shadowed by a user declaration in corpus")
                    }
                    guard let parsed = SpecType.parse(spelling, knownStructs: Set(catalog.structs.keys)) else {
                        throw .unsupported("unsupported local type annotation `\(spelling)` in `\(functionName)`")
                    }
                    hintType = parsed
                } else {
                    hintType = nil
                }
                let val = try lower(
                    BitVecVCGen.foldOperators(initializer.value),
                    in: ctx(for: updated, depth: depth + 1, allowSideEffectingCall: true),
                    expectedType: hintType
                )
                drainCallAssumptions(into: &updated)
                updated.env[pattern.identifier.text] = val
                updated.localShadowed.insert(pattern.identifier.text)
            }
            return [updated]

        case .stmt(let stmt):
            return try execStmt(stmt, state: state, depth: depth + 1)

        case .expr(let rawExpr):
            let expr = BitVecVCGen.foldOperators(rawExpr)
            if let macroExpr = expr.as(MacroExpansionExprSyntax.self) {
                return try execMacroExpr(macroExpr, state: state, depth: depth + 1)
            }
            if let call = expr.as(FunctionCallExprSyntax.self),
                let handled = try execBuiltinAssert(call, state: state, depth: depth + 1)
            {
                return [handled]
            }
            if let ifExpr = expr.as(IfExprSyntax.self) {
                return try execIf(ifExpr, state: state, asReturn: isLast && returnType != .void, depth: depth + 1)
            }
            if let infix = expr.as(InfixOperatorExprSyntax.self),
                let assigned = try execAssignment(
                    lhs: infix.leftOperand,
                    op: infix.operator.trimmedDescription,
                    rhs: infix.rightOperand,
                    state: state,
                    depth: depth + 1
                )
            {
                return [assigned]
            }
            if let seq = expr.as(SequenceExprSyntax.self),
                let assigned = try execSequenceAssignment(seq, state: state, depth: depth + 1)
            {
                return [assigned]
            }
            if isLast && returnType != .void && contract.memberKind != .initializer {
                var done = state
                try lowerReturnExpression(expr, into: &done, label: "implicit return", depth: depth + 1)
                return [done]
            }
            throw .unsupported("unsupported statement expression `\(expr.trimmedDescription)` in `\(functionName)`")
        }
    }

    private mutating func lowerReturnExpression(
        _ expr: ExprSyntax,
        into done: inout BitVecVCGen.ExecState,
        label: String,
        depth: Int
    ) throws(VCGenError) {
        let value = try lower(
            expr,
            in: ctx(for: done, depth: depth, allowSideEffectingCall: true),
            expectedType: returnType
        )
        drainCallAssumptions(into: &done)
        guard value.type == returnType else {
            throw .unsupported("\(label) expression type mismatch in `\(functionName)`")
        }
        done.returned = value
    }

    private mutating func execBuiltinAssert(
        _ call: FunctionCallExprSyntax,
        state: BitVecVCGen.ExecState,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.ExecState? {
        let callee = call.calledExpression.trimmedDescription
        guard callee == "precondition" || callee == "assert" else { return nil }
        // F20 & G1 (`a8_member_precondition_shadow`): check global AND enclosing-scope shadowing!
        if catalog.isBuiltinShadowed(callee, in: contract.enclosingType) {
            throw .unsupported("`\(callee)` is shadowed by a user declaration in corpus")
        }
        guard let first = call.arguments.first?.expression else { throw .unsupported("`\(callee)` missing condition") }
        let cond = try lowerBoolCondition(first, in: ctx(for: state, depth: depth + 1), context: callee)
        // F11: `assert(...)` is elided in Swift `-O` release builds and MUST ALWAYS be proved as
        // an obligation (even under `effects: .mayTrap`), never assumed unproved!
        if callee == "assert" || !mayTrap {
            checks.append(
                .init(
                    kind: callee == "assert" ? .proofAssert : .trapFreedom,
                    description: "`\(callee)(\(first.trimmedDescription))` holds",
                    pathCond: state.pathCond,
                    condition: cond
                )
            )
        }
        var next = state
        drainCallAssumptions(into: &next)
        next.pathCond = BitVecVCGen.smtAnd([next.pathCond, cond])
        return next
    }

    private mutating func execMacroExpr(
        _ macro: MacroExpansionExprSyntax,
        state: BitVecVCGen.ExecState,
        depth: Int
    ) throws(VCGenError) -> [BitVecVCGen.ExecState] {
        switch macro.macroName.text {
        case "proofAssert":
            guard let first = macro.arguments.first?.expression else {
                throw .unsupported("`#proofAssert` requires a condition")
            }
            let cond = try lowerAndCheckCondition(
                first,
                kind: .proofAssert,
                description: "`#proofAssert(\(first.trimmedDescription))` holds",
                in: ctx(for: state, checkTraps: false, depth: depth + 1, inSpecClause: true),
                context: "#proofAssert"
            )
            var next = state
            next.pathCond = BitVecVCGen.smtAnd([next.pathCond, cond])
            return [next]
        case "loopInvariant":
            return [state]
        default:
            throw .unsupported("unsupported macro `#\(macro.macroName.text)` in `\(functionName)`")
        }
    }

    private mutating func execStmt(
        _ stmt: StmtSyntax,
        state: BitVecVCGen.ExecState,
        depth: Int
    ) throws(VCGenError) -> [BitVecVCGen.ExecState] {
        if let ret = stmt.as(ReturnStmtSyntax.self) {
            var done = state
            if let expr = ret.expression {
                try lowerReturnExpression(
                    BitVecVCGen.foldOperators(expr),
                    into: &done,
                    label: "return",
                    depth: depth + 1
                )
            } else {
                guard returnType == .void || contract.memberKind == .initializer else {
                    throw .unsupported("empty `return` in non-Void function `\(functionName)`")
                }
                done.returned = .init(smt: "true", type: .void)
            }
            return [done]
        }
        if let guardStmt = stmt.as(GuardStmtSyntax.self) {
            let cond = try lowerConditions(guardStmt.conditions, in: ctx(for: state, depth: depth))
            var passState = state
            passState.pathCond = BitVecVCGen.smtAnd([state.pathCond, cond])
            var failState = state
            failState.pathCond = BitVecVCGen.smtAnd([state.pathCond, "(not \(cond))"])
            let elseResults = try execBlock(
                guardStmt.body.statements,
                states: [failState],
                asReturn: false,
                depth: depth + 1
            )
            for res in elseResults where res.returned == nil {
                throw .unsupported("`guard` else branch must exit via `return` in `\(functionName)`")
            }
            return elseResults + [passState]
        }
        if let whileStmt = stmt.as(WhileStmtSyntax.self) {
            return try execWhile(whileStmt, state: state, depth: depth + 1)
        }
        if let exprStmt = stmt.as(ExpressionStmtSyntax.self), let ifExpr = exprStmt.expression.as(IfExprSyntax.self) {
            return try execIf(ifExpr, state: state, asReturn: false, depth: depth + 1)
        }
        throw .unsupported("unsupported statement `\(stmt.trimmedDescription)` in `\(functionName)`")
    }

    private mutating func execIf(
        _ ifExpr: IfExprSyntax,
        state: BitVecVCGen.ExecState,
        asReturn: Bool,
        depth: Int
    ) throws(VCGenError) -> [BitVecVCGen.ExecState] {
        let cond = try lowerConditions(ifExpr.conditions, in: ctx(for: state, depth: depth))
        var thenState = state
        thenState.pathCond = BitVecVCGen.smtAnd([state.pathCond, cond])
        let thenResults = try execBlock(
            ifExpr.body.statements,
            states: [thenState],
            asReturn: asReturn,
            depth: depth + 1
        )
        var elseState = state
        elseState.pathCond = BitVecVCGen.smtAnd([state.pathCond, "(not \(cond))"])
        let elseResults: [BitVecVCGen.ExecState] =
            switch ifExpr.elseBody {
            case .codeBlock(let block):
                try execBlock(block.statements, states: [elseState], asReturn: asReturn, depth: depth + 1)
            case .ifExpr(let nested): try execIf(nested, state: elseState, asReturn: asReturn, depth: depth + 1)
            case nil: [elseState]
            }
        return thenResults + elseResults
    }

    mutating func lowerBoolCondition(
        _ expr: ExprSyntax,
        in ctx: BitVecVCGen.LowerContext,
        context: String
    ) throws(VCGenError) -> String {
        let term = try lower(BitVecVCGen.foldOperators(expr), in: ctx, expectedType: .bool)
        guard term.type == .bool else { throw .unsupported("\(context) condition must have type Bool") }
        return term.smt
    }

    mutating func lowerConditions(
        _ conditions: ConditionElementListSyntax,
        in ctx: BitVecVCGen.LowerContext
    ) throws(VCGenError) -> String {
        var parts: [String] = []
        for element in conditions {
            guard case .expression(let expr) = element.condition else {
                throw .unsupported("unsupported condition `\(element.trimmedDescription)` in `\(functionName)`")
            }
            parts.append(try lowerBoolCondition(expr, in: ctx.nested(), context: "branch"))
        }
        return BitVecVCGen.smtAnd(parts)
    }

    private mutating func execSequenceAssignment(
        _ seq: SequenceExprSyntax,
        state: BitVecVCGen.ExecState,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.ExecState? {
        let elements = Array(seq.elements)
        guard elements.count >= 3 else { return nil }
        let opText: String
        if elements[1].is(AssignmentExprSyntax.self) {
            opText = "="
        } else if let bin = elements[1].as(BinaryOperatorExprSyntax.self) {
            opText = bin.operator.text
        } else {
            return nil
        }
        let rhsExpr: ExprSyntax =
            elements.count == 3
            ? elements[2]
            : BitVecVCGen.foldOperators(ExprSyntax(SequenceExprSyntax(elements: ExprListSyntax(elements.dropFirst(2)))))
        return try execAssignment(lhs: elements[0], op: opText, rhs: rhsExpr, state: state, depth: depth + 1)
    }

    private static let compoundAssignmentBaseOps: Set<String> = Set(
        "+ - * / % &+ &- &* & | ^ << >> &<< &>>".split(separator: " ").map(String.init)
    )

    private mutating func execAssignment(
        lhs: ExprSyntax,
        op: String,
        rhs: ExprSyntax,
        state: BitVecVCGen.ExecState,
        depth: Int
    ) throws(VCGenError) -> BitVecVCGen.ExecState? {
        let isCompound = op.hasSuffix("=") && Self.compoundAssignmentBaseOps.contains(String(op.dropLast()))
        guard op == "=" || isCompound else { return nil }

        if op == "=", let sub = lhs.as(SubscriptCallExprSyntax.self) {
            var updated = state
            let resolved = try resolveSliceAccess(sub, in: ctx(for: updated, depth: depth + 1))
            let val = try lower(
                BitVecVCGen.foldOperators(rhs),
                in: ctx(for: updated, depth: depth + 1),
                expectedType: resolved.elementType
            )
            drainCallAssumptions(into: &updated)
            guard val.type == resolved.elementType else {
                throw .unsupported("subscript write type mismatch in `\(sub.trimmedDescription)`")
            }
            updated.env[resolved.baseName] = .init(
                smt: "(store \(resolved.slice.smt) \(resolved.index.smt) \(val.smt))",
                type: resolved.slice.type,
                lengthSMT: resolved.lengthSMT
            )
            return updated
        }

        let targetKey: String
        let mirrorKey: String?
        if let ident = lhs.as(DeclReferenceExprSyntax.self)?.baseName.text {
            // G3 (`b7_self_assign`): assigning to `self` directly (`self = o`) mutates all `self.*` fields;
            // fail closed unless handled explicitly so fields are never left stale!
            if ident == "self" {
                throw .unsupported("direct assignment to `self` is unsupported in `\(functionName)`")
            }
            targetKey = ident
            // F06: only mirror unqualified writes to `self.<ident>` when `<ident>` is NOT a local variable!
            let isField =
                contract.memberKind != .freeOrStatic
                && !state.localShadowed.contains(ident)
                && (state.env["self.\(ident)"] != nil
                    || contract.enclosingType.flatMap {
                        catalog.structs[$0]?.fields.contains(where: { $0.name == ident })
                    } == true)
            mirrorKey = isField ? "self.\(ident)" : nil
        } else if let member = lhs.as(MemberAccessExprSyntax.self) {
            let base = member.base?.trimmedDescription ?? ""
            let prop = member.declName.baseName.text
            if base == "self" {
                targetKey = "self.\(prop)"
                mirrorKey = state.localShadowed.contains(prop) ? nil : prop
            } else if state.env["\(base).\(prop)"] != nil {
                // F06/c25: struct parameter field write `s.n = ...`
                targetKey = "\(base).\(prop)"
                mirrorKey = nil
            } else {
                return nil
            }
        } else {
            return nil
        }

        let fieldBaseName = targetKey.hasPrefix("self.") ? String(targetKey.dropFirst(5)) : targetKey
        let expectedFieldType =
            state.env[targetKey]?.type
            ?? contract.enclosingType.flatMap {
                catalog.structs[$0]?.fields.first(where: { $0.name == fieldBaseName })?.type
            }
        var updated = state
        let rhsVal = try lower(
            BitVecVCGen.foldOperators(rhs),
            in: ctx(for: updated, depth: depth + 1, allowSideEffectingCall: op == "="),
            expectedType: expectedFieldType
        )
        drainCallAssumptions(into: &updated)

        if op == "=" {
            if let expected = expectedFieldType, rhsVal.type != expected {
                throw .unsupported("assignment type mismatch for `\(targetKey)`")
            }
            updated.env[targetKey] = rhsVal
            if let mirror = mirrorKey { updated.env[mirror] = rhsVal }
            return updated
        }
        guard let existing = updated.env[targetKey] else {
            throw .unsupported("compound assignment to unknown variable `\(targetKey)` in `\(functionName)`")
        }
        let baseOp = String(op.dropLast())
        if catalog.isBuiltinShadowed(baseOp, in: contract.enclosingType) {
            throw .unsupported("operator `\(baseOp)` is shadowed by a user declaration in corpus")
        }
        let nextVal = try applyBinary(
            op: baseOp,
            lhs: existing,
            rhs: rhsVal,
            pathCond: updated.pathCond,
            checkTraps: !mayTrap
        )
        updated.env[targetKey] = nextVal
        if let mirror = mirrorKey { updated.env[mirror] = nextVal }
        return updated
    }
}
