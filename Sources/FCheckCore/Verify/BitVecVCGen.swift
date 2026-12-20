internal import FCheckContracts
internal import SwiftOperators
internal import SwiftParser
internal import SwiftSyntax

/// Bit-precise SMT-LIB2 (`QF_BV` / `QF_ABV`) verification condition generator for Swift contracts.
public enum BitVecVCGen {
    /// Checks whether symbolic execution may descend one more block level without exceeding `maxDepth`.
    @Proof(.realizes, .smt2("canDescendDepth"))
    @Spec(
        requires: ["depth >= 0", "maxDepth >= 0"],
        ensures: ["implies(result, depth < maxDepth)", "implies(depth >= maxDepth, !result)"]
    )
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
    /// Runs on the 32 MB stack worker pool so deep operator chains & syntax teardowns never
    /// overflow a 544 KB Swift Concurrency cooperative task thread (Report #20 §2).
    public static func generate(
        for contract: FunctionContract,
        catalog: VerificationCatalog = VerificationCatalog()
    ) throws(VCGenError) -> GeneratedUnit {
        let outcome: Result<GeneratedUnit, VCGenError> = SafeSwiftParser.runOnLargeStack {
            do throws(VCGenError) {
                return .success(try generateOnCurrentStack(for: contract, catalog: catalog))
            } catch {
                return .failure(error)
            }
        }
        return try outcome.get()
    }

    private static func generateOnCurrentStack(
        for contract: FunctionContract,
        catalog: VerificationCatalog
    ) throws(VCGenError) -> GeneratedUnit {
        guard let body = contract.body else {
            throw .unsupported("`\(contract.qualifiedName)` has no function body to verify")
        }
        if let specIssue = contract.specIssue {
            throw .unsupported(specIssue)
        }
        if contract.hasGenerics {
            throw .unsupported("generic function or generic type member `\(contract.qualifiedName)` is unsupported")
        }
        guard let returnType = contract.returnType else {
            throw .unsupported(
                "unsupported return type `\(contract.returnTypeSpelling)` in `\(contract.qualifiedName)`"
            )
        }
        // F20 / G1: reject shadowed stdlib primitive types used in contract signature
        for typeSpelling in [contract.returnTypeSpelling] + contract.parameters.map(\.typeSpelling) {
            let trimmed = trimSpaces(typeSpelling)
            if catalog.isBuiltinShadowed(trimmed, in: contract.enclosingType) {
                throw .unsupported("type `\(trimmed)` is shadowed by a user declaration/typealias in corpus")
            }
        }
        // F09 / F21: reject structs with property observers/wrappers/computed setters or unencapsulated invariants
        // on instance/mutating/initializer members (static pure helper methods don't touch `self`!).
        if contract.memberKind != .freeOrStatic,
            let enclosing = contract.enclosingType,
            let issue = catalog.structIssues[enclosing]
        {
            throw .unsupported(issue)
        }
        for param in contract.parameters {
            if case .record(let sName) = param.type, let issue = catalog.structIssues[sName] {
                throw .unsupported(issue)
            }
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

        // Check that `requires` clauses themselves are trap-free under prior preconditions (c24b)!
        var preconditionTerms: [String] = []
        for req in contract.requires {
            let expr = try parseExpression(req, context: "requires")
            let term = try builder.lower(
                expr,
                in: LowerContext(
                    env: initialEnv,
                    oldEnv: builder.initialValues,
                    enclosingType: contract.enclosingType,
                    pathCond: smtAnd(structuralAssumptions + preconditionTerms),
                    checkTraps: false,
                    inSpecClause: true
                )
            )
            guard term.type == .bool else { throw .unsupported("`requires` clause `\(req)` must have type Bool") }
            preconditionTerms.append(term.smt)
        }
        let preConj = smtAnd(structuralAssumptions + preconditionTerms)

        // G3 (`a12_param_field_alias`, `a13_init_swap`): Swift parameters ALWAYS shadow same-named
        // struct fields, so `self.lo = hi` must NEVER mirror into parameter `lo`!
        let initialState = ExecState(
            env: initialEnv,
            pathCond: preConj,
            returned: nil,
            localShadowed: Set(contract.parameters.map(\.name))
        )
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
        // H4: ALWAYS emit a non-vacuity `sat` witness obligation even when preconditions are trivial,
        // so emitted `.smt2` files always have `; expect: sat unsat ...` and pass strict non-vacuity checks!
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

        appendCheckObligations(
            builder.checks[...],
            contractName: contract.name,
            logic: logic,
            decls: builder.extraDecls,
            into: &obligations
        )

        let existingChecksCount = builder.checks.count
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
                structInvariantPrefix: "self",
                enclosingStruct: structSpec,
                logic: logic,
                builder: &builder,
                into: &obligations
            )
        }
        // G5 (`b6_inout_other_invariant`): every `inout` struct parameter with `@Invariant` MUST
        // preserve its own type invariant on all exit paths!
        for param in contract.parameters where param.isInout {
            if case .record(let sName) = param.type,
                let paramSpec = catalog.structs[sName],
                !paramSpec.invariants.isEmpty
            {
                try appendClauseObligations(
                    clauses: paramSpec.invariants,
                    kind: .typeInvariant,
                    idPrefix: "\(contract.name)_inout_\(param.name)_invariant",
                    label: "inout parameter `\(param.name)` type invariant",
                    states: finalStates,
                    bindResult: false,
                    structInvariantPrefix: param.name,
                    enclosingStruct: paramSpec,
                    logic: logic,
                    builder: &builder,
                    into: &obligations
                )
            }
        }
        try appendClauseObligations(
            clauses: contract.ensures,
            kind: .postcondition,
            idPrefix: "\(contract.name)_ensures",
            label: "postcondition",
            states: finalStates,
            bindResult: true,
            structInvariantPrefix: nil,
            enclosingStruct: enclosingStruct,
            logic: logic,
            builder: &builder,
            into: &obligations
        )
        // Emit any trap-freedom checks triggered while lowering postconditions/invariants (c24_ensures_overflow).
        if builder.checks.count > existingChecksCount {
            appendCheckObligations(
                builder.checks[existingChecksCount...],
                contractName: contract.name,
                logic: logic,
                decls: builder.extraDecls,
                into: &obligations
            )
        }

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

