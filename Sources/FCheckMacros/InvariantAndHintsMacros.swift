internal import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// Validates `@Invariant("...")` on type declarations and expands to nothing (zero runtime cost).
public struct InvariantMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard
            declaration.is(StructDeclSyntax.self)
                || declaration.is(ClassDeclSyntax.self)
                || declaration.is(EnumDeclSyntax.self)
                || declaration.is(ActorDeclSyntax.self)
        else {
            throw MacroDiagnostic(
                "`@Invariant` can only be attached to a struct, class, enum, or actor",
                id: "invariant-requires-type"
            )
        }
        guard case .argumentList(let arguments) = node.arguments,
            let literal = arguments.first?.expression.as(StringLiteralExprSyntax.self),
            let text = staticStringLiteral(literal)
        else {
            throw MacroDiagnostic(
                "`@Invariant` requires a static string literal expression",
                id: "invariant-non-literal"
            )
        }
        let trimmed = trimWhitespace(text)
        let parsed = Parser.parse(source: trimmed)
        guard !trimmed.isEmpty, parsed.statements.count == 1,
            case .expr = parsed.statements.first?.item, !parsed.hasError
        else {
            throw MacroDiagnostic(
                "`@Invariant` condition `\(trimmed)` is not a valid Swift expression",
                id: "invariant-invalid-expression"
            )
        }
        return []
    }
}

/// Validates `@Pure` attachment on functions and expands to nothing (zero runtime cost).
public struct PureMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let fn = declaration.as(FunctionDeclSyntax.self) else {
            throw MacroDiagnostic(
                "`@Pure` can only be attached to a function declaration",
                id: "pure-requires-function"
            )
        }
        if fn.signature.effectSpecifiers?.asyncSpecifier != nil {
            throw MacroDiagnostic(
                "`@Pure` functions must be synchronous",
                id: "pure-forbids-async"
            )
        }
        return []
    }
}

/// Expands `#loopInvariant(...)` and `#proofAssert(...)` to `()` after `swiftc` type-checks the arguments.
public struct ProofHintMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext
    ) throws -> ExprSyntax {
        guard !node.arguments.isEmpty else {
            throw MacroDiagnostic("proof hint requires a Boolean condition", id: "hint-missing-condition")
        }
        return "()"
    }
}

/// Expands `#snapshot(value)` to `(value)` with zero runtime indirection.
public struct SnapshotMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext
    ) throws -> ExprSyntax {
        guard let first = node.arguments.first?.expression else {
            throw MacroDiagnostic("`#snapshot` requires an expression", id: "snapshot-missing-value")
        }
        return "(\(first.trimmed))"
    }
}
