internal import SwiftParser
internal import SwiftSyntax

/// Honest proof-strength tier classification (ported from `al` Study C & Wave 120):
/// distinguishes totality-only specs (Tier 0) from constant bounds (Tier 1), relational/conditional
/// invariants (Tier 2), and full functional equations (Tier 3).
public enum ProofStrengthTier: Int, Sendable, Codable, CaseIterable, Comparable {
    /// Zero `ensures` clauses (trap-freedom / termination / non-vacuity only).
    case tier0TotalOnly = 0
    /// Constant bounds or simple scalar predicate on `result` (no input parameter relation).
    case tier1RangeBounds = 1
    /// Relational invariant, implication (`implies`), ternary `? :`, `old(...)`, or struct/loop invariant.
    case tier2RelationalInvariant = 2
    /// Exact functional equation (`result == <expression of inputs>`).
    case tier3FunctionalEquation = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .tier0TotalOnly: "T0"
        case .tier1RangeBounds: "T1"
        case .tier2RelationalInvariant: "T2"
        case .tier3FunctionalEquation: "T3"
        }
    }
}

/// Summary statistics emitted by `fcheck verify --stats` and `--format json`.
public struct VerifyStats: Sendable, Codable, Equatable {
    public var totalFunctions: Int
    public var proved: Int
    public var failed: Int
    public var unsupported: Int
    public var vacuous: Int
    public var callSiteViolations: Int
    public var tier0: Int
    public var tier1: Int
    public var tier2: Int
    public var tier3: Int

    public init(
        totalFunctions: Int = 0,
        proved: Int = 0,
        failed: Int = 0,
        unsupported: Int = 0,
        vacuous: Int = 0,
        callSiteViolations: Int = 0,
        tier0: Int = 0,
        tier1: Int = 0,
        tier2: Int = 0,
        tier3: Int = 0
    ) {
        self.totalFunctions = totalFunctions
        self.proved = proved
        self.failed = failed
        self.unsupported = unsupported
        self.vacuous = vacuous
        self.callSiteViolations = callSiteViolations
        self.tier0 = tier0
        self.tier1 = tier1
        self.tier2 = tier2
        self.tier3 = tier3
    }

    public mutating func record(tier: ProofStrengthTier) {
        switch tier {
        case .tier0TotalOnly: tier0 += 1
        case .tier1RangeBounds: tier1 += 1
        case .tier2RelationalInvariant: tier2 += 1
        case .tier3FunctionalEquation: tier3 += 1
        }
    }

    public var summary: String {
        "tiers: T0=\(tier0), T1=\(tier1), T2=\(tier2), T3=\(tier3)"
            + " | vacuous=\(vacuous), unsupported=\(unsupported), call-site-violations=\(callSiteViolations)"
    }
}

/// Classifies a Swift `@Spec` ``FunctionContract`` into its honest ``ProofStrengthTier``.
public enum ProofTierClassifier {
    public static func classify(
        _ contract: FunctionContract,
        catalog: VerificationCatalog = VerificationCatalog()
    ) -> ProofStrengthTier {
        let paramNames = Set(contract.parameters.map(\.name))
        let hasStructInvariant: Bool =
            contract.enclosingType.flatMap { catalog.structs[$0]?.invariants.isEmpty == false } ?? false

        if contract.ensures.isEmpty {
            return hasStructInvariant && contract.memberKind != .freeOrStatic
                ? .tier2RelationalInvariant
                : .tier0TotalOnly
        }

        var highest = ProofStrengthTier.tier1RangeBounds
        for clause in contract.ensures {
            let tier = classifyClause(clause, paramNames: paramNames)
            if tier > highest { highest = tier }
        }
        return highest
    }

    private static func classifyClause(_ source: String, paramNames: Set<String>) -> ProofStrengthTier {
        guard case .parsed(let parsed) = SafeSwiftParser.parse(source: source),
            parsed.statements.count == 1,
            case .expr(let rawExpr) = parsed.statements.first?.item
        else { return .tier1RangeBounds }

        let expr = BitVecVCGen.foldOperators(rawExpr)
        if isFunctionalEquation(expr, paramNames: paramNames) {
            return .tier3FunctionalEquation
        }
        if isRelationalOrConditional(expr, paramNames: paramNames) {
            return .tier2RelationalInvariant
        }
        return .tier1RangeBounds
    }

    /// True iff `expr` is `result == <expr mentioning >=1 parameter>` (or symmetric `<expr> == result`).
    private static func isFunctionalEquation(_ expr: ExprSyntax, paramNames: Set<String>) -> Bool {
        guard let infix = expr.as(InfixOperatorExprSyntax.self),
            infix.operator.trimmedDescription == "=="
        else { return false }
        let lhsText = infix.leftOperand.trimmedDescription
        let rhsText = infix.rightOperand.trimmedDescription
        if lhsText == "result" {
            let rhsIdents = referencedIdentifiers(in: Syntax(infix.rightOperand))
            return !rhsIdents.isDisjoint(with: paramNames) && !rhsIdents.contains("result")
        }
        if rhsText == "result" {
            let lhsIdents = referencedIdentifiers(in: Syntax(infix.leftOperand))
            return !lhsIdents.isDisjoint(with: paramNames) && !lhsIdents.contains("result")
        }
        return false
    }

    private static func isRelationalOrConditional(_ expr: ExprSyntax, paramNames: Set<String>) -> Bool {
        var stack: [Syntax] = [Syntax(expr)]
        while let node = stack.popLast() {
            if node.is(TernaryExprSyntax.self) { return true }
            if let call = node.as(FunctionCallExprSyntax.self) {
                let callee = call.calledExpression.trimmedDescription
                if callee == "implies" || callee == "old" { return true }
            }
            if let ref = node.as(DeclReferenceExprSyntax.self), paramNames.contains(ref.baseName.text) {
                return true
            }
            for child in node.children(viewMode: .sourceAccurate) {
                stack.append(child)
            }
        }
        return false
    }

    private static func referencedIdentifiers(in root: Syntax) -> Set<String> {
        var names: Set<String> = []
        var stack: [Syntax] = [root]
        while let node = stack.popLast() {
            if let ref = node.as(DeclReferenceExprSyntax.self) {
                names.insert(ref.baseName.text)
            }
            for child in node.children(viewMode: .sourceAccurate) {
                stack.append(child)
            }
        }
        return names
    }
}
