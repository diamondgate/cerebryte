@_spi(Testing) import CerebryteStorage
import Foundation

// A table is append-only when a trigger refuses its updates and another its deletes. A replace gets past both:
// SQLite deletes the row a replace conflicts with without firing delete triggers (`recursive_triggers` is off), so
// each such table must also refuse, before it starts, an insert that conflicts with a row it holds. So must every
// other table a trigger guards, by refusing some of its updates or deletes. One that allows some updates must also
// refuse, before it starts, an update that gives a row a key another row holds: `UPDATE OR REPLACE` deletes that
// other row the same way.

/// The append-only tables of the database on `connection`, by name.
public func appendOnlyTables(in connection: Connection) throws -> [String] {
  let triggers = try beforeTriggers(in: connection)
  let refusing = { (event: String) in Set(triggers.filter { $0.event == event }.map(\.table)) }
  return refusing("UPDATE").intersection(refusing("DELETE")).sorted()
}

/// The tables of the database on `connection` that a trigger guards, refusing some of their updates or deletes, by
/// name.
public func guardedTables(in connection: Connection) throws -> [String] {
  Set(try beforeTriggers(in: connection).filter { $0.event != "INSERT" }.map(\.table)).sorted()
}

/// What ``checkReplaceGuards(in:)`` found. Each entry names its table.
public struct ReplaceGuardCheck: Equatable, Sendable {
  /// Keys of a guarded table, as `table (column, …)`, that no insert trigger refuses a conflict on; and, as
  /// `table (column, …) on update`, keys of one that allows some updates that no update trigger refuses a conflict
  /// on.
  public let openKeys: [String]
  /// Keys on which a replace, tried in a savepoint rolled back, was not refused by the table's own refusal, each
  /// with what happened.
  public let replacedKeys: [String]
  /// What the check could not judge, left for a check by hand: a table holding no row to try a replace on, and a
  /// partial or expression unique index.
  public let unchecked: [String]

  public init(openKeys: [String], replacedKeys: [String], unchecked: [String]) {
    self.openKeys = openKeys
    self.replacedKeys = replacedKeys
    self.unchecked = unchecked
  }

  public static let passed = ReplaceGuardCheck(openKeys: [], replacedKeys: [], unchecked: [])
}

