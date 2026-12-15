public import ProjectModel
import SwiftParser
import SwiftSyntax

/// Turns Swift source into ``FileFacts``.
public enum FactsExtractor {
    /// The type declarations, members and method effects of one file.
    /// - Parameters:
    ///   - source: the file's text.
    ///   - path: how findings and diagrams name the file.
    /// - Complexity: O(*n*) in the source size.
    ///   - classification: when given, the file's region is recorded from its project and its content.
    ///   - conditions: with a define, only the active `#if` clauses are modelled (analyzerkit ADR-0029).
    public static func extract(
        source: String,
        path: String,
        classification: ProjectClassification? = nil,
        conditions: CompilationConditions = CompilationConditions()
    ) -> FileFacts {
        let depths = SafeSwiftParser.scanMaxDepths(utf8: Array(source.utf8))
        let needsLargeStack = depths.total > SafeSwiftParser.inlineStackSafeDepth
        let parsed: SourceFileSyntax
        switch SafeSwiftParser.parse(source: source) {
        case .parsed(let t):
            parsed = t
        case .nestingLimitExceeded(let reason):
            return FileFacts(path: path, types: [], degraded: reason, region: 0)
        }
        return SafeSwiftParser.runOnLargeStack(ifDepthExceedsInline: needsLargeStack) {
            let region = classification?.classify(path, tree: parsed).region.rawValue ?? 0
            let tree: SourceFileSyntax
            if conditions.isRequested, let activeBytes = conditions.activeSource(Array(source.utf8), tree: parsed) {
                switch SafeSwiftParser.parse(source: String(decoding: activeBytes, as: UTF8.self)) {
                case .parsed(let t): tree = t
                case .nestingLimitExceeded: tree = parsed
                }
            } else {
                tree = parsed
            }
            if SyntaxDepth.exceeds(tree) {
                return FileFacts(
                    path: path,
                    types: [],
                    degraded: "nested deeper than \(SyntaxDepth.defaultLimit) levels; not modelled",
                    region: region
                )
            }
            var facts = DeclarationExtractor.extract(from: tree, path: path)
            facts.region = region
            return facts
        }
    }

    /// As ``extract(source:path:classification:)``, from the file's UTF-8 bytes. Invalid UTF-8 is replaced, not
    /// rejected.
    public static func extract(
        bytes: [UInt8],
        path: String,
        classification: ProjectClassification? = nil,
        conditions: CompilationConditions = CompilationConditions()
    ) -> FileFacts {
        extract(
            source: String(decoding: bytes, as: UTF8.self),
            path: path,
            classification: classification,
            conditions: conditions
        )
    }
}
