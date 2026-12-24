// Compiled into debug builds alone, so a release build has no way to offset a node's clock.
#if DEBUG
  import CerebryteProtocol
  import Foundation

  /// **Development only.** A node's system clock read at an offset from the machine's, for injecting a clock fault
  /// into a real process without changing the machine's clock (docs/operations.md, "Clock faults in development").
  extension NodeClocks {
    /// How far the offset may move the system clock either way: 10 years.
    public static let systemClockOffsetRange: ClosedRange<Int64> = -315_360_000...315_360_000

    /// The machine's clocks, with the system clock read `seconds` ahead of the machine's, or behind it when
    /// negative. Only raw time moves: the guard's monotonic and boot clocks are the machine's, so to the guard the
    /// offset is the system clock stepped, as a time source would step it. A process takes it as it starts, so
    /// the offset changes only with a restart.
    ///
    /// An offset other than 0 is refused unless the node in `stateDirectory` trusts a development fleet: a node of
    /// a production fleet, or one that holds no trust yet, never gets an offset clock. Only the trust file is read.
    ///
    /// - Parameter seconds: within ``systemClockOffsetRange``.
    public static func machine(
      settings: ClockGuardSettings, markWriteInterval: Duration, systemClockOffsetSeconds seconds: Int64,
      inStateDirectory stateDirectory: String
    ) throws(SystemClockOffsetRefusal) -> NodeClocks {
      if seconds != 0 { try requireDevelopmentTrust(in: stateDirectory) }
      return machine(
        system: OffsetSystemClock(seconds: seconds), settings: settings, markWriteInterval: markWriteInterval)
    }

    static func requireDevelopmentTrust(in stateDirectory: String) throws(SystemClockOffsetRefusal) {
      let trust: FleetTrust
      do {
        trust = try FleetTrustFile.load(from: stateDirectory)
      } catch {
        throw .trust(error)
      }
      guard case .insecureDevelopment = trust.rosters else { throw .productionTrust }
    }
  }

  /// Why a node refused to start at a system clock offset.
  public enum SystemClockOffsetRefusal: Error, Equatable, CustomStringConvertible {
    /// The node trusts a production fleet.
    case productionTrust
    /// The node's fleet trust could not be read, or it holds none yet.
    case trust(FleetTrustFileError)

    public var description: String { description(of: "--clock-offset-seconds") }

    /// The refusal of `option`, the command-line option that asked for the offset.
    public func description(of option: String) -> String {
      switch self {
      case .productionTrust:
        "\(option) is for development fleets only; this node trusts a production fleet"
      case .trust(let error):
        "\(option) is for development fleets only; this node's fleet trust is not readable: \(error)"
      }
    }
  }

  /// The machine's system clock, `seconds` ahead.
  private struct OffsetSystemClock: WallClock {
    let seconds: Int64

    func now() -> Date { Date().addingTimeInterval(TimeInterval(seconds)) }
  }
#endif
