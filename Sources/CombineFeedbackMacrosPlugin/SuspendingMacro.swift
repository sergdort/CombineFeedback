// This file uses only syntax API that all the swift-syntax versions of `Package.swift` have. So
// it reads effects and specifiers from their tokens.
import SwiftSyntax
import SwiftSyntaxMacros

/// The text of the error that the compiler shows at the attribute.
struct Unsupported: Error, CustomStringConvertible {
  let description: String

  init(_ what: String) {
    description = "@Suspending does not support \(what)"
  }
}

public struct SuspendingMacro: PeerMacro {
  public static func expansion(
    of _: AttributeSyntax,
    providingPeersOf declaration: some DeclSyntaxProtocol,
    in _: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    guard let proto = declaration.as(ProtocolDeclSyntax.self) else {
      throw Unsupported("declarations other than protocols")
    }

    let constraints =
      (proto.inheritanceClause?.inheritedTypes.map(\.type.trimmedDescription) ?? [])
      + (proto.genericWhereClause?.requirements.map(\.requirement.trimmedDescription) ?? [])
      .compactMap(selfConstraint)
    let inherited = constraints.flatMap(typeNames)
    if inherited.contains(where: ["Actor", "AnyActor", "DistributedActor"].contains) {
      throw Unsupported("actor protocols")
    }
    let attributes = proto.attributes.compactMap { $0.as(AttributeSyntax.self) }
    if attributes.contains(where: { $0.attributeName.trimmedDescription == "objc" }) {
      throw Unsupported("@objc protocols")
    }
    let isClass = inherited.contains("AnyObject") || inherited.contains("class")

    let access =
      proto.modifiers.map(\.name.text)
      .first(where: ["public", "package", "private", "fileprivate"].contains)
    // Members of a `private` or `fileprivate` type need no modifier.
    let memberAccess = access == "public" || access == "package" ? "\(access!) " : ""

    var wrapper = Wrapper(access: memberAccess, isClass: isClass)
    let members = try wrapper.members(proto.memberBlock.members)

    let name = proto.name.text
    let availability =
      attributes
      .filter { $0.attributeName.trimmedDescription == "available" }
      .map { "\($0.trimmedDescription)\n" }
      .joined()
    let typeAccess = access.map { "\($0) " } ?? ""
    let kind = isClass ? "final class" : "struct"
    let storage = wrapper.needsVar ? "var" : "let"

    return [
      """
      #if MOCKING
      \(raw: availability)\(raw: typeAccess)\(raw: kind) Suspending\(raw: name.filter { $0 != "`" }): \(raw: name) {
        private \(raw: storage) _wrapped: any \(raw: name)

        \(raw: memberAccess)init(_ wrapped: any \(raw: name)) {
          self._wrapped = wrapped
        }
      \(raw: members)
      }
      #endif
      """
    ]
  }

  /// `AnyObject` for the requirement `Self: AnyObject`, and so on.
  private static func selfConstraint(_ requirement: String) -> String? {
    let parts = requirement.split(separator: ":").map { $0.filter { !$0.isWhitespace } }
    return parts.count == 2 && parts[0] == "Self" ? parts[1] : nil
  }

  /// `AnyObject` and `Sendable` for `Swift.AnyObject & Sendable`.
  private static func typeNames(_ type: String) -> [String] {
    type.split(separator: "&").map { part in
      let name = part.filter { !$0.isWhitespace }
      for module in ["Swift.", "_Concurrency."] where name.hasPrefix(module) {
        return String(name.dropFirst(module.count))
      }
      return name
    }
  }
}

/// Writes the members of one wrapper.
private struct Wrapper {
  /// The access modifier of each member, with a space after it, or empty.
  let access: String
  let isClass: Bool
  /// `true` when a member changes the wrapped value of a struct.
  var needsVar = false

  private static let yield = "await _Concurrency.Task.yield()"

  mutating func members(_ list: MemberBlockItemListSyntax) throws -> String {
    try list.compactMap { try member($0.decl) }.map { "\n\($0)" }.joined(separator: "\n")
  }