    private static func appendCheckObligations(
        _ checks: ArraySlice<PendingCheck>,
        contractName: String,
        logic: String,
        decls: [String],
        into obligations: inout [ProofObligation]
    ) {
        for idx in checks.indices {
            let check = checks[idx]
            obligations.append(
                ProofObligation(
                    id: "\(contractName)_\(check.kind.rawValue)_\(idx + 1)",
                    kind: check.kind,
                    description: check.description,
                    smt2: renderSingleQuery(
                        logic: logic,
                        headerComment: "\(check.kind.rawValue): \(check.description)",
                        decls: decls,
                        assertions: ["(assert (and \(check.pathCond) (not \(check.condition))))"],
                        getModel: true
                    ),
                    expected: "unsat"
                )
            )
        }
    }

    static func bindSelfFields(
        of structSpec: StructSpec,
        prefix: String = "self",
        from source: [String: TypedTerm],
        into target: inout [String: TypedTerm]
    ) {
        for field in structSpec.fields {
            if let term = source["\(prefix).\(field.name)"] {
                target[field.name] = term
                target["self.\(field.name)"] = term
            }
        }
    }

    private static func appendClauseObligations(
        clauses: [String],
        kind: ProofObligation.Kind,
        idPrefix: String,
        label: String,
        states: [ExecState],
        bindResult: Bool,
        structInvariantPrefix: String?,
        enclosingStruct: StructSpec?,
        logic: String,
        builder: inout Builder,
        into obligations: inout [ProofObligation]
    ) throws(VCGenError) {
        for (idx, clause) in clauses.enumerated() {
            let expr = try parseExpression(clause, context: label)
            var violations: [String] = []
            for state in states {
                var postEnv: [String: TypedTerm] = [:]
                if let invPrefix = structInvariantPrefix, let structSpec = enclosingStruct {
                    bindSelfFields(of: structSpec, prefix: invPrefix, from: state.env, into: &postEnv)
                } else {
                    if let structSpec = enclosingStruct {
                        bindSelfFields(of: structSpec, from: state.env, into: &postEnv)
                    }
                    // F06 & G2 (`a3_param_shadow_ensures`): non-`inout` Swift parameters are immutable
                    // and MUST be read from `builder.initialValues` so a local `let a = a &+ 1` inside
                    // the body can NEVER shadow the parameter in `ensures`!
                    for param in builder.contract.parameters {
                        let sourceEnv = param.isInout ? state.env : builder.initialValues
                        if let term = sourceEnv[param.name] {
                            postEnv[param.name] = term
                        }
                        if case .record(let sName) = param.type, let sSpec = builder.catalog.structs[sName] {
                            for field in sSpec.fields {
                                if let fTerm = sourceEnv["\(param.name).\(field.name)"] {
                                    postEnv["\(param.name).\(field.name)"] = fTerm
                                }
                            }
                        }
                    }
                    if bindResult, let ret = state.returned { postEnv["result"] = ret }
                }
                // Check for traps inside postcondition/invariant expressions too (c24_ensures_overflow)!
                let term = try builder.lower(
                    expr,
                    in: LowerContext(
                        env: postEnv,
                        oldEnv: builder.initialValues,
                        enclosingType: builder.contract.enclosingType,
                        pathCond: state.pathCond,
                        checkTraps: true,
                        inSpecClause: true
                    )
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
        /// Scope-isolated `old(...)` bindings (caller's `initialValues` at top-level; callee's pre-call args at call sites, G2).
        var oldEnv: [String: TypedTerm]
        /// Lexical enclosing type for unqualified call resolution (callee's `enclosingType` inside inlined `@Pure` bodies, G1).
        var enclosingType: String?
        var pathCond: String
        var checkTraps: Bool
        var depth: Int = 0
        var callDepth: Int = 0
        /// True ONLY at the top level of a statement / assignment RHS / return expr (RT-FV5).
        var allowSideEffectingCall: Bool = false
        /// True ONLY while lowering specification predicates (`requires`, `ensures`, `@Invariant`,
        /// `#proofAssert`, `#loopInvariant`) — never inside Swift function bodies (RT-18.2).
        var inSpecClause: Bool = false

        func nested(
            pathCond: String? = nil,
            checkTraps: Bool? = nil,
            allowSideEffectingCall: Bool = false
        ) -> LowerContext {
            LowerContext(
                env: env,
                oldEnv: oldEnv,
                enclosingType: enclosingType,
                pathCond: pathCond ?? self.pathCond,
                checkTraps: checkTraps ?? self.checkTraps,
                depth: depth + 1,
                callDepth: callDepth,
                allowSideEffectingCall: allowSideEffectingCall,
                inSpecClause: inSpecClause
            )
        }

        func withCalleeScope(
            env newEnv: [String: TypedTerm],
            oldEnv newOldEnv: [String: TypedTerm],
            enclosingType newEnclosing: String?,
            checkTraps: Bool? = nil,
            stepCall: Bool = false,
            inSpecClause: Bool = false
        ) -> LowerContext {
            LowerContext(
                env: newEnv,
                oldEnv: newOldEnv,
                enclosingType: newEnclosing,
                pathCond: pathCond,
                checkTraps: checkTraps ?? self.checkTraps,
                depth: depth + 1,
                callDepth: stepCall ? callDepth + 1 : callDepth,
                allowSideEffectingCall: false,
                inSpecClause: inSpecClause
            )
        }
    }

    struct ExecState {
        var env: [String: TypedTerm]
        var pathCond: String
        var returned: TypedTerm?
        /// Identifiers currently bound by local `let`/`var` declarations (so writes to `x` do NOT
        /// mirror to `self.x`, and `self.x` mutations do NOT clobber local `x`) (F06).
        var localShadowed: Set<String> = []
    }

    struct PendingCheck {
        let kind: ProofObligation.Kind
        let description: String
        let pathCond: String
        let condition: String
    }

    struct Builder {
        static let maxDepth = 512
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
        /// Path-guarded callee postconditions `(callPathCond, postcondition)` emitted as `(=> callPathCond post)` (F19).
        var callAssumptions: [(pathCond: String, condition: String)] = []
        /// Whether a mutating callee was invoked during the current expression, requiring `self.*` havoc (F08).
        var pendingMutatedSelf = false
        /// Pre-allocated post-call havoc terms for `inout` arguments so callee `ensures` and caller
        /// post-state bind to the EXACT same post-call value (and fresh slice length!) (F08, G2, G3).
        var pendingInoutUpdates: [(targetKey: String, freshTerm: TypedTerm)] = []
        var freshCounter = 0
        var usesArrays = false

        init(contract: FunctionContract, returnType: SpecType, catalog: VerificationCatalog) {
            self.contract = contract
            self.functionName = contract.name
            self.returnType = returnType
            self.mayTrap = contract.mayTrap
            self.catalog = catalog
        }

        mutating func lowerAndCheckCondition(
            _ expr: ExprSyntax,
            kind: ProofObligation.Kind,
            description: String,
            in ctx: LowerContext,
            context: String
        ) throws(VCGenError) -> String {
            let cond = try lowerBoolCondition(expr, in: ctx, context: context)
            checks.append(.init(kind: kind, description: description, pathCond: ctx.pathCond, condition: cond))
            return cond
        }

        mutating func freshConst(prefix: String, type: SpecType) -> TypedTerm {
            freshCounter += 1
            let name = smtIdent("\(prefix)__\(freshCounter)")
            extraDecls.append("(declare-const \(name) \(type.smtSort))")
            return TypedTerm(smt: name, type: type)
        }

        /// Allocates a fresh symbolic value of `type`, including a fresh `lengthSMT` for dynamic
        /// slices so `inout` / loop havoc never retains a stale pre-mutation length (G2 `a18_inout_len_change`).
        mutating func freshHavocTerm(prefix: String, type: SpecType) -> TypedTerm {
            let base = freshConst(prefix: prefix, type: type)
            if case .slice(_, let fixedCount) = type {
                let lenSMT: String
                if let fixedCount {
                    lenSMT = "(_ bv\(fixedCount) 64)"
                } else {
                    freshCounter += 1
                    lenSMT = smtIdent("\(prefix)_len__\(freshCounter)")
                    extraDecls.append("(declare-const \(lenSMT) (_ BitVec 64))")
                }
                return TypedTerm(smt: base.smt, type: type, lengthSMT: lenSMT)
            }
            return base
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
                let cond = try lower(
                    expr,
                    in: LowerContext(
                        env: fieldEnv,
                        oldEnv: fieldEnv,
                        enclosingType: spec.name,
                        pathCond: "true",
                        checkTraps: false
                    )
                )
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
        guard case .parsed(let parsed) = SafeSwiftParser.parse(source: source) else {
            throw .unsupported("nesting limit exceeded in `\(context)`: `\(source)`")
        }
        guard parsed.statements.count == 1, case .expr(let expr) = parsed.statements.first?.item, !parsed.hasError
        else {
            throw .unsupported("invalid Swift expression in `\(context)`: `\(source)`")
        }
        return foldOperators(expr)
    }

    static func foldOperators(_ expr: ExprSyntax) -> ExprSyntax {
        if let seq = expr.as(SequenceExprSyntax.self), seq.elements.count > 8_000 {
            return expr
        }
        return (try? OperatorTable.standardOperators.foldAll(expr).as(ExprSyntax.self)) ?? expr
    }

    static func smtIdent(_ name: String) -> String {
        // F20/c20: sanitize SMT-LIB2 quoted-symbol delimiters `|` and `\` so raw Swift identifiers
        // (e.g. `` `a|) (assert false) (declare-const |b` ``) can NEVER break out of |...|!
        let safe = name.unicodeScalars.map { scalar -> String in
            let v = scalar.value
            if v == 0x7C || v == 0x5C || v < 0x20 || v > 0x7E {
                return "_u\(String(v, radix: 16, uppercase: true))_"
            }
            return String(scalar)
        }.joined()
        return "|\(safe)|"
    }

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
