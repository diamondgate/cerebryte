import CerebryteQueue
import CerebryteStorage

/// A coordinator database in memory, migrated at `now`, which seeds its clock mark.
public func inMemoryCoordinatorDatabase(at now: Int64 = Fleet.start) throws -> Database {
  let connection = try Connection.openInMemory()
  let pending = try Migrator.pending(CoordinatorDatabase.kind.migrations, in: connection)
  try Migrator.apply(pending, to: connection, at: now)
  return Database(connection)
}
