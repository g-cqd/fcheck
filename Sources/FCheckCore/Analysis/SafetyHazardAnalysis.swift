internal import ProjectModel
internal import SwiftParser
internal import SwiftSyntax

/// Static safety and concurrency hazard checks ported from `al` Waves 118–121:
/// - `unguarded-fp-to-int-cast` (`FpCastGuard`: unguarded `Float`/`Double` → integer conversions + IEEE `2^63`/`2^64` round-up UB)
/// - `nan-comparison` (`== .nan` / `!= .nan` IEEE-754 bug)
/// - `invalid-shift-or-div` (constant `/ 0`, `% 0`, `Int*.min / -1`, and out-of-width `<<` / `>>`)
/// - `lock-held-across-await` (`await` inside `withLock { ... }` or between `lock()` and `unlock()`)
public enum SafetyHazardAnalysis {
    /// Analyzes raw Swift sources and emits ``Finding`` values with each rule's default severity.
    public static func analyze(sources: [(path: String, source: String)]) -> [Finding] {
        var out: [Finding] = []
        for entry in sources {
            guard case .parsed(let tree) = SafeSwiftParser.parse(source: entry.source) else { continue }
            let converter = SourceLocationConverter(fileName: entry.path, tree: tree)
            let visitor = HazardVisitor(path: entry.path, converter: converter)
            visitor.walk(tree)
            out.append(contentsOf: visitor.findings)
        }
        return out.sorted(by: Finding.ordered)
    }

    private final class HazardVisitor: SyntaxVisitor {
        private static let intConstructors: [String: (bits: Int, signed: Bool)] = [
            "Int": (64, true), "Int64": (64, true), "Int32": (32, true),
            "Int16": (16, true), "Int8": (8, true),
            "UInt": (64, false), "UInt64": (64, false), "UInt32": (32, false),
            "UInt16": (16, false), "UInt8": (8, false),
        ]
        private static let floatTypes: Set<String> = [
            "Double", "Float", "Float16", "Float32", "Float64", "CGFloat",
        ]
        private static let lockClosures: Set<String> = [
            "withLock", "withLockUnchecked", "withLockIfAvailable",
        ]
        private static let safeCastLabels: Set<String> = [
            "exactly", "clamping", "bitPattern", "truncatingIfNeeded",
        ]

        let path: String
        let converter: SourceLocationConverter
        var findings: [Finding] = []

        private struct FunctionScope {
            var name: String = "<top-level>"
            var floatVars: Set<String> = []
            var intVarBits: [String: Int] = [:]
            var guardedFloatVars: Set<String> = []
            var hasBadRoundingGuardVars: Set<String> = []
            var hasFiniteGuard = false
        }

        private var typeScope: [String] = []
        private var scopeStack: [FunctionScope] = [FunctionScope()]
        private var lockClosureDepth = 0
        private var lockClosureName: String = ""
        private var savedLockDepthStack: [(depth: Int, name: String)] = []

