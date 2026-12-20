public import SwiftSyntax

/// Extracts `@Spec` / `@fc:spec` / `@Pure` contracts and value `struct` `@Invariant` specs from Swift syntax.
public struct SpecScan: Sendable {
    public var contracts: [FunctionContract] = []
    public var structs: [StructSpec] = []
    public var invariants: [(type: String, condition: String, path: String, line: Int)] = []

    /// Globally shadowed built-ins, scalar operators, or stdlib types (F20, G1).
    public var shadowedBuiltins: Set<String> = []
    /// Built-in names shadowed inside a specific enclosing type (e.g. `S.max`, `S.min`, `S.precondition`) (G1).
    public var shadowedBuiltinsByScope: [String: Set<String>] = [:]
    /// Non-`@Spec` free functions / methods scanned across the corpus (F20, G1).
    public var unannotatedCallables: [UnannotatedCallable] = []
    /// Member names declared inside protocols or extensions (G1).
    public var protocolOrExtensionMembers: Set<String> = []
    /// Types with inheritance clauses (potential protocol conformances) (G1).
    public var typesWithConformances: Set<String> = []
    /// Nested types & typealiases declared inside each enclosing scope (Report #15 §2 `n4`, `n9`).
    public var nestedTypeNamesByScope: [String: Set<String>] = [:]
    /// Top-level `typealias` names declared in the corpus (Report #15 §2 `n9`).
    public var globalTypeAliases: Set<String> = []
    /// All corpus `typealias` names (to catch scalar operator overloads spelled via typealias, G1).
    public var typeAliasNames: Set<String> = []
    /// Raw operator overloads `(op, paramTypeSpellings, extendedType)` re-checked with corpus `typeAliasNames` (G1).
    public var operatorOverloads: [(op: String, paramTypes: [String], enclosingType: String?)] = []
    /// Types with unannotated `init` / failable `init?` / `mutating func` in extensions (G5).
    public var extensionInvariantBreaches: [String: String] = [:]
    /// Structs whose stored properties are not fully encapsulated or have unsupported property features (F09, F21, G5).
    public var structIssues: [String: String] = [:]

    public init(path: String, source: SourceFileSyntax) {
        let converter = SourceLocationConverter(fileName: path, tree: source)
        let collector = Collector(path: path, converter: converter)
        collector.walk(source)
        self.structs = collector.structs
        self.invariants = collector.invariants
        self.shadowedBuiltins = collector.shadowedBuiltins
        self.shadowedBuiltinsByScope = collector.shadowedBuiltinsByScope
        self.unannotatedCallables = collector.unannotatedCallables
        self.protocolOrExtensionMembers = collector.protocolOrExtensionMembers
        self.typesWithConformances = collector.typesWithConformances
        self.nestedTypeNamesByScope = collector.nestedTypeNamesByScope
        self.globalTypeAliases = collector.globalTypeAliases
        self.typeAliasNames = collector.typeAliasNames
        self.operatorOverloads = collector.operatorOverloads
        self.extensionInvariantBreaches = collector.extensionInvariantBreaches
        self.structIssues = collector.structIssues
        self.contracts = Self.resolveStructTypes(collector.contracts, known: Set(collector.structs.map(\.name)))
    }

