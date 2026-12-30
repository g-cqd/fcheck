internal import SourceCorpus
internal import Suppression
internal import SwiftParser
internal import SwiftSyntax

/// `// @fc:` and `// @fcheck:` comments (and `@modeler:`, `@md:`) (analyzerkit's shared grammar): `accept [rules] [-- reason]` on the line and
/// the next, `accept:this`, `accept:next`, `disable [rules]` … `enable [rules]`.
///
/// Read only from the files that have findings, when `check` runs, so the cached facts stay what they were.
enum Suppressions {
    /// `modeler:` and `md:`, from when these checks were the modeler tool, are still read.
    static let namespaces = ["fc:", "fcheck:", "modeler:", "md:"]
    private static let grammar = DirectiveGrammar(namespaces: namespaces)

    /// For each finding not suppressed, nil; for a suppressed one, the reason the comment gave (or an empty reason).
    static func split(_ findings: [Finding]) -> (kept: [Finding], suppressed: [(Finding, String?)]) {
        var tables: [String: SuppressionTable<RuleID>] = [:]
        var kept: [Finding] = []
        var suppressed: [(Finding, String?)] = []
        for finding in findings {
            let table = tables[finding.path] ?? table(for: finding.path)
            tables[finding.path] = table
            if let reason = table.suppression(for: finding.rule, line: finding.line) {
                suppressed.append((finding, reason))
            } else {
                kept.append(finding)
            }
        }
        return (kept, suppressed)
    }

    private static func table(for path: String) -> SuppressionTable<RuleID> {
        guard let bytes = try? BoundedFileReader.read(path: path, cap: BoundedFileReader.sourceByteCap),
            grammar.containsMarker(String(decoding: bytes, as: UTF8.self))
        else { return SuppressionTable(directives: []) }
        guard case .parsed(let tree) = SafeSwiftParser.parse(source: String(decoding: bytes, as: UTF8.self)) else {
            return SuppressionTable(directives: [])
        }
        let converter = SourceLocationConverter(fileName: path, tree: tree)
        let directives = grammar.scan(tree: tree, converter: converter) { comment, line in
            grammar.parse(comment: comment, line: line, rule: RuleID.init(rawValue:))
        }
        return SuppressionTable(directives: directives)
    }
}

/// What `check` found in a model.
public struct CheckResult: Sendable {
    /// Not suppressed, in report order.
    public let findings: [Finding]
    public let suppressed: [(finding: Finding, reason: String?)]

    /// The findings of the rules `configuration` keeps, with its severities, less those a comment suppresses.
    /// `reentrancy` and `lock-gap` come from `causal` (``CheckThenAct``); `stale-index` from the facts. A write that is a
    /// stale index's use is reported under `stale-index` only.
    public init(
        _ facts: ModelFacts,
        configuration: Configuration,
        causal: [ReentrancyFinding],
        extraFindings: [Finding] = []
    ) {
        let indices = ReentrancyAnalysis.findings(in: facts).filter { $0.kind == .staleIndex }
        let uses = Set(indices.map { "\($0.file)|\($0.property)|\($0.writeLine)" })
        let raw = indices + causal.filter { !uses.contains("\($0.file)|\($0.property)|\($0.writeLine)") }
        let mapped = raw.map { finding in
            Finding(finding, severity: configuration.severity(of: finding.kind.rule))
        }
        let extra = extraFindings.map { finding in
            Finding(
                rule: finding.rule,
                severity: configuration.severity(of: finding.rule),
                path: finding.path,
                line: finding.line,
                column: finding.column,
                function: finding.function,
                member: finding.member,
                message: finding.message
            )
        }
        let all = (mapped + extra)
            .filter { configuration.isEnabled($0.rule) }
            .sorted(by: Finding.ordered)
        let split = Suppressions.split(all)
        findings = split.kept
        suppressed = split.suppressed.map { (finding: $0.0, reason: $0.1) }
    }
}
