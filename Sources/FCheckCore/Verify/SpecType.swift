internal import FCheckContracts
public import SwiftSyntax

/// Verification types supported in Profile v1+ formal verification (fail-closed outside this set).
public indirect enum SpecType: Equatable, Hashable, Sendable {
    case bool
    case int(bits: Int, signed: Bool)
    case void
    /// Contiguous sequence/buffer (`Span<T>`, `MutableSpan<T>`, `[T]`, `InlineArray<N, T>`).
    case slice(element: SpecType, fixedCount: Int?)
    /// Flat value `struct` whose stored properties are scalar `SpecType`s.
    case record(String)

    /// Parses a Swift type spelling into a `SpecType` (`Int`/`UInt` map to 64-bit).
    public static func parse(_ spelling: String, knownStructs: Set<String> = []) -> Self? {
        let s = trimSpaces(spelling)
        if let scalar = parseScalar(s) { return scalar }
        if s.hasPrefix("[") && s.hasSuffix("]") && !s.contains(":") {
            let inner = String(s.dropFirst().dropLast())
            if let elem = parseScalar(trimSpaces(inner)), elem != .void {
                return .slice(element: elem, fixedCount: nil)
            }
        }
        if let generic = parseGenericSlice(s) { return generic }
        if knownStructs.contains(s) { return .record(s) }
        return nil
    }

    private static func parseScalar(_ s: String) -> Self? {
        switch s {
        case "Bool": .bool
        case "Int", "Int64": .int(bits: 64, signed: true)
        case "Int32": .int(bits: 32, signed: true)
        case "Int16": .int(bits: 16, signed: true)
        case "Int8": .int(bits: 8, signed: true)
        case "UInt", "UInt64": .int(bits: 64, signed: false)
        case "UInt32": .int(bits: 32, signed: false)
        case "UInt16": .int(bits: 16, signed: false)
        case "UInt8": .int(bits: 8, signed: false)
        case "Void", "()": .void
        default: nil
        }
    }

    private static func parseGenericSlice(_ s: String) -> Self? {
        guard let lt = s.firstIndex(of: "<"), s.hasSuffix(">") else { return nil }
        let base = trimSpaces(String(s[..<lt]))
        let argsRaw = String(s[s.index(after: lt)..<s.index(before: s.endIndex)])
        let args = argsRaw.split(separator: ",").map { trimSpaces(String($0)) }
        switch base {
        case "Span", "MutableSpan", "Array":
            guard args.count == 1, let elem = parseScalar(args[0]), elem != .void else { return nil }
            return .slice(element: elem, fixedCount: nil)
        case "InlineArray":
            guard args.count == 2, let count = Int(args[0]), count >= 0,
                let elem = parseScalar(args[1]), elem != .void
            else { return nil }
            return .slice(element: elem, fixedCount: count)
        default:
            return nil
        }
    }

    /// Checks whether `bits` is a supported fixed-width Swift integer bit width (`8`, `16`, `32`, or `64`).
    @Proof(.realizes, .smt2("isSupportedBitWidth"))
    @Spec(
        ensures: [
            "implies(result, bits >= 8 && bits <= 64)",
            "implies(result, bits == 8 || bits == 16 || bits == 32 || bits == 64)",
        ]
    )
    public static func isSupportedBitWidth(_ bits: Int) -> Bool {
        bits == 8 || bits == 16 || bits == 32 || bits == 64
    }

    /// Computes the byte width (`1`, `2`, `4`, or `8`) for a supported integer bit width.
    @Proof(.realizes, .smt2("byteWidthForBits"))
    @Spec(
        requires: ["bits == 8 || bits == 16 || bits == 32 || bits == 64"],
        ensures: ["result >= 1", "result <= 8", "result * 8 == bits"]
    )
    public static func byteWidthForBits(_ bits: Int) -> Int {
        bits / 8
    }

    /// Computes the bit-width extension delta (`toBits - fromBits`) for widening integer casts.
    @Proof(.realizes, .smt2("wideningDeltaBits"))
    @Spec(
        requires: ["fromBits >= 8", "toBits >= fromBits", "toBits <= 64"],
        ensures: ["result >= 0", "result <= 56", "fromBits + result == toBits"]
    )
    public static func wideningDeltaBits(fromBits: Int, toBits: Int) -> Int {
        toBits - fromBits
    }

    /// Checks whether a shift amount `amount` stays strictly within `0 ..< bits` without trapping.
    @Proof(.realizes, .smt2("isSafeShiftAmount"))
    @Spec(
        requires: ["bits >= 8", "bits <= 64"],
        ensures: ["implies(result, amount >= 0 && amount < bits)", "implies(amount < 0 || amount >= bits, !result)"]
    )
    public static func isSafeShiftAmount(_ amount: Int, bits: Int) -> Bool {
        amount >= 0 && amount < bits
    }

    /// Returns `true` whenever converting `(fromBits, fromSigned)` to `(toBits, toSigned)` can trap
    /// and therefore requires a range obligation in `BitVecVCGen`.
    @Proof(.realizes, .smt2("needsNarrowingRangeCheck"))
    @Spec(
        requires: ["fromBits >= 8", "toBits >= 8"],
        ensures: [
            "implies(toBits < fromBits, result)",
            "implies(fromSigned != toSigned && toBits <= fromBits, result)",
        ]
    )
    public static func needsNarrowingRangeCheck(
        fromBits: Int,
        toBits: Int,
        fromSigned: Bool,
        toSigned: Bool
    ) -> Bool {
        if toBits < fromBits {
            return true
        }
        if fromSigned != toSigned {
            return toBits == fromBits || fromSigned
        }
        return false
    }

    public var isScalar: Bool {
        switch self {
        case .bool, .int, .void: true
        case .slice, .record: false
        }
    }

    public var smtSort: String {
        switch self {
        case .bool, .void: "Bool"
        case .int(let bits, _): "(_ BitVec \(bits))"
        case .slice(let elem, _): "(Array (_ BitVec 64) \(elem.smtSort))"
        case .record(let name): name
        }
    }

    public var leanType: String {
        switch self {
        case .bool: "Bool"
        case .int(let bits, let signed): signed ? "Int\(bits)" : "UInt\(bits)"
        case .void: "Unit"
        case .slice(let elem, _): "Array \(elem.leanType)"
        case .record(let name): name
        }
    }

    public var rocqType: String {
        switch self {
        case .bool: "bool"
        case .int: "Z"
        case .void: "unit"
        case .slice(let elem, _): "list \(elem.rocqType)"
        case .record(let name): name
        }
    }

    public var swiftType: String {
        switch self {
        case .bool: "Bool"
        case .int(let bits, let signed): signed ? "Int\(bits)" : "UInt\(bits)"
        case .void: "Void"
        case .slice(let elem, let fixed):
            fixed.map { "InlineArray<\($0), \(elem.swiftType)>" } ?? "[\(elem.swiftType)]"
        case .record(let name): name
        }
    }
}