    /// Combines scanned results from multiple files into a corpus-wide ``VerificationCatalog``.
    public static func catalog(
        from scans: [SpecScan],
        extraShadowedBuiltins: Set<String> = [],
        extraUnannotatedCallables: [UnannotatedCallable] = []
    ) -> VerificationCatalog {
        let structs = scans.flatMap(\.structs)
        let invariantStructNames = Set(structs.filter { !$0.invariants.isEmpty }.map(\.name))
        let contracts = resolveStructTypes(scans.flatMap(\.contracts), known: Set(structs.map(\.name)))
        var shadowed: Set<String> = extraShadowedBuiltins
        var shadowedByScope: [String: Set<String>] = [:]
        var unannotated: [UnannotatedCallable] = extraUnannotatedCallables
        var protoMembers: Set<String> = []
        var conformances: Set<String> = []
        var nestedByScope: [String: Set<String>] = [:]
        var globalAliases: Set<String> = []
        var allAliases: Set<String> = []
        var allOpOverloads: [(op: String, paramTypes: [String], enclosingType: String?)] = []
        var issues: [String: String] = [:]
        for s in scans {
            shadowed.formUnion(s.shadowedBuiltins)
            for (scope, names) in s.shadowedBuiltinsByScope {
                shadowedByScope[scope, default: []].formUnion(names)
            }
            unannotated.append(contentsOf: s.unannotatedCallables)
            protoMembers.formUnion(s.protocolOrExtensionMembers)
            conformances.formUnion(s.typesWithConformances)
            for (scope, names) in s.nestedTypeNamesByScope {
                nestedByScope[scope, default: []].formUnion(names)
            }
            globalAliases.formUnion(s.globalTypeAliases)
            allAliases.formUnion(s.typeAliasNames)
            allOpOverloads.append(contentsOf: s.operatorOverloads)
            for (k, v) in s.structIssues { issues[k] = v }
        }
        // G1 (`b2`/`b3`/`b4`): flag operator overloads touching scalar types via `Swift.Int32`, `Self`, or `typealias`.
        for ov in allOpOverloads {
            let touches =
                ov.paramTypes.isEmpty
                || ov.paramTypes.contains { raw in
                    let norm = Self.normalizeScalarTypeName(raw, enclosingType: ov.enclosingType)
                    return Collector.trackedScalarTypes.contains(norm) || allAliases.contains(norm)
                }
            if touches { shadowed.insert(ov.op) }
        }
        // G5 (`a21`/`a23`): flag any extension adding an unannotated `init` or `mutating func` to an `@Invariant` struct.
        for s in scans {
            for (typeName, reason) in s.extensionInvariantBreaches where invariantStructNames.contains(typeName) {
                if issues[typeName] == nil { issues[typeName] = reason }
            }
        }
        return VerificationCatalog(
            contracts: contracts,
            structs: structs,
            shadowedBuiltins: shadowed,
            shadowedBuiltinsByScope: shadowedByScope,
            unannotatedCallables: unannotated,
            protocolOrExtensionMembers: protoMembers,
            typesWithConformances: conformances,
            nestedTypeNamesByScope: nestedByScope,
            globalTypeAliases: globalAliases,
            structIssues: issues
        )
    }

    static func normalizeScalarTypeName(_ raw: String, enclosingType: String?) -> String {
        var s = trimSpaces(raw)
        if s.hasPrefix("inout ") { s = trimSpaces(String(s.dropFirst(6))) }
        if s == "Self", let enc = enclosingType { s = enc }
        if s.hasPrefix("Swift.") { s = String(s.dropFirst(6)) }
        return s
    }

    private static func resolveStructTypes(_ contracts: [FunctionContract], known: Set<String>) -> [FunctionContract] {
        contracts.map { raw in
            var copy = raw
            copy.parameters = raw.parameters.map { p in
                var pCopy = p
                if pCopy.type == nil { pCopy.type = SpecType.parse(p.typeSpelling, knownStructs: known) }
                return pCopy
            }
            if copy.returnType == nil {
                copy.returnType = SpecType.parse(raw.returnTypeSpelling, knownStructs: known)
            }
            return copy
        }
    }

    private final class Collector: SyntaxVisitor {
        private static func wordSet(_ words: String) -> Set<String> {
            Set(words.split(separator: " ").map(String.init))
        }

        static let trackedOperators: Set<String> = wordSet(
            "+ - * / % &+ &- &* & | ^ << >> &<< &>> == != < <= > >= && || ! ~"
        )
        static let trackedScalarTypes: Set<String> = wordSet(
            "Bool Int Int64 Int32 Int16 Int8 UInt UInt64 UInt32 UInt16 UInt8"
        )
        static let trackedBuiltinNames: Set<String> =
            trackedOperators
            .union(trackedScalarTypes)
            .union(wordSet("min max precondition assert implies old Void Array Span MutableSpan InlineArray"))
        static let compilerAttributes: Set<String> = wordSet(
            "usableFromInline inlinable inline available discardableResult MainActor Sendable unchecked preconcurrency objc nonobjc convention escaping autoclosure Spec Invariant Pure Proof frozen warn_unqualified_access backDeployed spi testable"
        )

