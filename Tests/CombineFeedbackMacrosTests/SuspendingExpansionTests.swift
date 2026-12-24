import CombineFeedbackMacrosPlugin
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

@Suite struct SuspendingExpansionTests {
  @Test func anAsyncCallYieldsBeforeAndAfterItAlsoWhenItThrows() {
    expand(
      """
      @Suspending
      public protocol Books: AnyObject, Sendable {
        func save(_ book: Int) async
        func load(id: Int) async throws(Missing) -> String
        func rename(_ title: inout String) async throws
        var count: Int { get set }
      }
      """,
      to: """
      public protocol Books: AnyObject, Sendable {
        func save(_ book: Int) async
        func load(id: Int) async throws(Missing) -> String
        func rename(_ title: inout String) async throws
        var count: Int { get set }
      }

      #if MOCKING
      public final class SuspendingBooks: Books {
        private let _wrapped: any Books

        public init(_ wrapped: any Books) {
          self._wrapped = wrapped
        }

        public func save(_ book: Int) async {
          await _Concurrency.Task.yield()
          await self._wrapped.save(book)
          await _Concurrency.Task.yield()
        }

        public func load(id: Int) async throws(Missing) -> String {
          await _Concurrency.Task.yield()
          do throws(Missing) {
            let _suspendingResult: String = try await self._wrapped.load(id: id)
            await _Concurrency.Task.yield()
            return _suspendingResult
          } catch {
            await _Concurrency.Task.yield()
            throw error
          }
        }

        public func rename(_ title: inout String) async throws {
          await _Concurrency.Task.yield()
          do {
            try await self._wrapped.rename(&title)
            await _Concurrency.Task.yield()
          } catch {
            await _Concurrency.Task.yield()
            throw error
          }
        }

        public var count: Int {
          get {
            self._wrapped.count
          }
          set {
            self._wrapped.count = newValue
          }
        }
      }
      #endif
      """
    )
  }

  /// A struct that must change its wrapped value, parameters that need a name or backticks, an
  /// attribute, and members that only forward the call.
  @Test func otherMembersForwardTheCall() {
    expand(
      """
      @available(macOS 15, *)
      @Suspending
      package protocol Shelf {
        @discardableResult func `repeat`(_ times: Int) -> Int
        nonisolated func add(_: Int, in: String)
        mutating func clear()
        var `default`: String { get }
        #if DEBUG
        func reset()
        #endif
      }
      """,
      to: """
      @available(macOS 15, *)
      package protocol Shelf {
        @discardableResult func `repeat`(_ times: Int) -> Int
        nonisolated func add(_: Int, in: String)
        mutating func clear()
        var `default`: String { get }
        #if DEBUG
        func reset()
        #endif
      }

      #if MOCKING
      @available(macOS 15, *)
      package struct SuspendingShelf: Shelf {
        private var _wrapped: any Shelf

        package init(_ wrapped: any Shelf) {
          self._wrapped = wrapped
        }

        @discardableResult
        package func `repeat`(_ times: Int) -> Int {
          self._wrapped.`repeat`(times)
        }

        package nonisolated func add(_ _p0: Int, in: String) {
          self._wrapped.add(_p0, in: `in`)
        }

        package mutating func clear() {
          self._wrapped.clear()
        }

        package var `default`: String {
          get {
            self._wrapped.`default`
          }
        }

        #if DEBUG

        package func reset() {
          self._wrapped.reset()
        }
        #endif
      }
      #endif
      """
    )
  }

  @Test(arguments: [
    ("static func f()", "static members"),
    ("associatedtype Item", "associated types"),
    ("init()", "initializer requirements"),
    ("subscript(index: Int) -> Int { get }", "subscripts"),
    ("var value: Int { get async }", "async or throwing properties"),
    ("var value: Int { get throws }", "async or throwing properties"),
    ("func copy() async -> Self", "`Self` requirements"),
    ("func add(_ values: Int...)", "variadic parameters"),
  ])
  func anUnsupportedRequirementGetsAnErrorAtTheAttribute(requirement: String, what: String) {
    expectError("protocol P {\n  \(requirement)\n}", what)
  }

  @Test(arguments: [
    ("struct S {\n}", "declarations other than protocols"),
    ("protocol P: Actor {\n}", "actor protocols"),
    ("protocol P where Self: Actor {\n}", "actor protocols"),
    ("protocol P: _Concurrency.Actor & Sendable {\n}", "actor protocols"),
  ])
  func anUnsupportedDeclarationGetsAnErrorAtTheAttribute(source: String, what: String) {
    expectError(source, what)
  }

  /// The macro adds nothing, and reports `what` at the attribute.
  private func expectError(_ source: String, _ what: String) {
    expand(
      "@Suspending\n\(source)",
      to: source,
      diagnostics: [DiagnosticSpec(message: "@Suspending does not support \(what)", line: 1, column: 1)]
    )
  }
}

private func expand(
  _ source: String,
  to expanded: String,
  diagnostics: [DiagnosticSpec] = [],
  sourceLocation: SourceLocation = #_sourceLocation
) {
  assertMacroExpansion(
    source,
    expandedSource: expanded,
    diagnostics: diagnostics,
    macroSpecs: ["Suspending": MacroSpec(type: SuspendingMacro.self)],
    indentationWidth: .spaces(2),
    failureHandler: { failure in
      Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
    }
  )
}
