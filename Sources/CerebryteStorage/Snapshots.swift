import CSQLite
import CerebryteProtocol
import Foundation

/// Whole-database snapshots in `<state directory>/snapshots`, owner-only like the database.
///
/// Migrations only go forward. Rolling an engine back means restoring the snapshot taken before the
/// migration: `StateDatabase.open` takes one automatically, and ``restore(_:in:snapshot:at:trust:busyTimeoutMilliseconds:)``
/// puts one back, first saving the current state as another snapshot.
public enum Snapshots {
  public static let directoryName = "snapshots"

  public static func directory(in stateDirectory: String) -> String { "\(stateDirectory)/\(directoryName)" }

  /// Snapshot file names for `kind`, oldest first.
  public static func list(_ kind: DatabaseKind, in stateDirectory: String) throws(StorageError) -> [String] {
    let directory = directory(in: stateDirectory)
    guard FileManager.default.fileExists(atPath: directory) else { return [] }
    try OwnerOnlyPath.checkDirectory(directory)
    do {
      return try FileManager.default.contentsOfDirectory(atPath: directory)
        .filter { $0.hasPrefix("\(kind.name)-") && $0.hasSuffix(".sqlite") }
        .sorted()
    } catch {
      throw .io(path: directory, errno: EIO)
    }
  }

  /// Copies the open database into a new snapshot file and returns its name.
  @discardableResult
  static func take(
    of connection: Connection, kind: DatabaseKind, in stateDirectory: String, label: String, at now: Int64
  ) throws(StorageError) -> String {
    let directory = directory(in: stateDirectory)
    try OwnerOnlyPath.ensureDirectory(directory)
    // Zero-padded so names sort in time order.
    let stamp = String(repeating: "0", count: max(0, 12 - String(now).count)) + String(now)
    let name = "\(kind.name)-\(stamp)-\(label).sqlite"
    let path = "\(directory)/\(name)"
    // Created first, so its mode is 0600 from the start.
    try OwnerOnlyPath.createExclusively(path)
    let snapshot = try StateDatabase.openFile(path, flags: SQLITE_OPEN_READWRITE)
    try StateDatabase.mapped {
      // Exclusive, so the copy never gets a shared-memory file; then rollback-journal mode, so the
      // snapshot is one self-contained file that opens read-only.
      try snapshot.execute("PRAGMA locking_mode = EXCLUSIVE")
      try copy(from: connection, to: snapshot)
      guard try snapshot.scalarText("PRAGMA journal_mode = DELETE") == "delete" else {
        throw SQLiteError.misuse("could not take the snapshot out of WAL mode")
      }
    }
    return name
  }

  /// Replaces `kind`'s database with a snapshot: the named one, or the newest. The coordinator must be
  /// stopped (its lock is checked). The current database is saved as a `pre-restore` snapshot first.
  ///
  /// The restored database keeps the current one's replay records, and, for a kind that carries rosters,
  /// its newer rosters and checkpoint, re-verified against `trust`; the replay records of rosters and a
  /// checkpoint not carried are not kept, so the genuine objects can be published again. It keeps the greater of
  /// the two clock marks, and a pending quarantine of either, and for each node the greater latest time of a claim
  /// or heartbeat and every request floor of either. If any of these cannot be carried, the current database is put
  /// back and the restore fails.
  public static func restore(
    _ kind: DatabaseKind, in stateDirectory: String, snapshot name: String?, at now: Int64,
    trust: FleetTrust? = nil, busyTimeoutMilliseconds: Int32 = StateDatabase.defaultBusyTimeoutMilliseconds
  ) throws(StorageError) -> (restored: String, savedCurrentAs: String, rosters: RosterCarry?) {
    let rosterTrust: FleetTrust?
    if kind.carriesRosters {
      guard let trust else { throw .fleetTrustRequired }
      rosterTrust = trust
    } else {
      rosterTrust = nil
    }
    // The live database first: its lock tells whether the coordinator is still running.
    let (live, registration) = try StateDatabase.openConnection(
      kind, in: stateDirectory, busyTimeoutMilliseconds: busyTimeoutMilliseconds)
    defer { withExtendedLifetime(registration) {} }
    let available = try list(kind, in: stateDirectory)
    let chosen: String
    if let name {
      guard !name.contains("/"), available.contains(name) else { throw .invalidSnapshotName }
      chosen = name
    } else {
      guard let newest = available.last else { throw .noSnapshot }
      chosen = newest
    }
    let sourcePath = "\(directory(in: stateDirectory))/\(chosen)"
    try OwnerOnlyPath.checkFile(sourcePath)
    let source = try StateDatabase.openFile(sourcePath, flags: SQLITE_OPEN_READONLY)
      .checkingIdentity(of: kind, mayStamp: false)
    let saved = try take(of: live, kind: kind, in: stateDirectory, label: "pre-restore", at: now)
    let holds = try StateDatabase.mapped { try kind.replayHolds?(live, now) ?? [] }
    let rosters = try StateDatabase.mapped {
      rosterTrust == nil ? nil : try RosterStore.carriable(from: live)
    }
    let mark = try StateDatabase.mapped { try ClockMarkStore.carriable(from: live) }
    let floors = try StateDatabase.mapped { try RequestFloorStore.carriable(from: live) }
    try StateDatabase.mapped { try copy(from: source, to: live) }
    let carried: RosterCarry?
    do {
      carried = try StateDatabase.mapped {
        try live.transaction {
          let carry = try rosterTrust.flatMap { trust in
            try rosters.map { try RosterStore.carry($0, into: live, trust: trust, at: now) }
          }
          let uncarried = try rosters.map { try RosterStore.uncarriedReplayKeys(of: $0, in: live) } ?? []
          try SQLiteReplayStore.hold(holds.filter { !uncarried.contains($0.key) }, in: live)
          try mark.map { try ClockMarkStore.carry($0, into: live, at: now) }
          try floors.map { try RequestFloorStore.carry($0, into: live) }
          return carry
        }
      }
    } catch {
      // Never leave the restored state without its replay records: put the current state back.
      do {
        let current = try StateDatabase.openFile(
          "\(directory(in: stateDirectory))/\(saved)", flags: SQLITE_OPEN_READONLY)
        try StateDatabase.mapped { try copy(from: current, to: live) }
      } catch let rollback {
        throw .restoreNotRolledBack(cause: error, rollback: rollback, preRestoreSnapshot: saved)
      }
      throw error
    }
    return (chosen, saved, carried)
  }

  /// SQLite's online backup: replaces every page of `destination`, in one step, under its lock.
  private static func copy(from source: Connection, to destination: Connection) throws(SQLiteError) {
    guard let backup = sqlite3_backup_init(destination.handle, "main", source.handle, "main") else {
      throw SQLiteError(code: sqlite3_extended_errcode(destination.handle), database: destination.handle)
    }
    let step = sqlite3_backup_step(backup, -1)
    let finish = sqlite3_backup_finish(backup)
    guard step == SQLITE_DONE, finish == SQLITE_OK else {
      throw SQLiteError(code: step == SQLITE_DONE ? finish : step, database: destination.handle)
    }
  }
}
