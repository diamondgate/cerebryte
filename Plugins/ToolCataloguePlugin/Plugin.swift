import Foundation
import PackagePlugin

/// Generates the operation catalogue of `CerebryteAgent` from the control API's spec.
@main struct ToolCataloguePlugin: BuildToolPlugin {
  func createBuildCommands(context: PluginContext, target: any Target) throws -> [Command] {
    let spec = context.package.directoryURL.appending(path: "Sources/CerebryteAPI/openapi.yaml")
    let output = context.pluginWorkDirectoryURL.appending(path: "ToolCatalogue+Generated.swift")
    return [
      .buildCommand(
        displayName: "Generating the operation catalogue",
        executable: try context.tool(named: "cerebryte-tool-catalogue").url,
        arguments: [spec.path(percentEncoded: false), output.path(percentEncoded: false)],
        inputFiles: [spec],
        outputFiles: [output])
    ]
  }
}
