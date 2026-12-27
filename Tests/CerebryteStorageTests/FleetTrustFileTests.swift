import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

private func writeTrust(_ text: String, in directory: TemporaryDirectory, mode: Int = 0o600) throws {
  let path = FleetTrustFile.path(in: directory.path)
  try Data(text.utf8).write(to: URL(fileURLWithPath: path))
  try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

private func development(_ fleet: Fleet, extra: String = "") -> String {
  #"{"fleet_id":"\#(Fleet.fleetID)","mode":"development","development_key":"\#(fleet.developmentKey.publicKey.rawRepresentation.base64EncodedString())"\#(extra)}"#
}

private func anchor(of fleet: Fleet) throws -> GenesisAnchor {
  guard case .production(let anchor?) = fleet.fleetTrust.rosters else { throw TrustFileTestError.wrongMode }
  return anchor
}

private func production(_ fleet: Fleet, mode: String = "production") throws -> String {
  let anchor = try anchor(of: fleet)
  return """
    {"fleet_id":"\(Fleet.fleetID)","mode":"\(mode)","genesis_anchor":{"vault_node":"\(anchor.vaultNode)",\
    "vault_node_key":"\(anchor.vaultNodeKey.rawRepresentation.base64EncodedString())",\
    "console":"\(anchor.console)",\
    "console_presence_key":"\(anchor.consolePresenceKey.rawRepresentation.base64EncodedString())"}}
    """
}

@Test(.timeLimit(.minutes(1))) func aDevelopmentTrustFileGivesTheFleetAndItsDevelopmentKey() throws {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  try writeTrust(development(fleet), in: directory)
  let trust = try FleetTrustFile.load(from: directory.path)
  #expect(trust.fleetID == Fleet.fleetID)
  guard case .insecureDevelopment(let key) = trust.rosters else { throw TrustFileTestError.wrongMode }
  #expect(key.rawRepresentation == fleet.developmentKey.publicKey.rawRepresentation)
  // The trust it gives accepts the fleet's own roster.
  let store = RosterStore(
    database: try StateDatabase.open(rosterNodeKind, in: directory.path, at: Fleet.start), trust: trust,
    clock: fleet.clock)
  #expect(try store.adopt(fleet.roster.encoded, onto: nil).adopted)
}

@Test(.timeLimit(.minutes(1))) func aProductionTrustFileGivesTheGenesisAnchor() throws {
  let fleet = try Fleet(trust: .production)
  let directory = try TemporaryDirectory()
  try writeTrust(try production(fleet), in: directory)
  let trust = try FleetTrustFile.load(from: directory.path)
  guard case .production(let loaded?) = trust.rosters else { throw TrustFileTestError.wrongMode }
  let expected = try anchor(of: fleet)
  #expect(loaded.vaultNode == expected.vaultNode)
  #expect(loaded.vaultNodeKey.rawRepresentation == expected.vaultNodeKey.rawRepresentation)
  #expect(loaded.console == expected.console)
  #expect(loaded.consolePresenceKey.rawRepresentation == expected.consolePresenceKey.rawRepresentation)
  let store = RosterStore(
    database: try StateDatabase.open(rosterNodeKind, in: directory.path, at: Fleet.start), trust: trust,
    clock: fleet.clock)
  #expect(try store.adopt(fleet.roster.encoded, onto: nil).adopted)
}

@Test(.timeLimit(.minutes(1))) func aMissingOrUnsafeTrustFileIsRefused() throws {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  let path = FleetTrustFile.path(in: directory.path)
  #expect(throws: FleetTrustFileError.missing(path: path)) { try FleetTrustFile.load(from: directory.path) }
  try writeTrust(development(fleet), in: directory, mode: 0o644)
  #expect(throws: FleetTrustFileError.unsafe(.insecurePermissions(path: path))) {
    try FleetTrustFile.load(from: directory.path)
  }
  try FileManager.default.removeItem(atPath: path)
  let elsewhere = directory.file("elsewhere.json")
  try Data(development(fleet).utf8).write(to: URL(fileURLWithPath: elsewhere))
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: elsewhere)
  try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
  #expect(throws: FleetTrustFileError.unsafe(.symbolicLinkInPath(path: path))) {
    try FleetTrustFile.load(from: directory.path)
  }
}

@Test(.timeLimit(.minutes(1))) func aMalformedTrustFileIsRefused() throws {
  let fleet = try Fleet(trust: .production)
  let directory = try TemporaryDirectory()
  let path = FleetTrustFile.path(in: directory.path)
  let key = fleet.developmentKey.publicKey.rawRepresentation
  let unusedBitSet = try #require(NonCanonicalBase64.unusedBitsSet.spelling(of: key))
  let cases: [(String, String)] = [
    (development(fleet, extra: #","note":1"#), "unknown_field"),
    (
      try production(fleet, mode: "development"),
      "mode must be production with genesis_anchor, or development with development_key"
    ),
    (
      #"{"fleet_id":"\#(Fleet.fleetID)","mode":"development","development_key":"AAAA"}"#,
      "development_key is not a composite public key"
    ),
    (
      #"{"fleet_id":"\#(Fleet.fleetID)","mode":"development"}"#,
      "mode must be production with genesis_anchor, or development with development_key"
    ),
    ("not json", "malformed_body"),
    // A key in base64 that is not canonical (docs/spec/signed-object.md, "Conventions"), as a hand-written file has.
    (
      development(fleet).replacingOccurrences(of: key.base64EncodedString(), with: unusedBitSet),
      "malformed_body"
    ),
    (development(fleet, extra: String(repeating: " ", count: 64 * 1024)), "larger than 65536 bytes"),
  ]
  for (text, reason) in cases {
    try writeTrust(text, in: directory)
    #expect(throws: FleetTrustFileError.malformed(path: path, reason: reason)) {
      try FleetTrustFile.load(from: directory.path)
    }
  }
}

private enum TrustFileTestError: Error { case wrongMode }

@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.development, .production])
func aCreatedTrustFileLoadsAsWritten(trust: Fleet.Trust) throws {
  let fleet = try Fleet(trust: trust)
  let directory = try TemporaryDirectory()
  try FleetTrustFile.create(fleet.fleetTrust, in: directory.path)
  #expect(try directory.mode(of: FleetTrustFile.path(in: directory.path)) == 0o600)
  let loaded = try FleetTrustFile.load(from: directory.path)
  #expect(loaded.fleetID == Fleet.fleetID)
  #expect(try FleetTrustFile.encode(loaded) == FleetTrustFile.encode(fleet.fleetTrust))
  // An existing file is never replaced.
  #expect(
    throws: FleetTrustFileError.unsafe(.io(path: FleetTrustFile.path(in: directory.path), errno: EEXIST))
  ) {
    try FleetTrustFile.create(try Fleet(trust: trust).fleetTrust, in: directory.path)
  }
  #expect(
    try FleetTrustFile.encode(try FleetTrustFile.load(from: directory.path))
      == FleetTrustFile.encode(fleet.fleetTrust))
  // Written aside and linked into place: nothing else is left behind, whether it was placed or refused.
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [FleetTrustFile.name])
}
