internal import SwiftOperators
internal import SwiftParser
internal import SwiftSyntax

/// Bit-precise SMT-LIB2 (`QF_BV` / `QF_ABV`) verification condition generator for Swift contracts.
public enum BitVecVCGen {
    /// Checks whether symbolic execution may descend one more block level without exceeding `maxDepth`.
    ///
    /// @fc:proof realizes smt2:canDescendDepth
    /// @fc:spec requires: depth >= 0
    /// @fc:spec requires: maxDepth >= 0
    /// @fc:spec ensures: implies(result, depth < maxDepth)
    /// @fc:spec ensures: implies(depth >= maxDepth, !result)
    static func canDescendDepth(depth: Int, maxDepth: Int) -> Bool {
        depth < maxDepth
    }

    public struct GeneratedUnit: Sendable, Equatable {
        public var functionName: String
        public var qualifiedName: String
        public var obligations: [ProofObligation]
        public var combinedSMT2: String
    }

    /// Generates all bit-precise verification obligations for `contract` using `catalog`.
    public static func generate(
        for contract: FunctionContract,
        catalog: VerificationCatalog = VerificationCatalog()
    ) throws(VCGenError) -> GeneratedUnit {
        guard let body = contract.body else {
            throw .unsupported("`\(contract.qualifiedName)` has no function body to verify")
        }
        guard let returnType = contract.returnType else {
            throw .unsupported(
                "unsupported return type `\(contract.returnTypeSpelling)` in `\(contract.qualifiedName)`"
            )
        }

        var builder = Builder(contract: contract, returnType: returnType, catalog: catalog)
        var initialEnv: [String: TypedTerm] = [:]
        var structuralAssumptions: [String] = []
        let enclosingStruct = try builder.bindSelfIfNeeded(env: &initialEnv, assumptions: &structuralAssumptions)

        for param in contract.parameters {
            guard let paramType = param.type, paramType != .void else {
                throw .unsupported(
                    "unsupported parameter type `\(param.typeSpelling)` for `\(param.name)` in `\(contract.qualifiedName)`"
                )
            }
            try builder.declareParameter(
                param.name,
                type: paramType,
                env: &initialEnv,
                assumptions: &structuralAssumptions
            )
        }

        var preconditionTerms: [String] = []
        for req in contract.requires {
            let expr = try parseExpression(req, context: "requires")
            let term = try builder.lower(expr, in: LowerContext(env: initialEnv, pathCond: "true", checkTraps: false))
            guard term.type == .bool else { throw .unsupported("`requires` clause `\(req)` must have type Bool") }
            preconditionTerms.append(term.smt)
        }
        let preConj = smtAnd(structuralAssumptions + preconditionTerms)

        let initialState = ExecState(env: initialEnv, pathCond: preConj, returned: nil)
        let isValueReturning = returnType != .void && contract.memberKind != .initializer
        let finalStates = try builder.execBlock(
            body.statements,
            states: [initialState],
            asReturn: isValueReturning,
            depth: 0
        )
        for state in finalStates where state.returned == nil && isValueReturning {
            throw .unsupported(
                "non-void function `\(contract.qualifiedName)` has a path without an explicit `return` or final expression"
            )
        }

        let logic = builder.usesArrays ? "QF_ABV" : "QF_BV"
        var obligations: [ProofObligation] = []
        if !preconditionTerms.isEmpty || !structuralAssumptions.isEmpty {
            obligations.append(
                ProofObligation(
                    id: "\(contract.name)_non_vacuity",
                    kind: .nonVacuity,
                    description: "preconditions of `\(contract.qualifiedName)` are satisfiable (non-vacuous)",
                    smt2: renderSingleQuery(
                        logic: logic,
                        headerComment: "non-vacuity check for \(contract.qualifiedName)",
                        decls: builder.extraDecls,
                        assertions: ["(assert \(preConj))"],
                        getModel: false
                    ),
                    expected: "sat"
                )
            )
        }

        for (idx, check) in builder.checks.enumerated() {
            obligations.append(
                ProofObligation(
                    id: "\(contract.name)_\(check.kind.rawValue)_\(idx + 1)",
                    kind: check.kind,
                    description: check.description,
                    smt2: renderSingleQuery(
                        logic: logic,
                        headerComment: "\(check.kind.rawValue): \(check.description)",
                        decls: builder.extraDecls,
                        assertions: ["(assert (and \(check.pathCond) (not \(check.condition))))"],
                        getModel: true
                    ),
                    expected: "unsat"
                )
            )
        }

        if let structSpec = enclosingStruct,
            contract.memberKind == .initializer || contract.memberKind == .mutatingMethod
        {
            try appendClauseObligations(
                clauses: structSpec.invariants,
                kind: .typeInvariant,
                idPrefix: "\(contract.name)_invariant",
                label: "type invariant",
                states: finalStates,
                bindResult: false,
                logic: logic,
                builder: &builder,
                into: &obligations
            )
        }
        try appendClauseObligations(
            clauses: contract.ensures,
            kind: .postcondition,
            idPrefix: "\(contract.name)_ensures",
            label: "postcondition",
            states: finalStates,
            bindResult: true,
            logic: logic,
            builder: &builder,
            into: &obligations
        )

        return GeneratedUnit(
            functionName: contract.name,
            qualifiedName: contract.qualifiedName,
            obligations: obligations,
            combinedSMT2: renderCombinedFile(
                logic: logic,
                contract: contract,
                decls: builder.extraDecls,
                obligations: obligations
            )
        )
    }