  private mutating func member(_ decl: DeclSyntax) throws -> String? {
    if let function = decl.as(FunctionDeclSyntax.self) {
      return try method(function)
    }
    if let variable = decl.as(VariableDeclSyntax.self) {
      return try property(variable)
    }
    if let condition = decl.as(IfConfigDeclSyntax.self) {
      return try conditional(condition)
    }
    // The wrapper gets a type alias of the protocol through its conformance.
    if decl.is(TypeAliasDeclSyntax.self) { return nil }
    if decl.is(AssociatedTypeDeclSyntax.self) { throw Unsupported("associated types") }
    if decl.is(InitializerDeclSyntax.self) { throw Unsupported("initializer requirements") }
    if decl.is(SubscriptDeclSyntax.self) { throw Unsupported("subscripts") }
    throw Unsupported("this member: \(decl.trimmedDescription)")
  }

  private mutating func conditional(_ declaration: IfConfigDeclSyntax) throws -> String {
    var lines: [String] = []
    for clause in declaration.clauses {
      let condition = clause.condition.map { " \($0.trimmedDescription)" } ?? ""
      lines.append("\(clause.poundKeyword.text)\(condition)")
      if case let .decls(list) = clause.elements {
        lines.append(try members(list))
      }
    }
    lines.append("#endif")
    return lines.joined(separator: "\n")
  }

  /// The attributes, the modifiers of the requirement, and the access modifier.
  private func head(_ attributes: AttributeListSyntax, _ modifiers: DeclModifierListSyntax) throws
    -> String
  {
    for modifier in modifiers {
      if ["static", "class"].contains(modifier.name.text) { throw Unsupported("static members") }
      if modifier.name.text == "optional" { throw Unsupported("optional requirements") }
    }
    let attributeLines = attributes.map { "\($0.trimmedDescription)\n" }.joined()
    let ownModifiers = modifiers.map { "\($0.trimmedDescription) " }.joined()
    return "\(attributeLines)\(access)\(ownModifiers)"
  }

  private mutating func method(_ function: FunctionDeclSyntax) throws -> String {
    let head = try head(function.attributes, function.modifiers)
    let signature = function.signature
    let generics = function.genericParameterClause?.trimmedDescription ?? ""
    let constraints = function.genericWhereClause.map { " \($0.trimmedDescription)" } ?? ""

    let typeSyntax: [Syntax] = [
      Syntax(signature),
      function.genericParameterClause.map(Syntax.init),
      function.genericWhereClause.map(Syntax.init),
    ].compactMap { $0 }
    if typeSyntax.contains(where: { $0.tokens(viewMode: .sourceAccurate).contains { $0.text == "Self" } }) {
      throw Unsupported("`Self` requirements")
    }
    if function.modifiers.contains(where: { $0.name.text == "mutating" }) { needsVar = true }

    var parameters: [String] = []
    var arguments: [String] = []
    for (index, parameter) in signature.parameterClause.parameters.enumerated() {
      let specifiers = specifiers(of: parameter.type)
      if parameter.ellipsis != nil { throw Unsupported("variadic parameters") }
      if specifiers.contains("autoclosure") { throw Unsupported("@autoclosure parameters") }
      if parameter.type.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == "repeat" }) {
        throw Unsupported("parameter packs")
      }

      let label = parameter.firstName.text
      var name = (parameter.secondName ?? parameter.firstName).text
      var declared = parameter.trimmedDescription
      if declared.hasSuffix(",") { declared.removeLast() }
      // A parameter with no name gets one, so that the wrapper can forward it.
      if name == "_" {
        name = "_p\(index)"
        let attributes = parameter.attributes.map { "\($0.trimmedDescription) " }.joined()
        declared = "\(attributes)\(label) \(name): \(parameter.type.trimmedDescription)"
      }
      parameters.append(declared)

