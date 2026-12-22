import CerebryteAgent
import Foundation
import Testing

private func operation(_ id: String) throws -> CatalogueOperation {
  try #require(ToolCatalogue.operations.first { $0.operationID == id })
}

@Test(.timeLimit(.minutes(1))) func catalogueMatchesTheSpec() throws {
  let specURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/CerebryteAPI/openapi.yaml")
  let spec = try String(contentsOf: specURL, encoding: .utf8)
  let declared = spec.matches(of: /\n +operationId: (\w+)/).map { String($0.1) }
  let catalogued = ToolCatalogue.operations.map(\.operationID)

  #expect(!declared.isEmpty)
  #expect(catalogued == declared.sorted())
}

@Test(.timeLimit(.minutes(1))) func cancelJobIsASignedRequest() throws {
  let cancel = try operation("cancelJob")

  #expect(cancel.permission == "jobs.cancel")
  #expect(cancel.signedRequest)
  #expect(cancel.condition == "none")
}

@Test(.timeLimit(.minutes(1))) func setSchedulingTuningCanRequireADevice() throws {
  #expect(try operation("setSchedulingTuning").condition == "device")
}

/// A signed request is not the same as a state change: the tool's handler decides its effect.
@Test(.timeLimit(.minutes(1))) func readDirectoryIsSignedButARead() throws {
  let read = try operation("readDirectory")

  #expect(read.signedRequest)
  #expect(read.method == "post")
}
