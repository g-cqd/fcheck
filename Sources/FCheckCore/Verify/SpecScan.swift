public import SwiftSyntax

/// Extracts `@Spec` / `@fc:spec` / `@Pure` contracts and value `struct` `@Invariant` specs from Swift syntax.
public struct SpecScan: Sendable {
    public var contracts: [FunctionContract] = []
    public var structs: [StructSpec] = []
    public var invariants: [(type: String, condition: String, path: String, line: Int)] = []

    public init(path: String, source: SourceFileSyntax) {
        let converter = SourceLocationConverter(fileName: path, tree: source)
        let collector = Collector(path: path, converter: converter)
        collector.walk(source)
        self.structs = collector.structs
        self.invariants = collector.invariants
        self.contracts = Self.resolveStructTypes(collector.contracts, known: Set(collector.structs.map(\.name)))
    }

    /// Combines scanned results from multiple files into a corpus-wide ``VerificationCatalog``.
    public static func catalog(from scans: [SpecScan]) -> VerificationCatalog {
        let structs = scans.flatMap(\.structs)
        let contracts = resolveStructTypes(scans.flatMap(\.contracts), known: Set(structs.map(\.name)))
        return VerificationCatalog(contracts: contracts, structs: structs)
    }

    private static func resolveStructTypes(_ contracts: [FunctionContract], known: Set<String>) -> [FunctionContract] {
        contracts.map { raw in
            var copy = raw
            copy.parameters = raw.parameters.map { p in
                var pCopy = p
                if pCopy.type == nil { pCopy.type = SpecType.parse(p.typeSpelling, knownStructs: known) }
                return pCopy
            }
            if copy.returnType == nil {
                copy.returnType = SpecType.parse(raw.returnTypeSpelling, knownStructs: known)
            }
            return copy
        }
    }