    private static func appendClauseObligations(
        clauses: [String],
        kind: ProofObligation.Kind,
        idPrefix: String,
        label: String,
        states: [ExecState],
        bindResult: Bool,
        logic: String,
        builder: inout Builder,
        into obligations: inout [ProofObligation]
    ) throws(VCGenError) {
        for (idx, clause) in clauses.enumerated() {
            let expr = try parseExpression(clause, context: label)
            var violations: [String] = []
            for state in states {
                var postEnv = state.env
                if bindResult, let ret = state.returned { postEnv["result"] = ret }
                let term = try builder.lower(
                    expr,
                    in: LowerContext(env: postEnv, pathCond: state.pathCond, checkTraps: false)
                )
                guard term.type == .bool else { throw .unsupported("\(label) `\(clause)` must have type Bool") }
                violations.append("(and \(state.pathCond) (not \(term.smt)))")
            }
            obligations.append(
                ProofObligation(
                    id: "\(idPrefix)_\(idx + 1)",
                    kind: kind,
                    description: "\(label) `\(clause)` holds on all exit paths",
                    smt2: renderSingleQuery(
                        logic: logic,
                        headerComment: "\(label) #\(idx + 1): \(clause)",
                        decls: builder.extraDecls,
                        assertions: ["(assert \(smtOr(violations)))"],
                        getModel: true
                    ),
                    expected: "unsat"
                )
            )
        }
    }

    // MARK: - Internal Symbolic State

    struct TypedTerm: Equatable {
        let smt: String
        let type: SpecType
        let lengthSMT: String?

        init(smt: String, type: SpecType, lengthSMT: String? = nil) {
            self.smt = smt
            self.type = type
            self.lengthSMT = lengthSMT
        }
    }

    struct LowerContext {
        var env: [String: TypedTerm]
        var pathCond: String
        var checkTraps: Bool
        var depth: Int = 0
        var callDepth: Int = 0

        func nested(pathCond: String? = nil, checkTraps: Bool? = nil) -> LowerContext {
            LowerContext(
                env: env,
                pathCond: pathCond ?? self.pathCond,
                checkTraps: checkTraps ?? self.checkTraps,
                depth: depth + 1,
                callDepth: callDepth
            )
        }

        func withEnv(_ newEnv: [String: TypedTerm], checkTraps: Bool? = nil, stepCall: Bool = false) -> LowerContext {
            LowerContext(
                env: newEnv,
                pathCond: pathCond,
                checkTraps: checkTraps ?? self.checkTraps,
                depth: depth + 1,
                callDepth: stepCall ? callDepth + 1 : callDepth
            )
        }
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
        static let maxCallDepth = 8

        let contract: FunctionContract
        let functionName: String
        let returnType: SpecType
        let mayTrap: Bool
        let catalog: VerificationCatalog
        var initialValues: [String: TypedTerm] = [:]
        var extraDecls: [String] = []
        var checks: [PendingCheck] = []
        var callAssumptions: [String] = []
        var freshCounter = 0
        var usesArrays = false

        init(contract: FunctionContract, returnType: SpecType, catalog: VerificationCatalog) {
            self.contract = contract
            self.functionName = contract.name
            self.returnType = returnType
            self.mayTrap = contract.mayTrap
            self.catalog = catalog
        }

        mutating func freshConst(prefix: String, type: SpecType) -> TypedTerm {
            freshCounter += 1
            let name = smtIdent("\(prefix)__\(freshCounter)")
            extraDecls.append("(declare-const \(name) \(type.smtSort))")
            return TypedTerm(smt: name, type: type)
        }

        mutating func bindSelfIfNeeded(
            env: inout [String: TypedTerm],
            assumptions: inout [String]
        ) throws(VCGenError) -> StructSpec? {
            guard let typeName = contract.enclosingType, contract.memberKind != .freeOrStatic else { return nil }
            guard let structSpec = catalog.structs[typeName] else {
                throw .unsupported("unsupported enclosing type `\(typeName)` for `\(contract.qualifiedName)`")
            }
            guard contract.memberKind != .initializer else { return structSpec }
            try bindStructFields(
                prefix: "self",
                spec: structSpec,
                exposeUnqualified: true,
                env: &env,
                assumptions: &assumptions
            )
            return structSpec
        }

