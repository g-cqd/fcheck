internal import AemiText
public import SwiftSyntax

/// A citation of a formal statement in Swift source: `// @fc:proof <role> <prover>:<name> [-- note]`, in the comments
/// directly before a declaration (doc comments included). The declaration is the code the statement is about.
public struct ProofAnnotation: Sendable, Equatable, Codable {
    /// How the code relates to the statement.
    public enum Role: String, Sendable, Codable, CaseIterable {
        /// The code is the algorithm the statement defines or is about (a Lean `def`, a TLA+ action).
        case realizes
        /// The code makes a hypothesis of the statement true (a check, a control run, a fallback).
        case establishes
        /// The code relies on the statement holding (it narrows, skips, or trusts because of it).
        case relies
        /// The code checks the statement against the implementation (a differential or model test).
        case checked
    }

    public var role: Role
    /// The prover's name as configured: `lean`, `tla`.
    public var prover: String
    /// The statement's qualified name in that prover (`Litmus.Covering.close_exact`, `CredentialRefresh!Safety`).
    public var name: String
    public var note: String?
    public var path: String
    public var line: Int
    public var column: Int
    /// The declaration the annotation is attached to (`Judge.selectionStages(_:)`); nil when it is attached to none.
    public var declaration: String?
    /// Normalized AST token fingerprint of the cited declaration (trivia-insensitive SHA-256).
    public var codeFingerprint: String?

    /// `prover:name`, as configuration and messages write it.
    public var reference: String { "\(prover):\(name)" }

    public init(
        role: Role,
        prover: String,
        name: String,
        note: String? = nil,
        path: String,
        line: Int,
        column: Int,
        declaration: String?,
        codeFingerprint: String? = nil
    ) {
        self.role = role
        self.prover = prover
        self.name = name
        self.note = note
        self.path = path
        self.line = line
        self.column = column
        self.declaration = declaration
        self.codeFingerprint = codeFingerprint
    }

    /// The directive in one comment's text, or nil when it is none. A comment that starts the directive but does not
    /// complete it is `.malformed`, so a typo is reported rather than ignored.
    enum Parsed: Equatable {
        case annotation(role: Role, prover: String, name: String, note: String?)
        case malformed(String)
    }

    static func parse(comment: String) -> Parsed? {
        var text = Substring(comment)
        for prefix in ["///", "//", "/**", "/*"] where text.hasPrefix(prefix) {
            text = text.dropFirst(prefix.count)
            break
        }
        if text.hasSuffix("*/") { text = text.dropLast(2) }
        text = text.drop { $0 == " " || $0 == "\t" }
        let markers = ["@fc:proof", "@fcheck:proof"]
        guard let marker = markers.first(where: { text.hasPrefix($0) }) else { return nil }
        text = text.dropFirst(marker.count)
        guard text.isEmpty || text.first == " " || text.first == "\t" else { return nil }
        var note: String?
        if let range = text.firstRange(of: " -- ") {
            note = String(text[range.upperBound...]).trimmedHorizontalWhitespace
            text = text[..<range.lowerBound]
        }
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard words.count == 2 else {
            return .malformed(
                "expected `@fc:proof <role> <prover>:<name>`, found `\(comment.trimmedHorizontalWhitespace)`"
            )
        }
        guard let role = Role(rawValue: words[0]) else {
            let roles = Role.allCases.map(\.rawValue).joined(separator: ", ")
            return .malformed("unknown role `\(words[0])`; the roles are \(roles)")
        }
        let reference = words[1]
        guard let colon = reference.firstIndex(of: ":"), colon != reference.startIndex,
            reference.index(after: colon) != reference.endIndex
        else {
            return .malformed("expected `<prover>:<name>`, found `\(reference)`")
        }
        return .annotation(
            role: role,
            prover: String(reference[..<colon]),
            name: String(reference[reference.index(after: colon)...]),
            note: note
        )
    }
}

/// Every proof annotation of a file: the ones attached to a declaration, and the ones attached to none or malformed,
/// as problems.
public struct ProofAnnotationScan: Sendable {
    public var annotations: [ProofAnnotation] = []
    /// Directives that are malformed, or not directly before a declaration: (line, column, message).
    public var problems: [(line: Int, column: Int, message: String)] = []

    public init(path: String, source: SourceFileSyntax) {
        let converter = SourceLocationConverter(fileName: path, tree: source)
        let visitor = Visitor(path: path, converter: converter)
        visitor.walk(source)
        annotations = visitor.annotations
        problems = visitor.problems
    }

