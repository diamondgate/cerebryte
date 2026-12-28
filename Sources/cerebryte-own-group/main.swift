import Darwin

// Becomes the program its arguments name, in a process group of its own: the same process, with the same pid and
// parent, so a shell that starts it in the background still has its pid in `$!` and still waits for it. The group
// is set by the kernel as part of the exec. Shell job control is no substitute: on a loaded Mac the job's own
// `setpgid` can fail, and the job then stays in the shell's group. The child-process tests start their sleepers
// with it.
let arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else {
  fputs("usage: cerebryte-own-group <program> [argument ...]\n", stderr)
  exit(64)
}
var attributes: posix_spawnattr_t?
guard posix_spawnattr_init(&attributes) == 0, posix_spawnattr_setpgroup(&attributes, 0) == 0,
  posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC | POSIX_SPAWN_SETPGROUP)) == 0
else {
  fputs("cerebryte-own-group: could not set up the spawn\n", stderr)
  exit(70)
}
let argv = arguments.map { strdup($0) } + [nil]
var pid = pid_t()
// With POSIX_SPAWN_SETEXEC it returns only when the exec failed.
let failure = posix_spawn(&pid, arguments[0], nil, &attributes, argv, environ)
fputs("cerebryte-own-group: \(arguments[0]): \(String(cString: strerror(failure)))\n", stderr)
exit(failure == ENOENT ? 127 : 126)