        let path: String
        let converter: SourceLocationConverter
        var scope: [String] = []
        var genericScopeDepth = 0
        var inProtocolOrExtensionDepth = 0
        var structs: [StructSpec] = []
        var invariants: [(type: String, condition: String, path: String, line: Int)] = []
        var contracts: [FunctionContract] = []
        var shadowedBuiltins: Set<String> = []
        var shadowedBuiltinsByScope: [String: Set<String>] = [:]
        var unannotatedCallables: [UnannotatedCallable] = []
        var protocolOrExtensionMembers: Set<String> = []
        var typesWithConformances: Set<String> = []
        var nestedTypeNamesByScope: [String: Set<String>] = [:]
        var globalTypeAliases: Set<String> = []
        var typeAliasNames: Set<String> = []
        var operatorOverloads: [(op: String, paramTypes: [String], enclosingType: String?)] = []
        var extensionInvariantBreaches: [String: String] = [:]
        var structIssues: [String: String] = [:]

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        private func recordNestedTypeName(_ name: String) {
            let clean = stripBackticks(name)
            if Self.trackedBuiltinNames.contains(clean) {
                shadowedBuiltins.insert(clean)
            }
            if !scope.isEmpty {
                nestedTypeNamesByScope[scope.joined(separator: "."), default: []].insert(clean)
            }
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            let currentScope = scope.isEmpty ? nil : scope.joined(separator: ".")
            for binding in node.bindings {
                for rawName in collectPatternIdentifiers(binding.pattern) {
                    let clean = stripBackticks(rawName)
                    if Self.trackedBuiltinNames.contains(clean) {
                        if let currentScope {
                            shadowedBuiltinsByScope[currentScope, default: []].insert(clean)
                        } else {
                            shadowedBuiltins.insert(clean)
                        }
                    }
                }
            }
            return .skipChildren
        }

        override func visit(_ node: EnumCaseElementSyntax) -> SyntaxVisitorContinueKind {
            let clean = stripBackticks(node.name.text)
            if Self.trackedBuiltinNames.contains(clean) {
                if let currentScope = scope.isEmpty ? nil : scope.joined(separator: ".") {
                    shadowedBuiltinsByScope[currentScope, default: []].insert(clean)
                } else {
                    shadowedBuiltins.insert(clean)
                }
            }
            return .skipChildren
        }

        override func visit(_ node: AssociatedTypeDeclSyntax) -> SyntaxVisitorContinueKind {
            let name = stripBackticks(node.name.text)
            typeAliasNames.insert(name)
            recordNestedTypeName(name)
            return .skipChildren
        }

        override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
            let name = stripBackticks(node.name.text)
            typeAliasNames.insert(name)
            if scope.isEmpty {
                globalTypeAliases.insert(name)
                if Self.trackedBuiltinNames.contains(name) { shadowedBuiltins.insert(name) }
            } else {
                recordNestedTypeName(name)
            }
            return .skipChildren
        }

