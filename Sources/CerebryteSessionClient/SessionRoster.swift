import CerebryteStorage

/// The roster an initiator checks the coordinator against (docs/spec/session.md, "The initiator's roster"): taken only
/// from rosters and checkpoints it verifies itself, and kept current through the signed directory. It is fresh while a
/// checkpoint for the roster held is within the bound the initiator holds itself to, and no session opens past it.
public protocol SessionRoster: Sendable {
  /// Whether a checkpoint for the roster held is within the bound at `now`; false while none is held.
  func isFresh(at now: Int64) -> Bool
  /// The roster held, fresh or not; nil while none is held.
  func heldRoster() async -> HeldRoster?
  /// The roster held, once fresh: as it is when it is, or after asking the directory for newer rosters and a newer
  /// checkpoint. ``ClientFailure/rosterStale`` when it is still past the bound.
  func fresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster
  /// Asks the directory for the rosters after the newest held, adopts every roster and checkpoint delivered that
  /// verifies, and answers the roster held then. ``ClientFailure/rosterStale`` when none is held even then.
  @discardableResult
  func refresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster
}
