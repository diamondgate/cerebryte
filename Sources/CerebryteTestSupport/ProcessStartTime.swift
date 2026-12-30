#if os(macOS)
  import Darwin

  /// When the system says `pid` started, in microseconds since 1970; nil once it is gone, or a zombie. A test that
  /// notes a pid notes this with it: on a busy Mac a pid is soon another process's, and only the two together name
  /// the process noted.
  public func startTime(of pid: pid_t) -> UInt64? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
  }

  /// Sends `signal` to `pid` only while it is still the process that started at `started`, and says whether it
  /// was sent: never to a process that took the pid after the one noted ended.
  @discardableResult
  public func kill(_ pid: pid_t, startedAt started: UInt64, with signal: Int32 = SIGKILL) -> Bool {
    startTime(of: pid) == started && Darwin.kill(pid, signal) == 0
  }
#endif