        private func recordGenericParams(_ clause: GenericParameterClauseSyntax?) -> Bool {
            guard let clause else { return false }
            for param in clause.parameters {
                let clean = stripBackticks(param.name.text)
                if Self.trackedBuiltinNames.contains(clean) {
                    shadowedBuiltins.insert(clean)
                }
            }
            return !clause.parameters.isEmpty
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            recordNestedTypeName(node.name.text)
            scope.append(node.name.text)
            if recordGenericParams(node.genericParameterClause) { genericScopeDepth += 1 }
            let typeName = scope.joined(separator: ".")
            if node.inheritanceClause != nil { typesWithConformances.insert(typeName) }
            let (invs, invIssue) = collectInvariants(
                attributes: node.attributes,
                leadingTrivia: node.leadingTrivia,
                typeName: typeName
            )
            var fields: [StructSpec.Field] = []
            var allScalar = true
            var hasUnsupportedMember: String? = invIssue
            var hasExplicitInit = false
            var hasUncheckedInit = false
            var hasUncheckedMutator = false
            var hasExternalMutableVar = false
            var invariantEscapeReason: String?

            // Report #15 §2 (`i5`): disallow Decodable/Codable/RawRepresentable/ExpressibleBy* conformances
            // that synthesize unverified initializers on `@Invariant` structs!
            if !invs.isEmpty, let inh = node.inheritanceClause {
                let inhText = inh.trimmedDescription
                for proto in ["Decodable", "Codable", "RawRepresentable", "ExpressibleBy"]
                where inhText.contains(proto) {
                    invariantEscapeReason =
                        "`@Invariant` struct `\(typeName)` conforms to `\(proto)` which can construct unverified values"
                }
            }

            for member in node.memberBlock.members {
                if let initDecl = member.decl.as(InitializerDeclSyntax.self) {
                    hasExplicitInit = true
                    let hasSpec = hasSpecAnnotation(attributes: initDecl.attributes, trivia: initDecl.leadingTrivia)
                    if !hasSpec || initDecl.optionalMark != nil { hasUncheckedInit = true }
                    continue
                }
                if let fnDecl = member.decl.as(FunctionDeclSyntax.self) {
                    let hasSpec =
                        hasSpecAnnotation(attributes: fnDecl.attributes, trivia: fnDecl.leadingTrivia)
                        || fnDecl.attributes.contains {
                            guard case .attribute(let a) = $0 else { return false }
                            return isAttribute(a, named: "Pure")
                        }
                    let isMutating = fnDecl.modifiers.contains { $0.name.tokenKind == .keyword(.mutating) }
                    if isMutating && !hasSpec {
                        hasUncheckedMutator = true
                    } else if !invs.isEmpty && !hasSpec {
                        // Report #15 §2 (`i3`, `i3b`): unannotated method or static factory inside an
                        // `@Invariant` struct can directly mutate a private field on a copy or construct
                        // an invalid instance!
                        invariantEscapeReason =
                            invariantEscapeReason
                            ?? "`@Invariant` struct `\(typeName)` has unverified member function `\(fnDecl.name.text)` that can access private fields"
                    }
                    continue
                }
                if member.decl.is(SubscriptDeclSyntax.self) {
                    if !invs.isEmpty {
                        // Report #15 §2 (`i4`): subscript setter can mutate private fields unchecked!
                        invariantEscapeReason =
                            invariantEscapeReason
                            ?? "`@Invariant` struct `\(typeName)` declares a subscript that can bypass invariant checks"
                    }
                    continue
                }
                if member.decl.is(StructDeclSyntax.self) || member.decl.is(ClassDeclSyntax.self)
                    || member.decl.is(EnumDeclSyntax.self) || member.decl.is(ActorDeclSyntax.self)
                {
                    if !invs.isEmpty {
                        // Report #15 §2 (`i13`): nested type inside `@Invariant` struct shares `private` access!
                        invariantEscapeReason =
                            invariantEscapeReason
                            ?? "`@Invariant` struct `\(typeName)` contains a nested type with `private` field access"
                    }
                    continue
                }
                guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
                let isStatic = varDecl.modifiers.contains {
                    $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
                }
                if isStatic {
                    if !invs.isEmpty {
                        // Report #15 §2 (`i10`): static property/closure inside `@Invariant` struct has
                        // `private` access and can produce an invalid `Self`!
                        invariantEscapeReason =
                            invariantEscapeReason
                            ?? "`@Invariant` struct `\(typeName)` has a `static` property that can construct unverified instances"
                    }
                    continue
                }
                let isVar = varDecl.bindingSpecifier.tokenKind == .keyword(.var)
                // Report #15 §2 (`i3c`): require strictly `private` (NOT `fileprivate`!) on `@Invariant`
                // mutable fields so free functions in the same file cannot mutate them unchecked!
                let isStrictlyPrivate = varDecl.modifiers.contains { $0.name.tokenKind == .keyword(.private) }
                let hasPropertyWrapper = varDecl.attributes.contains { elem in
                    guard case .attribute(let attr) = elem else { return false }
                    let attrName = attr.attributeName.trimmedDescription
                    return !Self.compilerAttributes.contains(attrName)
                }
                for binding in varDecl.bindings {
                    if let acc = binding.accessorBlock {
                        switch acc.accessors {
                        case .accessors(let list):
                            for item in list {
                                let spec = item.accessorSpecifier.text
                                if spec == "willSet" || spec == "didSet" {
                                    hasUnsupportedMember = "property observer `\(spec)` on `\(typeName)` is unsupported"
                                } else if spec == "set" || spec == "_modify" {
                                    hasUnsupportedMember = "computed property setter on `\(typeName)` is unsupported"
                                }
                            }
                        case .getter:
                            break
                        }
                        if !invs.isEmpty {
                            // Report #15 §2 (`i11`): computed property getter inside `@Invariant` struct
                            // has `private` access and can return a corrupted `Self` copy!
                            invariantEscapeReason =
                                invariantEscapeReason
                                ?? "`@Invariant` struct `\(typeName)` has an unverified computed property with `private` field access"
                        }
                        continue
                    }
                    if hasPropertyWrapper {
                        hasUnsupportedMember = "property wrapper on stored property of `\(typeName)` is unsupported"
                    }
                    if isVar && !isStrictlyPrivate { hasExternalMutableVar = true }
                    guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self),
                        let typeAnn = binding.typeAnnotation,
                        let specType = SpecType.parse(typeAnn.type.trimmedDescription),
                        specType.isScalar, specType != .void
                    else { allScalar = false; continue }
                    fields.append(
                        .init(
                            name: pattern.identifier.text,
                            typeSpelling: typeAnn.type.trimmedDescription,
                            type: specType
                        )
                    )
                }
            }
            if let issue = hasUnsupportedMember {
                structIssues[typeName] = issue
            } else if let escape = invariantEscapeReason {
                structIssues[typeName] = escape
            } else if !invs.isEmpty
                && (!hasExplicitInit || hasUncheckedInit || hasUncheckedMutator || hasExternalMutableVar)
            {
                let reason =
                    !hasExplicitInit
                    ? "`@Invariant` struct `\(typeName)` has a synthesized memberwise initializer that bypasses the invariant (declare a verified `@Spec init` and encapsulate mutable fields as `private` or `let`)"
                    : hasUncheckedInit
                        ? "`@Invariant` struct `\(typeName)` has an unverified or failable `init` without `@Spec`"
                        : hasUncheckedMutator
                            ? "`@Invariant` struct `\(typeName)` has an unverified `mutating func` without `@Spec`"
                            : "`@Invariant` struct `\(typeName)` exposes mutable `var` stored properties without `private` encapsulation"
                structIssues[typeName] = reason
            }
            if allScalar && !fields.isEmpty {
                let loc = converter.location(for: node.positionAfterSkippingLeadingTrivia)
                structs.append(.init(name: typeName, fields: fields, invariants: invs, path: path, line: loc.line))
            }
            return .visitChildren
        }
        override func visitPost(_ node: StructDeclSyntax) {
            if node.genericParameterClause != nil { genericScopeDepth -= 1 }
            scope.removeLast()
        }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            recordNestedTypeName(node.name.text)
            scope.append(node.name.text)
            if recordGenericParams(node.genericParameterClause) { genericScopeDepth += 1 }
            let typeName = scope.joined(separator: ".")
            if node.inheritanceClause != nil { typesWithConformances.insert(typeName) }
            _ = collectInvariants(attributes: node.attributes, leadingTrivia: node.leadingTrivia, typeName: typeName)
            return .visitChildren
        }
        override func visitPost(_ node: ClassDeclSyntax) {
            if node.genericParameterClause != nil { genericScopeDepth -= 1 }
            scope.removeLast()
        }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            recordNestedTypeName(node.name.text)
            scope.append(node.name.text)
            if recordGenericParams(node.genericParameterClause) { genericScopeDepth += 1 }
            if node.inheritanceClause != nil { typesWithConformances.insert(scope.joined(separator: ".")) }
            return .visitChildren
        }
        override func visitPost(_ node: EnumDeclSyntax) {
            if node.genericParameterClause != nil { genericScopeDepth -= 1 }
            scope.removeLast()
        }

        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            recordNestedTypeName(node.name.text)
            scope.append(node.name.text)
            if recordGenericParams(node.genericParameterClause) { genericScopeDepth += 1 }
            if node.inheritanceClause != nil { typesWithConformances.insert(scope.joined(separator: ".")) }
            return .visitChildren
        }
        override func visitPost(_ node: ActorDeclSyntax) {
            if node.genericParameterClause != nil { genericScopeDepth -= 1 }
            scope.removeLast()
        }

        override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
            recordNestedTypeName(node.name.text)
            scope.append(node.name.text)
            inProtocolOrExtensionDepth += 1
            return .visitChildren
        }
        override func visitPost(_ node: ProtocolDeclSyntax) {
            inProtocolOrExtensionDepth -= 1
            scope.removeLast()
        }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            let extType = node.extendedType.trimmedDescription
            scope.append(extType)
            inProtocolOrExtensionDepth += 1
            if node.inheritanceClause != nil { typesWithConformances.insert(extType) }
            // G5 (`a21`/`a23`, Report #15 §2 `i3`..`i13`): scan extension members for ANY unannotated
            // `init`, `func`, `subscript`, `var`, nested type, or synthesizing conformance on `@Invariant` structs!
            if let inh = node.inheritanceClause {
                let inhText = inh.trimmedDescription
                for proto in ["Decodable", "Codable", "RawRepresentable", "ExpressibleBy"]
                where inhText.contains(proto) {
                    extensionInvariantBreaches[extType] =
                        "`@Invariant` struct `\(extType)` adds `\(proto)` conformance in an extension"
                }
            }
            for member in node.memberBlock.members {
                if let initDecl = member.decl.as(InitializerDeclSyntax.self) {
                    let hasSpec = hasSpecAnnotation(attributes: initDecl.attributes, trivia: initDecl.leadingTrivia)
                    if !hasSpec || initDecl.optionalMark != nil {
                        extensionInvariantBreaches[extType] =
                            "`@Invariant` struct `\(extType)` has an unverified or failable `init` in an extension"
                    }
                } else if let fnDecl = member.decl.as(FunctionDeclSyntax.self) {
                    let hasSpec =
                        hasSpecAnnotation(attributes: fnDecl.attributes, trivia: fnDecl.leadingTrivia)
                        || fnDecl.attributes.contains {
                            guard case .attribute(let a) = $0 else { return false }
                            return isAttribute(a, named: "Pure")
                        }
                    if !hasSpec {
                        extensionInvariantBreaches[extType] =
                            "`@Invariant` struct `\(extType)` has an unverified method `\(fnDecl.name.text)` in an extension"
                    }
                } else if member.decl.is(SubscriptDeclSyntax.self) || member.decl.is(VariableDeclSyntax.self) {
                    extensionInvariantBreaches[extType] =
                        "`@Invariant` struct `\(extType)` declares an unverified member in an extension"
                }
            }
            return .visitChildren
        }
        override func visitPost(_ node: ExtensionDeclSyntax) {
            inProtocolOrExtensionDepth -= 1
            scope.removeLast()
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            let hasFnGenerics = recordGenericParams(node.genericParameterClause) || genericScopeDepth > 0
            collectCallable(
                name: node.name.text,
                attributes: node.attributes,
                modifiers: node.modifiers,
                leadingTrivia: node.leadingTrivia,
                parameters: node.signature.parameterClause.parameters,
                returnSpelling: node.signature.returnClause?.type.trimmedDescription ?? "Void",
                isInit: false,
                hasGenerics: hasFnGenerics,
                body: node.body,
                decl: DeclSyntax(node)
            )
            return .skipChildren
        }

        override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
            guard !scope.isEmpty, node.optionalMark == nil else { return .skipChildren }
            let hasInitGenerics = recordGenericParams(node.genericParameterClause) || genericScopeDepth > 0
            collectCallable(
                name: "init",
                attributes: node.attributes,
                modifiers: node.modifiers,
                leadingTrivia: node.leadingTrivia,
                parameters: node.signature.parameterClause.parameters,
                returnSpelling: scope.joined(separator: "."),
                isInit: true,
                hasGenerics: hasInitGenerics,
                body: node.body,
                decl: DeclSyntax(node)
            )
            return .skipChildren
        }

        private func hasSpecAnnotation(attributes: AttributeListSyntax, trivia: Trivia) -> Bool {
            attributes.contains { elem in
                guard case .attribute(let attr) = elem else { return false }
                return isAttribute(attr, named: "Spec")
            } || extractCommentSpec(from: trivia).present
        }

        private func collectInvariants(attributes: AttributeListSyntax, leadingTrivia: Trivia, typeName: String)
            -> (clauses: [String], issue: String?)
        {
            var out: [String] = []
            var issue: String?
            for element in attributes {
                guard case .attribute(let attr) = element,
                    isAttribute(attr, named: "Invariant"),
                    case .argumentList(let args) = attr.arguments,
                    let first = args.first
                else { continue }
                let (strs, bad) = extractStringsStrict(first.expression)
                if bad || strs.isEmpty {
                    issue = "`@Invariant` on `\(typeName)` requires a static string literal clause"
                    continue
                }
                let loc = converter.location(for: attr.positionAfterSkippingLeadingTrivia)
                invariants.append((typeName, strs[0], path, loc.line))
                out.append(strs[0])
            }
            for line in commentLines(in: leadingTrivia) {
                if let clause = directivePayload(line, prefixes: ["@fc:invariant", "@fcheck:invariant"]) {
                    invariants.append((typeName, clause, path, 1))
                    out.append(clause)
                }
            }
            return (out, issue)
        }

        // swiftlint:disable:next function_parameter_count
        private func collectCallable(
            name: String,
            attributes: AttributeListSyntax,
            modifiers: DeclModifierListSyntax,
            leadingTrivia: Trivia,
            parameters: FunctionParameterListSyntax,
            returnSpelling: String,
            isInit: Bool,
            hasGenerics: Bool,
            body: CodeBlockSyntax?,
            decl: DeclSyntax
        ) {
            let specAttrs = attributes.compactMap { elem -> AttributeSyntax? in
                guard case .attribute(let attr) = elem, isAttribute(attr, named: "Spec") else { return nil }
                return attr
            }
            let specAttr = specAttrs.first
            let isPure = attributes.contains { elem in
                guard case .attribute(let attr) = elem else { return false }
                return isAttribute(attr, named: "Pure")
            }
            let comment = extractCommentSpec(from: leadingTrivia)
            let hasExplicitSpec = specAttr != nil || comment.present
            let currentScope = scope.isEmpty ? nil : scope.joined(separator: ".")
            let cleanName = stripBackticks(name)
            if !isInit {
                if inProtocolOrExtensionDepth > 0 {
                    protocolOrExtensionMembers.insert(cleanName)
                }
                if Self.trackedBuiltinNames.contains(cleanName) {
                    if Self.trackedOperators.contains(cleanName) {
                        operatorOverloads.append(
                            (
                                op: cleanName, paramTypes: parameters.map { $0.type.trimmedDescription },
                                enclosingType: currentScope
                            )
                        )
                    } else if let currentScope {
                        shadowedBuiltinsByScope[currentScope, default: []].insert(cleanName)
                    } else {
                        shadowedBuiltins.insert(cleanName)
                    }
                }
                if !hasExplicitSpec && !isPure {
                    let labels = parameters.map { $0.firstName.text }
                    let hasDefault = parameters.contains { $0.defaultValue != nil }
                    unannotatedCallables.append(
                        UnannotatedCallable(
                            name: cleanName,
                            labels: labels,
                            enclosingType: currentScope,
                            hasDefaultArg: hasDefault
                        )
                    )
                }
            }
            guard hasExplicitSpec || isPure else { return }

            var requires = comment.requires
            var ensures = comment.ensures
            var decreases = comment.decreases
            var mayTrap = comment.mayTrap
            var mayDiverge = comment.mayDiverge
            var mayThrow = comment.mayThrow
            var specIssue: String? =
                specAttrs.count > 1 ? "multiple `@Spec` attributes on `\(name)` are unsupported" : nil
            if let specAttr, case .argumentList(let args) = specAttr.arguments {
                for arg in args {
                    switch stripBackticks(arg.label?.text ?? "") {
                    case "requires":
                        let (strs, bad) = extractStringsStrict(arg.expression)
                        if bad { specIssue = "`@Spec(requires:)` must use static string literal(s)" }
                        requires += strs
                    case "ensures":
                        let (strs, bad) = extractStringsStrict(arg.expression)
                        if bad { specIssue = "`@Spec(ensures:)` must use static string literal(s)" }
                        ensures += strs
                    case "decreases":
                        let (strs, bad) = extractStringsStrict(arg.expression)
                        if bad { specIssue = "`@Spec(decreases:)` must use a static string literal" }
                        decreases = strs.first
                    case "effects":
                        let text = arg.expression.trimmedDescription
                        if text.contains("mayTrap") { mayTrap = true }
                        if text.contains("mayDiverge") { mayDiverge = true }
                        if text.contains("mayThrow") { mayThrow = true }
                    default: continue
                    }
                }
            }

            let memberKind: FunctionContract.MemberKind =
                if isInit {
                    .initializer
                } else if scope.isEmpty
                    || modifiers.contains(where: {
                        $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
                    })
                { .freeOrStatic } else if modifiers.contains(where: { $0.name.tokenKind == .keyword(.mutating) }) {
                    .mutatingMethod
                } else { .instanceMethod }

            let params = parameters.map { param -> SpecParameter in
                let label = param.firstName.text
                let attributed = param.type.as(AttributedTypeSyntax.self)
                let baseType = attributed?.baseType.trimmedDescription ?? param.type.trimmedDescription
                return SpecParameter(
                    label: label,
                    name: param.secondName?.text ?? label,
                    typeSpelling: baseType,
                    type: SpecType.parse(baseType),
                    isInout: attributed?.specifiers.trimmedDescription.contains("inout") ?? false
                )
            }
            let labels = params.map { "\($0.label):" }.joined()
            let qualified = (scope + ["\(name)(\(labels))"]).joined(separator: ".")
            let loc = converter.location(
                for: specAttr?.positionAfterSkippingLeadingTrivia ?? decl.positionAfterSkippingLeadingTrivia
            )
            contracts.append(
                FunctionContract(
                    name: name,
                    qualifiedName: qualified,
                    enclosingType: currentScope,
                    memberKind: memberKind,
                    path: path,
                    line: loc.line,
                    column: loc.column,
                    parameters: params,
                    returnTypeSpelling: returnSpelling,
                    returnType: SpecType.parse(returnSpelling),
                    requires: requires,
                    ensures: ensures,
                    decreases: decreases,
                    mayTrap: mayTrap,
                    mayDiverge: mayDiverge,
                    mayThrow: mayThrow,
                    isPure: isPure,
                    hasExplicitSpec: hasExplicitSpec,
                    hasGenerics: hasGenerics,
                    specIssue: specIssue,
                    body: body,
                    codeFingerprint: ProofFingerprint.declaration(decl)
                )
            )
        }
    }
}