/// Checks that every guarded table refuses a replace on every key, by reading its triggers and by trying one, and
/// that every one that allows some updates refuses an `UPDATE OR REPLACE` on every key the same way.
///
/// A key is every unique index, the primary key included, and the rowid of a table that has one. Reading the
/// schema, an insert trigger covers a key when it raises an abort with
/// `EXISTS (SELECT 1 FROM table WHERE column = NEW.column AND …)`, the key's columns in its index's order, or with
/// `EXISTS (SELECT 1 FROM table)` for a table that holds one row at most. Trying it, `INSERT OR REPLACE` of the
/// table's first row, with fresh values in the columns of its other keys, must be refused with the message of one of
/// the table's own update or delete refusals, and leave its rows as they were: an insert guard whose message is none
/// of those is reported, so a partly guarded table's insert guard must reuse the message of one of its own update or
/// delete refusals. Each try runs in a savepoint that is
/// rolled back. SQLite fires the newest trigger first, so a table's replace guard must be made after its other
/// insert triggers, or one of those may refuse first, with its own message.
///
/// A table allows some updates unless an update trigger with no `WHEN` and no column list refuses them all, or it
/// holds one row at most. Reading the schema, an update trigger covers a key when it raises an abort with
/// `EXISTS (SELECT 1 FROM table WHERE column = NEW.column AND … AND rowid IS NOT OLD.rowid)`, or with
/// `NEW.column IS NOT OLD.column` for each of the key's columns. Trying it, an `UPDATE OR REPLACE` that gives the
/// table's second row the key of its first must be refused with the message of a trigger covering that key, and
/// leave its rows as they were.
public func checkReplaceGuards(in connection: Connection) throws -> ReplaceGuardCheck {
  let triggers = try beforeTriggers(in: connection)
  let keys = try uniqueKeys(in: connection)
  let columns = try tableColumns(in: connection)
  let selectors = try rowSelectors(in: connection)
  var open: [String] = []
  var replaced: [String] = []
  var unchecked: [String] = []
  for table in try guardedTables(in: connection) {
    let tableKeys = keys.keys[table, default: []]
    let ownRefusals = Set(
      triggers.filter { $0.table == table && $0.event != "INSERT" }.flatMap { abortMessages(in: $0.sql) })
    open += keysOpenToReplace(table, tableKeys, triggers: triggers)
    unchecked += keys.unchecked[table, default: []]
    for key in tableKeys {
      let others = Set(tableKeys.filter { $0 != key }.flatMap { $0 }).subtracting(key)
      guard
        let tried = try tryReplace(
          on: table, keeping: key, freshening: others, columns: columns[table, default: []], in: connection)
      else {
        unchecked.append("\(table): holds no row to try a replace on")
        break
      }
      let named = "\(table) (\(key.joined(separator: ", ")))"
      if let refusal = tried.refusal {
        if !ownRefusals.contains(refusal) {
          replaced.append("\(named): refused with \"\(refusal)\", not the table's own refusal")
        } else if tried.changedRows {
          replaced.append("\(named): refused, but the table's rows changed")
        }
      } else {
        replaced.append("\(named): not refused")
      }
    }
    guard allowsSomeUpdates(table, triggers: triggers) else { continue }
    open += keysOpenToReplacingUpdate(table, tableKeys, triggers: triggers)
    for key in tableKeys {
      guard
        let tried = try tryReplacingUpdate(
          on: table, giving: key, selectedBy: selectors[table, default: ["rowid"]], in: connection)
      else {
        unchecked.append("\(table): holds fewer than two rows to try an update that replaces on")
        break
      }
      let named = "\(table) (\(key.joined(separator: ", "))) on update"
      let guards = Set(updateGuards(of: table, covering: key, triggers: triggers).flatMap(abortMessages))
      if let refusal = tried.refusal {
        if !guards.contains(refusal) {
          replaced.append("\(named): refused with \"\(refusal)\", not the key's update guard")
        } else if tried.changedRows {
          replaced.append("\(named): refused, but the table's rows changed")
        }
      } else {
        replaced.append("\(named): not refused")
      }
    }
  }
  return ReplaceGuardCheck(openKeys: open, replacedKeys: replaced, unchecked: unchecked)
}

/// Each key of a guarded table that no insert trigger refuses a conflict on, and each of one that allows some updates
/// that no update trigger does, named and read from the schema as ``checkReplaceGuards(in:)`` reads it.
public func keysOpenToReplace(in connection: Connection) throws -> [String] {
  let triggers = try beforeTriggers(in: connection)
  let keys = try uniqueKeys(in: connection).keys
  return try guardedTables(in: connection).flatMap { table in
    let tableKeys = keys[table, default: []]
    return keysOpenToReplace(table, tableKeys, triggers: triggers)
      + (allowsSomeUpdates(table, triggers: triggers)
        ? keysOpenToReplacingUpdate(table, tableKeys, triggers: triggers) : [])
  }
}

private func keysOpenToReplace(_ table: String, _ keys: [[String]], triggers: [RefusalTrigger]) -> [String] {
  let guards = triggers.filter { $0.table == table && $0.event == "INSERT" }.map(\.sql)
  let anyRow = "EXISTS (SELECT 1 FROM \(table))"
  return keys.compactMap { key in
    let matches = key.map { column in "\(column) = NEW.\(column)" }.joined(separator: " AND ")
    let conflict = "EXISTS (SELECT 1 FROM \(table) WHERE \(matches))"
    let covered = guards.contains { $0.contains(conflict) || $0.contains(anyRow) }
    return covered ? nil : "\(table) (\(key.joined(separator: ", ")))"
  }
}

