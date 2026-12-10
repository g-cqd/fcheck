public import SwiftSyntax

/// Fixed-width scalar types supported in Profile v1 formal verification.
///
/// Any type outside this closed set fails closed rather than being silently approximated.
public enum SpecType: Equatable, Hashable, Sendable, Codable {
    case bool
    case int(bits: Int, signed: Bool)
    case void

    /// Parses a Swift standard library scalar type spelling (`Int`/`UInt` map to 64-bit).
    public static func parse(_ spelling: String) -> Self? {
        switch spelling.trimmingSpaces() {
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

    public var smtSort: String {
        switch self {
        case .bool: "Bool"
        case .int(let bits, _): "(_ BitVec \(bits))"
        case .void: "Bool"
        }
    }

    public var leanType: String {
        switch self {
        case .bool: "Bool"
        case .int(let bits, let signed):
            signed ? "Int\(bits)" : "UInt\(bits)"
        case .void: "Unit"
        }
    }

    public var rocqType: String {
        switch self {
        case .bool: "bool"
        case .int: "Z"
        case .void: "unit"
        }
    }

    public var swiftType: String {
        switch self {
        case .bool: "Bool"
        case .int(let bits, let signed):
            signed ? "Int\(bits)" : "UInt\(bits)"
        case .void: "Void"
        }
    }
}

/// One parameter of a `@Spec`-annotated function.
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

/// A Swift function annotated with `@Spec(...)`, extracted from syntax.
public struct FunctionContract: Sendable {
    public var name: String
    public var qualifiedName: String
    public var path: String
    public var line: Int
    public var column: Int
    public var isStaticOrTopLevel: Bool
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
    public var body: CodeBlockSyntax?
    public var codeFingerprint: String

    public init(
        name: String,
        qualifiedName: String,
        path: String,
        line: Int,
        column: Int,
        isStaticOrTopLevel: Bool = true,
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
        body: CodeBlockSyntax?,
        codeFingerprint: String
    ) {
        self.name = name
        self.qualifiedName = qualifiedName
        self.path = path
        self.line = line
        self.column = column
        self.isStaticOrTopLevel = isStaticOrTopLevel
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
        self.body = body
        self.codeFingerprint = codeFingerprint
    }
}

private extension String {
    func trimmingSpaces() -> String {
        let start = drop(while: \.isWhitespace)
        return String(start.reversed().drop(while: \.isWhitespace).reversed())
    }
}