private struct CommentSpec {
    var present = false
    var requires: [String] = []
    var ensures: [String] = []
    var decreases: String?
    var mayTrap = false
    var mayDiverge = false
    var mayThrow = false
}

private func extractCommentSpec(from trivia: Trivia) -> CommentSpec {
    var spec = CommentSpec()
    for line in commentLines(in: trivia) {
        guard let rest = directivePayload(line, prefixes: ["@fc:spec", "@fcheck:spec"]) else { continue }
        spec.present = true
        if rest.hasPrefix("requires:") {
            let clause = trimSpaces(String(rest.dropFirst(9)))
            if !clause.isEmpty { spec.requires.append(clause) }
        } else if rest.hasPrefix("ensures:") {
            let clause = trimSpaces(String(rest.dropFirst(8)))
            if !clause.isEmpty { spec.ensures.append(clause) }
        } else if rest.hasPrefix("decreases:") {
            spec.decreases = trimSpaces(String(rest.dropFirst(10)))
        } else if rest.hasPrefix("effects:") {
            let clause = String(rest.dropFirst(8))
            if clause.contains("mayTrap") { spec.mayTrap = true }
            if clause.contains("mayDiverge") { spec.mayDiverge = true }
            if clause.contains("mayThrow") { spec.mayThrow = true }
        }
    }
    return spec
}

