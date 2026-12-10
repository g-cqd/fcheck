internal import SwiftOperators
internal import SwiftParser
internal import SwiftSyntax

/// Bit-precise SMT-LIB2 (`QF_BV`) verification condition generator for Profile v1 Swift functions.
///
/// Models exact Swift fixed-width two's-complement semantics, operator precedence (via
/// `SwiftOperators`), path-sensitive branching (`if`/`else`/`guard`), inductive `while` loops
/// with `#loopInvariant(_, decreases:)`, `inout` (`old(x)`), and explicit trap-freedom checks.
/// Unsupported constructs and excessive nesting/path counts fail closed with ``VCGenError``.
public enum BitVecVCGen {
    public struct GeneratedUnit: Sendable, Equatable {
        public var functionName: String
        public var qualifiedName: String
        public var obligations: [ProofObligation]
        /// Combined multi-query `.smt2` file with `; expect:` header compatible with `fcheck proofs`.
        public var combinedSMT2: String
    }

    /// Generates all bit-precise verification obligations for `contract`.
    public static func generate(for contract: FunctionContract) throws(VCGenError) -> GeneratedUnit {
        guard let body = contract.body else {
            throw .unsupported("`\(contract.qualifiedName)` has no function body to verify")
        }
        guard let returnType = contract.returnType else {
            throw .unsupported(
                "unsupported return type `\(contract.returnTypeSpelling)` in `\(contract.qualifiedName)`"
            )
        }
        var initialEnv: [String: TypedTerm] = [:]
        var decls: [String] = []
        var initialValues: [String: TypedTerm] = [:]
        for param in contract.parameters {
            guard let paramType = param.type, paramType != .void else {
                throw .unsupported(
                    "unsupported parameter type `\(param.typeSpelling)` for `\(param.name)` in `\(contract.qualifiedName)`"
                )
            }
            let sym = smtIdent(param.name)
            decls.append("(declare-const \(sym) \(paramType.smtSort))")
            let term = TypedTerm(smt: sym, type: paramType)
            initialEnv[param.name] = term
            initialValues[param.name] = term
        }

        var builder = Builder(
            functionName: contract.name,
            returnType: returnType,
            mayTrap: contract.mayTrap,
            initialValues: initialValues,
            extraDecls: decls
        )
        var preconditionTerms: [String] = []
        for req in contract.requires {
            let expr = try parseExpression(req, context: "requires")
            let term = try builder.lowerExpr(expr, env: initialEnv, pathCond: "true", checkTraps: false, depth: 0)
            guard term.type == .bool else {
                throw .unsupported("`requires` clause `\(req)` must have type Bool")
            }
            preconditionTerms.append(term.smt)
        }
        let preConj = smtAnd(preconditionTerms)

        let initialState = ExecState(env: initialEnv, pathCond: preConj, returned: nil)
        let finalStates = try builder.execBlock(body.statements, states: [initialState], asReturn: true, depth: 0)

        for state in finalStates where state.returned == nil && returnType != .void {
            throw .unsupported(
                "non-void function `\(contract.qualifiedName)` has a path without an explicit `return` or final expression"
            )
        }

        var obligations: [ProofObligation] = []
        if !preconditionTerms.isEmpty {
            let smt = renderSingleQuery(
                headerComment: "non-vacuity check for \(contract.qualifiedName)",
                decls: builder.extraDecls,
                assertions: ["(assert \(preConj))"],
                getModel: false
            )
            obligations.append(
                ProofObligation(
                    id: "\(contract.name)_non_vacuity",
                    kind: .nonVacuity,
                    description: "preconditions of `\(contract.qualifiedName)` are satisfiable (non-vacuous)",
                    smt2: smt,
                    expected: "sat"
                )
            )
        }

        for (idx, check) in builder.checks.enumerated() {
            let negated = "(and \(check.pathCond) (not \(check.condition)))"
            let smt = renderSingleQuery(
                headerComment: "\(check.kind.rawValue): \(check.description)",
                decls: builder.extraDecls,
                assertions: ["(assert \(negated))"],
                getModel: true
            )
            obligations.append(
                ProofObligation(
                    id: "\(contract.name)_\(check.kind.rawValue)_\(idx + 1)",
                    kind: check.kind,
                    description: check.description,
                    smt2: smt,
                    expected: "unsat"
                )
            )
        }

        for (idx, ens) in contract.ensures.enumerated() {
            let expr = try parseExpression(ens, context: "ensures")
            var violations: [String] = []
            for state in finalStates {
                var postEnv = state.env
                if let ret = state.returned {
                    postEnv["result"] = ret
                }
                let postTerm = try builder.lowerExpr(
                    expr,
                    env: postEnv,
                    pathCond: state.pathCond,
                    checkTraps: false,
                    depth: 0
                )
                guard postTerm.type == .bool else {
                    throw .unsupported("`ensures` clause `\(ens)` must have type Bool")
                }
                violations.append("(and \(state.pathCond) (not \(postTerm.smt)))")
            }
            let smt = renderSingleQuery(
                headerComment: "postcondition #\(idx + 1): \(ens)",
                decls: builder.extraDecls,
                assertions: ["(assert \(smtOr(violations)))"],
                getModel: true
            )
            obligations.append(
                ProofObligation(
                    id: "\(contract.name)_ensures_\(idx + 1)",
                    kind: .postcondition,
                    description: "postcondition `\(ens)` holds on all exit paths",
                    smt2: smt,
                    expected: "unsat"
                )
            )
        }

        let combined = renderCombinedFile(
            contract: contract,
            decls: builder.extraDecls,
            obligations: obligations
        )
        return GeneratedUnit(
            functionName: contract.name,
            qualifiedName: contract.qualifiedName,
            obligations: obligations,
            combinedSMT2: combined
        )
    }

