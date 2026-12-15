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
        case "Span", "MutableSpan", "Array", "UnsafeBufferPointer", "UnsafeMutableBufferPointer":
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
        self.body = body
        self.codeFingerprint = codeFingerprint
    }
}

/// Corpus-wide index of `@Spec` / `@Pure` callables and value `struct` definitions for modular verification.
public struct VerificationCatalog: Sendable {
    public var contracts: [FunctionContract]
    public var structs: [String: StructSpec]
    /// Built-in names (`min`, `max`, `precondition`, `assert`, `Int32`, `+`, `&+`, etc.) shadowed in the corpus (F20).
    public var shadowedBuiltins: Set<String>
    /// Non-`@Spec` callables in the corpus, used to prevent cross-type name capture (F20).
    public var unannotatedCallables: [(name: String, arity: Int, enclosingType: String?)]
    /// Per-struct soundness blockers (property observers/wrappers, computed setters, unencapsulated `@Invariant`s) (F09, F21).
    public var structIssues: [String: String]
    /// Qualified names of functions participating in direct or mutual recursion cycles (F22, RT-FV1).
    public var cyclicFunctions: Set<String>

    public init(
        contracts: [FunctionContract] = [],
        structs: [StructSpec] = [],
        shadowedBuiltins: Set<String> = [],
        unannotatedCallables: [(name: String, arity: Int, enclosingType: String?)] = [],
        structIssues: [String: String] = [:]
    ) {
        self.contracts = contracts
        var byName: [String: StructSpec] = [:]
        for s in structs { byName[s.name] = s }
        self.structs = byName
        self.shadowedBuiltins = shadowedBuiltins
        self.unannotatedCallables = unannotatedCallables
        self.structIssues = structIssues
        self.cyclicFunctions = []
        self.cyclicFunctions = computeCyclicFunctions()
    }

    private func computeCyclicFunctions() -> Set<String> {
        final class CallCollector: SyntaxVisitor {
            var calls: [(name: String, arity: Int)] = []
            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                let raw = node.calledExpression.trimmedDescription
                let clean = raw.hasPrefix("Self.") ? String(raw.dropFirst(5)) : raw
                calls.append((clean, node.arguments.count))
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
                if let target = lookup(callee: call.name, arity: call.arity, enclosingType: c.enclosingType) {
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

    /// Strict scope-aware callee lookup (F20):
    /// - Inside `enclosingType`, checks members of `enclosingType` first, then top-level free functions.
    /// - Outside any type (or when calling unqualified), ONLY resolves top-level free functions
    ///   (NEVER captures another struct's method of the same name!).
    /// - If an unannotated callable in the matching scope matches `(callee, arity)`, returns `nil`
    ///   so verification fails closed rather than binding the wrong `@Spec`.
    public func lookup(callee: String, arity: Int, enclosingType: String? = nil) -> FunctionContract? {
        if let enclosing = enclosingType {
            let sameType = contracts.filter {
                $0.enclosingType == enclosing && $0.name == callee && $0.parameters.count == arity
            }
            if sameType.count == 1 { return sameType[0] }
            if sameType.count > 1 { return nil }
            if unannotatedCallables.contains(where: {
                $0.enclosingType == enclosing && $0.name == callee && $0.arity == arity
            }) {
                return nil
            }
        }
        if callee.contains(".") {
            let parts = callee.split(separator: ".")
            if parts.count == 2 {
                let typeName = String(parts[0])
                let fnName = String(parts[1])
                let matches = contracts.filter {
                    $0.enclosingType == typeName && $0.name == fnName && $0.parameters.count == arity
                }
                return matches.count == 1 ? matches[0] : nil
            }
            return nil
        }
        if unannotatedCallables.contains(where: {
            $0.enclosingType == nil && $0.name == callee && $0.arity == arity
        }) {
            return nil
        }
        let freeMatches = contracts.filter {
            $0.enclosingType == nil && $0.name == callee && $0.parameters.count == arity
        }
        return freeMatches.count == 1 ? freeMatches[0] : nil
    }
}

func trimSpaces(_ text: String) -> String {
    let start = text.drop(while: \.isWhitespace)
    return String(start.reversed().drop(while: \.isWhitespace).reversed())
}