/// One parameter of a `@Spec`-annotated function or initializer.
public struct SpecParameter: Equatable, Sendable {
    public var label: String
    public var name: String
    public var typeSpelling: String
    public var type: SpecType?
    public var isInout: Bool

    public init(label: String, name: String, typeSpelling: String, type: SpecType?, isInout: Bool) {
        self.label = label
        self.name = name
        self.typeSpelling = typeSpelling
        self.type = type
        self.isInout = isInout
    }
}

/// A flat value `struct` whose stored properties are scalar `SpecType`s, together with its `@Invariant`s.
public struct StructSpec: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public var name: String
        public var typeSpelling: String
        public var type: SpecType

        public init(name: String, typeSpelling: String, type: SpecType) {
            self.name = name
            self.typeSpelling = typeSpelling
            self.type = type
        }
    }

    public var name: String
    public var fields: [Field]
    public var invariants: [String]
    public var path: String
    public var line: Int

    public init(name: String, fields: [Field], invariants: [String], path: String, line: Int) {
        self.name = name
        self.fields = fields
        self.invariants = invariants
        self.path = path
        self.line = line
    }
}

/// A Swift function, method, or initializer annotated with `@Spec` / `@fc:spec` or `@Pure`.
public struct FunctionContract: Sendable {
    public enum MemberKind: String, Sendable, Equatable {
        case freeOrStatic
        case instanceMethod
        case mutatingMethod
        case initializer
    }

