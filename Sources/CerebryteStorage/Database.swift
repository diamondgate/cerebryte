import Synchronization

/// The shared handle to one connection. Calls are serialized: the database has a single writer, and each
/// call is short. Calls must not nest; a nested call would wait on itself.
public final class Database: Sendable {
  private let connection: Mutex<Connection>
  /// Keeps a state database's file registered as open in this process for as long as the handle lives.
  private let registration: OpenDatabases.Registration?

  public convenience init(_ connection: consuming sending Connection) {
    self.init(connection, registration: nil)
  }

  init(_ connection: consuming sending Connection, registration: OpenDatabases.Registration?) {
    self.connection = Mutex(connection)
    self.registration = registration
  }

  public func withConnection<T: Sendable>(_ body: (Connection) throws -> T) throws -> T {
    try connection.withLock { connection in try body(connection) }
  }
}
