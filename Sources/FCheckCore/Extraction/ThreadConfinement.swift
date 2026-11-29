import SwiftSyntax

/// Whether a method asserts that it runs on one thread or executor: its members are then guarded by that confinement,
/// not by a lock, and a check and a write in it cannot be interleaved by another thread.
enum ThreadConfinement {
    /// Calls that confine the rest of the method to one thread or executor.
    static let assertions: Set<String> = [
        "assertInEventLoop", "preconditionInEventLoop", "dispatchPrecondition", "assertIsolated",
        "preconditionIsolated", "assertOnQueue", "assertMainThread", "assertOnMainThread",
    ]
    /// What an `assert(…)` or `precondition(…)` must test to confine the method: the current thread.
    static let threadTests = ["isCurrent", "isMainThread", "inEventLoop", "currentEventLoop", "Thread.current"]

    /// The assertion among `body`'s top-level statements that confines the method, as written; nil without one.
    static func assertion(in body: CodeBlockSyntax?) -> String? {
        for item in body?.statements ?? [] {
            guard let call = Self.call(item.item) else { continue }
            let name = Self.calleeName(call.calledExpression)
            if assertions.contains(name) { return call.trimmedDescription }
            if ["assert", "precondition"].contains(name),
                let test = call.arguments.first?.expression.trimmedDescription,
                threadTests.contains(where: test.contains)
            {
                return call.trimmedDescription
            }
        }
        return nil
    }

    private static func call(_ item: CodeBlockItemSyntax.Item) -> FunctionCallExprSyntax? {
        if let expression = item.as(ExprSyntax.self) {
            let unwrapped = expression.as(TryExprSyntax.self)?.expression ?? expression
            return unwrapped.as(FunctionCallExprSyntax.self)
        }
        return nil
    }

    private static func calleeName(_ callee: ExprSyntax) -> String {
        if let member = callee.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
        if let reference = callee.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
        return ""
    }
}
