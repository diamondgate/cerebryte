/// Why a state database could not be opened, migrated, snapshotted or restored. Every case refuses: nothing
/// runs on a database that failed a check.
public enum StorageError: Error, Equatable, Sendable {
  case sqlite(SQLiteError)
  /// The path is a symlink, or not the kind of file system object expected.
  case notARegularFile(path: String)
  case notADirectory(path: String)
  /// SQLite refuses database paths with a symbolic link anywhere in them; give the resolved path.
  case symbolicLinkInPath(path: String)
  case wrongOwner(path: String)
  /// Group or others have any permission on the path.
  case insecurePermissions(path: String)
  case io(path: String, errno: Int32)
  /// Another process holds the database: one coordinator per state directory.
  case lockedByAnotherProcess
  /// This process already has the database open. Opening it again would close a descriptor on the file,
  /// which drops the process's POSIX locks on it, including the open database's.
  case alreadyOpenInThisProcess
  /// The file is a SQLite database of another kind or another application.
  case foreignDatabase
  case integrityCheckFailed(String)
  /// An applied migration's SQL differs from this engine's copy of it.
  case migrationChecksumMismatch(component: String, version: Int64)
  /// The database has migrations this engine does not know: it was written by a newer engine.
  case schemaNewerThanEngine(component: String, version: Int64)
  /// The engine's migration list is out of order or has gaps; a build defect.
  case invalidMigrationList
  case noSnapshot
  /// A snapshot name must be a bare file name inside the snapshot directory.
  case invalidSnapshotName
  /// Restoring a database whose kind keeps a roster chain needs the node's fleet trust, to re-verify the rosters
  /// it carries forward.
  case fleetTrustRequired
  /// The snapshot predates the roster tables, but the database it would replace holds rosters: restoring it
  /// would move the node's roster back to none while their replay records stay spent.
  case restoreWouldDropRosters
  /// The snapshot predates the clock tables, but the database it would replace holds a clock mark: restoring it
  /// would take the node's clock guard back to no mark.
  case restoreWouldDropClockMark
  /// The snapshot predates the coordinator's request floors, but the database it would replace holds them: restoring
  /// it would let a claim or heartbeat copied from before a reset of the coordinator's mark be taken again.
  case restoreWouldDropRequestFloors
  /// The snapshot's own roster chain does not re-verify against the fleet trust.
  case restoredRosterChainRefused(RosterLoadError)
  /// A restore could not hold the replay records it carries over (`cause`), and putting the current state
  /// back failed too (`rollback`): the live database is the restored snapshot without them. Restore
  /// `preRestoreSnapshot` before starting the coordinator.
  indirect case restoreNotRolledBack(cause: StorageError, rollback: StorageError, preRestoreSnapshot: String)
}