    private final class Collector: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var scope: [String] = []
        var structs: [StructSpec] = []
        var invariants: [(type: String, condition: String, path: String, line: Int)] = []
        var contracts: [FunctionContract] = []

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text)
            let typeName = scope.joined(separator: ".")
            let invs = collectInvariants(
                attributes: node.attributes,
                leadingTrivia: node.leadingTrivia,
                typeName: typeName
            )
            var fields: [StructSpec.Field] = []
            var allScalar = true
            for member in node.memberBlock.members {
                guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
                if varDecl.modifiers.contains(where: {
                    $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
                }) {
                    continue
                }
                for binding in varDecl.bindings where binding.accessorBlock == nil {
                    guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self),
                        let typeAnn = binding.typeAnnotation,
                        let specType = SpecType.parse(typeAnn.type.trimmedDescription),
                        specType.isScalar, specType != .void
                    else { allScalar = false; continue }
                    fields.append(
                        .init(
                            name: pattern.identifier.text,
                            typeSpelling: typeAnn.type.trimmedDescription,
                            type: specType
                        )
                    )
                }
            }
            if allScalar && !fields.isEmpty {
                let loc = converter.location(for: node.positionAfterSkippingLeadingTrivia)
                structs.append(.init(name: typeName, fields: fields, invariants: invs, path: path, line: loc.line))
            }
            return .visitChildren
        }
        override func visitPost(_ node: StructDeclSyntax) { scope.removeLast() }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text)
            _ = collectInvariants(
                attributes: node.attributes,
                leadingTrivia: node.leadingTrivia,
                typeName: scope.joined(separator: ".")
            )
            return .visitChildren
        }
        override func visitPost(_ node: ClassDeclSyntax) { scope.removeLast() }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text); return .visitChildren
        }
        override func visitPost(_ node: EnumDeclSyntax) { scope.removeLast() }

        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.name.text); return .visitChildren
        }
        override func visitPost(_ node: ActorDeclSyntax) { scope.removeLast() }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            scope.append(node.extendedType.trimmedDescription); return .visitChildren
        }
        override func visitPost(_ node: ExtensionDeclSyntax) { scope.removeLast() }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            collectCallable(
                name: node.name.text,
                attributes: node.attributes,
                modifiers: node.modifiers,
                leadingTrivia: node.leadingTrivia,
                parameters: node.signature.parameterClause.parameters,
                returnSpelling: node.signature.returnClause?.type.trimmedDescription ?? "Void",
                isInit: false,
                body: node.body,
                decl: DeclSyntax(node)
            )
            return .skipChildren
        }

        override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
            guard !scope.isEmpty, node.optionalMark == nil else { return .skipChildren }
            collectCallable(
                name: "init",
                attributes: node.attributes,
                modifiers: node.modifiers,
                leadingTrivia: node.leadingTrivia,
                parameters: node.signature.parameterClause.parameters,
                returnSpelling: scope.joined(separator: "."),
                isInit: true,
                body: node.body,
                decl: DeclSyntax(node)
            )
            return .skipChildren
        }

        private func collectInvariants(attributes: AttributeListSyntax, leadingTrivia: Trivia, typeName: String)
            -> [String]
        {
            var out: [String] = []
            for element in attributes {
                guard case .attribute(let attr) = element,
                    isAttribute(attr, named: "Invariant"),
                    case .argumentList(let args) = attr.arguments,
                    let first = args.first,
                    let cond = extractStrings(first.expression).first
                else { continue }
                let loc = converter.location(for: attr.positionAfterSkippingLeadingTrivia)
                invariants.append((typeName, cond, path, loc.line))
                out.append(cond)
            }
            for line in commentLines(in: leadingTrivia) {
                if let clause = directivePayload(line, prefixes: ["@fc:invariant", "@fcheck:invariant"]) {
                    invariants.append((typeName, clause, path, 1))
                    out.append(clause)
                }
            }
            return out
        }

        private func collectCallable(
            name: String,
            attributes: AttributeListSyntax,
            modifiers: DeclModifierListSyntax,
            leadingTrivia: Trivia,
            parameters: FunctionParameterListSyntax,
            returnSpelling: String,
            isInit: Bool,
            body: CodeBlockSyntax?,
            decl: DeclSyntax
        ) {
            let specAttr = attributes.compactMap { elem -> AttributeSyntax? in
                guard case .attribute(let attr) = elem, isAttribute(attr, named: "Spec") else { return nil }
                return attr
            }.first
            let isPure = attributes.contains { elem in
                guard case .attribute(let attr) = elem else { return false }
                return isAttribute(attr, named: "Pure")
            }
            let comment = extractCommentSpec(from: leadingTrivia)
            let hasExplicitSpec = specAttr != nil || comment.present
            guard hasExplicitSpec || isPure else { return }

            var requires = comment.requires
            var ensures = comment.ensures
            var decreases = comment.decreases
            var mayTrap = comment.mayTrap
            var mayDiverge = comment.mayDiverge
            var mayThrow = comment.mayThrow
            if let specAttr, case .argumentList(let args) = specAttr.arguments {
                for arg in args {
                    switch arg.label?.text ?? "" {
                    case "requires": requires += extractStrings(arg.expression)
                    case "ensures": ensures += extractStrings(arg.expression)
                    case "decreases": decreases = extractStrings(arg.expression).first
                    case "effects":
                        let text = arg.expression.trimmedDescription
                        if text.contains("mayTrap") { mayTrap = true }
                        if text.contains("mayDiverge") { mayDiverge = true }
                        if text.contains("mayThrow") { mayThrow = true }
                    default: continue
                    }
                }
            }

            let memberKind: FunctionContract.MemberKind =
                if isInit {
                    .initializer
                } else if scope.isEmpty
                    || modifiers.contains(where: {
                        $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
                    })
                { .freeOrStatic } else if modifiers.contains(where: { $0.name.tokenKind == .keyword(.mutating) }) {
                    .mutatingMethod
                } else { .instanceMethod }

            let params = parameters.map { param -> SpecParameter in
                let label = param.firstName.text
                let attributed = param.type.as(AttributedTypeSyntax.self)
                let baseType = attributed?.baseType.trimmedDescription ?? param.type.trimmedDescription
                return SpecParameter(
                    label: label,
                    name: param.secondName?.text ?? label,
                    typeSpelling: baseType,
                    type: SpecType.parse(baseType),
                    isInout: attributed?.specifiers.trimmedDescription.contains("inout") ?? false
                )
            }
            let labels = params.map { "\($0.label):" }.joined()
            let qualified = (scope + ["\(name)(\(labels))"]).joined(separator: ".")
            let loc = converter.location(
                for: specAttr?.positionAfterSkippingLeadingTrivia ?? decl.positionAfterSkippingLeadingTrivia
            )
            contracts.append(
                FunctionContract(
                    name: name,
                    qualifiedName: qualified,
                    enclosingType: scope.isEmpty ? nil : scope.joined(separator: "."),
                    memberKind: memberKind,
                    path: path,
                    line: loc.line,
                    column: loc.column,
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
                    hasExplicitSpec: hasExplicitSpec,
                    body: body,
                    codeFingerprint: ProofFingerprint.declaration(decl)
                )
            )
        }
    }
}

