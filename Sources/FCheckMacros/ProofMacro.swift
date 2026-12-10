internal import SwiftDiagnostics
public import SwiftSyntax
public import SwiftSyntaxMacros

struct MacroDiagnostic: DiagnosticMessage, Error {
    let message: String
    let diagnosticID: MessageID
    let severity: DiagnosticSeverity

    init(_ message: String, id: String, severity: DiagnosticSeverity = .error) {
        self.message = message
        self.diagnosticID = MessageID(domain: "FCheckMacros", id: id)
        self.severity = severity
    }
}

/// Validates `@Proof(_:_:note:)` syntax at compile time and expands to nothing (zero runtime cost).
public struct ProofMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard case .argumentList(let arguments) = node.arguments, arguments.count >= 2 else {
            throw MacroDiagnostic(
                "`@Proof` requires a role and a proof reference, e.g. `@Proof(.realizes, .lean(\"Module.thm\"))`",
                id: "proof-missing-arguments"
            )
        }
        let args = Array(arguments)
        let roleText = args[0].expression.trimmedDescription
        let validRoles = [".realizes", ".establishes", ".relies", ".checked"]
        if !validRoles.contains(where: { roleText.hasSuffix($0) }) {
            throw MacroDiagnostic(
                "`@Proof` role must be one of .realizes, .establishes, .relies, or .checked (found `\(roleText)`)",
                id: "proof-invalid-role"
            )
        }

        // Validate literal reference names when written with `.lean("...")` / `.rocq("...")` / `.tla("...")` / `.smt2("...")`.
        if let call = args[1].expression.as(FunctionCallExprSyntax.self),
            let nameArg = call.arguments.first?.expression.as(StringLiteralExprSyntax.self)
        {
            if let value = staticStringLiteral(nameArg) {
                if value.isEmpty || value.contains(where: \.isWhitespace) {
                    throw MacroDiagnostic(
                        "`@Proof` reference name must be a non-empty identifier without whitespace",
                        id: "proof-invalid-reference-name"
                    )
                }
            }
        }
        return []
    }
}

func staticStringLiteral(_ literal: StringLiteralExprSyntax) -> String? {
    var result = ""
    for segment in literal.segments {
        guard case .stringSegment(let text) = segment else { return nil }
        result += text.content.text
    }
    return result
}