    public var name: String
    public var qualifiedName: String
    public var enclosingType: String?
    public var memberKind: MemberKind
    public var path: String
    public var line: Int
    public var column: Int
    public var parameters: [SpecParameter]
    public var returnTypeSpelling: String
    public var returnType: SpecType?
    public var requires: [String]
    public var ensures: [String]
    public var decreases: String?
    public var mayTrap: Bool
    public var mayDiverge: Bool
    public var mayThrow: Bool
    public var isPure: Bool
    public var hasExplicitSpec: Bool
    public var hasGenerics: Bool
    public var specIssue: String?
    public var body: CodeBlockSyntax?
    public var codeFingerprint: String

    public var isStaticOrTopLevel: Bool { memberKind == .freeOrStatic }

    public init(
        name: String,
        qualifiedName: String,
        enclosingType: String? = nil,
        memberKind: MemberKind = .freeOrStatic,
        path: String,
        line: Int,
        column: Int,
        parameters: [SpecParameter],
        returnTypeSpelling: String,
        returnType: SpecType?,
        requires: [String],
        ensures: [String],
        decreases: String?,
        mayTrap: Bool,
        mayDiverge: Bool,
        mayThrow: Bool,
        isPure: Bool,
        hasExplicitSpec: Bool = true,
        hasGenerics: Bool = false,
        specIssue: String? = nil,
        body: CodeBlockSyntax?,
        codeFingerprint: String
    ) {
        self.name = name
        self.qualifiedName = qualifiedName
        self.enclosingType = enclosingType
        self.memberKind = memberKind
        self.path = path
        self.line = line
        self.column = column
        self.parameters = parameters
        self.returnTypeSpelling = returnTypeSpelling
        self.returnType = returnType
        self.requires = requires
        self.ensures = ensures
        self.decreases = decreases
        self.mayTrap = mayTrap
        self.mayDiverge = mayDiverge
        self.mayThrow = mayThrow
        self.isPure = isPure
        self.hasExplicitSpec = hasExplicitSpec
        self.hasGenerics = hasGenerics
        self.specIssue = specIssue
        self.body = body
        self.codeFingerprint = codeFingerprint
    }
}

/// Non-`@Spec` callable signature recorded to prevent false name capture (F20, G1, Report #15 §2).
public struct UnannotatedCallable: Sendable, Hashable {
    public var name: String
    public var labels: [String]
    public var enclosingType: String?
    public var hasDefaultArg: Bool

    public init(name: String, labels: [String], enclosingType: String?, hasDefaultArg: Bool = false) {
        self.name = name
        self.labels = labels
        self.enclosingType = enclosingType
        self.hasDefaultArg = hasDefaultArg
    }
}