    private final class Visitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var annotations: [ProofAnnotation] = []
        var problems: [(line: Int, column: Int, message: String)] = []
        /// The enclosing types' names, outermost first.
        var scope: [String] = []

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        /// Every directive in a token's leading comments: attached to `declaration` when the token starts one.
        func collect(_ token: TokenSyntax, declaration: String?, codeFingerprint: String?) {
            var offset = token.position
            for piece in token.leadingTrivia {
                defer { offset = offset + piece.sourceLength }
                let text: String
                switch piece {
                case .lineComment(let t), .docLineComment(let t), .blockComment(let t), .docBlockComment(let t):
                    text = t
                default: continue
                }
                guard let parsed = ProofAnnotation.parse(comment: text) else { continue }
                let location = converter.location(for: offset)
                switch parsed {
                case .malformed(let message):
                    problems.append((location.line, location.column, message))
                case .annotation(let role, let prover, let name, let note):
                    guard let declaration else {
                        problems.append(
                            (location.line, location.column, "`@fc:proof` is not directly before a declaration")
                        )
                        continue
                    }
                    annotations.append(
                        ProofAnnotation(
                            role: role,
                            prover: prover,
                            name: name,
                            note: note,
                            path: path,
                            line: location.line,
                            column: location.column,
                            declaration: declaration,
                            codeFingerprint: codeFingerprint
                        )
                    )
                }
            }
        }

        /// Parses a `@Proof(.role, .prover("name"), note: "...")` attribute attached to `declaration`.
        func collectProofAttributes(
            on declaration: DeclSyntax,
            declarationName: String,
            codeFingerprint: String
        ) {
            guard let attributed = declaration.asProtocol((any WithAttributesSyntax).self) else { return }
            for element in attributed.attributes {
                guard case .attribute(let attr) = element,
                    ProofFingerprint.isProofAttribute(attr)
                else { continue }
                let location = converter.location(for: attr.positionAfterSkippingLeadingTrivia)
                switch Self.parseProofAttribute(attr) {
                case .annotation(let role, let prover, let name, let note):
                    annotations.append(
                        ProofAnnotation(
                            role: role,
                            prover: prover,
                            name: name,
                            note: note,
                            path: path,
                            line: location.line,
                            column: location.column,
                            declaration: declarationName,
                            codeFingerprint: codeFingerprint
                        )
                    )
                case .malformed(let message):
                    problems.append((location.line, location.column, message))
                }
            }
        }

        static func parseProofAttribute(_ attr: AttributeSyntax) -> ProofAnnotation.Parsed {
            guard case .argumentList(let argList) = attr.arguments else {
                return .malformed("`@Proof` requires a role and a proof reference")
            }
            let args = Array(argList)
            guard args.count >= 2 else {
                return .malformed("`@Proof` requires a role and a proof reference")
            }
            // Role: `.realizes` or `ProofRole.realizes`
            let rawRole = args[0].expression.trimmedDescription
            let roleName = rawRole.split(separator: ".").last.map(String.init) ?? rawRole
            guard let role = ProofAnnotation.Role(rawValue: roleName) else {
                let roles = ProofAnnotation.Role.allCases.map(\.rawValue).joined(separator: ", ")
                return .malformed("unknown `@Proof` role `\(rawRole)`; the roles are \(roles)")
            }
            // Reference: `.lean("Name")`, `ProofRef.rocq("Name")`, or `ProofRef(prover: .lean, name: "Name")`
            guard let ref = parseProofRef(args[1].expression) else {
                return .malformed(
                    "expected `@Proof` reference like `.lean(\"Module.thm\")`, found `\(args[1].expression.trimmedDescription)`"
                )
            }
            var note: String?
            if args.count >= 3 {
                let noteArg = args[2]
                if let literal = noteArg.expression.as(StringLiteralExprSyntax.self) {
                    note = staticLiteralText(literal)
                }
            }
            return .annotation(role: role, prover: ref.prover, name: ref.name, note: note)
        }

        private static func parseProofRef(_ expr: ExprSyntax) -> (prover: String, name: String)? {
            guard let call = expr.as(FunctionCallExprSyntax.self) else { return nil }
            let callArgs = Array(call.arguments)
            // Form 1: `.lean("Name")` or `ProofRef.lean("Name")`
            if callArgs.count == 1,
                let literal = callArgs[0].expression.as(StringLiteralExprSyntax.self),
                let name = staticLiteralText(literal),
                !name.isEmpty, !name.contains(where: \.isWhitespace)
            {
                let callee = call.calledExpression.trimmedDescription
                if let prover = callee.split(separator: ".").last.map(String.init), !prover.isEmpty {
                    return (prover, name)
                }
            }
            // Form 2: `ProofRef(prover: .lean, name: "Name")`
            if callArgs.count == 2,
                callArgs[0].label?.text == "prover",
                callArgs[1].label?.text == "name",
                let literal = callArgs[1].expression.as(StringLiteralExprSyntax.self),
                let name = staticLiteralText(literal),
                !name.isEmpty, !name.contains(where: \.isWhitespace)
            {
                let rawProver = callArgs[0].expression.trimmedDescription
                if let prover = rawProver.split(separator: ".").last.map(String.init), !prover.isEmpty {
                    return (prover, name)
                }
            }
            return nil
        }