        private var currentFunction: String { scopeStack.last?.name ?? "<top-level>" }
        private var floatVars: Set<String> {
            get { scopeStack[scopeStack.count - 1].floatVars }
            set { scopeStack[scopeStack.count - 1].floatVars = newValue }
        }
        private var intVarBits: [String: Int] {
            get { scopeStack[scopeStack.count - 1].intVarBits }
            set { scopeStack[scopeStack.count - 1].intVarBits = newValue }
        }
        private var guardedFloatVars: Set<String> {
            get { scopeStack[scopeStack.count - 1].guardedFloatVars }
            set { scopeStack[scopeStack.count - 1].guardedFloatVars = newValue }
        }
        private var hasBadRoundingGuardVars: Set<String> {
            get { scopeStack[scopeStack.count - 1].hasBadRoundingGuardVars }
            set { scopeStack[scopeStack.count - 1].hasBadRoundingGuardVars = newValue }
        }
        private var functionHasFiniteGuard: Bool {
            get { scopeStack[scopeStack.count - 1].hasFiniteGuard }
            set { scopeStack[scopeStack.count - 1].hasFiniteGuard = newValue }
        }

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        // MARK: - Type Scopes

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: StructDeclSyntax) { typeScope.removeLast() }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: ClassDeclSyntax) { typeScope.removeLast() }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: EnumDeclSyntax) { typeScope.removeLast() }

        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: ActorDeclSyntax) { typeScope.removeLast() }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.extendedType.trimmedDescription)
            return .visitChildren
        }
        override func visitPost(_ node: ExtensionDeclSyntax) { typeScope.removeLast() }

        // MARK: - Function & Initializer Scopes

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            let prefix = typeScope.isEmpty ? "" : typeScope.joined(separator: ".") + "."
            let labels = node.signature.parameterClause.parameters.map { "\($0.firstName.text):" }.joined()
            pushFunctionScope(
                name: "\(prefix)\(node.name.text)(\(labels))",
                parameters: node.signature.parameterClause.parameters,
                body: node.body
            )
            if let body = node.body { checkManualLockAcrossAwait(in: body.statements) }
            return .visitChildren
        }

        override func visitPost(_ node: FunctionDeclSyntax) {
            if scopeStack.count > 1 { scopeStack.removeLast() }
        }

        override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
            let prefix = typeScope.isEmpty ? "" : typeScope.joined(separator: ".") + "."
            pushFunctionScope(
                name: "\(prefix)init()",
                parameters: node.signature.parameterClause.parameters,
                body: node.body
            )
            if let body = node.body { checkManualLockAcrossAwait(in: body.statements) }
            return .visitChildren
        }

        override func visitPost(_ node: InitializerDeclSyntax) {
            if scopeStack.count > 1 { scopeStack.removeLast() }
        }

        private func pushFunctionScope(
            name: String,
            parameters: FunctionParameterListSyntax,
            body: CodeBlockSyntax?
        ) {
            scopeStack.append(FunctionScope(name: name))
            for param in parameters {
                let paramName = param.secondName?.text ?? param.firstName.text
                let ty = cleanTypeName(param.type.trimmedDescription)
                if Self.floatTypes.contains(ty) {
                    floatVars.insert(paramName)
                } else if let info = Self.intConstructors[ty] {
                    intVarBits[paramName] = info.bits
                }
            }
            if let body {
                prescanBodyGuards(body)
            }
        }

        private func prescanBodyGuards(_ body: CodeBlockSyntax) {
            let text = body.trimmedDescription
            if text.contains(".isFinite") || text.contains("CheckedFloatCast") {
                functionHasFiniteGuard = true
            }
            // Detect IEEE-754 rounding-up upper-bound checks such as `x <= Double(Int64.max)`,
            // `x <= 9223372036854775807.0`, `x <= Double(UInt64.max)`, `x <= Float(Int32.max)`.
            var stack: [Syntax] = [Syntax(body)]
            while let node = stack.popLast() {
                if let seq = node.as(SequenceExprSyntax.self) {
                    let elems = Array(seq.elements)
                    for i in stride(from: 1, to: elems.count - 1, by: 2)
                    where elems[i].trimmedDescription == "<=" {
                        if let name = elems[i - 1].as(DeclReferenceExprSyntax.self)?.baseName.text,
                            isRoundingUpUpperBound(elems[i + 1])
                        {
                            hasBadRoundingGuardVars.insert(name)
                        }
                    }
                }
                if let member = node.as(MemberAccessExprSyntax.self),
                    member.declName.baseName.text == "isFinite",
                    let base = member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text
                {
                    guardedFloatVars.insert(base)
                }
                for child in node.children(viewMode: .sourceAccurate) {
                    stack.append(child)
                }
            }
        }

        private func isRoundingUpUpperBound(_ expr: ExprSyntax) -> Bool {
            let text = expr.trimmedDescription.replacing("_", with: "")
            let badPatterns = [
                "Double(Int64.max)", "Double(Int.max)", "Double(UInt64.max)", "Double(UInt.max)",
                "Float(Int64.max)", "Float(Int.max)", "Float(UInt64.max)", "Float(UInt.max)",
                "Float(Int32.max)", "Float(UInt32.max)",
                "9223372036854775807.0", "18446744073709551615.0",
            ]
            return badPatterns.contains(where: { text.contains($0) })
        }

        // MARK: - Local Bindings (Track Float & Typed Int Locals)

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            for binding in node.bindings {
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
                if let typeAnn = binding.typeAnnotation {
                    let ty = cleanTypeName(typeAnn.type.trimmedDescription)
                    if Self.floatTypes.contains(ty) {
                        floatVars.insert(name)
                    } else if let info = Self.intConstructors[ty] {
                        intVarBits[name] = info.bits
                    }
                } else if let initExpr = binding.initializer?.value, isFloatExpr(initExpr) {
                    floatVars.insert(name)
                }
            }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            // A nested closure inside `withLock { ... }` (such as `Task { await ... }` or `Task.detached { ... }`)
            // executes asynchronously / outside the lock scope; suspend the outer lock context while still
            // checking all hazards (including any inner lock held across await) inside the closure.
            savedLockDepthStack.append((lockClosureDepth, lockClosureName))
            lockClosureDepth = 0
            lockClosureName = ""
            return .visitChildren
        }

        override func visitPost(_ node: ClosureExprSyntax) {
            if let prev = savedLockDepthStack.popLast() {
                lockClosureDepth = prev.depth
                lockClosureName = prev.name
            }
        }

        // MARK: - Rule 1 (`unguarded-fp-to-int-cast`) & Rule 4 (`lock-held-across-await` closure)

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            // Track lock closures (`withLock { ... }`) for `lock-held-across-await`.
            // Walk the lock closure's `.statements` directly so direct `await` (including inside
            // `if`/`for`/`while`/`do`/`switch`) is caught while nested closures (`Task { await ... }`)
            // hit `visit(_: ClosureExprSyntax)` and suspend the outer lock context.
            if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
                Self.lockClosures.contains(member.declName.baseName.text)
            {
                let prevName = lockClosureName
                lockClosureName = member.base?.trimmedDescription ?? member.declName.baseName.text
                lockClosureDepth += 1
                if let trailing = node.trailingClosure {
                    walk(trailing.statements)
                }
                for arg in node.arguments {
                    if let closure = arg.expression.as(ClosureExprSyntax.self) {
                        walk(closure.statements)
                    } else {
                        walk(arg)
                    }
                }
                lockClosureDepth -= 1
                lockClosureName = prevName
                return .skipChildren
            }

            // Check `Int(x)`, `Int64(x)`, `UInt32(x)`, etc. on floating-point expressions.
            let callee = node.calledExpression.trimmedDescription
            if Self.intConstructors[callee] != nil,
                node.arguments.count == 1,
                let arg = node.arguments.first
            {
                let label = arg.label?.text ?? ""
                if !Self.safeCastLabels.contains(label), isFloatExpr(arg.expression) {
                    let baseIdent = extractBaseIdent(arg.expression)
                    let badRounding = baseIdent.map { hasBadRoundingGuardVars.contains($0) } ?? false
                    let isGuarded =
                        !badRounding
                        && (functionHasFiniteGuard
                            || (baseIdent.map { guardedFloatVars.contains($0) } ?? false)
                            || isClampedExpression(arg.expression))
                    if !isGuarded {
                        let loc = converter.location(for: node.positionAfterSkippingLeadingTrivia)
                        let why =
                            badRounding
                            ? "its upper-bound check uses an IEEE-754 value that rounds up past `\(callee).max` and still traps"
                            : "no finiteness (`isFinite`) or `CheckedFloatCast` guard protects against `NaN`, `±∞`, or out-of-range traps"
                        emit(
                            rule: .unguardedFpToIntCast,
                            line: loc.line,
                            column: loc.column,
                            member: callee,
                            message: "`\(node.trimmedDescription)` converts floating-point input to `\(callee)`: \(why)"
                        )
                    }
                }
            }
            return .visitChildren
        }

        override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind {
            if lockClosureDepth > 0 {
                let loc = converter.location(for: node.positionAfterSkippingLeadingTrivia)
                emit(
                    rule: .lockHeldAcrossAwait,
                    line: loc.line,
                    column: loc.column,
                    member: lockClosureName,
                    message:
                        "`await \(node.expression.trimmedDescription)` executes inside `withLock` on `\(lockClosureName)`; release the lock before awaiting to avoid thread-pool deadlock"
                )
            }
            return .visitChildren
        }

        // MARK: - Rule 2 (`nan-comparison`) & Rule 3 (`invalid-shift-or-div`)

        override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
            let elems = Array(node.elements)
            guard elems.count >= 3 else { return .visitChildren }
            for i in stride(from: 1, to: elems.count - 1, by: 2) {
                let op = elems[i].trimmedDescription
                checkBinaryHazard(op: op, lhs: elems[i - 1], rhs: elems[i + 1], anchor: Syntax(elems[i]))
            }
            return .visitChildren
        }

        override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
            checkBinaryHazard(
                op: node.operator.trimmedDescription,
                lhs: node.leftOperand,
                rhs: node.rightOperand,
                anchor: Syntax(node.operator)
            )
            return .visitChildren
        }

        private func checkBinaryHazard(op: String, lhs: ExprSyntax, rhs: ExprSyntax, anchor: Syntax) {
            let loc = converter.location(for: anchor.positionAfterSkippingLeadingTrivia)
            if op == "==" || op == "!=" {
                if isNaNExpr(lhs) || isNaNExpr(rhs) {
                    emit(
                        rule: .nanComparison,
                        line: loc.line,
                        column: loc.column,
                        member: ".nan",
                        message:
                            "direct `\(op)` comparison with `.nan` is always \(op == "==" ? "false" : "true") under IEEE-754; use `.isNaN`"
                    )
                }
                return
            }
            if op == "/" || op == "%" {
                if let rVal = constantInt(rhs), rVal == 0 {
                    emit(
                        rule: .invalidShiftOrDiv,
                        line: loc.line,
                        column: loc.column,
                        member: op,
                        message: "constant `\(op) 0` traps unconditionally at runtime"
                    )
                    return
                }
                if let rVal = constantInt(rhs), rVal == -1, isSignedMinExpr(lhs) {
                    emit(
                        rule: .invalidShiftOrDiv,
                        line: loc.line,
                        column: loc.column,
                        member: op,
                        message:
                            "signed minimum `\(lhs.trimmedDescription) \(op) -1` overflows and traps at runtime"
                    )
                }
                return
            }
            if op == "<<" || op == ">>" {
                guard let shift = constantInt(rhs) else { return }
                let width = inferredIntBits(lhs) ?? 64
                if shift < 0 || shift >= width {
                    emit(
                        rule: .invalidShiftOrDiv,
                        line: loc.line,
                        column: loc.column,
                        member: op,
                        message:
                            "shift `\(lhs.trimmedDescription) \(op) \(shift)` is outside `0 ..< \(width)` for \(width)-bit integer"
                    )
                }
            }
        }

        // MARK: - Manual `lock.lock()` ... `await` ... `lock.unlock()` Detection

        private func checkManualLockAcrossAwait(in statements: CodeBlockItemListSyntax) {
            var heldLocks: [String] = []
            for item in statements {
                let text = item.trimmedDescription
                if let lockName = matchLockCall(item, method: "lock") {
                    heldLocks.append(lockName)
                    continue
                }
                if let lockName = matchLockCall(item, method: "unlock") {
                    heldLocks.removeAll { $0 == lockName }
                    continue
                }
                if !heldLocks.isEmpty, text.contains("await ") {
                    if let awaitNode = firstAwaitOutsideClosures(in: Syntax(item)) {
                        let loc = converter.location(for: awaitNode.positionAfterSkippingLeadingTrivia)
                        let held = heldLocks.last ?? "lock"
                        emit(
                            rule: .lockHeldAcrossAwait,
                            line: loc.line,
                            column: loc.column,
                            member: held,
                            message:
                                "`await \(awaitNode.expression.trimmedDescription)` executes while `\(held).lock()` is held; unlock before awaiting"
                        )
                    }
                }
            }
        }

        private func matchLockCall(_ item: CodeBlockItemSyntax, method: String) -> String? {
            let expr: ExprSyntax? =
                if case .expr(let e) = item.item { e } else if case .stmt(let s) = item.item {
                    s.as(ExpressionStmtSyntax.self)?.expression
                } else { nil }
            guard let call = expr?.as(FunctionCallExprSyntax.self),
                call.arguments.isEmpty,
                let member = call.calledExpression.as(MemberAccessExprSyntax.self),
                member.declName.baseName.text == method,
                let base = member.base?.trimmedDescription,
                !base.isEmpty
            else { return nil }
            return base
        }

        private func firstAwaitOutsideClosures(in root: Syntax) -> AwaitExprSyntax? {
            var stack: [Syntax] = [root]
            while let node = stack.popLast() {
                if node.is(ClosureExprSyntax.self) { continue }
                if let awaitExpr = node.as(AwaitExprSyntax.self) { return awaitExpr }
                for child in node.children(viewMode: .sourceAccurate).reversed() {
                    stack.append(child)
                }
            }
            return nil
        }

        // MARK: - Helpers

        private func emit(rule: RuleID, line: Int, column: Int, member: String, message: String) {
            findings.append(
                Finding(
                    rule: rule,
                    severity: rule.defaultSeverity,
                    path: path,
                    line: line,
                    column: column,
                    function: currentFunction,
                    member: member,
                    message: message
                )
            )
        }

        private func cleanTypeName(_ raw: String) -> String {
            var s = trimSpaces(raw)
            for prefix in ["inout ", "borrowing ", "consuming "] where s.hasPrefix(prefix) {
                s = trimSpaces(String(s.dropFirst(prefix.count)))
            }
            if s.hasPrefix("Swift.") { s = String(s.dropFirst(6)) }
            return s
        }

        private func isFloatExpr(_ rawExpr: ExprSyntax) -> Bool {
            var expr = rawExpr
            while let tuple = expr.as(TupleExprSyntax.self), tuple.elements.count == 1,
                let inner = tuple.elements.first?.expression
            {
                expr = inner
            }
            if expr.is(FloatLiteralExprSyntax.self) { return true }
            if let ref = expr.as(DeclReferenceExprSyntax.self) { return floatVars.contains(ref.baseName.text) }
            if let call = expr.as(FunctionCallExprSyntax.self) {
                let callee = call.calledExpression.trimmedDescription
                if Self.floatTypes.contains(callee) { return true }
                if let member = call.calledExpression.as(MemberAccessExprSyntax.self) {
                    let fn = member.declName.baseName.text
                    if ["rounded", "squareRoot", "truncatingRemainder"].contains(fn) { return true }
                    if let base = member.base, isFloatExpr(base) { return true }
                }
                if ["floor", "ceil", "round", "trunc", "abs", "min", "max"].contains(callee) {
                    return call.arguments.contains { isFloatExpr($0.expression) }
                }
            }
            if let seq = expr.as(SequenceExprSyntax.self) {
                return seq.elements.contains { isFloatExpr($0) }
            }
            if let infix = expr.as(InfixOperatorExprSyntax.self) {
                return isFloatExpr(infix.leftOperand) || isFloatExpr(infix.rightOperand)
            }
            return false
        }

        private func isClampedExpression(_ expr: ExprSyntax) -> Bool {
            let text = expr.trimmedDescription
            return (text.contains("min(") && text.contains("max(")) || text.contains("CheckedFloatCast")
        }

        private func extractBaseIdent(_ expr: ExprSyntax) -> String? {
            if let ref = expr.as(DeclReferenceExprSyntax.self) { return ref.baseName.text }
            if let call = expr.as(FunctionCallExprSyntax.self),
                let member = call.calledExpression.as(MemberAccessExprSyntax.self),
                let base = member.base
            {
                return extractBaseIdent(base)
            }
            return nil
        }

        private func isNaNExpr(_ expr: ExprSyntax) -> Bool {
            guard let member = expr.as(MemberAccessExprSyntax.self) else { return false }
            let name = member.declName.baseName.text
            guard name == "nan" || name == "signalingNaN" else { return false }
            guard let base = member.base?.trimmedDescription else { return true }
            return Self.floatTypes.contains(base)
        }

        private func isSignedMinExpr(_ expr: ExprSyntax) -> Bool {
            guard let member = expr.as(MemberAccessExprSyntax.self),
                member.declName.baseName.text == "min",
                let base = member.base?.trimmedDescription,
                let info = Self.intConstructors[base]
            else { return false }
            return info.signed
        }

        private func inferredIntBits(_ expr: ExprSyntax) -> Int? {
            if let ref = expr.as(DeclReferenceExprSyntax.self) { return intVarBits[ref.baseName.text] }
            if let call = expr.as(FunctionCallExprSyntax.self),
                let info = Self.intConstructors[call.calledExpression.trimmedDescription]
            {
                return info.bits
            }
            return nil
        }

        private func constantInt(_ rawExpr: ExprSyntax) -> Int64? {
            var expr = rawExpr
            while let tuple = expr.as(TupleExprSyntax.self), tuple.elements.count == 1,
                let inner = tuple.elements.first?.expression
            {
                expr = inner
            }
            if let lit = expr.as(IntegerLiteralExprSyntax.self) {
                return Int64(lit.literal.text.replacing("_", with: ""))
            }
            if let pre = expr.as(PrefixOperatorExprSyntax.self),
                pre.operator.text == "-",
                let lit = pre.expression.as(IntegerLiteralExprSyntax.self),
                let mag = Int64(lit.literal.text.replacing("_", with: ""))
            {
                return -mag
            }
            return nil
        }
    }
}
