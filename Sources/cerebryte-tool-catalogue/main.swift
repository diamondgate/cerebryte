import Foundation

// Run by `ToolCataloguePlugin` as `cerebryte-tool-catalogue <openapi.yaml> <output.swift>`.
do {
  let arguments = Array(CommandLine.arguments.dropFirst())
  guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: cerebryte-tool-catalogue <input> <output>\n".utf8))
    exit(1)
  }
  let yaml = try String(contentsOf: URL(fileURLWithPath: arguments[0]), encoding: .utf8)
  try CatalogueGenerator.source(fromYAML: yaml)
    .write(to: URL(fileURLWithPath: arguments[1]), atomically: true, encoding: .utf8)
} catch {
  FileHandle.standardError.write(Data("cerebryte-tool-catalogue: \(error)\n".utf8))
  exit(1)
}
