/// Lightweight, zero-fork parser and trap-site auditor for canonical Swift Intermediate Language
/// (`swiftc -emit-sil`), analogous to Google Anneal's Stage 1 `Runtime(PostCleanup)` MIR capture.
///
/// Extracts SIL function definitions, basic blocks, and explicit compiler trap instructions
/// (`cond_fail`) so `fcheck verify --audit-sil` can cross-check SMT trap-freedom against the
/// actual post-typecheck, post-optimization SIL emitted by `swiftc`.
public struct SILFunction: Equatable, Sendable {
    public struct TrapSite: Equatable, Sendable {
        public let block: String
        public let message: String

        public init(block: String, message: String) {
            self.block = block
            self.message = message
        }
    }

    public struct Block: Equatable, Sendable {
        public let label: String
        public let instructions: [String]

        public init(label: String, instructions: [String]) {
            self.label = label
            self.instructions = instructions
        }
    }

    /// Mangled SIL symbol name (e.g. `$s4Math7safeDivyS2i_SitF`).
    public let mangledName: String
    /// Demangled comment above the SIL function when emitted by `swiftc`, if present.
    public let demangledHeader: String?
    public let blocks: [Block]
    /// Every `cond_fail` trap site remaining in this function's SIL.
    public let trapSites: [TrapSite]

    public init(mangledName: String, demangledHeader: String?, blocks: [Block], trapSites: [TrapSite]) {
        self.mangledName = mangledName
        self.demangledHeader = demangledHeader
        self.blocks = blocks
        self.trapSites = trapSites
    }

    /// True iff `swiftc` proved/eliminated every `cond_fail` trap in this function's SIL.
    public var isTrapFreeInSIL: Bool { trapSites.isEmpty }
}

/// Parses canonical `swiftc -emit-sil` text into structured ``SILFunction`` records.
public enum SILParser {
    public static func parse(_ silText: String) -> [SILFunction] {
        var functions: [SILFunction] = []
        let lines = silText.split(separator: "\n", omittingEmptySubsequences: false)
        var pendingComment: String?
        var currentName: String?
        var currentHeader: String?
        var currentBlocks: [SILFunction.Block] = []
        var currentBlockLabel: String?
        var currentInstructions: [String] = []
        var currentTraps: [SILFunction.TrapSite] = []

        func flushBlock() {
            guard let label = currentBlockLabel else { return }
            currentBlocks.append(SILFunction.Block(label: label, instructions: currentInstructions))
            currentBlockLabel = nil
            currentInstructions = []
        }

        func flushFunction() {
            flushBlock()
            guard let name = currentName else { return }
            functions.append(
                SILFunction(
                    mangledName: name,
                    demangledHeader: currentHeader,
                    blocks: currentBlocks,
                    trapSites: currentTraps
                )
            )
            currentName = nil
            currentHeader = nil
            currentBlocks = []
            currentTraps = []
        }

        for rawLine in lines {
            let line = trimSpaces(String(rawLine))
            if currentName == nil {
                if line.hasPrefix("// ") {
                    pendingComment = String(line.dropFirst(3))
                } else if line.hasPrefix("sil "), line.hasSuffix("{"), let mangled = extractMangledName(line) {
                    currentName = mangled
                    currentHeader = pendingComment
                    pendingComment = nil
                } else if !line.isEmpty {
                    pendingComment = nil
                }
                continue
            }

            if line == "} // end sil function" || line.hasPrefix("} // end sil function") || line == "}" {
                flushFunction()
                continue
            }
            if line.hasPrefix("bb"), let colon = line.firstIndex(of: ":") {
                let prefix = line[..<colon]
                let labelPart = prefix.split(separator: "(").first.map(String.init) ?? String(prefix)
                if labelPart.dropFirst(2).allSatisfy(\.isNumber), labelPart.count >= 3 {
                    flushBlock()
                    currentBlockLabel = labelPart
                    continue
                }
            }
            guard !line.isEmpty, !line.hasPrefix("//") else { continue }
            currentInstructions.append(line)
            if line.hasPrefix("cond_fail ") {
                let msg = extractQuotedMessage(line) ?? "runtime trap"
                currentTraps.append(.init(block: currentBlockLabel ?? "bb0", message: msg))
            }
        }
        flushFunction()
        return functions
    }

    /// Matches a Swift function name against parsed SIL functions via demangled comment or mangled suffix.
    public static func find(functionName: String, in functions: [SILFunction]) -> SILFunction? {
        if let byHeader = functions.first(where: { fn in
            guard let header = fn.demangledHeader else { return false }
            return header.contains(".\(functionName)(") || header.hasPrefix("\(functionName)(")
        }) {
            return byHeader
        }
        let needle = "\(functionName.utf8.count)\(functionName)"
        return functions.first { $0.mangledName.contains(needle) }
    }

    private static func extractMangledName(_ line: String) -> String? {
        guard let at = line.firstIndex(of: "@") else { return nil }
        let after = line[line.index(after: at)...]
        let name = String(after.prefix { !$0.isWhitespace && $0 != ":" })
        return name.isEmpty ? nil : name
    }

    private static func extractQuotedMessage(_ line: String) -> String? {
        guard let first = line.firstIndex(of: "\"") else { return nil }
        let after = line[line.index(after: first)...]
        guard let end = after.firstIndex(of: "\"") else { return nil }
        return String(after[..<end])
    }
}
