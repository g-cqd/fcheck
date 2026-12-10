internal import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// Validates `@Spec(...)` clauses at compile time and emits a dead-stripped
/// signature type-check peer so `swiftc` catches parameter renames and type errors immediately.
public struct SpecMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let function = declaration.as(FunctionDeclSyntax.self) else {
            throw MacroDiagnostic(
                "`@Spec` can only be attached to a function declaration",
                id: "spec-requires-function"
            )
        }
        let clauses = try extractClauses(from: node)
        for clause in clauses.requires {
            try validateExpression(clause, label: "requires")
        }
        for clause in clauses.ensures {
            try validateExpression(clause, label: "ensures")
        }
        if let decreases = clauses.decreases {
            try validateExpression(decreases, label: "decreases")
        }

        // Protocol requirements have no body and cannot host a private peer stub.
        guard function.body != nil else { return [] }
        // Bare `@Spec()` (default total/trap-free contract with no expression clauses) needs no stub.
        guard !clauses.requires.isEmpty || !clauses.ensures.isEmpty || clauses.decreases != nil else {
            return []
        }

        return [buildTypeCheckStub(for: function, clauses: clauses)]
    }

    struct ExtractedClauses {
        var requires: [String] = []
        var ensures: [String] = []
        var decreases: String?
    }

    private static func extractClauses(from node: AttributeSyntax) throws -> ExtractedClauses {
        var extracted = ExtractedClauses()
        guard case .argumentList(let arguments) = node.arguments else { return extracted }
        for argument in arguments {
            let label = argument.label?.text ?? ""
            switch label {
            case "requires":
                extracted.requires += try extractStringOrArray(argument.expression, label: "requires")
            case "ensures":
                extracted.ensures += try extractStringOrArray(argument.expression, label: "ensures")
            case "decreases":
                let values = try extractStringOrArray(argument.expression, label: "decreases")
                if let first = values.first { extracted.decreases = first }
            default:
                continue
            }
        }
        return extracted
    }

    private static func extractStringOrArray(_ expr: ExprSyntax, label: String) throws -> [String] {
        if expr.is(NilLiteralExprSyntax.self) { return [] }
        if let literal = expr.as(StringLiteralExprSyntax.self) {
            guard let text = staticStringLiteral(literal) else {
                throw MacroDiagnostic(
                    "`@Spec` \(label) clause must be a static string literal without interpolation",
                    id: "spec-interpolated-clause"
                )
            }
            return [text]
        }
        if let array = expr.as(ArrayExprSyntax.self) {
            var values: [String] = []
            for element in array.elements {
                guard let literal = element.expression.as(StringLiteralExprSyntax.self),
                    let text = staticStringLiteral(literal)
                else {
                    throw MacroDiagnostic(
                        "`@Spec` \(label) array elements must be static string literals without interpolation",
                        id: "spec-interpolated-clause"
                    )
                }
                values.append(text)
            }
            return values
        }
        throw MacroDiagnostic(
            "`@Spec` \(label) must be a static string literal or array of static string literals",
            id: "spec-non-literal-clause"
        )
    }

    private static func validateExpression(_ source: String, label: String) throws {
        let trimmed = trimWhitespace(source)
        guard !trimmed.isEmpty else {
            throw MacroDiagnostic(
                "`@Spec` \(label) clause must not be empty",
                id: "spec-empty-clause"
            )
        }
        let parsed = Parser.parse(source: trimmed)
        guard parsed.statements.count == 1,
            let item = parsed.statements.first?.item,
            case .expr(let expr) = item,
            !parsed.hasError
        else {
            throw MacroDiagnostic(
                "`@Spec` \(label) clause `\(trimmed)` is not a valid Swift expression",
                id: "spec-invalid-expression"
            )
        }
        if containsImpureSyntax(Syntax(expr)) {
            throw MacroDiagnostic(
                "`@Spec` \(label) clause `\(trimmed)` must be a pure expression without assignments or `try`/`await`",
                id: "spec-impure-expression"
            )
        }
    }

    private static func containsImpureSyntax(_ node: Syntax) -> Bool {
        if node.is(AssignmentExprSyntax.self)
            || node.is(AwaitExprSyntax.self)
            || node.is(TryExprSyntax.self)
            || node.is(ThrowStmtSyntax.self)
        {
            return true
        }
        if let op = node.as(BinaryOperatorExprSyntax.self) {
            let text = op.operator.text
            if text == "=" || (text.hasSuffix("=") && !["==", "!=", "<=", ">="].contains(text)) {
                return true
            }
        }
        for child in node.children(viewMode: .sourceAccurate) {
            if containsImpureSyntax(child) { return true }
        }
        return false
    }

    private static func buildTypeCheckStub(
        for function: FunctionDeclSyntax,
        clauses: ExtractedClauses
    ) -> DeclSyntax {
        let isStatic = function.modifiers.contains {
            $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
        }
        let staticPrefix = isStatic ? "static " : ""
        let generics = function.genericParameterClause?.trimmedDescription ?? ""
        let whereClause = function.genericWhereClause.map { " \($0.trimmedDescription)" } ?? ""

        var stubParams: [String] = []
        for param in function.signature.parameterClause.parameters {
            let first = param.firstName.text
            let second = param.secondName?.text
            let cleanType = strippedParameterType(param.type)
            if let second {
                stubParams.append("\(first) \(second): \(cleanType)")
            } else {
                stubParams.append("\(first): \(cleanType)")
            }
        }
        let returnType = function.signature.returnClause?.type.trimmedDescription ?? "Void"
        stubParams.append("__fcheck_result result: \(returnType)")

        let allClauses = clauses.requires + clauses.ensures + (clauses.decreases.map { [$0] } ?? [])
        var helpers: [String] = []
        if allClauses.contains(where: { $0.contains("old(") }) {
            helpers.append("    func old<__FCheckValue>(_ value: __FCheckValue) -> __FCheckValue { value }")
        }
        if allClauses.contains(where: { $0.contains("implies(") }) {
            helpers.append(
                "    func implies(_ antecedent: Bool, _ consequent: Bool) -> Bool { !antecedent || consequent }"
            )
        }
        let helperBlock = helpers.isEmpty ? "" : helpers.joined(separator: "\n") + "\n"

        var checks: [String] = []
        for clause in clauses.requires {
            checks.append("        let _: Bool = (\(clause))")
        }
        for clause in clauses.ensures {
            checks.append("        let _: Bool = (\(clause))")
        }
        if let decreases = clauses.decreases {
            checks.append("        let _ = (\(decreases))")
        }

        let declText = """
            private \(staticPrefix)func __fcheck_spec_\(function.name.text)\(generics)(
                \(stubParams.joined(separator: ",\n    "))
            )\(whereClause) {
            \(helperBlock)    if false {
            \(checks.joined(separator: "\n"))
                }
            }
            """
        return DeclSyntax(stringLiteral: declText)
    }

    private static func strippedParameterType(_ type: TypeSyntax) -> String {
        if let attributed = type.as(AttributedTypeSyntax.self) {
            return attributed.baseType.trimmedDescription
        }
        return type.trimmedDescription
    }
}

func trimWhitespace(_ text: String) -> String {
    let trimmed = text.drop(while: \.isWhitespace)
    return String(trimmed.reversed().drop(while: \.isWhitespace).reversed())
}
