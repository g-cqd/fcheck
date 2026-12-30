internal import SwiftParser
public import SwiftSyntax

/// A static call-site violation of a callee's `@Spec(requires: ...)` precondition from a non-`@Spec` caller
/// (ported from `al` Wave 119 `PRF-C4`: covers free functions and `struct`/`enum`/`actor`/`class` static methods).
public struct CallSiteViolation: Sendable, Equatable, Codable {
    public let path: String
    public let line: Int
    public let caller: String
    public let callee: String
    public let clause: String
    public let callExpression: String

    public init(
        path: String,
        line: Int,
        caller: String,
        callee: String,
        clause: String,
        callExpression: String
    ) {
        self.path = path
        self.line = line
        self.caller = caller
        self.callee = callee
        self.clause = clause
        self.callExpression = callExpression
    }
}

/// Checks constant/literal call sites in non-`@Spec` Swift functions and methods against callee `@Spec(requires: ...)`.
///
/// `@Spec`-annotated callers are already checked symbolically by ``BitVecVCGen``; this pass closes the
/// blind spot where ordinary callers pass violating constant arguments (e.g. `SafeMath.div(10, 0)` or
/// `clamp(x, lo: 10, hi: 5)`) to verified `@Spec` callees.
public enum CallSitePreconditionAudit {
    /// Audits every non-`@Spec` callable in `sources` against `catalog` using `AemiFormalEngine.checkSMT`.
    public static func audit(
        sources: [(path: String, tree: SourceFileSyntax)],
        catalog: VerificationCatalog
    ) -> [CallSiteViolation] {
        let guardedContracts = catalog.contracts.filter { !$0.requires.isEmpty && $0.isStaticOrTopLevel }
        guard !guardedContracts.isEmpty else { return [] }

        var violations: [CallSiteViolation] = []
        for entry in sources {
            let converter = SourceLocationConverter(fileName: entry.path, tree: entry.tree)
            let walker = CallSiteWalker(path: entry.path, converter: converter, catalog: catalog)
            walker.walk(entry.tree)
            violations.append(contentsOf: walker.violations)
        }
        return violations.sorted { ($0.path, $0.line, $0.callee, $0.clause) < ($1.path, $1.line, $1.callee, $1.clause) }
    }

    private final class CallSiteWalker: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        let catalog: VerificationCatalog
        var typeScope: [String] = []
        var currentCaller: String = "<top-level>"
        var insideSpecCallable = false
        var violations: [CallSiteViolation] = []