/// Corpus-wide index of `@Spec` / `@Pure` callables and value `struct` definitions for modular verification.
public struct VerificationCatalog: Sendable {
    public var contracts: [FunctionContract]
    public var structs: [String: StructSpec]
    /// Globally shadowed built-in names (`min`, `max`, `precondition`, `assert`, `Int32`, `+`, etc.) (F20, G1).
    public var shadowedBuiltins: Set<String>
    /// Built-in names shadowed inside a specific enclosing type (e.g. `S.max`, `S.min`, `S.precondition`) (G1).
    public var shadowedBuiltinsByScope: [String: Set<String>]
    /// Non-`@Spec` callables in the corpus, used to prevent cross-type or label-overload name capture (F20, G1).
    public var unannotatedCallables: [UnannotatedCallable]
    /// Member names declared inside any `protocol` or `extension` in the corpus (G1).
    public var protocolOrExtensionMembers: Set<String>
    /// Types in the corpus that have an inheritance clause (potential protocol conformances) (G1).
    public var typesWithConformances: Set<String>
    /// All nested type & typealias names declared inside each enclosing scope (Report #15 §2 `n4`, `n9`).
    public var nestedTypeNamesByScope: [String: Set<String>]
    /// Global typealias names declared in the corpus (Report #15 §2 `n9`).
    public var globalTypeAliases: Set<String>
    /// Per-struct soundness blockers (observers/wrappers/computed setters, unencapsulated `@Invariant`s) (F09, F21, G5).
    public var structIssues: [String: String]
    /// Qualified names of functions participating in direct or mutual recursion cycles (F22, RT-FV1).
    public var cyclicFunctions: Set<String>

    public init(
        contracts: [FunctionContract] = [],
        structs: [StructSpec] = [],
        shadowedBuiltins: Set<String> = [],
        shadowedBuiltinsByScope: [String: Set<String>] = [:],
        unannotatedCallables: [UnannotatedCallable] = [],
        protocolOrExtensionMembers: Set<String> = [],
        typesWithConformances: Set<String> = [],
        nestedTypeNamesByScope: [String: Set<String>] = [:],
        globalTypeAliases: Set<String> = [],
        structIssues: [String: String] = [:]
    ) {
        self.contracts = contracts
        var byName: [String: StructSpec] = [:]
        for s in structs { byName[s.name] = s }
        self.structs = byName
        self.shadowedBuiltins = shadowedBuiltins
        self.shadowedBuiltinsByScope = shadowedBuiltinsByScope
        self.unannotatedCallables = unannotatedCallables
        self.protocolOrExtensionMembers = protocolOrExtensionMembers
        self.typesWithConformances = typesWithConformances
        self.nestedTypeNamesByScope = nestedTypeNamesByScope
        self.globalTypeAliases = globalTypeAliases
        self.structIssues = structIssues
        self.cyclicFunctions = []
        self.cyclicFunctions = computeCyclicFunctions()
    }

    /// Returns `true` if built-in `name` is shadowed globally or in `enclosingType` (or any outer ancestor type) (G1).
    public func isBuiltinShadowed(_ name: String, in enclosingType: String?) -> Bool {
        if shadowedBuiltins.contains(name) { return true }
        for scope in Self.enclosingScopeChain(enclosingType) {
            if shadowedBuiltinsByScope[scope]?.contains(name) == true { return true }
        }
        return false
    }

    static func enclosingScopeChain(_ enclosingType: String?) -> [String] {
        guard let enclosingType, !enclosingType.isEmpty else { return [] }
        let parts = enclosingType.split(separator: ".").map(String.init)
        var chain: [String] = []
        for count in stride(from: parts.count, through: 1, by: -1) {
            chain.append(parts.prefix(count).joined(separator: "."))
        }
        return chain
    }

