import CerebryteStorage

// A table is append-only when a trigger refuses its updates and another its deletes. A replace gets past both:
// SQLite deletes the row a replace conflicts with without firing delete triggers (`recursive_triggers` is off), so
// each such table must also refuse, before it starts, an insert that conflicts with a row it holds.

/// The append-only tables of the database on `connection`, by name.
public func appendOnlyTables(in connection: Connection) throws -> [String] {
  let triggers = try beforeTriggers(in: connection)
  let refusing = { (event: String) in Set(triggers.filter { $0.event == event }.map(\.table)) }
  return refusing("UPDATE").intersection(refusing("DELETE")).sorted()
}

/// Each key of an append-only table, as `table (column, …)`, that no insert trigger refuses a conflict on.
///
/// A key is every unique index, the primary key included, and the rowid of a table that has one. An insert trigger
/// covers a key when it raises an abort with `EXISTS (SELECT 1 FROM table WHERE column = NEW.column AND …)`, the
/// key's columns in its index's order, or with `EXISTS (SELECT 1 FROM table)` for a table that holds one row at most.
public func keysOpenToReplace(in connection: Connection) throws -> [String] {
  let inserts = try beforeTriggers(in: connection).filter { $0.event == "INSERT" }
  let keys = try uniqueKeys(in: connection)
  var open: [String] = []
  for table in try appendOnlyTables(in: connection) {
    let guards = inserts.filter { $0.table == table }.map(\.sql)
    let anyRow = "EXISTS (SELECT 1 FROM \(table))"
    for key in keys[table, default: []] {
      let matches = key.map { column in "\(column) = NEW.\(column)" }.joined(separator: " AND ")
      let conflict = "EXISTS (SELECT 1 FROM \(table) WHERE \(matches))"
      if !guards.contains(where: { $0.contains(conflict) || $0.contains(anyRow) }) {
        open.append("\(table) (\(key.joined(separator: ", ")))")
      }
    }
  }
  return open
}

/// A `BEFORE` trigger that raises an abort, with its SQL on one line.
private struct RefusalTrigger {
  let table: String
  let event: String
  let sql: String
}

private func beforeTriggers(in connection: Connection) throws -> [RefusalTrigger] {
  let triggers = try connection.rows("SELECT tbl_name, sql FROM sqlite_schema WHERE type = 'trigger'") {
    row in
    (
      table: try row.text(0),
      sql: try row.text(1).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    )
  }
  return triggers.compactMap { trigger in
    let words = trigger.sql.uppercased().split(separator: " ").map(String.init)
    guard words.contains(where: { $0.contains("RAISE(ABORT") }), let before = words.firstIndex(of: "BEFORE"),
      before + 1 < words.count
    else { return nil }
    return RefusalTrigger(table: trigger.table, event: words[before + 1], sql: trigger.sql)
  }
}

/// Every table's unique keys, each its columns in index order: its unique indexes, the primary key's included, and
/// for a table with a rowid, the rowid, under the name of the column that aliases it if one does.
private func uniqueKeys(in connection: Connection) throws -> [String: [[String]]] {
  let columns = try connection.rows(
    """
    SELECT t.name, i.name, c.name FROM sqlite_schema t, pragma_index_list(t.name) i, pragma_index_info(i.name) c
    WHERE t.type = 'table' AND i."unique" = 1 ORDER BY t.name, i.name, c.seqno
    """
  ) { row in (table: try row.text(0), index: try row.text(1), column: try row.text(2)) }
  var keys: [String: [[String]]] = [:]
  var indexes: [String: [String: [String]]] = [:]
  for column in columns {
    indexes[column.table, default: [:]][column.index, default: []].append(column.column)
  }
  for (table, byIndex) in indexes {
    keys[table] = byIndex.keys.sorted().compactMap { byIndex[$0] }
  }
  let rowidTables = try connection.rows(
    """
    SELECT t.name, (SELECT group_concat(c.name || ' ' || c.type, ',') FROM pragma_table_info(t.name) c WHERE c.pk > 0)
    FROM sqlite_schema t, pragma_table_list(t.name) l
    WHERE t.type = 'table' AND l.schema = 'main' AND l.wr = 0
    """
  ) { row in (table: try row.text(0), primaryKey: try row.optionalText(1)) }
  for table in rowidTables {
    let alias = table.primaryKey.flatMap { key -> String? in
      let parts = key.split(separator: " ").map(String.init)
      guard !key.contains(","), parts.count == 2, parts[1].uppercased() == "INTEGER" else { return nil }
      return parts[0]
    }
    keys[table.table, default: []].append([alias ?? "rowid"])
  }
  return keys
}

/// What a replace did to an append-only table: the message SQLite refused it with, nil when it went through, and
/// whether the table's rows are as they were.
public struct ReplaceOutcome: Equatable, Sendable {
  public let refusal: String?
  public let rowsUnchanged: Bool

  public init(refusal: String?, rowsUnchanged: Bool) {
    self.refusal = refusal
    self.rowsUnchanged = rowsUnchanged
  }

  /// Refused with `message`, leaving the table as it was.
  public static func refused(_ message: String) -> ReplaceOutcome {
    ReplaceOutcome(refusal: message, rowsUnchanged: true)
  }
}

/// Runs `statement` on `database`, comparing the table's rows, each one text column read by `rows`, before and after.
public func outcome(of statement: StaticString, in database: Database, rows: StaticString) throws
  -> ReplaceOutcome
{
  let read = { () throws -> [String] in try database.withConnection { try $0.rows(rows) { try $0.text(0) } } }
  let before = try read()
  var refusal: String?
  do {
    try database.withConnection { try $0.run(statement) }
  } catch let error as SQLiteError {
    refusal = error.message
  }
  return ReplaceOutcome(refusal: refusal, rowsUnchanged: try read() == before)
}