/// Whether some update of `table` gets past its triggers: none refuses every update, and it may hold more than one
/// row. A trigger with no `WHEN` and no column list refuses every update only if its body has no `WHERE` or `FROM`,
/// which may refuse only some.
private func allowsSomeUpdates(_ table: String, triggers: [RefusalTrigger]) -> Bool {
  let own = triggers.filter { $0.table == table }
  let refusesEvery = own.contains { trigger in
    let sql = trigger.sql.uppercased()
    return trigger.event == "UPDATE" && !sql.contains(" WHEN ") && !sql.contains(" UPDATE OF ")
      && !sql.contains(" WHERE ") && !sql.contains(" FROM ")
  }
  let oneRowAtMost = own.contains {
    $0.event == "INSERT" && $0.sql.contains("EXISTS (SELECT 1 FROM \(table))")
  }
  return !refusesEvery && !oneRowAtMost
}

/// The update triggers of `table` that refuse giving a row `key` when another row holds it, read from the schema.
private func updateGuards(of table: String, covering key: [String], triggers: [RefusalTrigger]) -> [String] {
  let matches = key.map { column in "\(column) = NEW.\(column)" }.joined(separator: " AND ")
  let conflict = "EXISTS (SELECT 1 FROM \(table) WHERE \(matches) AND rowid IS NOT OLD.rowid)"
  let changes = key.map { column in "NEW.\(column) IS NOT OLD.\(column)" }
  return triggers.filter { $0.table == table && $0.event == "UPDATE" }.map(\.sql).filter { sql in
    sql.contains(conflict) || changes.allSatisfy(sql.contains)
  }
}