        init(path: String, converter: SourceLocationConverter, catalog: VerificationCatalog) {
            self.path = path
            self.converter = converter
            self.catalog = catalog
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: StructDeclSyntax) { typeScope.removeLast() }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: EnumDeclSyntax) { typeScope.removeLast() }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            typeScope.append(node.name.text)
            return .visitChildren
        }
        override func visitPost(_ node: ClassDeclSyntax) { typeScope.removeLast() }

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

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            if hasSpecAttribute(node.attributes) {
                insideSpecCallable = true
                return .skipChildren
            }
            let prefix = typeScope.isEmpty ? "" : typeScope.joined(separator: ".") + "."
            currentCaller = prefix + node.name.text
            insideSpecCallable = false
            return .visitChildren
        }

        override func visitPost(_ node: FunctionDeclSyntax) {
            insideSpecCallable = false
            currentCaller = "<top-level>"
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard !insideSpecCallable else { return .skipChildren }
            checkCall(node)
            return .visitChildren
        }

        private func checkCall(_ call: FunctionCallExprSyntax) {
            let rawCallee = call.calledExpression.trimmedDescription
            let lookupName = rawCallee.hasPrefix("Self.") ? String(rawCallee.dropFirst(5)) : rawCallee
            let args = Array(call.arguments)
            let labels = args.map { $0.label?.text ?? "_" }
            let enclosing = typeScope.isEmpty ? nil : typeScope.joined(separator: ".")

            guard let callee = catalog.lookup(callee: lookupName, labels: labels, enclosingType: enclosing),
                !callee.requires.isEmpty,
                callee.isStaticOrTopLevel,
                callee.parameters.count == args.count,
                callee.parameters.allSatisfy({ $0.type?.isScalar == true && $0.type != .void && !$0.isInout })
            else { return }

            // Collect constant arguments; non-constant args remain free symbolic variables (so we only flag
            // calls whose constant arguments ALREADY contradict `requires` for EVERY possible value of other args!).
            var constantAssignments: [String: String] = [:]
            var hasAnyConstant = false
            for (param, arg) in zip(callee.parameters, args) {
                guard let paramType = param.type else { return }
                if let literal = constantSMT(for: arg.expression, type: paramType) {
                    constantAssignments[param.name] = literal
                    hasAnyConstant = true
                }
            }
            guard hasAnyConstant else { return }

            let loc = converter.location(for: call.positionAfterSkippingLeadingTrivia)
            for clause in callee.requires {
                if let smt = buildRequirementCheckSMT(
                    callee: callee,
                    clause: clause,
                    constants: constantAssignments
                ) {
                    let result = AemiFormalEngine.checkSMT(source: smt)
                    let verdict = trimSpaces(result.output)
                    // If `(constants && clause)` is UNSAT, the call site PROVABLY violates `clause`!
                    if verdict == "unsat" {
                        violations.append(
                            CallSiteViolation(
                                path: path,
                                line: loc.line,
                                caller: currentCaller,
                                callee: callee.qualifiedName,
                                clause: clause,
                                callExpression: call.trimmedDescription
                            )
                        )
                    }
                }
            }
        }

        private func hasSpecAttribute(_ attributes: AttributeListSyntax) -> Bool {
            attributes.contains { elem in
                guard case .attribute(let attr) = elem else { return false }
                let raw = attr.attributeName.trimmedDescription
                let base = raw.split(separator: ".").last.map(String.init) ?? raw
                return base == "Spec"
            }
        }

        private func buildRequirementCheckSMT(
            callee: FunctionContract,
            clause: String,
            constants: [String: String]
        ) -> String? {
            // Synthesize a minimal dummy `@Spec` wrapper whose `requires` conjoins `constants` + `clause`
            // and reuses `BitVecVCGen`'s exact bit-precise `non-vacuity` query!
            var reqClauses: [String] = []
            for param in callee.parameters {
                if let lit = constants[param.name] {
                    reqClauses.append("\(param.name) == \(lit)")
                }
            }
            reqClauses.append(clause)
            let paramDecls = callee.parameters.map { "\($0.name): \($0.typeSpelling)" }.joined(separator: ", ")
            let synthetic = """
                @Spec(requires: [\(reqClauses.map { "\"\($0)\"" }.joined(separator: ", "))])
                func __callsite_check(\(paramDecls)) -> Bool { true }
                """
            guard case .parsed(let tree) = SafeSwiftParser.parse(source: synthetic) else { return nil }
            let scan = SpecScan(path: "<callsite>", source: tree)
            guard let contract = scan.contracts.first else { return nil }
            guard let unit = try? BitVecVCGen.generate(for: contract, catalog: VerificationCatalog()) else {
                return nil
            }
            return unit.obligations.first(where: { $0.kind == .nonVacuity })?.smt2
        }

        private func constantSMT(for rawExpr: ExprSyntax, type: SpecType) -> String? {
            var expr = rawExpr
            while let tuple = expr.as(TupleExprSyntax.self), tuple.elements.count == 1,
                let inner = tuple.elements.first?.expression
            {
                expr = inner
            }
            if type == .bool, let b = expr.as(BooleanLiteralExprSyntax.self) {
                return b.literal.text
            }
            guard case .int = type else { return nil }
            if let lit = expr.as(IntegerLiteralExprSyntax.self) {
                return lit.literal.text
            }
            if let pre = expr.as(PrefixOperatorExprSyntax.self),
                pre.operator.text == "-",
                let lit = pre.expression.as(IntegerLiteralExprSyntax.self)
            {
                return "-\(lit.literal.text)"
            }
            if let member = expr.as(MemberAccessExprSyntax.self),
                let base = member.base?.trimmedDescription,
                SpecType.parse(base) == type
            {
                let name = member.declName.baseName.text
                if name == "min" || name == "max" {
                    return "\(base).\(name)"
                }
            }
            return nil
        }
    }
}
