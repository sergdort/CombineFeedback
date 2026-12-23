import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct CombineFeedbackMacrosPlugin: CompilerPlugin {
  let providingMacros: [any Macro.Type] = [SuspendingMacro.self]
}