        mutating func bindStructFields(
            prefix: String,
            spec: StructSpec,
            exposeUnqualified: Bool,
            env: inout [String: TypedTerm],
            assumptions: inout [String]
        ) throws(VCGenError) {
            var fieldEnv: [String: TypedTerm] = [:]
            for field in spec.fields {
                let sym = smtIdent("\(prefix).\(field.name)")
                extraDecls.append("(declare-const \(sym) \(field.type.smtSort))")
                let term = TypedTerm(smt: sym, type: field.type)
                env["\(prefix).\(field.name)"] = term
                initialValues["\(prefix).\(field.name)"] = term
                fieldEnv[field.name] = term
                fieldEnv["self.\(field.name)"] = term
                if exposeUnqualified {
                    env[field.name] = term
                    initialValues[field.name] = term
                }
            }
            for inv in spec.invariants {
                let expr = try BitVecVCGen.parseExpression(inv, context: "invariant")
                let cond = try lower(expr, in: LowerContext(env: fieldEnv, pathCond: "true", checkTraps: false))
                guard cond.type == .bool else { throw .unsupported("`@Invariant` `\(inv)` must have type Bool") }
                assumptions.append(cond.smt)
            }
        }

        mutating func declareParameter(
            _ name: String,
            type: SpecType,
            env: inout [String: TypedTerm],
            assumptions: inout [String]
        ) throws(VCGenError) {
            switch type {
            case .bool, .int:
                let sym = smtIdent(name)
                extraDecls.append("(declare-const \(sym) \(type.smtSort))")
                let term = TypedTerm(smt: sym, type: type)
                env[name] = term
                initialValues[name] = term
            case .slice(_, let fixedCount):
                usesArrays = true
                let dataSym = smtIdent("\(name)__data")
                let lenSym = smtIdent("\(name)__len")
                extraDecls.append("(declare-const \(dataSym) \(type.smtSort))")
                extraDecls.append("(declare-const \(lenSym) (_ BitVec 64))")
                assumptions.append(fixedCount.map { "(= \(lenSym) (_ bv\($0) 64))" } ?? "(bvsge \(lenSym) (_ bv0 64))")
                let term = TypedTerm(smt: dataSym, type: type, lengthSMT: lenSym)
                env[name] = term
                initialValues[name] = term
            case .record(let structName):
                guard let spec = catalog.structs[structName] else {
                    throw .unsupported("unknown struct type `\(structName)` for parameter `\(name)`")
                }
                env[name] = TypedTerm(smt: name, type: type)
                initialValues[name] = TypedTerm(smt: name, type: type)
                try bindStructFields(
                    prefix: name,
                    spec: spec,
                    exposeUnqualified: false,
                    env: &env,
                    assumptions: &assumptions
                )
            case .void:
                throw .unsupported("Void parameter `\(name)` is unsupported")
            }
        }
    }

    static func parseExpression(_ source: String, context: String) throws(VCGenError) -> ExprSyntax {
        let parsed = Parser.parse(source: source)
        guard parsed.statements.count == 1, case .expr(let expr) = parsed.statements.first?.item, !parsed.hasError
        else {
            throw .unsupported("invalid Swift expression in `\(context)`: `\(source)`")
        }
        return foldOperators(expr)
    }

    static func foldOperators(_ expr: ExprSyntax) -> ExprSyntax {
        (try? OperatorTable.standardOperators.foldAll(expr).as(ExprSyntax.self)) ?? expr
    }

    static func smtIdent(_ name: String) -> String { "|\(name)|" }

    static func smtAnd(_ parts: [String]) -> String {
        let nonTrivial = parts.filter { $0 != "true" }
        if nonTrivial.isEmpty { return "true" }
        return nonTrivial.count == 1 ? nonTrivial[0] : "(and \(nonTrivial.joined(separator: " ")))"
    }

    static func smtOr(_ parts: [String]) -> String {
        let nonTrivial = parts.filter { $0 != "false" }
        if nonTrivial.isEmpty { return "false" }
        return nonTrivial.count == 1 ? nonTrivial[0] : "(or \(nonTrivial.joined(separator: " ")))"
    }

    private static func renderSingleQuery(
        logic: String,
        headerComment: String,
        decls: [String],
        assertions: [String],
        getModel: Bool
    ) -> String {
        var lines = ["; \(headerComment)", "(set-logic \(logic))"] + decls + assertions + ["(check-sat)"]
        if getModel { lines.append("(get-model)") }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderCombinedFile(
        logic: String,
        contract: FunctionContract,
        decls: [String],
        obligations: [ProofObligation]
    ) -> String {
        var lines =
            [
                "; id: \(contract.name)",
                "; claim: formal contract and trap-freedom proof for \(contract.qualifiedName)",
                "; expect: \(obligations.map(\.expected).joined(separator: " "))",
                "(set-logic \(logic))",
            ] + decls
        for ob in obligations {
            lines.append("")
            lines.append("; obligation: \(ob.id) (\(ob.description))")
            lines.append("(push)")
            for raw in ob.smt2.split(whereSeparator: \.isNewline) where raw.hasPrefix("(assert ") {
                lines.append(String(raw))
            }
            lines.append("(check-sat)")
            lines.append("(pop)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