        private static func staticLiteralText(_ literal: StringLiteralExprSyntax) -> String? {
            var text = ""
            for segment in literal.segments {
                guard case .stringSegment(let part) = segment else { return nil }
                text += part.content.text
            }
            return text
        }

        override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
            // Comments before a declaration's first token, between its attributes/modifiers, or directly
            // before its introducer keyword attach to the declaration; comments elsewhere do not.
            if let parent = token.parent, let declaration = Self.declaration(of: parent) {
                let isFirst = declaration.firstToken(viewMode: .sourceAccurate) == token
                if isFirst || Self.isDeclarationHeaderToken(token, of: declaration) {
                    let declName = name(of: declaration)
                    let fingerprint = ProofFingerprint.declaration(declaration)
                    collect(token, declaration: declName, codeFingerprint: fingerprint)
                    if isFirst {
                        collectProofAttributes(
                            on: declaration,
                            declarationName: declName,
                            codeFingerprint: fingerprint
                        )
                    }
                    return .visitChildren
                }
            }
            collect(token, declaration: nil, codeFingerprint: nil)
            return .visitChildren
        }

        private static func isDeclarationHeaderToken(_ token: TokenSyntax, of declaration: DeclSyntax) -> Bool {
            if let fn = declaration.as(FunctionDeclSyntax.self), token == fn.funcKeyword { return true }
            if let initializer = declaration.as(InitializerDeclSyntax.self), token == initializer.initKeyword {
                return true
            }
            if let variable = declaration.as(VariableDeclSyntax.self), token == variable.bindingSpecifier {
                return true
            }
            if let s = declaration.as(StructDeclSyntax.self), token == s.structKeyword { return true }
            if let c = declaration.as(ClassDeclSyntax.self), token == c.classKeyword { return true }
            if let e = declaration.as(EnumDeclSyntax.self), token == e.enumKeyword { return true }
            if let a = declaration.as(ActorDeclSyntax.self), token == a.actorKeyword { return true }
            if let p = declaration.as(ProtocolDeclSyntax.self), token == p.protocolKeyword { return true }
            if let x = declaration.as(ExtensionDeclSyntax.self), token == x.extensionKeyword { return true }
            if let attr = token.parent?.as(AttributeSyntax.self), attr.atSign == token { return true }
            if let mod = token.parent?.as(DeclModifierSyntax.self), mod.name == token { return true }
            return false
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { push(node.name.text) }
        override func visitPost(_ node: StructDeclSyntax) { scope.removeLast() }
        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { push(node.name.text) }
        override func visitPost(_ node: ClassDeclSyntax) { scope.removeLast() }
        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { push(node.name.text) }
        override func visitPost(_ node: EnumDeclSyntax) { scope.removeLast() }
        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { push(node.name.text) }
        override func visitPost(_ node: ActorDeclSyntax) { scope.removeLast() }
        override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind { push(node.name.text) }
        override func visitPost(_ node: ProtocolDeclSyntax) { scope.removeLast() }
        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            push(node.extendedType.trimmedDescription)
        }
        override func visitPost(_ node: ExtensionDeclSyntax) { scope.removeLast() }

        private func push(_ name: String) -> SyntaxVisitorContinueKind {
            scope.append(name)
            return .visitChildren
        }

        /// The declaration `node` is, walking up through the attribute and modifier lists a declaration starts with.
        static func declaration(of node: Syntax) -> DeclSyntax? {
            var current: Syntax? = node
            for _ in 0..<4 {
                guard let candidate = current else { return nil }
                if let declaration = candidate.as(DeclSyntax.self) { return declaration }
                current = candidate.parent
            }
            return nil
        }

        /// `Type.member(labels:)`, with the enclosing types.
        func name(of declaration: DeclSyntax) -> String {
            let own: String
            if let function = declaration.as(FunctionDeclSyntax.self) {
                let labels = function.signature.parameterClause.parameters.map { "\($0.firstName.text):" }.joined()
                own = "\(function.name.text)(\(labels))"
            } else if let initializer = declaration.as(InitializerDeclSyntax.self) {
                let labels = initializer.signature.parameterClause.parameters.map { "\($0.firstName.text):" }.joined()
                own = "init(\(labels))"
            } else if let variable = declaration.as(VariableDeclSyntax.self) {
                own = variable.bindings.first?.pattern.trimmedDescription ?? "var"
            } else if declaration.is(StructDeclSyntax.self) || declaration.is(ClassDeclSyntax.self)
                || declaration.is(EnumDeclSyntax.self) || declaration.is(ActorDeclSyntax.self)
                || declaration.is(ProtocolDeclSyntax.self) || declaration.is(ExtensionDeclSyntax.self)
            {
                // A type or an extension: already the last scope entry when its first token is visited.
                return scope.joined(separator: ".")
            } else if let named = declaration.asProtocol((any NamedDeclSyntax).self) {
                own = named.name.text
            } else {
                own = "\(declaration.kind)"
            }
            return (scope + [own]).joined(separator: ".")
        }
    }
}
