internal import SwiftCompilerPlugin
internal import SwiftSyntaxMacros

@main
struct FCheckMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [
        ProofMacro.self,
        SpecMacro.self,
        InvariantMacro.self,
        PureMacro.self,
        ProofHintMacro.self,
        SnapshotMacro.self,
    ]
}
