import Foundation

/// The content hashes of the last `capacity` distinct objects, the oldest forgotten first. Remembers which
/// refused publications were already raised, so sending one again raises nothing more; in memory only.
public struct RecentContentHashes: Sendable {
  public let capacity: Int
  private var order: [Data] = []
  private var members: Set<Data> = []

  public init(capacity: Int) {
    self.capacity = capacity
  }

  /// Remembers `hash`; false when it is already remembered.
  public mutating func insert(_ hash: Data) -> Bool {
    guard members.insert(hash).inserted else { return false }
    order.append(hash)
    if order.count > capacity { members.remove(order.removeFirst()) }
    return true
  }
}