private func collectPatternIdentifiers(_ root: PatternSyntax) -> [String] {
    var names: [String] = []
    var stack: [PatternSyntax] = [root]
    while let pat = stack.popLast() {
        if let id = pat.as(IdentifierPatternSyntax.self) {
            names.append(id.identifier.text)
        } else if let tuple = pat.as(TuplePatternSyntax.self) {
            for elem in tuple.elements { stack.append(elem.pattern) }
        } else if let vb = pat.as(ValueBindingPatternSyntax.self) {
            stack.append(vb.pattern)
        }
    }
    return names
}

private func stripBackticks(_ text: String) -> String {
    let t = trimSpaces(text)
    if t.count >= 2, t.first == "`", t.last == "`" {
        return String(t.dropFirst().dropLast())
    }
    return t
}

private func isAttribute(_ attr: AttributeSyntax, named name: String) -> Bool {
    let raw = attr.attributeName.trimmedDescription
    let last = raw.split(separator: ".").last.map(String.init) ?? raw
    return stripBackticks(last) == name
}

private func commentLines(in trivia: Trivia) -> [String] {
    trivia.compactMap { piece in
        switch piece {
        case .lineComment(let text), .docLineComment(let text): text
        default: nil
        }
    }
}

private func directivePayload(_ line: String, prefixes: [String]) -> String? {
    let trimmed = line.drop(while: { $0 == "/" || $0 == " " || $0 == "\t" })
    for prefix in prefixes where trimmed.hasPrefix(prefix) {
        let rest = trimSpaces(String(trimmed.dropFirst(prefix.count)))
        if !rest.isEmpty { return rest }
    }
    return nil
}

/// Extracts static string literal(s) from an `@Spec`/`@Invariant` argument and reports `hadInvalid = true`
/// whenever a non-literal expression (e.g. `"result == 1" + ""` or string interpolation) is encountered (G6).
private func extractStringsStrict(_ expr: ExprSyntax) -> (strings: [String], hadInvalid: Bool) {
    if let literal = expr.as(StringLiteralExprSyntax.self) {
        if let text = staticLiteralString(literal) { return ([text], false) }
        return ([], true)
    }
    if let array = expr.as(ArrayExprSyntax.self) {
        var out: [String] = []
        for elem in array.elements {
            guard let lit = elem.expression.as(StringLiteralExprSyntax.self), let text = staticLiteralString(lit) else {
                return (out, true)
            }
            out.append(text)
        }
        return (out, false)
    }
    return ([], true)
}

func staticLiteralString(_ literal: StringLiteralExprSyntax) -> String? {
    var out = ""
    for seg in literal.segments {
        guard case .stringSegment(let part) = seg else { return nil }
        out += part.content.text
    }
    return out
}
