public import SwiftSyntax

/// Extracts `@Spec` contracts and `@Invariant` clauses from a Swift syntax tree.
public struct SpecScan: Sendable {
    public var contracts: [FunctionContract] = []
    public var invariants: [(type: String, condition: String, path: String, line: Int)] = []

    public init(path: String, source: SourceFileSyntax) {
        let converter = SourceLocationConverter(fileName: path, tree: source)
        let visitor = Visitor(path: path, converter: converter)
        visitor.walk(source)
        self.contracts = visitor.contracts
        self.invariants = visitor.invariants
    }

    private final class Visitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var scope: [String] = []
        var contracts: [FunctionContract] = []
        var invariants: [(type: String, condition: String, path: String, line: Int)] = []

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text)
            collectInvariants(on: node.attributes)
            return .visitChildren
        }
        override func visitPost(_ node: StructDeclSyntax) { scope.removeLast() }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text)
            collectInvariants(on: node.attributes)
            return .visitChildren
        }
        override func visitPost(_ node: ClassDeclSyntax) { scope.removeLast() }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text)
            collectInvariants(on: node.attributes)
            return .visitChildren
        }
        override func visitPost(_ node: EnumDeclSyntax) { scope.removeLast() }

        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text)
            collectInvariants(on: node.attributes)
            return .visitChildren
        }
        override func visitPost(_ node: ActorDeclSyntax) { scope.removeLast() }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.extendedType.trimmedDescription)
            return .visitChildren
        }
        override func visitPost(_ node: ExtensionDeclSyntax) { scope.removeLast() }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            var specAttr: AttributeSyntax?
            var isPure = false
            for element in node.attributes {
                guard case .attribute(let attr) = element else { continue }
                let attrName = attr.attributeName.trimmedDescription
                if attrName == "Spec" || attrName.hasSuffix(".Spec") {
                    specAttr = attr
                } else if attrName == "Pure" || attrName.hasSuffix(".Pure") {
                    isPure = true
                }
            }
            guard let specAttr else { return .skipChildren }

            var requires: [String] = []
            var ensures: [String] = []
            var decreases: String?
            var mayTrap = false
            var mayDiverge = false
            var mayThrow = false

            if case .argumentList(let args) = specAttr.arguments {
                for arg in args {
                    let label = arg.label?.text ?? ""
                    switch label {
                    case "requires":
                        requires += Self.extractStrings(arg.expression)
                    case "ensures":
                        ensures += Self.extractStrings(arg.expression)
                    case "decreases":
                        decreases = Self.extractStrings(arg.expression).first
                    case "effects":
                        let text = arg.expression.trimmedDescription
                        if text.contains("mayTrap") { mayTrap = true }
                        if text.contains("mayDiverge") { mayDiverge = true }
                        if text.contains("mayThrow") { mayThrow = true }
                    default:
                        continue
                    }
                }
            }

            let isStatic = node.modifiers.contains {
                $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
            }
            let params: [SpecParameter] = node.signature.parameterClause.parameters.map { param in
                let label = param.firstName.text
                let internalName = param.secondName?.text ?? label
                let isInout: Bool
                let baseType: String
                if let attributed = param.type.as(AttributedTypeSyntax.self) {
                    isInout = attributed.specifiers.trimmedDescription.contains("inout")
                    baseType = attributed.baseType.trimmedDescription
                } else {
                    isInout = false
                    baseType = param.type.trimmedDescription
                }
                return SpecParameter(
                    label: label,
                    name: internalName,
                    typeSpelling: baseType,
                    type: SpecType.parse(baseType),
                    isInout: isInout
                )
            }
            let returnSpelling = node.signature.returnClause?.type.trimmedDescription ?? "Void"
            let labels = params.map { "\($0.label):" }.joined()
            let ownName = "\(node.name.text)(\(labels))"
            let qualified = (scope + [ownName]).joined(separator: ".")
            let loc = converter.location(for: specAttr.positionAfterSkippingLeadingTrivia)
            contracts.append(
                FunctionContract(
                    name: node.name.text,
                    qualifiedName: qualified,
                    path: path,
                    line: loc.line,
                    column: loc.column,
                    isStaticOrTopLevel: scope.isEmpty || isStatic,
                    parameters: params,
                    returnTypeSpelling: returnSpelling,
                    returnType: SpecType.parse(returnSpelling),
                    requires: requires,
                    ensures: ensures,
                    decreases: decreases,
                    mayTrap: mayTrap,
                    mayDiverge: mayDiverge,
                    mayThrow: mayThrow,
                    isPure: isPure,
                    body: node.body,
                    codeFingerprint: ProofFingerprint.declaration(DeclSyntax(node))
                )
            )
            return .skipChildren
        }

        private func collectInvariants(on attributes: AttributeListSyntax) {
            let typeName = scope.joined(separator: ".")
            for element in attributes {
                guard case .attribute(let attr) = element else { continue }
                let attrName = attr.attributeName.trimmedDescription
                guard attrName == "Invariant" || attrName.hasSuffix(".Invariant") else { continue }
                guard case .argumentList(let args) = attr.arguments,
                    let first = args.first,
                    let cond = Self.extractStrings(first.expression).first
                else { continue }
                let loc = converter.location(for: attr.positionAfterSkippingLeadingTrivia)
                invariants.append((typeName, cond, path, loc.line))
            }
        }

        private static func extractStrings(_ expr: ExprSyntax) -> [String] {
            if let literal = expr.as(StringLiteralExprSyntax.self), let text = staticText(literal) {
                return [text]
            }
            if let array = expr.as(ArrayExprSyntax.self) {
                return array.elements.compactMap { elem in
                    elem.expression.as(StringLiteralExprSyntax.self).flatMap(staticText)
                }
            }
            return []
        }

        private static func staticText(_ literal: StringLiteralExprSyntax) -> String? {
            var out = ""
            for seg in literal.segments {
                guard case .stringSegment(let part) = seg else { return nil }
                out += part.content.text
            }
            return out
        }
    }
}
