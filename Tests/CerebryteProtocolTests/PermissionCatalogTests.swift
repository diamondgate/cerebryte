import CerebryteProtocol
import Foundation
import Testing

/// The catalog is the table in docs/spec/grants.md, "Catalog": every permission, the scopes a grant of it may
/// restrict, its floor and the identities it may be bound to, and no permission the table leaves out.
@Test(.timeLimit(.minutes(1))) func theCatalogIsTheSpecsTable() throws {
  let rows = try catalogTable()
  #expect(rows.map(\.name) == Permission.catalog.map(\.name))
  for permission in Permission.catalog {
    let row = try #require(rows.first { $0.name == permission.name })
    #expect(row.scopes == Set(permission.scopes.map(\.rawValue)), "\(permission.name)")
    #expect(row.floor == floorCell(permission.floor), "\(permission.name)")
    #expect(row.boundTo == boundToCell(permission.boundTo), "\(permission.name)")
  }
}

private struct CatalogRow {
  let name: String
  let scopes: Set<String>
  let floor: String
  let boundTo: String
}

/// How the table writes a floor. The requirements of a floor set by tier ceremony are the table under "Tier
/// ceremonies".
private func floorCell(_ floor: PermissionFloor) -> String {
  switch floor {
  case .condition(let condition): condition == .none ? "none" : "`\(condition.rawValue)`"
  case .byTier: "by tier ceremony"
  }
}

private func boundToCell(_ boundTo: BindingClass) -> String {
  switch boundTo {
  case .anyone: "anyone"
  case .nodesOnly: "nodes only"
  case .devicesOnly: "devices only"
  }
}

/// The rows of the first table after the "## Catalog" heading, in order.
private func catalogTable() throws -> [CatalogRow] {
  let url = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("docs/spec/grants.md")
  let lines = try String(contentsOf: url, encoding: .utf8).split(
    separator: "\n", omittingEmptySubsequences: false)
  let heading = try #require(lines.firstIndex(of: "## Catalog"))
  let table = lines[(heading + 1)...].drop { !$0.hasPrefix("|") }.prefix { $0.hasPrefix("|") }
  try #require(table.count > 2)
  return try table.dropFirst(2).map { line in
    let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    try #require(cells.count == 4, "\(line)")
    let scopes = cells[1] == "none" ? [] : cells[1].split(separator: ",").map(unquoted)
    return CatalogRow(name: unquoted(cells[0]), scopes: Set(scopes), floor: cells[2], boundTo: cells[3])
  }
}

private func unquoted(_ cell: some StringProtocol) -> String {
  cell.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
}