private struct CommentSpec {
    var present = false
    var requires: [String] = []
    var ensures: [String] = []
    var decreases: String?
    var mayTrap = false
    var mayDiverge = false
    var mayThrow = false
}

private func extractCommentSpec(from trivia: Trivia) -> CommentSpec {
    var spec = CommentSpec()
    for line in commentLines(in: trivia) {
        guard let rest = directivePayload(line, prefixes: ["@fc:spec", "@fcheck:spec"]) else { continue }
        spec.present = true
        if rest.hasPrefix("requires:") {
            let clause = trimSpaces(String(rest.dropFirst(9)))
            if !clause.isEmpty { spec.requires.append(clause) }
        } else if rest.hasPrefix("ensures:") {
            let clause = trimSpaces(String(rest.dropFirst(8)))
            if !clause.isEmpty { spec.ensures.append(clause) }
        } else if rest.hasPrefix("decreases:") {
            spec.decreases = trimSpaces(String(rest.dropFirst(10)))
        } else if rest.hasPrefix("effects:") {
            let clause = String(rest.dropFirst(8))
            if clause.contains("mayTrap") { spec.mayTrap = true }
            if clause.contains("mayDiverge") { spec.mayDiverge = true }
            if clause.contains("mayThrow") { spec.mayThrow = true }
        }
    }
    return spec
}

private func isAttribute(_ attr: AttributeSyntax, named name: String) -> Bool {
    let text = attr.attributeName.trimmedDescription
    return text == name || text.hasSuffix(".\(name)")
}

private func commentLines(in trivia: Trivia) -> [String] {
    trivia.compactMap { piece in
        switch piece {
        case .lineComment(let text), .docLineComment(let text): text
        default: nil
        }
    }
}

private func directivePayload(_ line: String, prefixes: [String]) -> String? {
    let trimmed = line.drop(while: { $0 == "/" || $0 == " " || $0 == "\t" })
    for prefix in prefixes where trimmed.hasPrefix(prefix) {
        let rest = trimSpaces(String(trimmed.dropFirst(prefix.count)))
        if !rest.isEmpty { return rest }
    }
    return nil
}

private func extractStrings(_ expr: ExprSyntax) -> [String] {
    if let literal = expr.as(StringLiteralExprSyntax.self), let text = staticLiteralString(literal) { return [text] }
    if let array = expr.as(ArrayExprSyntax.self) {
        return array.elements.compactMap { $0.expression.as(StringLiteralExprSyntax.self).flatMap(staticLiteralString) }
    }
    return []
}

func staticLiteralString(_ literal: StringLiteralExprSyntax) -> String? {
    var out = ""
    for seg in literal.segments {
        guard case .stringSegment(let part) = seg else { return nil }
        out += part.content.text
    }
    return out
}