    // MARK: - Internal Symbolic State

    struct TypedTerm: Equatable {
        let smt: String
        let type: SpecType
    }

    struct ExecState {
        var env: [String: TypedTerm]
        var pathCond: String
        var returned: TypedTerm?
    }

    struct PendingCheck {
        let kind: ProofObligation.Kind
        let description: String
        let pathCond: String
        let condition: String
    }

    struct Builder {
        static let maxDepth = 64
        static let maxPaths = 64

        let functionName: String
        let returnType: SpecType
        let mayTrap: Bool
        let initialValues: [String: TypedTerm]
        var extraDecls: [String]
        var checks: [PendingCheck] = []
        var freshCounter = 0

        mutating func freshConst(prefix: String, type: SpecType) -> TypedTerm {
            freshCounter += 1
            let name = smtIdent("\(prefix)__\(freshCounter)")
            extraDecls.append("(declare-const \(name) \(type.smtSort))")
            return TypedTerm(smt: name, type: type)
        }
    }

    static func parseExpression(_ source: String, context: String) throws(VCGenError) -> ExprSyntax {
        let parsed = Parser.parse(source: source)
        guard parsed.statements.count == 1,
            case .expr(let expr) = parsed.statements.first?.item,
            !parsed.hasError
        else {
            throw .unsupported("invalid Swift expression in `\(context)`: `\(source)`")
        }
        return foldOperators(expr)
    }

    static func foldOperators(_ expr: ExprSyntax) -> ExprSyntax {
        guard let folded = try? OperatorTable.standardOperators.foldAll(expr).as(ExprSyntax.self) else {
            return expr
        }
        return folded
    }

    static func smtIdent(_ name: String) -> String { "|\(name)|" }

    static func smtAnd(_ parts: [String]) -> String {
        let nonTrivial = parts.filter { $0 != "true" }
        if nonTrivial.isEmpty { return "true" }
        if nonTrivial.count == 1 { return nonTrivial[0] }
        return "(and \(nonTrivial.joined(separator: " ")))"
    }

    static func smtOr(_ parts: [String]) -> String {
        let nonTrivial = parts.filter { $0 != "false" }
        if nonTrivial.isEmpty { return "false" }
        if nonTrivial.count == 1 { return nonTrivial[0] }
        return "(or \(nonTrivial.joined(separator: " ")))"
    }

    private static func renderSingleQuery(
        headerComment: String,
        decls: [String],
        assertions: [String],
        getModel: Bool
    ) -> String {
        var lines = [
            "; \(headerComment)",
            "(set-logic QF_BV)",
        ]
        lines += decls
        lines += assertions
        lines.append("(check-sat)")
        if getModel { lines.append("(get-model)") }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderCombinedFile(
        contract: FunctionContract,
        decls: [String],
        obligations: [ProofObligation]
    ) -> String {
        let expectedLine = obligations.map(\.expected).joined(separator: " ")
        var lines = [
            "; id: \(contract.name)",
            "; claim: Profile v1 contract and trap-freedom proof for \(contract.qualifiedName)",
            "; expect: \(expectedLine)",
            "(set-logic QF_BV)",
        ]
        lines += decls
        for ob in obligations {
            lines.append("")
            lines.append("; obligation: \(ob.id) (\(ob.description))")
            lines.append("(push)")
            for rawLine in ob.smt2.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                if line.hasPrefix("(assert ") { lines.append(line) }
            }
            lines.append("(check-sat)")
            lines.append("(pop)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
