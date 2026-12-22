import Yams

/// Why the spec cannot be turned into a catalogue.
enum GeneratorError: Error, Equatable, CustomStringConvertible {
  case noPaths
  case missing(String, operation: String)
  case duplicateOperationID(String)
  case notAMapping(path: String)
  case notAString(String, operation: String)

  var description: String {
    switch self {
    case .noPaths: "the spec has no paths"
    case .missing(let key, let operation): "operation \(operation) has no \(key)"
    case .duplicateOperationID(let id): "operationId \(id) is used more than once"
    case .notAMapping(let path): "path \(path) is not a mapping"
    case .notAString(let key, let operation): "operation \(operation) has a \(key) that is not a string"
    }
  }
}

/// Writes the Swift source of `ToolCatalogue.operations` from the control API's spec.
enum CatalogueGenerator {
  /// The keys of a path item that are operations; the others, such as `parameters`, apply to all of them.
  private static let methods: Set = ["get", "put", "post", "delete", "options", "head", "patch", "trace"]

  private struct Operation {
    var id: String
    var method: String
    var path: String
    var summary: String
    var permission: String
    var condition: String
    var transport: String
    var session: String?
    var signedRequest: Bool
  }

  static func source(fromYAML yaml: String) throws -> String {
    let operations = try operations(fromYAML: yaml).sorted { $0.id < $1.id }
    for (previous, next) in zip(operations, operations.dropFirst()) where previous.id == next.id {
      throw GeneratorError.duplicateOperationID(next.id)
    }
    return """
      // Generated from openapi.yaml by cerebryte-tool-catalogue. Do not edit.

      extension ToolCatalogue {
        public static let operations: [CatalogueOperation] = [
      \(operations.map(entry).joined(separator: "\n"))
        ]
      }

      """
  }

  private static func operations(fromYAML yaml: String) throws -> [Operation] {
    guard let spec = try Yams.load(yaml: yaml) as? [String: Any],
      let paths = spec["paths"] as? [String: Any]
    else { throw GeneratorError.noPaths }
    return try paths.flatMap { path, value in
      guard let item = value as? [String: Any] else { throw GeneratorError.notAMapping(path: path) }
      return try item.filter { methods.contains($0.key) }.map { method, value in
        try operation(value, method: method, path: path)
      }
    }
  }

  private static func operation(_ value: Any, method: String, path: String) throws -> Operation {
    let fields = value as? [String: Any] ?? [:]
    guard let id = fields["operationId"] as? String else {
      throw GeneratorError.missing("operationId", operation: "\(method) \(path)")
    }
    func required(_ key: String, in mapping: [String: Any]) throws -> String {
      guard let found = mapping[key] as? String else { throw GeneratorError.missing(key, operation: id) }
      return found
    }
    guard let authz = fields["x-cerebryte-authz"] as? [String: Any] else {
      throw GeneratorError.missing("x-cerebryte-authz", operation: id)
    }
    let session = authz["session"]
    guard session == nil || session is String else {
      throw GeneratorError.notAString("session", operation: id)
    }
    let body = fields["requestBody"] as? [String: Any]
    return Operation(
      id: id,
      method: method,
      path: path,
      summary: try required("summary", in: fields),
      permission: try required("permission", in: authz),
      condition: try required("condition", in: authz),
      transport: try required("transport", in: authz),
      session: session as? String,
      signedRequest: body?["$ref"] as? String == "#/components/requestBodies/SignedObject")
  }

  private static func entry(_ operation: Operation) -> String {
    """
        CatalogueOperation(
          operationID: \(literal(operation.id)),
          method: \(literal(operation.method)),
          path: \(literal(operation.path)),
          summary: \(literal(operation.summary)),
          permission: \(literal(operation.permission)),
          condition: \(literal(operation.condition)),
          transport: \(literal(operation.transport)),
          session: \(operation.session.map(literal) ?? "nil"),
          signedRequest: \(operation.signedRequest)),
    """
  }

  /// `text` as a Swift string literal.
  private static func literal(_ text: String) -> String {
    var escaped = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\\": escaped += #"\\"#
      case "\"": escaped += #"\""#
      case "\n": escaped += #"\n"#
      case "\r": escaped += #"\r"#
      case "\t": escaped += #"\t"#
      case "\0"..<" ", "\u{7f}": escaped += "\\u{\(String(scalar.value, radix: 16))}"
      default: escaped.unicodeScalars.append(scalar)
      }
    }
    return "\"\(escaped)\""
  }
}
