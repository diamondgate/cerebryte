import CerebryteStorage

/// Test-only database kinds; the application id spells "TEST".
enum TestKinds {
  static let applicationID: Int32 = 0x5445_5354

  static let v1 = Migration(
    component: "notes", version: 1,
    sql: "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL) STRICT")
  static let v2 = Migration(
    component: "notes", version: 2, sql: "ALTER TABLE notes ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0")

  static let notesV1 = DatabaseKind(name: "notes", applicationID: applicationID, migrations: [v1])
  static let notesV2 = DatabaseKind(name: "notes", applicationID: applicationID, migrations: [v1, v2])
  static let other = DatabaseKind(name: "notes", applicationID: 0x4F54_4852, migrations: [v1])
  static let otherV2 = DatabaseKind(name: "notes", applicationID: 0x4F54_4852, migrations: [v1, v2])
}

/// Zero wait on a held lock, so lock tests fail fast.
let noWait: Int32 = 0
