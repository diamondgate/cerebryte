import CerebryteCore

/// How one check came out, and a report overall. Raw values are stable, in the JSON report.
public enum PreflightStatus: String, Sendable, Comparable {
  case pass
  /// Neither passed nor failed: what the check reads could not be read, such as a setting only an administrator may.
  case unknown
  case warn
  case fail

  /// A report's status is its most severe check's: fail, then warn, then unknown, then pass.
  private var severity: Int {
    switch self {
    case .pass: 0
    case .unknown: 1
    case .warn: 2
    case .fail: 3
    }
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.severity < rhs.severity }
}

/// The checks, in the order they run and are reported. Raw values are stable, in the JSON report.
public enum PreflightCheckName: String, Sendable, CaseIterable {
  case macOSVersion = "macos_version"
  case networkTime = "network_time"
  case clockOffset = "clock_offset"
}

/// A macOS version, as major.minor.patch.
public struct MacOSVersion: Equatable, Sendable, CustomStringConvertible {
  public let major: Int
  public let minor: Int
  public let patch: Int

  public init(major: Int, minor: Int, patch: Int) {
    self.major = major
    self.minor = minor
    self.patch = patch
  }

  public var description: String { "\(major).\(minor).\(patch)" }
}

/// The version floor: every node runs macOS 26 or later, the platform Package.swift builds for.
public struct MacOSVersionCheck: Equatable, Sendable {
  public static let minimumMajorVersion = 26

  public let version: MacOSVersion

  public var status: PreflightStatus { version.major >= Self.minimumMajorVersion ? .pass : .fail }

  public var message: String {
    status == .pass
      ? "macOS \(version), at least \(Self.minimumMajorVersion)"
      : "macOS \(version) is older than \(Self.minimumMajorVersion), the least a node runs; update macOS"
  }
}

/// The network time setting, as `systemsetup -getusingnetworktime` reports it.
public enum NetworkTimeSetting: Equatable, Sendable {
  case on
  case off
  /// systemsetup refused: reading the setting needs administrator rights.
  case needsAdministrator
  /// systemsetup could not be run, or its answer was not understood.
  case unreadable

  /// The setting systemsetup's standard output gives, nil when it could not be run. It exits 0 even when it refuses.
  init(systemsetup output: String?) {
    guard let output else {
      self = .unreadable
      return
    }
    let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingWhitespace.lowercased() }
    if lines.contains("network time: on") {
      self = .on
    } else if lines.contains("network time: off") {
      self = .off
    } else if lines.contains(where: { $0.contains("administrator access") }) {
      self = .needsAdministrator
    } else {
      self = .unreadable
    }
  }
}

/// Whether network time is on: off fails, and a setting not read is unknown.
public struct NetworkTimeCheck: Equatable, Sendable {
  public let setting: NetworkTimeSetting
  /// The executable whose `enroll` runs the check, which never has the rights to read the setting; nil for
  /// `preflight`.
  public let enrolling: String?

  public var status: PreflightStatus {
    switch setting {
    case .on: .pass
    case .off: .fail
    case .needsAdministrator, .unreadable: .unknown
    }
  }

  public var message: String {
    switch setting {
    case .on: "network time is on"
    case .off:
      """
      network time is off: in System Settings, General, Date & Time, turn on "Set time and date automatically"
      """
    case .needsAdministrator:
      if let enrolling {
        """
        reading the setting needs administrator rights, which enroll does not run with; check it with \
        `sudo \(enrolling) preflight`
        """
      } else {
        "reading the setting needs administrator rights; rerun with sudo to check it"
      }
    case .unreadable:
      "systemsetup -getusingnetworktime gave no answer understood; check the setting in System Settings"
    }
  }
}

/// Where the time server measured against came from. Raw values are stable, in the JSON report.
public enum TimeServerOrigin: String, Sendable {
  /// Given with `--time-server`.
  case option
  /// The server this Mac is set to use.
  case system
  /// ``TimeServer/standard``, as this Mac's own server could not be read.
  case standard = "default"
}

/// The clock's offset from a time server, judged against the coordinator's limits: certainly beyond the refuse
/// limit, or too uncertain to show it within, fails, as the coordinator would refuse the node work; not certainly
/// within the warn limit warns; and a server that gave no answer warns.
public struct ClockOffsetCheck: Equatable, Sendable {
  public let server: TimeServer
  public let origin: TimeServerOrigin
  /// Nil when the server gave no answer understood.
  public let measurement: ClockOffsetMeasurement?
  /// `clock_offset_warn_milliseconds` and `clock_offset_refuse_milliseconds`.
  public let warnMilliseconds: Int64
  public let refuseMilliseconds: Int64

  public var status: PreflightStatus {
    guard let reading = measurement?.reading else { return .warn }
    if reading.isBeyond(refuseMilliseconds) { return .fail }
    return reading.isWithin(warnMilliseconds) ? .pass : .warn
  }

  public var message: String {
    let source = "\(server.host)\(originNote)"
    guard let measurement else {
      return """
        no answer from \(source), so the offset is not known: check the network, or give a server it reaches with \
        --time-server
        """
    }
    let offset = """
      this Mac's clock is \(milliseconds(measurement.offsetMicroseconds)) ms from \(server.host)'s\(originNote), \
      give or take \(milliseconds(measurement.boundMicroseconds, signed: false)) ms
      """
    switch status {
    case .pass: return "\(offset); within clock_offset_warn_milliseconds, \(warnMilliseconds) ms"
    case .fail:
      return """
        \(offset); certainly beyond clock_offset_refuse_milliseconds, \(refuseMilliseconds) ms, or too uncertain \
        to show within it, so the coordinator would give this node no work: fix this Mac's time service
        """
    default: return "\(offset); not certainly within clock_offset_warn_milliseconds, \(warnMilliseconds) ms"
    }
  }

  private var originNote: String {
    switch origin {
    case .option: " (given with --time-server)"
    case .system: " (this Mac's time server)"
    case .standard: " (the default, as this Mac's own time server could not be read)"
    }
  }
}

/// Microseconds as milliseconds to three decimals, with a sign unless `signed` is false.
private func milliseconds(_ microseconds: Int64, signed: Bool = true) -> String {
  let magnitude = microseconds.magnitude
  let fraction = String(magnitude % 1_000)
  let sign = signed ? (microseconds < 0 ? "-" : "+") : ""
  return "\(sign)\(magnitude / 1_000).\(String(repeating: "0", count: 3 - fraction.count))\(fraction)"
}

extension StringProtocol {
  var trimmingWhitespace: String {
    String(drop { $0.isWhitespace }.reversed().drop { $0.isWhitespace }.reversed())
  }
}