    private func computeCyclicFunctions() -> Set<String> {
        final class CallCollector: SyntaxVisitor {
            var calls: [(name: String, labels: [String])] = []
            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                let raw = node.calledExpression.trimmedDescription
                let clean = raw.hasPrefix("Self.") ? String(raw.dropFirst(5)) : raw
                let labels = node.arguments.map { $0.label?.text ?? "_" }
                calls.append((clean, labels))
                return .visitChildren
            }
        }
        var adj: [String: Set<String>] = [:]
        for c in contracts {
            guard let body = c.body else { continue }
            let collector = CallCollector(viewMode: .sourceAccurate)
            collector.walk(body)
            var targets: Set<String> = []
            for call in collector.calls {
                if let target = lookup(callee: call.name, labels: call.labels, enclosingType: c.enclosingType) {
                    targets.insert(target.qualifiedName)
                }
            }
            adj[c.qualifiedName] = targets
        }
        var cyclic: Set<String> = []
        for c in contracts {
            let start = c.qualifiedName
            var stack = Array(adj[start] ?? [])
            var visited: Set<String> = []
            while let cur = stack.popLast() {
                if cur == start {
                    cyclic.insert(start)
                    break
                }
                if visited.insert(cur).inserted {
                    stack.append(contentsOf: adj[cur] ?? [])
                }
            }
        }
        return cyclic
    }

    /// Strict scope-aware, label-aware callee lookup (F20, G1, Report #15 §2 `n1`/`n4`/`n9`).
    public func lookup(callee: String, labels: [String], enclosingType: String? = nil) -> FunctionContract? {
        if callee.contains(".") {
            let dotIdx = callee.lastIndex(of: ".")!
            let typeName = String(callee[..<dotIdx])
            let fnName = String(callee[callee.index(after: dotIdx)...])
            let headType = String(typeName.split(separator: ".").first ?? Substring(typeName))
            // Report #15 §2 (`n4_nested_type_qualified`, `n9_typealias_qualified`):
            // if `headType` is shadowed by a nested type or typealias in `enclosingType` (or any outer
            // ancestor scope), or by a global typealias, resolve to that inner type first or fail closed!
            if globalTypeAliases.contains(headType) { return nil }
            for scope in Self.enclosingScopeChain(enclosingType) {
                if nestedTypeNamesByScope[scope]?.contains(headType) == true {
                    let nestedTarget = "\(scope).\(typeName)"
                    if unannotatedCallables.contains(where: {
                        $0.enclosingType == nestedTarget && $0.name == fnName
                            && ($0.labels == labels || ($0.hasDefaultArg && $0.labels.count >= labels.count))
                    }) {
                        return nil
                    }
                    let nestedMatches = contracts.filter {
                        $0.enclosingType == nestedTarget && $0.name == fnName && $0.parameters.map(\.label) == labels
                    }
                    return nestedMatches.count == 1 ? nestedMatches[0] : nil
                }
            }
            if unannotatedCallables.contains(where: {
                $0.enclosingType == typeName && $0.name == fnName
                    && ($0.labels == labels || ($0.hasDefaultArg && $0.labels.count >= labels.count))
            }) {
                return nil
            }
            let matches = contracts.filter {
                $0.enclosingType == typeName && $0.name == fnName && $0.parameters.map(\.label) == labels
            }
            return matches.count == 1 ? matches[0] : nil
        }

        let scopeChain = Self.enclosingScopeChain(enclosingType)
        for scope in scopeChain {
            // Report #15 §2 (`n1_default_arg_member`): an unannotated member with default arguments
            // (`g(_:_: Int = 0)`) wins over a free `@Spec g(_:)` in Swift — fail closed!
            let unannotatedHit = unannotatedCallables.contains {
                $0.enclosingType == scope && $0.name == callee
                    && ($0.labels == labels || $0.labels.count == labels.count
                        || ($0.hasDefaultArg && $0.labels.count >= labels.count))
            }
            let matches = contracts.filter {
                $0.enclosingType == scope && $0.name == callee && $0.parameters.map(\.label) == labels
            }
            if unannotatedHit { return nil }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { return nil }
            if typesWithConformances.contains(scope) && protocolOrExtensionMembers.contains(callee) {
                return nil
            }
        }

        if unannotatedCallables.contains(where: {
            $0.enclosingType == nil && $0.name == callee
                && ($0.labels == labels || ($0.hasDefaultArg && $0.labels.count >= labels.count))
        }) {
            return nil
        }
        let freeMatches = contracts.filter {
            $0.enclosingType == nil && $0.name == callee && $0.parameters.map(\.label) == labels
        }
        return freeMatches.count == 1 ? freeMatches[0] : nil
    }
}

func trimSpaces(_ text: String) -> String {
    let start = text.drop(while: \.isWhitespace)
    return String(start.reversed().drop(while: \.isWhitespace).reversed())
}
