import CerebryteQueue
import CerebryteStorage

/// A migrated coordinator database in memory.
public func inMemoryCoordinatorDatabase() throws -> Database {
  let connection = try Connection.openInMemory()
  let pending = try Migrator.pending(CoordinatorDatabase.kind.migrations, in: connection)
  try Migrator.apply(pending, to: connection, at: Fleet.start)
  return Database(connection)
}