      let value = (specifiers.contains("inout") ? "&" : "") + escaped(name)
      arguments.append(label == "_" ? value : "\(label): \(value)")
    }

    // `async`, `throws`, `throws(Failure)`, `rethrows`, or a combination.
    let effects = signature.effectSpecifiers?.trimmedDescription ?? ""
    let isAsync = signature.effectSpecifiers?.asyncSpecifier != nil
    var thrown: String?
    var typedError: String?
    if let keyword = effects.firstRange(of: "throws") {
      var type = effects[keyword.upperBound...].drop(while: \.isWhitespace)
      if type.first == "(" {
        type = type.dropFirst().dropLast()
        typedError = String(type)
      }
      // `throws(Never)` does not throw.
      thrown = typedError == "Never" ? nil : "try "
    }

    var result = signature.returnClause?.type.trimmedDescription
    if result == "Void" || result == "()" { result = nil }

    let declaration = """
      \(head)func \(function.name.text)\(generics)(\(parameters.joined(separator: ", ")))\
      \(effects.isEmpty ? "" : " \(effects)")\
      \(signature.returnClause.map { " \($0.trimmedDescription)" } ?? "")\(constraints)
      """
    let call = """
      \(thrown ?? "")\(isAsync ? "await " : "")self._wrapped.\(function.name.text)\
      (\(arguments.joined(separator: ", ")))
      """

    guard isAsync else {
      return "\(declaration) {\n\(call)\n}"
    }

    var lines: [String]
    if let result, result != "Never" {
      // The type helps a generic method whose result type is not in its parameters.
      let type = result.hasPrefix("sending ") ? String(result.dropFirst("sending ".count)) : result
      lines = [
        "let _suspendingResult: \(type) = \(call)",
        Self.yield,
        "return _suspendingResult",
      ]
    } else {
      lines = result == nil ? [call, Self.yield] : [call]
    }
    if thrown != nil {
      let typed = typedError.map { " throws(\($0))" } ?? ""
      lines =
        ["do\(typed) {"] + lines + ["} catch {", Self.yield, "throw error", "}"]
    }
    return "\(declaration) {\n\(([Self.yield] + lines).joined(separator: "\n"))\n}"
  }

  private mutating func property(_ variable: VariableDeclSyntax) throws -> String {
    let head = try head(variable.attributes, variable.modifiers)
    return try variable.bindings.map { binding in
      let name = binding.pattern.trimmedDescription
      guard
        let type = binding.typeAnnotation?.type,
        case let .accessors(accessors) = binding.accessorBlock?.accessors
      else { throw Unsupported("this property: \(name)") }
      if type.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == "Self" }) {
        throw Unsupported("`Self` requirements")
      }

      let body = try accessors.map { accessor in
        if let effects = accessor.effectSpecifiers, !effects.trimmedDescription.isEmpty {
          throw Unsupported("async or throwing properties")
        }
        let modifier = accessor.modifier.map { "\($0.trimmedDescription) " } ?? ""
        let kind = accessor.accessorSpecifier.text
        // A class-bound value can change through `let`.
        let changes =
          kind == "set" ? accessor.modifier?.name.text != "nonmutating"
          : accessor.modifier?.name.text == "mutating"
        if changes, !isClass { needsVar = true }
        return kind == "set"
          ? "\(modifier)set {\nself._wrapped.\(name) = newValue\n}"
          : "\(modifier)get {\nself._wrapped.\(name)\n}"
      }
      return "\(head)var \(name): \(type.trimmedDescription) {\n\(body.joined(separator: "\n"))\n}"
    }.joined(separator: "\n")
  }

  /// The words before the base type, for example `inout`.
  private func specifiers(of type: TypeSyntax) -> [String] {
    guard let attributed = type.as(AttributedTypeSyntax.self) else { return [] }
    return attributed.tokens(viewMode: .sourceAccurate)
      .prefix { $0.position < attributed.baseType.position }
      .map(\.text)
  }

  /// A keyword can name a parameter, but it needs backticks in an expression.
  private func escaped(_ name: String) -> String {
    Self.keywords.contains(name) ? "`\(name)`" : name
  }

  private static let keywords: Set<String> = [
    "Any", "as", "associatedtype", "break", "case", "catch", "class", "continue", "default",
    "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate",
    "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "nil",
    "operator", "precedencegroup", "private", "protocol", "public", "repeat", "rethrows", "return",
    "static", "struct", "subscript", "super", "switch", "throw", "throws", "true", "try",
    "typealias", "var", "where", "while",
  ]
}
