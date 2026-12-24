/// The help `preflight`, and `enroll`'s preflight options, show in both node executables, written once.
public enum PreflightHelp {
  public static let abstract =
    "Check that this Mac is ready to be a node: its macOS version, network time and clock."

  public static let discussion = """
    Checks that this Mac runs macOS \(MacOSVersionCheck.minimumMajorVersion) or later, that network time is on, and \
    how far its clock is from a time server, measured with sntp, against the coordinator's \
    clock_offset_warn_milliseconds and clock_offset_refuse_milliseconds at their defaults. Network time off, or an \
    offset certainly beyond the refuse limit or too uncertain to show within it, fails; an offset not certainly \
    within the warn limit, or a server that gives no answer, warns. Only an administrator can read the network \
    time setting: run as any other user, it is reported \
    unknown, neither passed nor failed, so run this with sudo to check it. It only reads: it changes no setting, \
    and never sets the clock. Exits 1 when a check fails, else 0. `enroll` runs the same checks first.
    """

  public static let json = "Print the report as JSON (docs/cli.md, \"Node preflight\")."

  public static let timeServer = """
    The time server to measure this Mac's clock against: a host name or an IP address. Default: the server this \
    Mac is set to use, which only an administrator can read, else \(TimeServer.standard.host).
    """

  public static let timeServerRefused = "--time-server must be a host name or an IP address."

  /// What `enroll`'s discussion adds.
  public static let enroll = """
    It runs `preflight` first, writing its report on standard error: a check that fails stops it before the bundle \
    is read or anything is created, unless --accept-clock-risk. Run as the node's own user, as it must be, it \
    cannot read the network time setting and reports it unknown: check that first, with `preflight` run with sudo.
    """

  public static let acceptClockRisk = """
    Enroll even though preflight's clock checks fail, as when this Mac's clock is certainly beyond the \
    coordinator's refuse limit or too uncertain to show within it. Logged as preflight_overridden. A Mac below \
    the macOS version floor is never enrolled.
    """
}