private func keysOpenToReplacingUpdate(_ table: String, _ keys: [[String]], triggers: [RefusalTrigger])
  -> [String]
{
  keys.compactMap { key in
    updateGuards(of: table, covering: key, triggers: triggers).isEmpty
      ? "\(table) (\(key.joined(separator: ", "))) on update" : nil
  }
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

/// The messages of every `RAISE(ABORT, '…')` in a trigger's SQL.
private func abortMessages(in sql: String) -> [String] {
  sql.components(separatedBy: "RAISE(ABORT, '").dropFirst().compactMap { rest in
    rest.components(separatedBy: "')").first
  }
}

/// A column of a table, as `pragma_table_info` lists it.
private struct TableColumn {
  let name: String
  let type: String
}

private func tableColumns(in connection: Connection) throws -> [String: [TableColumn]] {
  let rows = try connection.rows(
    """
    SELECT t.name, c.name, c.type FROM sqlite_schema t, pragma_table_info(t.name) c
    WHERE t.type = 'table' ORDER BY t.name, c.cid
    """
  ) { row in (table: try row.text(0), column: TableColumn(name: try row.text(1), type: try row.text(2))) }
  return Dictionary(grouping: rows, by: \.table).mapValues { $0.map(\.column) }
}

/// One column of a unique index; `column` is nil for an expression.
private struct IndexColumn {
  let table: String
  let index: String
  let partial: Bool
  let column: String?
}

/// Every table's unique keys, each its columns in index order: its unique indexes, the primary key's included, and
/// for a table with a rowid, the rowid, under the name of the column that aliases it if one does. A partial or
/// expression unique index is no key the check can read or try: it is named in `unchecked` instead.
private func uniqueKeys(in connection: Connection) throws -> (
  keys: [String: [[String]]], unchecked: [String: [String]]
) {
  let columns = try connection.rows(
    """
    SELECT t.name, i.name, i.partial, c.name
    FROM sqlite_schema t, pragma_index_list(t.name) i, pragma_index_info(i.name) c
    WHERE t.type = 'table' AND i."unique" = 1 ORDER BY t.name, i.name, c.seqno
    """
  ) { row in
    IndexColumn(
      table: try row.text(0), index: try row.text(1), partial: try row.integer(2) != 0,
      column: try row.optionalText(3))
  }
  var keys: [String: [[String]]] = [:]
  var unchecked: [String: [String]] = [:]
  for (table, tableColumns) in Dictionary(grouping: columns, by: \.table) {
    let byIndex = Dictionary(grouping: tableColumns, by: \.index)
    for index in byIndex.keys.sorted() {
      let indexColumns = byIndex[index, default: []]
      if let reason = uncheckable(indexColumns) {
        unchecked[table, default: []].append(
          "\(table): unique index \(index) is \(reason); check by hand that a replace on it is refused")
      } else {
        keys[table, default: []].append(indexColumns.compactMap(\.column))
      }
    }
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
  return (keys, unchecked)
}

/// The columns that pick out one row of each table: its rowid, or for a table without one, its primary key's.
private func rowSelectors(in connection: Connection) throws -> [String: [String]] {
  let columns = try connection.rows(
    """
    SELECT t.name, l.wr, c.name FROM sqlite_schema t, pragma_table_list(t.name) l, pragma_table_info(t.name) c
    WHERE t.type = 'table' AND l.schema = 'main' AND c.pk > 0 ORDER BY t.name, c.pk
    """
  ) { row in (table: try row.text(0), withoutRowid: try row.integer(1) != 0, column: try row.text(2)) }
  return Dictionary(grouping: columns.filter(\.withoutRowid), by: \.table).mapValues { $0.map(\.column) }
}

/// Why a unique index is no key the check can judge, or nil when it is one.
private func uncheckable(_ columns: [IndexColumn]) -> String? {
  if columns.contains(where: \.partial) { return "partial" }
  if columns.contains(where: { $0.column == nil }) { return "on an expression" }
  return nil
}

/// What a replace tried on a table did.
private struct TriedReplace {
  let refusal: String?
  let changedRows: Bool
}

/// `INSERT OR REPLACE` of `table`'s first row, keeping `key` and giving each column in `freshening` a value no row
/// holds, so the copy conflicts on `key` alone; nil when the table holds no row. Runs in a savepoint that is rolled
/// back, whatever happens; a rollback that fails is thrown, so a transaction left open fails the check.
private func tryReplace(
  on table: String, keeping key: [String], freshening: Set<String>, columns: [TableColumn],
  in connection: Connection
) throws -> TriedReplace? {
  try connection.execute("SAVEPOINT replace_check")
  let tried = Result {
    try tryReplaceInSavepoint(
      on: table, keeping: key, freshening: freshening, columns: columns, in: connection)
  }
  try connection.execute("ROLLBACK TO replace_check; RELEASE replace_check")
  return try tried.get()
}

private func tryReplaceInSavepoint(
  on table: String, keeping key: [String], freshening: Set<String>, columns: [TableColumn],
  in connection: Connection
) throws -> TriedReplace? {
  let name = quoted(table)
  // The rowid is a key only of a table without a column aliasing it, and `SELECT *` leaves it out.
  let rowid = key == ["rowid"] ? [TableColumn(name: "rowid", type: "INTEGER")] : []
  let copied = rowid + columns
  let names = copied.map { quoted($0.name) }.joined(separator: ", ")
  let values = copied.map { column in
    freshening.contains(column.name) ? fresh(column, in: name) : quoted(column.name)
  }.joined(separator: ", ")
  try connection.execute(built: "CREATE TEMP TABLE replace_check_before AS SELECT * FROM \(name)")
  let held = try connection.row("SELECT count(*) FROM temp.replace_check_before") { try $0.integer(0) }
  guard held != 0 else { return nil }
  let refusal = refusalMessage(
    of: "INSERT OR REPLACE INTO \(name) (\(names)) SELECT \(values) FROM \(name) LIMIT 1", in: connection)
  let before = "temp.replace_check_before"
  try connection.execute(
    built: """
      CREATE TEMP TABLE replace_check_changes AS SELECT
        (SELECT count(*) FROM (SELECT * FROM \(name) EXCEPT SELECT * FROM \(before)))
        + (SELECT count(*) FROM (SELECT * FROM \(before) EXCEPT SELECT * FROM \(name))) AS n
      """)
  let changes = try connection.row("SELECT n FROM temp.replace_check_changes") { try $0.integer(0) }
  return TriedReplace(refusal: refusal, changedRows: changes != 0)
}

/// `UPDATE OR REPLACE` giving `table`'s second row, in the order of `selector`, the values in `key` of its first, so
/// it conflicts on `key` alone; nil when the table holds fewer than two rows. Runs in a savepoint that is rolled
/// back, whatever happens.
private func tryReplacingUpdate(
  on table: String, giving key: [String], selectedBy selector: [String], in connection: Connection
) throws -> TriedReplace? {
  try connection.execute("SAVEPOINT replace_check")
  let tried = Result {
    try tryReplacingUpdateInSavepoint(on: table, giving: key, selectedBy: selector, in: connection)
  }
  try connection.execute("ROLLBACK TO replace_check; RELEASE replace_check")
  return try tried.get()
}

private func tryReplacingUpdateInSavepoint(
  on table: String, giving key: [String], selectedBy selector: [String], in connection: Connection
) throws -> TriedReplace? {
  let name = quoted(table)
  let keyColumns = key.map(quoted).joined(separator: ", ")
  let selecting = selector.map(quoted).joined(separator: ", ")
  try connection.execute(built: "CREATE TEMP TABLE replace_check_before AS SELECT * FROM \(name)")
  let held = try connection.row("SELECT count(*) FROM temp.replace_check_before") { try $0.integer(0) }
  guard (held ?? 0) >= 2 else { return nil }
  let refusal = refusalMessage(
    of: """
      UPDATE OR REPLACE \(name) SET (\(keyColumns)) = (SELECT \(keyColumns) FROM \(name) ORDER BY \(selecting) LIMIT 1)
      WHERE (\(selecting)) = (SELECT \(selecting) FROM \(name) ORDER BY \(selecting) LIMIT 1 OFFSET 1)
      """, in: connection)
  let before = "temp.replace_check_before"
  try connection.execute(
    built: """
      CREATE TEMP TABLE replace_check_changes AS SELECT
        (SELECT count(*) FROM (SELECT * FROM \(name) EXCEPT SELECT * FROM \(before)))
        + (SELECT count(*) FROM (SELECT * FROM \(before) EXCEPT SELECT * FROM \(name))) AS n
      """)
  let changes = try connection.row("SELECT n FROM temp.replace_check_changes") { try $0.integer(0) }
  return TriedReplace(refusal: refusal, changedRows: changes != 0)
}

/// The message SQLite refuses `sql` with, or nil when it runs.
private func refusalMessage(of sql: String, in connection: Connection) -> String? {
  do throws(SQLiteError) {
    try connection.execute(built: sql)
    return nil
  } catch {
    return error.message
  }
}

/// A value for `column` that no row of `table` holds, of the column's type and, for a blob, its length.
private func fresh(_ column: TableColumn, in table: String) -> String {
  let name = quoted(column.name)
  let type = column.type.uppercased()
  if type.contains("INT") || type == "REAL" { return "(SELECT coalesce(max(\(name)), 0) + 1 FROM \(table))" }
  if type == "BLOB" { return "randomblob(coalesce(length(\(name)), 16))" }
  return "coalesce(\(name), '') || ' (replace check)'"
}

private func quoted(_ identifier: String) -> String {
  "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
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
/// It runs in a savepoint that is rolled back, so one try leaves nothing for the next.
///
/// The tests read rows with `json_array`, which SQLite 3.37, the oldest the engine opens, has only when built with
/// JSON1; from 3.38 it is built in. ``checkReplaceGuards(in:)`` uses no JSON.
public func outcome(of statement: StaticString, in database: Database, rows: StaticString) throws
  -> ReplaceOutcome
{
  try database.withConnection { connection in
    let read = { () throws -> [String] in try connection.rows(rows) { try $0.text(0) } }
    try connection.execute("SAVEPOINT outcome_of")
    let tried = Result { () throws -> ReplaceOutcome in
      let before = try read()
      var refusal: String?
      do {
        try connection.run(statement)
      } catch let error as SQLiteError {
        refusal = error.message
      }
      return ReplaceOutcome(refusal: refusal, rowsUnchanged: try read() == before)
    }
    try connection.execute("ROLLBACK TO outcome_of; RELEASE outcome_of")
    return try tried.get()
  }
}
