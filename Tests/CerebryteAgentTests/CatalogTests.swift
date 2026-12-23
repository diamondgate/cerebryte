import CerebryteAgent
import Foundation
import Testing

private func operation(_ id: String) throws -> CatalogOperation {
  try #require(ToolCatalog.operations.first { $0.operationID == id })
}

private func specText() throws -> String {
  let specURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/CerebryteAPI/openapi.yaml")
  return try String(contentsOf: specURL, encoding: .utf8)
}

@Test(.timeLimit(.minutes(1))) func catalogMatchesTheSpec() throws {
  let spec = try specText()
  let declared = spec.matches(of: /\n +operationId: (\w+)/).map { String($0.1) }
  let cataloged = ToolCatalog.operations.map(\.operationID)

  #expect(!declared.isEmpty)
  #expect(cataloged == declared.sorted())
}

@Test(.timeLimit(.minutes(1))) func everySignedObjectBodyIsASignedRequest() throws {
  let references = try specText().matches(of: /\$ref: "#\/components\/requestBodies\/SignedObject"/)

  #expect(!references.isEmpty)
  #expect(ToolCatalog.operations.count(where: \.signedRequest) == references.count)
}

@Test(.timeLimit(.minutes(1)), arguments: ["submitEnrollmentRequest", "exchangeSessionFrame"])
func otherRequestBodiesAreNotSignedRequests(id: String) throws {
  #expect(try !operation(id).signedRequest)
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
