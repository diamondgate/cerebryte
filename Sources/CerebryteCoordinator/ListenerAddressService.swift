import CerebryteCore
import CerebryteMetrics
import CerebryteSessionServer
import Logging
import ServiceLifecycle

/// Checks on an interval that an interface that is up still holds the address each listener is bound to: a listener
/// whose address has gone stays open and receives nothing. It reports and changes nothing about serving
/// (docs/operations.md, "A listener's address"). A wildcard is no one address, and a loopback address cannot be lost, so
/// neither is checked: Linux binds any address of 127.0.0.0/8 while its interface lists only 127.0.0.1.
struct ListenerAddressService<Sleeper: Clock<Duration>>: Service {
  struct Listener: Sendable {
    let label: ListenerLabel
    let address: String
  }

  private struct Watched {
    let listener: Listener
    let literal: AddressLiteral
    /// When the address was found no longer held; nil while it is. It starts held, as the listener binds to it.
    var lostAt: Sleeper.Instant?
  }

  private struct FailedReads {
    let since: Sleeper.Instant
    var count = 0
  }

  let listeners: [Listener]
  let intervalSeconds: Int64
  let sleeper: Sleeper
  let metrics: MetricRegistry
  let alerts: AlertSink
  let logger: Logger
  var interfaces: @Sendable () -> InterfaceAddresses? = InterfaceAddresses.read

  func run() async {
    let checked = listeners.compactMap(watched)
    guard !checked.isEmpty else {
      // A service that returns stops the whole application, so with nothing to check it waits to be stopped.
      try? await gracefulShutdown()
      return
    }
    for entry in checked { setHeld(true, entry.listener) }
    await cancelWhenGracefulShutdown {
      var watched = checked
      var failedReads: FailedReads?
      repeat {
        check(&watched, &failedReads)
      } while (try? await sleeper.sleep(for: .seconds(intervalSeconds))) != nil
    }
  }

  /// `listener` as one to check, or nil with why it is not logged: once, as this is asked only at the start.
  private func watched(_ listener: Listener) -> Watched? {
    let literal = AddressLiteral(listener.address)
    let reason: String
    switch literal {
    case nil: reason = "not_an_address"
    case let literal? where literal.isUnspecified: reason = "unspecified"
    case let literal? where literal.isLoopback: reason = "loopback"
    case let literal?: return Watched(listener: listener, literal: literal)
    }
    logger.info(
      "listener_address_not_checked",
      metadata: [
        "listener": "\(listener.label.rawValue)", "address": "\(listener.address)", "reason": "\(reason)",
      ])
    return nil
  }

  /// One read of the interfaces. A failed one says nothing of any address, so each keeps what was last seen of it,
  /// and only the first of a run of failures is logged.
  private func check(_ watched: inout [Watched], _ failedReads: inout FailedReads?) {
    guard let addresses = interfaces() else {
      metrics.increment(MetricCatalog.listenerAddressCheckFailuresTotal)
      if failedReads == nil {
        logger.warning("listener_address_check_failed")
      }
      var failed = failedReads ?? FailedReads(since: sleeper.now)
      failed.count += 1
      failedReads = failed
      return
    }
    if let failed = failedReads {
      logger.info(
        "listener_address_check_recovered",
        metadata: [
          "failed_checks": "\(failed.count)", "failed_seconds": "\(seconds(since: failed.since))",
        ])
      failedReads = nil
    }
    for index in watched.indices {
      update(&watched[index], held: addresses.held.contains(watched[index].literal))
    }
  }

  /// Reports a move between held and not held, and nothing while the address stays as it was.
  private func update(_ entry: inout Watched, held: Bool) {
    let listener = entry.listener
    let metadata: Logger.Metadata = [
      "listener": "\(listener.label.rawValue)", "address": "\(listener.address)",
    ]
    if held, let lostAt = entry.lostAt {
      entry.lostAt = nil
      setHeld(true, listener)
      logger.info(
        "listener_address_returned",
        metadata: metadata.merging(["lost_seconds": "\(seconds(since: lostAt))"]) { first, _ in first })
    } else if !held, entry.lostAt == nil {
      entry.lostAt = sleeper.now
      setHeld(false, listener)
      metrics.increment(MetricCatalog.listenerAddressLostTotal, labels: [LabelValue(listener.label)])
      alerts.raise(.listenerAddressLost, metadata)
    }
  }

  private func setHeld(_ held: Bool, _ listener: Listener) {
    metrics.set(MetricCatalog.listenerAddressHeld, to: held ? 1 : 0, labels: [LabelValue(listener.label)])
  }

  private func seconds(since start: Sleeper.Instant) -> Int64 {
    start.duration(to: sleeper.now).components.seconds
  }
}
