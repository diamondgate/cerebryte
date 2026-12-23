import Foundation
import PackagePlugin

/// Generates the operation catalog of `CerebryteAgent` from the control API's spec.
@main struct ToolCatalogPlugin: BuildToolPlugin {
  func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
    let spec = context.package.directoryURL.appending(path: "Sources/CerebryteAPI/openapi.yaml")
    let output = context.pluginWorkDirectoryURL.appending(path: "ToolCatalog+Generated.swift")
    return [
      .buildCommand(
        displayName: "Generating the operation catalog",
        executable: try context.tool(named: "cerebryte-tool-catalog").url,
        arguments: [spec.path(percentEncoded: false), output.path(percentEncoded: false)],
        inputFiles: [spec],
        outputFiles: [output])
    ]
  }
}
