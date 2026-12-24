# Operations

Status: designed, not yet implemented. Sections marked "to be written" are not yet specified. The goal is a guide a stranger can follow to bootstrap their own fleet, with example configs shipped in this repo.

## Hardware and OS prerequisites

- Apple silicon Macs, 1 to 8 on a LAN.
- macOS 26 or later on every node; iOS 26 or later for hardware-backed keys on iPhones.
- Cluster mode: macOS 26.2 or later and Thunderbolt 5 cabling in a ring, kept alongside normal Ethernet.
- Macs that may hold the deploy tier or be promoted to vault primary need their own Touch ID keyboard, not shared through a KVM.
- At most 2 concurrent macOS VMs per Mac under the macOS license.
- SQLite 3.37 or later on coordinator nodes: the system library, which macOS includes. A Linux build needs `libsqlite3-dev` ([Getting started](getting-started.md)).
- Build toolchain (only on the Mac you build on, not on every node): Swift 6.2 or later, from Xcode 26 or later (recommended) or the Command Line Tools. The Command Line Tools can build the engine; running its tests with them needs an extra flag, and building the macOS app (from M1) needs full Xcode. Details in [Getting started](getting-started.md).

## Node bootstrap outline

From first power-on to a running node. The steps that can be taken today are written out in [Deployment](deployment.md#3-prepare-each-mac); the others are still to be written.

1. Install macOS and confirm the version floor ([Install macOS](deployment.md#install-macos)).
2. Turn network time on ([Time sync](deployment.md#time-sync)).
3. Harden the node: FileVault, the firewall, automatic security updates, and a Touch ID keyboard of its own where it may hold the deploy tier or become vault primary ([Harden the Mac](deployment.md#harden-the-mac)). The full guides are to be written ([below](#vault-node-hardening)).
4. For cluster mode, enable RDMA over Thunderbolt from macOS Recovery (macOS 26.2+, Apple silicon with Thunderbolt 5): in Recovery open Utilities → Terminal, run `rdma_ctl enable`, reboot, then confirm the interfaces with `ibv_devices`. Turn off Thunderbolt Bridge when Macs are cabled in a loop. Source: [Apple TN3205](https://developer.apple.com/documentation/technotes/tn3205-low-latency-communication-with-rdma-over-thunderbolt).
5. Copy the engine to the node ([Install the engine](deployment.md#4-install-the-engine)), and check the node with `sudo … preflight`: the version floor, network time and the clock's offset from a time server ([Check the Mac with preflight](deployment.md#check-the-mac-with-preflight)). This step is required: only it can check network time, which needs administrator rights.
6. Start the engine as the node's own user ([Run the engine](deployment.md#run-the-engine)); not yet enrolled, it waits for a bundle. Service definitions that start it at boot: to be written.
7. Initialize the vault (vault init, seal/unseal, break-glass export). To be written.
8. Enroll the node, as its own user: single-use token from the vault console, fingerprint comparison, Touch ID approval (see [protocol.md](protocol.md), and [Enroll the node](deployment.md#enroll-the-node)). `enroll` runs `preflight` first, but without administrator rights it cannot check network time.
9. Wire GitHub JIT runners. To be written.

Production nodes run a release build of the engine, `swift build -c release`. A debug build, which plain `swift build` makes, is for development only: it has options a production node must not have, such as `--clock-offset-seconds` ([Clock faults in development](#clock-faults-in-development)).

Still to be written: job-class, secret and network matrix template with worked examples.

## Coordinator state

The coordinator keeps its queue, and the replay records of every signed object it accepted, in `coordinator.sqlite` inside the directory given with `--state-dir`. The option is required.

The directory must:

- exist already, and be given as an absolute path with no symbolic links anywhere in it (on macOS, `/tmp` and `/var` are symbolic links: use `/private/tmp` and `/private/var`, or a directory under your home);
- be owned by the user the coordinator runs as, with no group or other permissions (mode 0700);
- hold one coordinator only. The coordinator locks the database exclusively; a second one on the same directory stops with an error (`lockedByAnotherProcess`, or `alreadyOpenInThisProcess` within one process).

The coordinator refuses to start, naming the problem, when any of these fail, when the database is not a coordinator database, or when it fails its integrity check. It also refuses a database written by a newer engine.

Never edit the database directly; every change goes through the API, which logs it in each job's history.

With `--metrics-listen`, the directory also holds `metrics-scrape-token`, the scrape listener's token ([Scraping the metrics](#scraping-the-metrics)). It is a secret like the node key: leave it out of backups you share and out of every repository.

### Fleet trust and the roster

The state directory must also hold `fleet-trust.json`: the fleet id and the trust the first roster is checked against, the enrollment anchor or, for a development fleet, the development public key ([roster.md](spec/roster.md#the-fleet-trust-file)). It holds public keys only, must be mode 0600 and owned by the coordinator's user, and is never written by the coordinator. Tooling creates it by hard-linking a finished file into place, which never replaces an existing one, so the state directory must be on a file system with hard links, such as APFS or ext4. Without it, or with one that is malformed or not owner-only, the coordinator refuses to start, naming the file. It must be in place before the coordinator routes any enrollment, its own included, and the coordinator enrolls only into the trust it loaded from it at start ([The coordinator's identity](#the-coordinators-identity)). For a development fleet, `cerebryte-dev fleet init` writes it ([Getting started](getting-started.md#run-the-coordinator)); how a production fleet's coordinator gets it is not yet specified.

The coordinator stores every roster published to it, and the newest checkpoint, in `coordinator.sqlite`, and re-verifies the whole chain against the trust file at every start; it logs `roster_loaded` with the version, epoch, chain length, checkpoint age and how long the load took. Until the first roster is published, it answers every signed request `roster_unavailable`. Publish rosters in order, then a checkpoint for the newest ([job queue](spec/job-queue.md#rosters)).

If the stored chain fails re-verification, the coordinator logs `roster_load_failed` with the version and reason and refuses to start: a byte of a roster, a stored column, the order of the chain or the trust file has changed since the rosters were accepted. Never edit the trust file to make it start. To recover, restore a snapshot taken after the first roster was published (below) and publish again, in order, the roster the restore says carrying stopped at and every one after it; or put back a copy of the state directory and publish again every roster since the copy. A snapshot from before roster persistence, which has no roster tables, cannot be restored once rosters are stored ([Going back to an older engine](#going-back-to-an-older-engine)); without a later snapshot or copy, the coordinator needs a new state directory, losing its queue.

### The coordinator's identity

The coordinator enrolls as a node of its own, bound to the built-in `coordinator` role ([enrollment.md](spec/enrollment.md#the-coordinator)). Start `serve` as usual; until it is enrolled it logs `awaiting_enrollment` and serves everything else. Issue a token for its id and the `coordinator` role, and hand the bundle to it as its user, on its Mac, with the same state directory:

```sh
cerebryte-coordinator enroll --state-dir <dir> --bundle - --node-id <id>
```

`enroll` prints the 12 words; approve at the authority only when its first six match, by typing the last six. `--software-key` holds the key in software rather than in this Mac's Secure Enclave, and `--confirmed-at-console` reports that the words were compared at this Mac's console rather than remotely; a software key or a remote confirmation keeps the approval under the ceiling ([enrollment.md](spec/enrollment.md#ceiling)). `--wait-seconds` sets how long `enroll` waits for the request to be held, 120 s by default. The service, not `enroll`, makes the key, so the state directory then also holds `node-hardware-key` (or `node-key` with `--software-key`, mode 0600), and while it enrolls, the files a worker keeps ([worker.md](spec/worker.md#enrollment)). Its id, public key and enrolling request are pinned in `coordinator.sqlite`, once; the database refuses any change to them.

Keep the key file with the database: the coordinator checks at every start that the key in its state directory is the one pinned, and logs `coordinator_key_unusable` when it is not ([Enrollment](#enrollment)). It then serves everything outside sessions, but answers every session operation `session_unavailable`, logged as `session_refused` with `key_unusable`, so no client can open a session. It decides that once, at the first session operation, and keeps to it while it runs: put the right key file back, then restart the coordinator, and sessions are served again. A copy of the state directory carries both. A load that failed for a reason that passes by itself, such as no descriptor free, is not kept: that session operation is answered the same, and the key is loaded again by a later one, at most once a second, so sessions are served once a load succeeds, logged as `coordinator_key_loaded`. One session operation loads the key at a time, and those that come meanwhile take its outcome. Each failed load is counted in `coordinator_key_load_failures_total` and logged as `coordinator_key_load_failed`, once per cause per `session_refusal_alert_window_seconds`, since anyone can cause one. A load at start that fails for such a reason is logged the same way, as a warning, rather than as `coordinator_key_unusable`. A bundle handed to a coordinator that is enrolled is refused (`already_enrolled`). One handed to a coordinator whose state directory holds a node key with no id pinned, as after the restore below, is refused (`node_key_not_pinned`), and the key is kept: it is neither used for a new enrollment nor removed. How to give a coordinator a new key, or enroll one again in that state, is not yet specified.

### Tuning the queue

The queue's limits and timings can be tuned within the scheduling bounds in the roster ([job queue](spec/job-queue.md#tunable-values)). To allow tuning, add bounds for the settings you want tunable at the vault console; a setting without bounds stays at its default. Tune from an operator device with `PUT /scheduling/tuning`, signed with its presence key; read the bounds, the current tuning and the values in force with `GET /scheduling/tuning`. Each tuning replaces the whole previous one, so start from the values the read returns.

The coordinator keeps every tuning it applied and a policy event for every change to the values in force, both append-only: the database refuses to change, delete or replace an entry. When a new roster changes the bounds, the coordinator keeps the tuning, clamps each value into the new bounds and logs a warning for each setting it moves, naming the cause: `bounds_clamped` when narrower bounds pulled it, `bounds_widened` when wider bounds let it move back toward its tuned value or default, and `tuning_pinned_by_roster` for a setting the roster no longer bounds. After an upgrade, a setting moved by a changed engine default is logged as `engine_default_changed`. Each warning carries the setting, the old and new values and the roster version. The first time a coordinator computes the policy on a database, it records the values in force as a `baseline` policy event, without a warning. A new roster whose bounds move nothing is recorded as a `bounds_recorded` policy event, also without a warning. Values stay within the bounds when each bound overlaps its safety range; where one does not, the safety range wins. If the bounds leave the node liveness thresholds without a valid pair, the coordinator moves them: with both bounded, to a valid pair within the bounds (or the safety ranges, where those win), logged like any other moved setting; with only one bounded, to the engine defaults, with a warning of its own. To control both thresholds, bound both.

### Coordinator settings

`serve` takes these settings, each with an option of the same name in dashes (`--node-without-prekey-after-seconds` for `node_without_prekey_after_seconds`). A value outside its range is refused before anything starts, naming the setting and the range. One that does not parse, or an option the command does not take, is refused (exit code 64) without the command line being repeated, as `cerebryte` refuses one ([CLI](cli.md#exit-codes)). Each setting other than its default is logged at start as `coordinator_setting_changed`, a warning, so a changed setting is seen in the log.

| Setting | Default | Range | What it does |
|---|---|---|---|
| `enrollment_alert_window_seconds` | 900 | 60 to 86 400 | Raise `enrollment_without_token`, and log `enrollment_request_refused` for each reason, at most once within this long ([Enrollment](#enrollment)). |
| `clock_refusals_exclusion_threshold` | 3 | 2 to 10 | Exclude a node from a job once it has refused this many offers of it with `clock_refused`, and raise `clock_refusals_repeated`. An honest worker sends one at most each time its clock refuses work ([Time sync](#time-sync)), so it rarely gets there: with the default, only across three separate times its clock refused. Lapsed offers are counted apart, so with the defaults a node can bounce one job at most four times, two lapses and two clock refusals, before it is excluded. |
| `node_without_prekey_after_seconds` | 30 | 30 to 3 600 | Raise `node_without_prekey` once an alive node holding `node.jobs.run` has held no valid prekey for this long. The default is two heartbeat intervals. |
| `session_pending_seconds` | 30 | 5 to 120 | End a pending session whose finish has not arrived within this long ([Sessions](#sessions)). |
| `session_idle_seconds` | 3 600 | 60 to 3 600 | End a session with no frame either way for this long. A session whose request is still being answered, such as a claim waiting for work, is not idle. The default is the decided ceiling, so it can only be lowered. |
| `session_max_age_seconds` | 43 200 | 300 to 43 200 | End a session this long after it opened, however busy. The default is the decided ceiling, so it can only be lowered. |
| `sessions_per_identity` | 4 | 2 to 16 | Sessions, pending ones included, one identity holds at most. A hello beyond it ends that identity's longest-idle session to make room. At least 2, so a worker holds its claim session beside its control session ([worker.md](spec/worker.md#sessions)). |
| `sessions_total` | 256 | 16 to 4 096 | Sessions held at most, pending ones included. A hello beyond it is refused `session_capacity`. |
| `sessions_pending` | 64 | 8 to 512 | Pending sessions held at most. A hello beyond it is refused `session_capacity`. |
| `session_refusal_alert_threshold` | 20 | 5 to 1 000 | Raise `session_handshake_refusals` once more handshakes than this are refused within the window. |
| `session_refusal_alert_window_seconds` | 60 | 10 to 3 600 | The window of the refusal alert, and the least time between two of it, of `session_suite_below_floor` or `session_frame_rejected`, or of `session_refused` lines of one kind ([Sessions](#sessions)), or of `coordinator_key_load_failed` lines of one cause ([Enrollment](#enrollment)). |
| `connections_max` | 128 | 16 to 4 096 | Connections the control API's listener holds open at most. Past it, new ones wait until one closes ([Connection limits](#connection-limits)). |
| `connections_per_peer_max` | 16 | 2 to 4 096 | Connections the control API's listener holds open at most from one peer address other than a loopback one. Past it, the peer's new connections are closed unserved, so no one caller can hold every connection ([Connection limits](#connection-limits)). Loopback peers share one address, so only `connections_max` bounds them. At or above `connections_max` it has no effect. |
| `descriptors_reserved` | 64 | 32 to 1 024 | Descriptors held back beside those open at the start and the listeners' sockets and connections, for what `serve` opens after its start: the database and the files it reads. `serve` refuses to start when they and the listeners could need more descriptors than it may open ([Connection limits](#connection-limits)). |
| `request_read_seconds` | 10 | 1 to 60 | Seconds the control API's listener gives a request, headers and body, to arrive whole from its first byte. Past them it answers `408 Request Timeout` and closes the connection ([Connection limits](#connection-limits)). |
| `connection_idle_seconds` | 30 | 1 to 60 | Seconds the control API's listener keeps a connection on which it reads no part of a request and writes no answer, while no request waits for its answer: from when it opens, and between requests. An answer counts as written once it is queued, so a client reading one slower than its size divided by this gets it cut short: about 140 KB/s for a 4 MiB answer at the default, which for a single answer is stricter than `write_stall_seconds`. A claim waiting for work is not idle ([Connection limits](#connection-limits)). Keep it well above the workers' 15 s heartbeat interval, or the listener may close a worker's connection just as the worker sends its next heartbeat on it. |
| `write_stall_seconds` | 30 | 1 to 60 | Seconds the control API's listener lets bytes of a connection's answers wait to be sent with none of them sent. Past them it closes the connection, so a client that stops reading cannot hold it ([Connection limits](#connection-limits)). It sees progress only when the client's TCP stack takes bytes, in steps the client's buffering sets, up to about 1 MB as measured on macOS, where the listeners run, so a reader of a large answer should keep above roughly 1 MB per bound. It mainly limits pipelined connections, on which the idle bound does not run. |
| `rate_limit_requests_per_minute` | 600 | 60 to 6 000 | Requests one identity has answered a minute at most: each request inside a session, and a directory read outside one. Past it, each is refused `rate_limited` ([Rate limits](#rate-limits)). |
| `rate_limit_handshakes_per_minute` | 12 | 2 to 120 | Hellos one identity has taken a minute at most. Past it, each is refused `rate_limited`. |
| `verifications_max` | twice the active cores, at most 256 | 1 to 256 | Checks of signatures nothing has authenticated yet that run at once at most: a hello's, and outside a session a directory read's or a roster's, roster checkpoint's or clock reset's. Past it, each is refused `verification_busy` ([Rate limits](#rate-limits)). |
| `clock_backwards_limit_seconds` | 5 | 1 to 60 | How far the system clock may be behind the latest time the node has trusted before it refuses new work; a forward step this large or larger waits to settle ([Time sync](#time-sync)). Also how far ahead of the node's clock a reset it applies may have been signed ([time.md](spec/time.md#reset)). |
| `clock_step_settle_seconds` | 120 | 30 to 3 600 | How long a forward step must hold before its time is adopted; the node refuses new work meanwhile. |
| `clock_drift_drain_ppm` | 500 | 100 to 1 000 | Parts per million of elapsed time by which the clock may gain without counting toward a step. The default is the kernel's limit on a time service's frequency correction. |
| `metrics_scrape_cache_seconds` | 1 | 1 to 60 | Serve one rendering of the metrics to every scrape for this long ([Scraping the metrics](#scraping-the-metrics)). |
| `metrics_scrape_refusal_log_window_seconds` | 60 | 1 to 3 600 | Log `metrics_scrape_refused` at most once within this long for each reason. |
| `metrics_scrape_connections_max` | 8 | 2 to 64 | Connections the scrape listener holds open at most. Past it, new ones wait until one closes ([Connection limits](#connection-limits)). |
| `metrics_scrape_write_stall_seconds` | 30 | 1 to 60 | Seconds the scrape listener lets bytes of a connection's answers wait to be sent with none of them sent. Past them it closes the connection ([Connection limits](#connection-limits)). |
| `clock_reset_refusal_log_window_seconds` | 60 | 1 to 3 600 | Log `clock_reset_refused` at most once within this long for each reason, measured on the monotonic clock ([Time sync](#time-sync)). |
| `clock_offset_window` | 8 | 1 to 32 | Estimate each node's clock offset from the narrowest of its latest this many heartbeat exchanges ([time.md](spec/time.md#measurement)). A wider window rides out more slow exchanges in a row, and follows a change in the offset more slowly. |
| `clock_offset_restart_floor_milliseconds` | 5 | 1 to 1 000 | Start a node's clock offset estimate again for a step once an exchange's bounds are this far from the estimate's, plus the drift below ([time.md](spec/time.md#measurement)). It covers the times' resolution and the drift during the exchanges themselves. A higher floor starts the estimate again less often, and leaves a step under it unseen: the estimate may then miss the offset by up to the floor and the drift, plus an exchange's width, beyond its bound, until the window moves past it. |
| `clock_offset_restart_drift_ppm` | 500 | 100 to 1 000 | Parts per million by which a node's clock and the coordinator's may drift apart: of the time since the estimate's exchange, up to the window's span of heartbeats, without starting the estimate again; and of each held exchange's age and width, which widen its bounds as it ages, so the estimate's bound holds the offset however long ago it was measured. A higher value keeps old exchanges the estimate for less time. The default is the kernel's limit on a time service's frequency correction; twice that covers two clocks corrected the opposite ways. |
| `clock_offset_warn_milliseconds` | 1 000 | 250 to 30 000 | Stand a node `warning`, and raise `clock_offset_warning`, once this many readings in a row, `clock_offset_samples`, put its clock certainly further from the coordinator's than this either way, or too uncertain to show within it ([time.md](spec/time.md#limits)). |
| `clock_offset_refuse_milliseconds` | 5 000 | 1 000 to 60 000, and no less than the warn limit | Stand a node `refused`, raise `clock_offset_refused`, and give it no new work, past this. The coordinator also holds a reset of its own mark to it ([time.md](spec/time.md#reset)). |
| `clock_offset_samples` | 3 | 1 to 20 | Readings in a row that move a node's standing, either way. |
| `clock_offset_vault_warn_milliseconds` | 1 000 | 250 to 30 000 | The warn limit for a node the roster names in `vault_nodes`; the lesser of it and the fleet's applies. |
| `clock_offset_vault_refuse_milliseconds` | 2 000 | 1 000 to 60 000, and no less than the vault warn limit | The refuse limit for a vault node; the lesser of it and the fleet's applies. |
| `clock_offset_refused_share_percent` | 50 | 10 to 99 | Raise `clock_offset_refused_share` once more than this percentage of the alive nodes measured: `ok`, `warning` or `refused`, neither suspect nor lost, stand `refused` at once, which points at the coordinator's own clock ([Clock offset limits](#clock-offset-limits)). Half is not more than half: one of two refused is the other agreeing with the coordinator. An alert only: no node is judged otherwise for it. |
| `clock_offset_refused_share_min_nodes` | 3 | 2 to 1 000 | The fewest of those nodes for that share to count: one node alone tells nothing of the coordinator's clock. |
| `clock_offset_unmeasured_after_seconds` | 60 | 30 to 3 600 | Log `node_clock_unmeasured`, and raise `clock_unmeasured_nodes`, once an alive node has been heard for longer than this with its clock still `unmeasured`: no heartbeat exchange has completed, its readings straddle the refuse limit, or too few of those beyond it have come in a row ([Clock offset limits](#clock-offset-limits)). The default is four heartbeat intervals. |
| `node_metrics_stale_after_seconds` | 180 | 60 to 3 600 | Mark a worker's metrics report stale, and leave its series out of the text output, once the coordinator took it this long ago ([Worker metrics](#worker-metrics)), measured on its monotonic clock, so a report still goes stale while its clock is behind. The default is the heartbeat's lost threshold. |
| `metrics_export_node_reports` | `on` | `on`, `off` | Whether the text output, read in a session or scraped, carries the series of the workers' reports. Turn it off when the workers are scraped themselves. |

`serve` also refuses to start with `clock_offset_warn_milliseconds` or `clock_offset_vault_warn_milliseconds` at or under what a step of a node's clock can go unseen by in its estimate: `clock_offset_restart_floor_milliseconds` plus `clock_offset_restart_drift_ppm` over `clock_offset_window` heartbeats, 65 ms at the defaults, and names the figures. The worker's `clock_offset_refuse_milliseconds` is held over the same tolerance, its own.

`serve` listens on a loopback address only, `127.0.0.1` by default: `--host` takes an IPv4 address in 127.0.0.0/8 written out in full, or `::1`, and refuses anything else, a name such as `localhost` included, before anything starts. Every byte of the API, sessions included, is nevertheless the one a relay would carry.

`--metrics-listen <address:port>` starts the scrape listener beside the API's, on a loopback address only, written `127.0.0.1:9464` or `[::1]:9464`; anything else is refused before anything starts, as is the API's own address and port. Only an address configured on the Mac binds: on macOS that is `127.0.0.1` alone of 127.0.0.0/8, so another address in it passes the check and fails at start. It is off unless given. The four scrape settings apply only with it.

### Connection limits

Each listener holds a limited number of connections open: the control API's `connections_max`, the scrape listener's `metrics_scrape_connections_max`. At its limit a listener stops accepting. New connections wait in the kernel's listen backlog until one the listener holds closes, and are then served in turn. The ones it holds are served as before.

The backlog is bounded. The server asks for 256; macOS caps that at `kern.ipc.somaxconn`, 128 by default, and Linux at `net.core.somaxconn`. Once the backlog is full, macOS resets each new connection, so its client gets `ECONNRESET`. Linux by default (`net.ipv4.tcp_abort_on_overflow` 0) drops it and leaves the client's kernel to try again, so the client waits longer or times out.

The server accepts up to four connections in one read of a listening socket (NIO's default `maxMessagesPerRead`) before it checks the limit again, so a burst can take a listener up to 3 over its limit.

The listeners share the process's descriptors with everything else it has open. `serve` checks them before it makes or opens anything in its state directory, so a refused start changes nothing there. It first brings up the server's event loops, a loop for each core, which hold one descriptor each on macOS and three on Linux, and counts the descriptors open then. It refuses to start when those, each listener's socket and limit, plus 3 for a burst, and `descriptors_reserved` add up to more than the descriptors the process may open: its soft `RLIMIT_NOFILE`, and on macOS no more than `kern.maxfilesperproc`. The reserve is for what `serve` opens after the check: its database and the files it reads, such as the node key it loads for the first session after a start or an enrollment. So a full listener cannot stop the coordinator's own work.

Beside the descriptors open at the check, the defaults need 196, or 208 with the scrape listener. The refusal names the count, each setting and the limit, and so what the limit must be raised to. On macOS the count was the core count plus 3 when measured, so the soft limit of 256 that launchd gives a job by default fits the defaults, the scrape listener included, on a Mac of up to 45 cores. On Linux the event loops take three times the core count. The reserve need not grow with the core count: the event loops are counted, not reserved. To raise the process's limit under launchd, set `NumberOfFiles` under `SoftResourceLimits` in the job's property list:

```xml
<key>SoftResourceLimits</key>
<dict>
  <key>NumberOfFiles</key>
  <integer>1024</integer>
</dict>
```

From a shell, `ulimit -n` sets the limit for what it starts. The process never raises its own limit.

Each pause is counted, and logged at most once per listener per 60 s:

| Token | Level | Metadata |
|---|---|---|
| `listener_connection_limit` | warning | `listener` (`api` or `scrape`), `connections_max` (the listener's limit), `suppressed` (the pauses of that listener not logged since its last line) |

A pause starts when the listener reaches its limit and ends when it accepts again. Once a connection it holds closes it takes the next one waiting, and reaching its limit again starts another pause. So a listener whose connections all stay open counts one pause however long it waits, and one held at its limit by clients that keep coming counts a pause each time a connection closes and another takes its place. `listener_accept_paused_total{listener}` counts every pause and `listener_connections{listener}` reads the connections held ([Coordinator metrics](#coordinator-metrics)). A pause that recurs points at a limit too low for the clients, or at a caller holding connections open.

The control API's listener also limits the connections one peer address holds open: `connections_per_peer_max`, 16 by default. A connection from a peer that already holds that many is closed as soon as it is accepted, before any of it is read, so its client sees the connection close with no answer, or reset if it had already sent bytes. The peer's other connections are served as before, and once one of them closes it can connect again. The connection counts toward `connections_max` only for the moment it is open. Loopback peers are left out: the CLI, the TUI, a worker and development tools on the coordinator's own Mac all connect from `127.0.0.1` or `::1`, whoever runs them, so a limit on that one address would only be a second, lower `connections_max` for them all. A loopback address mapped into IPv6 counts as loopback. Peers behind one NAT or proxy share its address, and are limited together; raise the limit for them. An IPv6 peer is limited by its whole address, not by its network's prefix. The listener listens on loopback only for now, so the limit takes effect once it listens beyond it.

Each refusal is counted in `listener_peer_limit_refused_total{listener}`, and logged at most once per listener per 60 s:

| Token | Level | Metadata |
|---|---|---|
| `listener_peer_limit` | warning | `listener` (`api`), `connections_per_peer_max` (the listener's limit), `suppressed` (the refusals of that listener not logged since its last line) |

A count that keeps rising points at a caller holding connections open from one address, or at clients sharing an address, for which the limit can be raised.

The control API's listener closes a connection idle for `connection_idle_seconds`, 30 s by default: one on which it has read no part of a request and written no answer for that long, while no request waits for its answer. That bounds the time a client may hold a connection before it sends its first request, and between requests on a connection kept alive. The idle time restarts with every part of a request the listener reads, so on its own it would let a client that sends a request a byte at a time hold a connection for as long as it liked. The listener therefore gives each request `request_read_seconds`, 10 s by default, from its first byte to arrive whole, headers and body. Past them it answers `408 Request Timeout` with `Connection: close` and closes the connection; when an answer to an earlier request on the connection is still owed or still being written, it closes the connection without a 408, which the client would read as that answer. A request answered before it has all arrived, such as one refused before its body is read, has its connection closed once the answer is written, which says `Connection: close`, rather than read on.

Either close shuts the listener's side of the connection first and throws away what the client still sends, until the client closes its own side, the request's deadline passes (for a 408, one more `request_read_seconds`), or the connection is idle as above. A connection closed with bytes of a request unread is reset, and the reset can reach the client before the answer does. While a request that has all arrived waits for its answer, as a claim does, neither bound applies; a client that begins another request on the connection meanwhile gives that one its own deadline. So a client holds a connection for at most `connection_idle_seconds` without sending a request, and about twice `request_read_seconds` for each one it sends too slowly. Neither bounds a connection on which an answer waits to be sent: a client that sends requests back to back and reads none of the answers always has a request waiting for its answer. The scrape listener has neither: its idle timeout is 60 s and it has no read deadline.

So each listener also bounds how long its answers may stall: once bytes of a connection's answers have waited to be sent, with none of them sent, for `write_stall_seconds` (the scrape listener's `metrics_scrape_write_stall_seconds`), 30 s by default, it closes the connection and drops the answers it still holds. It looks at what waits once a second, so it closes the connection up to a second past the bound. A byte counts as sent once the kernel takes it, so the client's receive buffer and the listener's send buffer fill first: a client that stops reading is closed about `write_stall_seconds` after they are full, whether or not it sends its requests back to back, and has to connect again to hold a connection longer. Bytes the socket takes are progress, and start the wait again. The socket takes more only when the client's TCP stack takes bytes, which happens in steps the client's buffering sets, not read by read: up to about 1 MB at a time as measured on macOS, where the listeners run, whose receive buffers grow past what the client asks for. On Linux, where only the listener library builds, the step is set by the server's own send buffer, which can reach the kernel's `tcp_wmem` maximum ([issue #196](https://github.com/diamondgate/cerebryte/issues/196)). So a reader slower than about one such step per `write_stall_seconds` can be closed however steadily it reads, and a large answer's reader should keep above roughly 1 MB per bound. For a single answer the idle bound below is already stricter, so this bound mainly limits pipelined connections, on which the idle bound does not run. A reader that keeps its answers moving can hold a slot for as long as it keeps reading, so clients can still keep a listener full without coming back, by reading just enough on the connections they hold; [issue #196](https://github.com/diamondgate/cerebryte/issues/196) tracks a bound on answer delivery by a minimum rate or a total deadline. A connection on which nothing waits to be sent, such as a claim waiting for work, is never closed by it.

An answer counts as written once the listener has queued it to be sent, not once the client has read it: the idle time starts then. So a client that reads an answer slower than its size divided by `connection_idle_seconds` has the connection closed under it, and gets the answer cut short. At the defaults that is a 4 MiB enrollment response read slower than about 140 KB/s, which for a single answer is stricter than the write stall bound. Answers are far smaller in practice, and a client that reads them as they come is not affected.

Until it has been sent to the client, or the connection closes, an answer is held in memory, queued or waiting behind one queued. The largest any caller can ask for without a key is an enrollment response, at most 4 MiB, read by anyone holding its request id ([enrollment.md](spec/enrollment.md#what-a-caller-with-no-key-costs)). A caller that asks for one twice on a connection, without waiting, and reads nothing has one answer queued and the next waiting behind it, holding up to about 2 × 4 MiB until the write stall bound closes the connection, about `write_stall_seconds` after its buffers are full. Callers that do so on every connection, and connect and ask again as each is closed, hold up to about (`connections_max` + 3) × 2 × 4 MiB: about 1 GiB at the default `connections_max` of 128, and about 32 GiB at its maximum of 4 096. The bound does not lower that figure: it makes the caller come back every `write_stall_seconds` rather than hold what it has, and each return is counted and logged as below. A caller that reads just enough to keep its answers moving is not closed by it, and holds the same for as long as it keeps reading ([issue #196](https://github.com/diamondgate/cerebryte/issues/196)). This is an accepted risk: a caller gets only the response the authority stored, a real one is far smaller, and it needs a request id seen on the path to the coordinator. On a coordinator where that memory matters, `connections_max` is what bounds it.

Each connection closed at the deadline is counted in `listener_read_deadline_closed_total{listener}`, and logged at most once per listener per 60 s:

| Token | Level | Metadata |
|---|---|---|
| `listener_read_deadline` | warning | `listener` (`api`), `request_read_seconds` (the listener's deadline), `suppressed` (the connections of that listener closed at the deadline and not logged since its last line) |

A count that keeps rising points at clients on a slow network, for which the deadline can be raised, or at a caller holding connections open.

Each connection closed idle is counted in `listener_idle_closed_total{listener}`, and logged at most once per listener per 60 s:

| Token | Level | Metadata |
|---|---|---|
| `listener_idle` | info | `listener` (`api`), `connection_idle_seconds` (the listener's bound), `suppressed` (the connections of that listener closed idle and not logged since its last line) |

Closing idle connections is part of normal use: a client that keeps its connection open between requests has it closed once it has been idle that long, so the line is at info. A count far above the clients' own connections points at a caller that opens connections and sends nothing. The scrape listener's 60 s idle timeout is the server library's own, and its closings are not counted.

Each connection closed at the write stall bound is counted in `listener_write_stall_closed_total{listener}`, and logged at most once per listener per 60 s:

| Token | Level | Metadata |
|---|---|---|
| `listener_write_stall` | warning | `listener` (`api` or `scrape`), `write_stall_seconds` (the listener's bound), `suppressed` (the connections of that listener closed at the bound and not logged since its last line) |

A connection answered 408 whose answer then stalls can be counted both here and in `listener_read_deadline_closed_total`.

A count that keeps rising points at a caller that asks for answers it does not read, holding connections open, or at clients whose network stalls for that long, for which the bound can be raised.

The worker's scrape listener has the same limit, `metrics_scrape_connections_max` ([Worker settings](#worker-settings)). The worker holds back a fixed 64 descriptors beside it, not a setting. With `--metrics-listen` it makes the same check as `serve`, before anything in its state directory is made or opened: it refuses to start when the descriptors open, the listener's socket, its limit plus 3, and the 64 add up to more than it may open. The 64 are not sized for the worker's own connections to the coordinator, which its HTTP client opens as it needs them, or for descriptors a job's task opens; the built-in diagnostic task opens none.

A listener stops as its process does: `serve` on SIGTERM or SIGINT, or when another part of it fails, and the worker's scrape listener with the worker. As it stops, it can accept a connection in the moment its accept loop ends, before the connection is handed over to be served. Such a connection is closed unanswered: its client sees it close with no answer, and can try again once the process is back. Each is counted in `listener_connections_unserved_total{listener}`, and logged at most once per listener per 60 s:

| Token | Level | Metadata |
|---|---|---|
| `listener_connection_unserved` | info | `listener` (`api` or `scrape`), `suppressed` (the connections of that listener closed unserved and not logged since its last line) |

While its accept loop runs, a listener hands every connection it accepts over to be served, so a line logged other than as the process stops points at a defect.

### Accept errors

A listener can meet an error as it accepts a connection. The server keeps the listener open on a few, the `recoverable` ones; after one that is an errno, it waits a second before it accepts again:
- `ECONNABORTED`: a client closed or reset its connection while it waited in the backlog.
- `EMFILE`, `ENFILE`: the process, or the system, has no descriptor left ([Connection limits](#connection-limits)).
- `ENOBUFS`, `ENOMEM`: memory is short.
- `NIOFcntlFailedError`, on macOS: a connection opened and closed at once.

Every other error is `closing`: it closes the listener. An errno not in the list above closes the listening socket, and an error that is not an errno ends the server's accept loop. Which errors `accept(2)` can return on macOS, which a client can cause, and what the server does with each are set out, with the evidence, in [issue #169](https://github.com/diamondgate/cerebryte/issues/169#issuecomment-8039064697). None known that a client can cause closes the listener on macOS, where the listeners run.

Each error is counted in `listener_accept_errors_total{listener,kind}`, and logged at most once per listener and kind per 60 s, so a flood of recoverable errors cannot hide the one that closes the listener:

| Token | Level | Metadata |
|---|---|---|
| `listener_accept_error` | warning when `recoverable`, error when `closing` | `listener` (`api` or `scrape`), `errno` (the error's number, for an error the system returned) or `error` (any other error, as the server describes it), `kind` (`recoverable` or `closing`), `suppressed` (the errors of that listener and kind not logged since its last line) |
| `listener_closed` | error | `listener`, and `errno` or `error` as above: the first closing error, which closed the listener. The process stops |

A listener closed by an error is not opened again. Its socket cannot listen again, so its service ends and its process stops. `serve` cancels the rest of its services, its other listener and its sweeps among them, and exits with ServiceLifecycle's error that a service finished unexpectedly. The worker logs `metrics_listener_failed` and stops ([Worker log](#worker-log)). Starting the process again is left to whatever supervises it, such as launchd. The `listener_closed` line logged before it stops says which listener closed and why.

A count of `recoverable` errors that keeps rising points at descriptors or memory running short, or at clients that reset their connections before they are accepted.

The listener begins watching its socket once the server listens: the server library gives no way to watch it from when the socket is set up. So an error in the moment between, from when the socket binds until the watch begins, is not counted and logs no `listener_accept_error`. The server library's own `Server channel error` line, at error level, still logs it: on macOS it logs every accept error that way but `NIOFcntlFailedError`, the recoverable ones too. If such an error closes the listener, no `listener_closed` line follows. ServiceLifecycle logs `Service finished unexpectedly`, but at debug level, below what `serve` logs by default, so what shows the stop is the server library's line and the error `serve` exits with.

### Rate limits

Each identity has two budgets, held in memory only, so a restart makes them whole again: one for its requests, `rate_limit_requests_per_minute`, and one for its hellos, `rate_limit_handshakes_per_minute` ([Coordinator settings](#coordinator-settings)). Hellos have a budget of their own, so hellos sent to force new handshakes cannot starve the requests of a session already open. A budget holds a minute's worth, which can be spent at once, and refills at its rate: at the defaults, one request every 100 ms and one hello every 5 s. A worker's steady load is under about 30 requests a minute.

A budget is charged only once its identity is authenticated, so neither a stranger nor someone resending what they saw on the network can spend another identity's budget:

- Every request inside a session is charged to the session's peer, whatever its operation.
- A directory read outside a session is charged to its signer once its signatures verified and its signer may read the directory, in the same transaction that records it against replay, before anything is read for it. Only the read that records it is charged: a copy (`replayed`), even one sent at the same moment, and a read refused for any other reason charge nothing. One over the budget is refused and counted as refused in `directory_requests_total`, and its replay record is rolled back, so nothing of it is recorded: the same bytes are answered once `Retry-After` has passed, within the request's lifetime.
- A hello is charged to its signer once its signatures verified, it was recorded against replay and it would be held. A hello that fails a check, a copy of one already taken included, or that is refused `session_capacity`, charges nothing, so a client backing off from a full coordinator is not then refused for its budget. One over the budget is refused, and nothing is held or ended for it: no session is made, and none of its signer's sessions is ended to make room.

A read or signed request refused `session_required` outside a session is not charged: it is refused before its body is read ([Sessions](#sessions)). Nor is a roster, a roster checkpoint or a clock reset outside a session: its signers are the roster's authority, which is no roster identity and has no budget, whatever identity a signature names, so publishing one never spends the budget of an identity that signed it. The cap on verifications alone bounds them.

Over its budget, a request or hello is refused 429 `rate_limited`, with `Retry-After`: the seconds until the budget holds one more, rounded up. Inside a session the refusal is the request's response, sealed like any other, and the session stays open. No header travels in a session, so that refusal carries no `Retry-After` ([session.md](spec/session.md#over-the-api)).

The coordinator keeps at most 4 096 identities' budgets at once. A budget that is whole again is the same as none kept, so those are dropped first. Past that, a new identity ends the budget nearest whole, which makes that one whole again. Only an identity a roster names is ever charged, so the rosters bound them too.

Every refusal is counted in `rate_limit_refusals_total{scope}`, `scope` `request` or `handshake` ([Coordinator metrics](#coordinator-metrics)). It is logged at most once a minute per identity and scope:

| Token | Level | Metadata |
|---|---|---|
| `rate_limited` | notice | `peer` (the roster id charged, never an address), `scope`, `retry_after_seconds`, `suppressed` (the refusals of that identity and scope not logged since its last line) |

And raised, as a warning:

| Alert | Metadata | When |
|---|---|---|
| `identity_rate_limited` | `peer`, `scope` (of the refusal raised), `suppressed` (the refusals of that identity not raised since the last) | an identity was refused for a budget; at most once a minute per identity |

At most 1 024 identities, and as many (identity, scope) pairs, are windowed at once. One more ends the one logged longest ago, which loses only its count of lines not logged. An identity refused again and again is a client sending too fast, or a key someone else holds: a stolen device key is held to these rates until its identity is suspended.

#### The cap on verifications

No budget bounds what a request costs before its signatures verify, since no identity is known until they do. So the coordinator caps the checks of signatures nothing has authenticated yet that run at once, `verifications_max`, twice the active cores by default ([Coordinator settings](#coordinator-settings)). A hello takes a slot for the whole of its acceptance: the check of its signatures, its record against replay, and making its answer. Outside a session, a directory read, a roster, a roster checkpoint and a clock reset each take one for the check of their signatures: the four signed operations answered outside a session. A request inside a session takes none: its peer is authenticated, and its request charged. Every other signed request outside a session is refused `session_required` before any signature is checked, but enrollment's, which never travel in a session: they are not covered, and check their signatures without taking a slot. A check over the cap is refused at once, never queued, with 503 `verification_busy` and `Retry-After: 1`. It was never run, so nothing of it is recorded and nothing is charged: the same bytes may be sent again.

Every refusal is counted in `verification_busy_total{operation}`, `operation` `openSession`, `readDirectory`, `publishRoster`, `publishRosterCheckpoint` or `publishClockReset` ([Coordinator metrics](#coordinator-metrics)), and logged at most once a minute per operation:

| Token | Level | Metadata |
|---|---|---|
| `verification_busy` | notice | `operation`, `verifications_max`, `suppressed` (the refusals of that operation not logged since its last line) |

Refusals that keep coming point at a flood of hellos, reads or publications, signed or not, or at a cap too low for the clients.

The budgets do not bound what a hello costs before it verifies; the cap bounds the cores it can take. Measured on one core of an Apple silicon Mac, with a release build, the coordinator refused about 8 000 hellos a second whose signature did not verify, and took about 700 valid hellos a second whole: verified, recorded against replay in memory, and answered with a signed accept. The Mac was busy with other work as it was measured, so these are a floor.

### Snapshots

Before applying schema migrations to an existing database, the coordinator saves a snapshot in `snapshots/` inside the state directory, named `coordinator-<time>-pre-migration.sqlite`. Snapshots are complete, self-contained database files. Nothing deletes them; remove old ones yourself when you no longer need them.

To go back to a snapshot, stop the coordinator, then:

```sh
cerebryte-coordinator restore-snapshot --state-dir <dir>                      # the newest snapshot
cerebryte-coordinator restore-snapshot --state-dir <dir> --snapshot <name>    # a named one
```

The restore first checks the snapshot is a sound coordinator database, then saves the current database as a new `pre-restore` snapshot, then replaces it. Running the restore again without `--snapshot` therefore undoes it. If the coordinator is still running, the restore stops with an error and changes nothing. A restored coordinator forgets jobs newer than the snapshot, but not that their signed objects were spent: the restore carries every replay record of the database it replaces into the restored one, and holds each of its jobs' signer and unique id through the whole second of the job spec's expiry plus 120 s, as a replay record is held ([signed-object.md](spec/signed-object.md#verification)). Holds are added only for jobs whose spec has not yet passed that second. The restore also forgets every start acknowledged after the snapshot. For an attempt offered before the snapshot and started after it, its node's result is refused and recorded as `started_without_acknowledgment`, which raises a violation alert; for one offered after the snapshot, the result is refused as `not_found`. After a restore, expect such alerts for attempts that were running at the time, and check them against the nodes rather than treating them as misbehavior. A restore never takes the roster back: rosters published after the snapshot, and a newer checkpoint, are re-verified against `fleet-trust.json` and carried into the restored database, and the restore prints which versions it carried. Carrying stops at the first roster that does not verify as the next; publish that one and those after it again. The restore keeps no replay record for a roster or checkpoint it did not carry, so they can be published again at once; the chain still refuses any roster already held or out of order. A stored roster or checkpoint damaged so that its header cannot be read is the exception: its replay record cannot be told apart, so it is kept, and the same object is refused as `replayed` until that record expires; sign it again with a new unique id instead. The restore refuses a snapshot whose own roster chain does not verify, and a snapshot without roster tables when the current database holds rosters. A restore never takes the clock's mark back either ([time.md](spec/time.md#the-mark)): the restored database keeps the greater of its mark and the snapshot's, a quarantine pending in either, and every reset applied to either, with its exact bytes, so a reset still applies once and the log still shows who signed it, and records `restored` in its clock event log. The mark is written with the clocks the replaced database last wrote it at, never the snapshot's, so a start within the same boot goes on from that write as the replaced coordinator would have, a clock set back since it fell behind still counted; after a reboot, a system clock `clock_backwards_limit_seconds` or more ahead of the mark settles before it is adopted. A restore keeps each node's greater latest claim or heartbeat time and every request floor of either database too ([time.md](spec/time.md#claims-and-heartbeats-signed-before-a-reset)), and refuses a snapshot without them when the current database holds any (`restoreWouldDropRequestFloors`). A snapshot taken before a [reset](#recovering-a-mark-in-the-future) brings back the mark the reset replaced: the coordinator is `behind` it again, and the reset it already applied is refused (`already_applied`, or `expired` by then), so it takes no work until a new reset is signed for that mark. Prefer a snapshot taken after the reset. The restore refuses a snapshot without clock tables when the current database holds a mark. A restore also takes the queue's tuning back to the snapshot's; a tuning applied since stays spent, so read the policy and tune again from it. The values in force return to the snapshot's without a policy event, since the restored database's last event already holds them; a roster or engine default that differs from the snapshot's is compared with that event, and logged, at the coordinator's first recompute. If that step fails, the restore puts the current database back and stops with an error. If putting it back fails too, the restore stops with `restoreNotRolledBack`, which reports both failures and names the `pre-restore` snapshot to restore by hand (`restore-snapshot --snapshot <name>`) before starting the coordinator.

To back up the state directory, stop the coordinator and copy the directory, or copy a snapshot. Putting a copied directory back carries nothing forward: publish the rosters accepted since the copy again, and expect objects accepted since the copy to be accepted again if resent before they expire, since their replay records are gone.

Jobs queued before payload sealing (queue migration 4) carry no recipients. The coordinator never offers them, raises `job_without_recipient` once for each, and lets them expire with their specs; to run one, submit it again.

### Going back to an older engine

An older coordinator may be unable to read what a newer one wrote, so never go back by swapping the binary alone. From the release that added grant evaluation, an attempt refused at start for its node's grants or capacity ends with the reason `start_not_permitted` or `over_capacity`, values an older coordinator reports as corrupt rows. From the release that added queue tuning, the database holds the tunings and policy events, and an older coordinator refuses it as written by a newer engine; a roster with scheduling bounds is refused by older engines too, so raise the roster's `minimum_engine_version` when you add bounds. Before upgrading, stop the coordinator and back up the state directory (above); to go back, stop the coordinator, put that copy back, or restore a snapshot taken before the upgrade, and only then start the older binary. Tunings applied since the upgrade are then gone.

From the release that added roster persistence, the coordinator needs `fleet-trust.json` in its state directory to start, and its database holds the roster chain, which an older coordinator refuses as written by a newer engine. Once a roster is stored, `restore-snapshot` refuses a snapshot from before that release, so the only way back is the copy of the state directory taken before the upgrade:

1. Before upgrading, stop the coordinator and copy the state directory. Write `fleet-trust.json`, start the new coordinator, then publish the roster chain from version 1 and a checkpoint for the newest.
2. To go back, stop the coordinator, put the copy back in place of the state directory, and only then start the older binary.

A copy carries nothing forward. The older coordinator forgets the rosters, and the replay records of every signed object accepted since the copy: until each such object expires (a day at most, for a job spec), the same bytes can be accepted again, so keep clients from resending them, or wait that long before serving again. Upgrading again starts from the copy, so publish the roster chain from version 1 again.

From the release that added enrollment routing, the database holds the authority's enrollment prekey, the token slots and the requests, which an older coordinator refuses as written by a newer engine. To go back, stop the coordinator and restore the snapshot it took before the migration (`restore-snapshot`), then start the older binary. Enrollments under way are lost with the slots and requests: issue their tokens again after upgrading again, and publish the authority's prekey again.

From the release that added the coordinator's enrollment, the queue database holds the coordinator's pinned identity (queue migration 6), which an older coordinator refuses as written by a newer engine. To go back, stop the coordinator and restore the snapshot it took before the migration (`restore-snapshot`), then start the older binary. The pin is lost with it, while the node key stays in the state directory. Upgrading again applies the migration again with no id pinned, so the coordinator serves as one not enrolled and refuses a bundle (`node_key_not_pinned`) rather than use or remove that key ([The coordinator's identity](#the-coordinators-identity)). Older engines refuse a roster that holds the built-in `coordinator` role (`invalid_builtin_role`), and `cerebryte-dev fleet init` writes the role into roster 1. A development fleet made before this release has no `coordinator` role, so a token for it is refused (`invalid_grant`): add the role, written out as `fleet init` writes it, to the next roster with `cerebryte-dev roster sign`, or make a new fleet with `fleet init`.

From the release whose append-only tables refuse a replace, the coordinator's database holds queue migration 7 and roster migration 2, a worker's roster migration 2 and worker migration 2, and a client's roster migration 2. They only add triggers, so every row is kept, but an older engine refuses a migrated database as written by a newer engine. To go back, stop the coordinator and restore the snapshot it took before the migration, then start the older binary; what it recorded since the snapshot is lost, as with any restore. A coordinator takes a snapshot at each start that finds a migration to apply, so after an upgrade that was interrupted and started again, the newer snapshots may hold part of the migration: restore the oldest pre-migration snapshot from this upgrade, by name (`restore-snapshot --snapshot <name>`). A worker and a client also keep a snapshot from before the migration in `snapshots/`, but have no restore command. Before upgrading a client, copy its state directory while no command runs ([Client state](#client-state)). Before upgrading a worker, stop it and copy its state directory, leaving `prekeys/` out ([Worker state](#worker-state)). To go back, put the copy back in place of the state directory, then start the older binary. A worker's copy takes back its replay records, so wait as Worker state describes before starting it. It also holds no prekeys, so the worker starts without any, those made since the copy included: a job sealed to them may go to another recipient it was also sealed to, and the worker makes and publishes new prekeys.

With the engine that runs the backwards-clock guard ([Time sync](#time-sync)), a coordinator's or a worker's database gains clock migration 1, and a coordinator's queue migration 8 as well, which adds to each attempt the time its runtime deadline is pushed out by for the coordinator's refusals ([time.md](spec/time.md#in-the-coordinator-and-the-worker)); an older engine refuses either as written by a newer engine. The migration seeds the clock's mark from the latest time a migration was applied to that database. On a coordinator and a worker alike it applies before every other migration the upgrade brings but the replay store's, so that time is one an earlier start applied; an upgrade that stops part way therefore leaves it applied, and going back is then by the copy of the state directory too. At the first start after the upgrade, a system clock `clock_backwards_limit_seconds` or more past that time, as it almost always is, cannot be told from a step, so the node starts `unconfirmed` and settles once, for `clock_step_settle_seconds` (2 minutes by default), taking no new work until it does. If a migration was ever applied while the node's clock was far ahead, the seeded mark is that far-ahead time: the node starts `behind`, and stays so until true time passes the mark, as for any mark far in the future ([Time sync](#time-sync)). Since the migrated database holds a mark, `restore-snapshot` refuses the snapshot taken before the migration (`restoreWouldDropClockMark`), so the only way back is a copy of the state directory taken before upgrading, put back with the node stopped.

From the release that added clock resets ([Recovering a mark in the future](#recovering-a-mark-in-the-future)), every heartbeat a worker signs carries its clock guard's `clock`, and, once it has applied a reset, the reset's `applied_reset` inside it. An older coordinator refuses a heartbeat with a member it does not know (`unknown_field`), so upgrade the coordinator before its workers. A worker upgraded first logs `heartbeat_refused` with `reason` `unknown_field` at every heartbeat, and the coordinator, hearing none, takes it for lost, until the coordinator is upgraded too. A newer coordinator takes a heartbeat without `clock` from an older worker, until the release that requires every heartbeat to say when it was signed (below). To go back, take the workers back before the coordinator.

From the release that measures clock offsets ([time.md](spec/time.md#measurement)), a worker's heartbeat `clock` also carries `sent_at_milliseconds` and `last_exchange`, which an older coordinator refuses (`unknown_field`) as above, so upgrade the coordinator before its workers here too. The coordinator's answers gain `clock`, which an older worker ignores, and a newer coordinator takes a heartbeat without the new members, until the release that requires every heartbeat to say when it was signed (below). To go back, take the workers back before the coordinator.

From the release that judges clock offsets against limits ([Clock offset limits](#clock-offset-limits)), no migration runs and standings are kept in memory only, but an attempt ended for its node's clock standing records the reason `clock_offset`, a value an older coordinator reports as a corrupt row. Upgrade the coordinator first. Its heartbeat answers gain `clock_standing`, which an older worker ignores; an older worker does not heartbeat again at once when told `unmeasured`, so after each coordinator start it waits up to one heartbeat interval, 15 s, before it is offered work. A newer worker under an older coordinator gets no standing to report, and its start gate still opens on its own estimate.

1. Before upgrading, stop the coordinator and copy the state directory.
2. To go back, take the workers back first, then stop the coordinator, put the copy back in place of the state directory, and only then start the older binary. A copy carries nothing forward, as above.

From the release that keeps request floors ([time.md](spec/time.md#claims-and-heartbeats-signed-before-a-reset)), the coordinator's database gains request floor migration 1, each node's latest claim or heartbeat time and the floors a reset keeps from them, and queue migration 10, which seeds each node's latest time from its last heartbeat. They apply right after the clock's migration, before the queue's; an older coordinator refuses the migrated database as written by a newer engine. A reset of the coordinator's mark that the older engine applied keeps no floor, and the newer engine no longer refuses what was signed before it, so upgrade no sooner than 240 s after such a reset, once a claim or heartbeat signed before it is no longer fresh. That wait does not cover a node whose clock ran ahead along with the coordinator's: its copies carry the ahead times and become fresh only later, which is the gap the older engine left (#75). So upgrade a coordinator whose clock ran ahead before its clock is corrected. The seed covers heartbeats only: a claim the older engine took after a node's last heartbeat is above the floor the first reset after the upgrade keeps, and a copy of it would be taken once fresh again. So after the upgrade, reset the coordinator's mark only once every node has been heard from since, by a heartbeat and a claim. For the same reason, a held `side_effects` offer drawn before the upgrade is kept only from heartbeats signed no later than its node's last heartbeat ([job-queue.md](spec/job-queue.md#offers-that-lapse)): for up to 240 s after the upgrade, one signed between that heartbeat and the claim can still release it, as before the upgrade. That matters only for a worker that breaks the worker contract. A coordinator `behind` its mark hears from no node, so upgrade one whose clock ran ahead before its clock is corrected, or after its reset by the older engine, no sooner than 240 s later. Since the migrated database holds each node's latest time once any node has been heard from, `restore-snapshot` refuses the snapshot taken before the migration (`restoreWouldDropRequestFloors`), so the only way back is a copy of the state directory:

1. Before upgrading, stop the coordinator and copy the state directory.
2. To go back, stop the coordinator, put the copy back in place of the state directory, and only then start the older binary. A copy carries nothing forward, as above.

From the release that added worker enrollment, a worker joins only by enrollment, and `cerebryte-worker init` and `cerebryte-dev fleet add-node` are gone. A worker set up before it, with `init`, starts as before: its database and files are unchanged. An enrolled worker's directory is read by an older worker only if its key is `node-key`: an older engine does not read `node-hardware-key`, and refuses to start without `node-key`. An older development fleet works with `cerebryte-dev enrollment` once its newest signed roster holds the built-in `worker` role, which `add-node` added with `operator-1`; otherwise make a new one with `fleet init`.

From the release that added the `cerebryte` client, `cerebryte-dev` no longer signs as a submitter: `directory request`, `job sign` and `job cancel` are gone, and `fleet init` writes no `operator-1` identity and no `operator-1-key`. A development fleet made before it keeps `operator-1` in its rosters and its key in the fleet directory, but nothing uses them. Enroll an operator device with `cerebryte enroll` to submit ([cli.md](cli.md#enrollment)), then revoke `operator-1` with `cerebryte-dev fleet set-status` and delete `operator-1-key`. Nothing in a coordinator's or worker's state directory changes, so going back needs no restore.

From the release whose partly guarded tables refuse a replace, the coordinator's database holds queue migration 11 and a worker's worker migration 3. The jobs, their attempts and recipients, the enrollment requests, and the worker's attempts and results refuse an insert that conflicts with a row, whatever its conflict clause, and an update that gives a row a key another row holds: either would delete that other row without firing a trigger. The migrations only add triggers, so every row is kept, but an older engine refuses a migrated database as written by a newer engine. To take a coordinator back, stop it and restore the snapshot it took before the migration (`restore-snapshot`), then start the older binary; for an upgrade from the release just before, that snapshot already holds the clock's mark and the request floors, so the restore carries them forward, and what the coordinator recorded since the snapshot is lost, as with any restore. A worker has no restore command: before upgrading it, stop it and copy its state directory as for the release whose append-only tables refuse a replace (above), and to go back, put the copy back.

From the release that requires every heartbeat to say when it was signed ([time.md](spec/time.md#readings)), the coordinator refuses a heartbeat without `clock`, or whose `clock` has no `sent_at_milliseconds`, as `malformed_body`, and never judges a node's clock by its header's `issued_at` alone. A worker from the release that measures clock offsets or later sends both; an older worker does not, so the coordinator refuses its every heartbeat and takes its node for suspect, then lost, with the work it runs. No migration runs. The coordinator's `node_clock_samples_total` no longer has the `result` `unmeasured`, a heartbeat answer's `clock_standing` limits are no longer held to 2 s, and every node first heard since the coordinator started stands `unmeasured` until an exchange measures it.

1. Upgrade every worker before the coordinator. A worker older than the release that measures clock offsets needs a coordinator of that release or later first, as that release says, so take such a fleet through it: the coordinator, then the workers, then the coordinator to this release.
2. To go back, take the coordinator back first, then the workers. A coordinator older than the release that measures clock offsets refuses `sent_at_milliseconds` as `unknown_field`, as that release says, so take such a fleet back through it, the reverse of step 1: the coordinator to that release, then the workers, then the coordinator.

From the release that spells in American English, the values that name a cancel are spelled with one l: the job and attempt state and the result outcome `canceled`, the stop reason `canceled`, the state reasons `canceled_by_submitter` and `canceled_by_worker`, the result reason `executor_canceled`, the worker's restart recovery `canceled_run`, and the reason `canceled` in the worker log. The node violation reason and alert `started_without_acknowledgment` is spelled the American way too. The databases store these values, and queue migration 1 and worker migration 1 name the cancel values in their checks, so those two migrations were edited in place, once, before any deployment: the only edit ever made to an applied migration. A coordinator or worker database created by an earlier build refuses to open with `migrationChecksumMismatch` and must be recreated; no deployed node holds one. An older engine does not know the new values, so run one release across the coordinator and its workers.

From the release that reports a request that never left as not sent, `cerebryte` exits with code 3 (`coordinator_unreachable`) where a request frame was never sent because the connection to the coordinator was refused or its host could not be found, and `submit` says `job <id> was not submitted`. Earlier releases exited with code 5 (`outcome_unknown`) there. A script that reads exit code 5 as "may have been carried out" now sees 3 when nothing was sent, and may send the request again in a new session. Exit code 5 keeps its meaning for every other failure after a request may have left, a timeout included. No migration runs and nothing changes in the database, so going back is a matter of the older binary.

From the release in which only a frame that opens can end a session ([session.md](spec/session.md#opening-a-frame)), the coordinator refuses a frame of an open session that does not open and keeps the session, where earlier releases ended it as `frame_rejected`. It still ends a session whose frame opened and broke the rules. `session_frame_rejected` is raised at most once per window, with `suppressed`, for a frame that did not open, and every time for one that opened and broke the rules, where earlier releases raised it for every frame. A frame refused before it opened is answered `frame_refused` whichever check it failed, where earlier releases answered with the check's reason; `envelope_rejects_total` still counts it under that reason. The frames and the handshake are unchanged. A client of this release opens a new session and sends the request again when its frame is refused under either release, `frame_refused` included. A client of an earlier release does not know `frame_refused`: when this coordinator refuses its frame before it opens, the client reports the request's outcome as unknown (exit code 5, `outcome_unknown`) instead of sending it again, so upgrade clients with the coordinator. No migration runs, so going back is a matter of the older binary.

From the release that prunes the job specs a client keeps ([cli.md](cli.md#job-specs-kept)), a client's database gains client migration 3. It adds to each record of a job spec the last second its job could still run, empty for the records already there, an index that pruning reads, and the list of the records still to be filled in, which `submit` fills in from their specs, 256 at a time, as it prunes. Every record is kept, but an older client refuses the migrated database as written by a newer engine. The client keeps a snapshot from before the migration in `snapshots/` but has no restore command, so before upgrading a client, copy its state directory while no command runs ([Client state](#client-state)). To go back, put the copy back in place of the state directory, then run the older binary. The copy holds no spec of a job submitted since it was taken, so the results of those jobs then read `unverified (job_spec_not_held)`. No coordinator or worker changes.

From the release in which a worker never begins an attempt after its spec has expired ([worker.md](spec/worker.md#running-an-attempt)), a worker told `started` for an attempt it has not begun, such as one it recovers after a restart, refuses it once the spec's expiry plus 120 s has passed on its clock, and reports `refused` with the reason `job_expired`. A coordinator of this release takes that refusal past the spec's expiry and ends the job `expired`, or `canceled` with a cancel pending ([job-queue.md](spec/job-queue.md#late-refusal)); an older coordinator refuses it as `outcome_not_allowed`, and the worker raises `result_delivery_unconfirmed`, leaving the job `outcome_unknown`, or `running` until its runtime deadline, for the operator. An older worker begins such an attempt whatever its spec's expiry. The job ends `expired` only with both the worker and its coordinator on this release, so upgrade the coordinator before its workers, and to go back, take the workers back first. No migration runs, so going back is a matter of the older binaries.

From the release in which a worker sends its heartbeats, starts, results, prekeys and metrics reports in a session ([worker.md](spec/worker.md#sessions)), a worker needs a coordinator that serves sessions: one of a release that does, enrolled ([Enrollment](#enrollment)), with its key in its state directory. Against any other the worker's session never opens, so it enrolls, but then logs `coordinator_request_failed` and sends no heartbeat. Those requests are now charged to the worker's request budget (`rate_limit_requests_per_minute`), about five a minute for its heartbeats and reports, and each session it opens to its handshake budget. In that release its claims and its enrollment still go outside a session. Enroll and upgrade the coordinator before its workers, and to go back, take the workers back first. No migration runs, so going back is a matter of the older binaries.

From the release in which sessions are always required ([session.md](spec/session.md#use)), the coordinator refuses every read and every signed request outside a session as `session_required` (401), before its body is read and whatever its clock, but the directory read and the roster, roster checkpoint and clock reset publications; enrollment, the health check and the session operations are answered as before. A worker sends its claims in a claim session of their own, beside its control session ([worker.md](spec/worker.md#sessions)), so it holds two sessions with the coordinator, counted against `sessions_per_identity`, and its claims are charged to its request budget. The `require_sessions` setting is gone: `serve` refuses `--require-sessions`, whatever its value, and says so, so take it out of whatever starts the coordinator. No migration runs.

1. Upgrade every worker before the coordinator. A coordinator of the release in which a worker sends its heartbeats in a session answers a claim in a session as this one does, so a worker of this release works against it; an older worker against a coordinator of this release has its claims refused `session_required`, and takes no work. A worker of this release needs a coordinator that serves sessions, as that release says, so take an older fleet through it first.
2. To go back, take the coordinator back first, then the workers.

From the release in which a request sent again and then refused is an unknown outcome ([session.md](spec/session.md#the-client)), `cerebryte` exits with code 5 (`outcome_unknown (<reason>)`) when it sent a request again in a new session after its frame left and the coordinator refused it for any reason but `roster_changed`: `replayed`, as for a directory read whose first copy ran, or a reason such as `rate_limited` or `permission_denied` that the first copy may have brought about. Earlier releases reported the refusal, with exit code 1. A script that reads exit code 1 as "not carried out" now sees 5 there, since the first copy may have run. A `roster_changed` refusal is sent again as before. Nothing else is sent again or not that was before, the frames are unchanged, and no migration runs, so going back is a matter of the older binary.

## Worker state

A worker keeps everything in the directory given to `cerebryte-worker` with `--state-dir`, under the same rules as the coordinator's state directory (above): an existing absolute path with no symbolic links in it, owned by the worker's user with mode 0700, and one worker per directory. It holds:

- `node-hardware-key` or `node-key`: the node's identity key, created when the worker enrolls, mode 0600 ([worker.md](spec/worker.md#enrollment)). `node-hardware-key` holds blobs only this Mac's Secure Enclave can use, which keeps the private keys; it is useless anywhere else. `node-key`, made with `enroll --software-key`, is a software key, readable by the worker's user; never copy it to another node.
- `worker.sqlite`: the node id pinned at enrollment, the roster chain and newest checkpoint the worker adopted, the replay records of the job specs and cancels it acted on, its attempts, its event log (append-only: the database refuses to change, delete or replace an entry) and its result outbox.
- `fleet-trust.json`: the fleet's trust file, as for the coordinator ([Fleet trust and the roster](#fleet-trust-and-the-roster)), written by enrollment from the authority's response.
- While it enrolls: `enrollment-bundle.json` (the bundle `enroll` handed over, a secret until used), `enrollment-taken-up.json`, `enrollment-reply-key`, `enrollment-request.json`, `enrollment-sent.json`, `enrollment-adopted.json` and, for a hardware key, `enrollment-hardware-key-attempt`, each mode 0600. Enrollment removes them when it completes or ends ([worker.md](spec/worker.md#enrollment)). Never edit them.
- With `--metrics-listen`: `metrics-scrape-token`, the scrape listener's token, under the coordinator's rules ([Worker metrics](#worker-metrics)). It is a secret: leave it out of backups you share and out of every repository.
- `prekeys/`: the node's private prekeys, which open the job payloads sealed to it ([worker.md](spec/worker.md#prekeys)). One file per prekey, named by its id, mode 0600, in a directory of mode 0700; never in the database. The worker creates and deletes them itself: each is deleted once more than 86 640 s have passed since its prekey expired, or later while an attempt sealed to it has not ended. A file left half written by a crash (`.tmp`) is removed at start. A file that is damaged, belongs to another node, or is open to others stops the worker from starting with `prekeys`, naming the file. Never edit these files or copy them to another node. A prekey removed makes every job sealed to it unrunnable here, so remove one only to recover from a damaged file (below), and leave `prekeys/` out of backups (below).

Enrollment pins the node id to the key, once: a node id is never changed, and the key behind it never replaced. The database refuses any change to the pin, a replace included. The roster must list the node under that key; while the roster it holds lists another key for the node, the worker claims nothing and raises `identity_key_mismatch`.

`run` refuses to start, naming the problem, when the directory or a file in it breaks these rules, it holds a trust file but was never enrolled, the system reserve is not below physical memory, or the database cannot be settled after the last run ([worker.md](spec/worker.md#restarts)). It re-verifies its stored roster chain against the trust file at every start. If that fails, it logs `roster_load_failed` with the version and reason and refuses to start: a stored roster, the trust file or the database has changed since the rosters were accepted. Never edit the trust file to make it start. To recover, put back a copy of the state directory taken while the worker was stopped. Without one, enroll a new, empty state directory under a new node id, with a token that supersedes the old id. The new directory knows nothing of the old one's attempts: results it had not delivered are lost, and the coordinator settles those attempts as it does for a lost node.

Restoring or replacing the state directory also takes back the worker's replay records. A worker started on a copy taken earlier, or on a new directory, has no record of the job specs it admitted since. It would admit such a spec again if it were offered again, and run it a second time, side effects included. So before starting it, wait until every job spec the old directory admitted can no longer verify: 1 day, 4 minutes and 1 second after the last one it admitted. That is the longest job-spec lifetime, 1 day, plus the 120 s clock tolerance twice, plus 1 s, since a spec may be issued up to 120 s ahead of the worker's clock and is taken until the end of the second 120 s past its expiry. If you cannot wait, start it only once you have explicitly accepted that risk.

To give a node a new key, for new hardware, a lost state directory, or a move from a software key to the Secure Enclave, enroll a new, empty state directory under a new id, with a token that names the old id it supersedes ([enrollment.md](spec/enrollment.md#replacement)). The approval revokes the old id in the roster that adds the new one, so the old key can no longer sign; the old worker logs `standing_refused` (`signer_not_active`) and claims nothing more, and the coordinator drops its prekey (`node_not_active`). Stop it and keep its directory only as long as you need its log. In a development fleet, `cerebryte-dev enrollment token --supersedes <old id>` issues such a token, and `cerebryte-dev fleet set-status` suspends, reactivates or revokes an identity without a replacement; revocation is final.

Restoring a copy also takes back the `prekeys/` in it, or none if it was left out. Jobs sealed to a prekey the copy does not hold cannot be opened: the worker refuses them as `prekey_not_held`, or ends an attempt it already admitted as `infrastructure_failure` with that reason, and each may go to another recipient it was also sealed to; a job sealed only to this worker cannot run. The coordinator then names a prekey the worker does not hold, so the worker makes and publishes a new one. A restored coordinator is given each node's prekey again the same way, with the next heartbeat.

If the worker will not start because of `prekeys`, naming a file that is damaged or belongs to another node, move that file out of the state directory, to a place only you can read, and start the worker again. The prekey is then gone from this node, as when a copy without it is restored (above): a job sealed to it may go to another recipient it was also sealed to, and the worker makes and publishes a new prekey. The file may hold a private prekey, so remove it once you have looked at it.

Never edit the database directly. Back the directory up only while the worker is stopped, and leave `prekeys/` out. A backup that holds `prekeys/` holds the node's private prekeys: whoever reads it can open every job sealed to them, for as long as the backup exists, long after the worker has deleted them. A worker restored without them heals as above.

### What sealing protects

Every job payload is sealed to the nodes that may run it ([sealed-box.md](spec/sealed-box.md)), so neither the coordinator process nor its database ever holds one in the clear. What each party can still learn:

| Who | Can read or do | Cannot |
|---|---|---|
| The coordinator, or anyone holding its database | Each job's schedule, submitter, recipient ids and the payload's size, to the nearest 1 KiB bucket. It can withhold prekeys or serve old ones, and withhold jobs | Read a payload; add a recipient to a sealed job |
| A worker, or root on its host | Every payload sealed to a prekey it still holds: up to the prekey's 48-hour lifetime plus a day back, including jobs it never ran if it obtains the ciphertext | Read payloads sealed only to other nodes; sign as anyone else |
| Anyone holding a backup of a worker's state directory that includes `prekeys/` | Every payload sealed to a prekey in the backup, if they obtain the ciphertext, for as long as the backup exists | Read payloads sealed to prekeys made after the backup |

A worker deletes a prekey by removing its file. That is not a secure erase, and the removal is not synced to disk: until the blocks are reused, the key may be recovered from the disk, and a crash right after a deletion may leave the file in place, to be deleted again after the next start. FileVault keeps what is left unreadable on a powered-off machine.

To cut a node off, set its `status` to `revoked` (or `suspended`) in the next roster (in a development fleet, `cerebryte-dev fleet set-status`). Once the roster is published, the coordinator drops its prekey (`node_not_active`) and serves it to no one, offers it nothing, and submitters whose rosters are current stop sealing to it. Jobs sealed to it before then can be opened with the prekeys it still holds, if it obtains them. Giving the machine a new key means a new node id, added in a later roster ([Worker state](#worker-state)).

When a worker runs on the same machine as the coordinator, root there reads that worker's prekey files. On a single-machine fleet, sealing protects the network path and the queue database, not the host. It pays off once the coordinator runs elsewhere.

### Worker settings

The worker's alert thresholds, safety limits and clock settings can be set when it starts, each with an option of the same name in dashes (`--coordinator-unreachable-after-seconds` for `coordinator_unreachable_after_seconds`). A value outside its range is refused before anything starts, naming the setting and the range. One that does not parse, or an option the command does not take, is refused (exit code 64) without the command line being repeated, as `cerebryte` refuses one ([CLI](cli.md#exit-codes)). Each setting other than its default is logged at start as `worker_setting_changed`, a warning, so a changed setting is seen in the log.

| Setting | Default | Range | What it does |
|---|---|---|---|
| `coordinator_unreachable_after_seconds` | 60 | 30 to 3 600 | Raise `coordinator_unreachable` once no heartbeat has been accepted for this long. The default is the coordinator's default `node_suspect_after`. |
| `fenced_attempts_count` | 3 | 1 to 100 | Raise `attempts_fenced_repeatedly` once this many attempts are fenced within the window. |
| `fenced_attempts_window_seconds` | 3 600 | 60 to 86 400 | The window for `fenced_attempts_count`. |
| `cancel_refused_alert_interval_seconds` | 3 600 | 60 to 86 400 | Raise `cancel_refused` at most once per attempt within this long; every refusal is still logged and counted. |
| `answered_result_retention_seconds` | 86 400 | 3 600 to 2 592 000 | Keep a result in the outbox this long after the coordinator answered it. |
| `retry_after_ceiling_seconds` | 300 | 30 to 3 600 | The longest `Retry-After` honored, so a coordinator cannot park the worker. |
| `prekey_unpublished_after_seconds` | 900 | 60 to 86 400 | Raise `prekey_unpublished` once the coordinator has held no valid prekey of this node for this long of the worker's uptime. |
| `prekey_churn_alert_interval_seconds` | 900 | 60 to 86 400 | Raise `prekey_churn` at most once within this long. |
| `claim_wait_minimum_seconds` | 1 | 1 to 10 | The shortest wait for work the worker takes from the coordinator's `maximum_claim_wait_seconds`. |
| `claim_wait_maximum_seconds` | 25 | 10 to 55 | The longest wait for work in one claim. A request in the claim session may go unanswered for this plus 35 s, and take 120 s in all, before the worker gives up on it; one in the control session, 30 s and 60 s. A claim waiting for its answer is not idle, so the coordinator's `connection_idle_seconds` does not cut it short. |
| `clock_skew_backoff_floor_seconds` | 60 | 10 to 300, and at most the cap | The first wait after the coordinator refuses a request for its time window (`expired`, `not_yet_valid`). |
| `clock_skew_backoff_cap_seconds` | 900 | 60 to 3 600 | The longest such wait; the waits double from the floor. |
| `unknown_prekey_replacement_interval_seconds` | 900 | 60 to 86 400 | Answer a prekey id the coordinator names that the worker does not hold with a new prekey at most once within this long. Ids named faster raise `prekey_churn` instead. The caps of eight prekeys held and 64 ids remembered are fixed. |
| `clock_backwards_limit_seconds` | 5 | 1 to 60 | How far the system clock may be behind the latest time the node has trusted before it refuses new work; a forward step this large or larger waits to settle ([Time sync](#time-sync)). Also how far ahead of the node's clock a reset it applies may have been signed ([time.md](spec/time.md#reset)). |
| `clock_step_settle_seconds` | 120 | 30 to 3 600 | How long a forward step must hold before its time is adopted; the node refuses new work meanwhile. |
| `clock_drift_drain_ppm` | 500 | 100 to 1 000 | Parts per million of elapsed time by which the clock may gain without counting toward a step. The default is the kernel's limit on a time service's frequency correction. |
| `metrics_report_interval_seconds` | 60 | 15 to 600 | Send the coordinator the worker's metrics this often ([Worker metrics](#worker-metrics)). |
| `stale_roster_session_maximum_age_seconds` | 43 200 | 300 to 43 200 | While the roster is past its freshness bound, end the session once it is older than this (`client_session_aged`), and open none ([worker.md](spec/worker.md#sessions)). The worker keeps this bound itself, timed on its monotonic clock, whatever the coordinator's `session_max_age_seconds`. With the roster fresh it does not apply. The default and range are those of `session_max_age_seconds`. |
| `clock_offset_window` | 8 | 1 to 32 | Estimate the clock's offset from the coordinator's from the narrowest of the latest this many heartbeat exchanges, as the coordinator does ([Coordinator settings](#coordinator-settings)). |
| `clock_offset_restart_floor_milliseconds` | 5 | 1 to 1 000 | Start the clock offset estimate again for a step once an exchange's bounds are this far from the estimate's, plus the drift below, as the coordinator does ([Coordinator settings](#coordinator-settings)). |
| `clock_offset_restart_drift_ppm` | 500 | 100 to 1 000 | Parts per million by which the clock and the coordinator's may drift apart, which starts the estimate again past it and widens each held exchange's bounds as it ages, as the coordinator does ([Coordinator settings](#coordinator-settings)). |
| `clock_offset_refuse_milliseconds` | 5 000 | 1 000 to 60 000, and over the restart floor plus its drift over the window's heartbeats | Take no work after a start, adopt no forward step, and agree to no reset, until the worker's own estimate puts its clock certainly this close to the coordinator's either way; hold guarded time to the monotonic pace while it is certainly further ([time.md](spec/time.md#the-worker)). The coordinator's answer never changes it. |
| `metrics_scrape_cache_seconds` | 1 | 1 to 60 | Serve one rendering of the worker's metrics to every scrape for this long. |
| `metrics_scrape_refusal_log_window_seconds` | 60 | 1 to 3 600 | Log `metrics_scrape_refused` at most once within this long for each reason. |
| `metrics_scrape_connections_max` | 8 | 2 to 64 | Connections the worker's scrape listener holds open at most. Past it, new ones wait until one closes ([Connection limits](#connection-limits)). |
| `metrics_scrape_write_stall_seconds` | 30 | 1 to 60 | Seconds the worker's scrape listener lets bytes of a connection's answers wait to be sent with none of them sent. Past them it closes the connection ([Connection limits](#connection-limits)). |

`--system-reserve-bytes` replaces the computed system reserve ([scheduling.md](scheduling.md#reserves)); it must not be negative, and must be below physical memory. `--coordinator` names the coordinator's address: plain HTTP to an IP address, by default `http://127.0.0.1:23732`. The host must be an IPv4 address written out in full, in plain decimal, such as `127.0.0.1` or `192.0.2.10`, or an IPv6 address in brackets, such as `[::1]` or `[2001:db8::10]`. A name such as `localhost`, a shortened, numeric or zero-padded form, a zone id, and an unspecified, multicast, broadcast or IPv4-mapped address are refused. For now the coordinator listens on a loopback address only, so the worker runs on its Mac. The port must be 1 to 65535. The address is only a scheme, a host and a port. The worker follows no redirects and uses no proxy. The roster staleness bounds are compiled in, not settings ([permissions.md](permissions.md#roster-staleness)).

`--metrics-listen <address:port>` starts the worker's scrape listener, on a loopback address only, written `127.0.0.1:9465` or `[::1]:9465`, under the same rules as the coordinator's ([Coordinator settings](#coordinator-settings)); the coordinator's own address and port, as `--coordinator` names it, is refused. It is off unless given. The four scrape settings apply only with it.

## Client state

An operator device keeps everything `cerebryte` needs in its state directory: by default `~/Library/Application Support/cerebryte`, or the directory given with `--state-directory` or `CEREBRYTE_STATE_DIRECTORY` ([cli.md](cli.md#state-directory)). It follows the worker's rules: an absolute path with no symbolic links in it, owned by the operator's user with mode 0700, and one fleet per directory. `cerebryte enroll` creates it, mode 0700, if it is missing. It holds:

- `node-hardware-key` or `node-key`: the device's identity key, mode 0600 ([enrollment.md](spec/enrollment.md#operator-devices)). `node-hardware-key` holds blobs only this Mac's Secure Enclave can use. `node-key`, made with `enroll --software-key`, is a software key readable by the operator's user; whoever reads it can act as the device until its identity is revoked.
- `client.sqlite`: the identity pinned at enrollment, the roster chain from version 1, the newest checkpoint, the replay records of its rosters, and the job specs it submitted, which its results are judged against, until `submit` prunes them ([cli.md](cli.md#job-specs-kept)). Before applying a migration to an existing database, the client keeps a snapshot of it in `snapshots/`. No released client before the one that keeps job specs (client migration 2) opened a client database, so there is nothing to go back to; a database migrated to it is refused by an older engine as written by a newer one.
- `fleet-trust.json`: the fleet's trust file, written by enrollment from the authority's response.
- While it enrolls: the enrollment files a worker keeps ([Worker state](#worker-state)), and `enrollment-coordinator.json`, the coordinator address `enroll` sends the request to, with the request's id, which a resumed `enroll` sends to again and a `--coordinator` that holds the request replaces ([cli.md](cli.md#enrollment)); an older `enroll` that ends an enrollment leaves it behind, and it is then ignored, since it names a request no longer kept, and replaced when the next request is made, each mode 0600, removed when enrollment completes or ends. The bundle is kept in `enrollment-bundle.json` until the request is made. Never edit them.

Nothing of a session is written: the session keys live in the memory of the one command that uses them, and are gone when it exits.

Each job spec in `client.sqlite` is about 7 KB for a job sealed to one node, and more for each further node. `submit` prunes those of jobs that can no longer run once the retention has passed, 90 days by default, set with `--job-spec-retention-days` or `CEREBRYTE_JOB_SPEC_RETENTION_DAYS` ([cli.md](cli.md#job-specs-kept)). It holds the specs of the jobs submitted within the retention, of older jobs that could still run, of those whose specs give no last second they could run, and, after the upgrade to client migration 3, of older records not yet filled in, which each submit fills in 256 at a time. The file does not shrink when records are pruned: their space is reused by later records. The results of pruned jobs read `unverified (job_spec_not_held)`.

One command uses a state directory at a time. While one runs, as `submit --wait` does until its job ends, another on the same directory waits up to 5 s and then stops with `state_directory_busy: <directory>: another cerebryte command is using it; run this one again once it ends` (exit code 4). Nothing is wrong with the directory: run the command again once the other ends.

Every command loads the roster chain and verifies it again from the trust file, and stops with exit code 4 when it does not verify. Never edit the trust file or the database to make it pass. To recover, put back a copy of the directory taken while no command ran. Without one, enroll a new directory under a new id with a token that supersedes the old ([enrollment.md](spec/enrollment.md#replacement)). The same holds for a lost or replaced Mac: a state directory is never moved to another Mac. A copy of `client.sqlite` without the identity key, or with a hardware key on another Mac, cannot sign.

A copy put back holds an older roster chain; the client catches up through the directory before it opens a session. To stop a device from acting, suspend or revoke its identity at the authority (`cerebryte-dev fleet set-status` in a development fleet). Once the coordinator holds that roster, the device's handshakes and signed requests are refused (`signer_not_active`, exit code 1).

## Time sync

Every signed object is judged against the verifier's clock within 120 s either way, so keep network time on for every node. The coordinator and every worker also run a backwards-clock guard ([time.md](spec/time.md)): they judge time by the latest time their own clock has shown, the mark, kept in their state database, so a clock turned back never makes an expired object, signer or prekey valid again. A clock stepped back or forward never stops a node, and it only refuses new work for a while, recovering with no operator, except from a mark set far in the future (the last case below):

- **Behind.** A system clock more than `clock_backwards_limit_seconds` behind the mark refuses new work until it is back within the limit. Correct the clock, or wait: true time passes the mark by itself.
- **Stepped forward.** A system clock stepped forward by the limit or more is not trusted at once: the node stays on its old timeline and refuses new work until the new time has held for `clock_step_settle_seconds`, then adopts it. Forward corrections a time service slews rather than steps can add up to the same, and settle the same way.
- **First start after the upgrade.** The first start of a node whose database just gained the clock's migration usually settles once in this way ([Going back to an older engine](#going-back-to-an-older-engine)).
- **Out of step with the coordinator.** Every heartbeat exchange measures the node's clock against the coordinator's ([time.md](spec/time.md#measurement)): the coordinator's estimate of each node's is `node_clock_offset_seconds`, the node's clock less its own, and a worker's own is `clock_offset_seconds`, the coordinator's clock less its own, each with its bound. Each side judges the node by its bounds against limits ([Clock offset limits](#clock-offset-limits)): the coordinator gives no new work to a node certainly beyond `clock_offset_refuse_milliseconds`, 5 s, and a worker takes none after it starts, and adopts no forward step, until its own estimate is certainly within its own.
- **A mark far in the future.** A clock that showed a time far ahead long enough to be adopted, such as a clock set a year ahead that held for `clock_step_settle_seconds`, sets the mark to that time. Correcting the clock then leaves the node `behind`, refusing new work until true time passes the mark, a year later in that example, unless the fleet's authority replaces the mark with a signed reset ([Recovering a mark in the future](#recovering-a-mark-in-the-future)).

### Recovering a mark in the future

A node `behind` a mark that only a reset will clear is seen by its `clock_behind` alert and its `clock_state` and `clock_high_water_timestamp_seconds` gauges. Then:

1. **Correct the node's clock first**, and check it against a trusted time source. A reset lowers the mark to what the node's system clock reads as it applies it, so a clock still wrong makes the new mark wrong.
2. **Read the mark the node holds**: `high_water` in its `clock_behind` alert or `clock_state_changed` line, or its `clock_high_water_timestamp_seconds` gauge. A reset names that exact mark, and the node refuses one naming any other (`mark_mismatch`).
3. **Sign a reset** for that node and mark at the fleet's authority: a vault node's identity key with a console's presence, as for a roster. Under a development fleet, `cerebryte-dev clock reset --dir <fleet> --node <id> --replaces <mark> --reason <why> --output <file>` signs one with the development key, valid for 300 s ([cli.md](cli.md#clock-resets)). A reset lives at most 300 s from when it was signed, judged by the node's clock, so publish it at once.
4. **Publish it** to the coordinator with `PUT /nodes/<node id>/clock-reset` (`--send` with `cerebryte-dev`). The answer is `held` for a worker, which takes it with its next heartbeat answer, within 15 s, and `applied` for the coordinator, or the coordinator's refusal ([time.md](spec/time.md#reset)). While the coordinator's own clock refuses work, it takes only a reset of its own mark: reset the coordinator first, and sign each worker's reset only once the coordinator's is applied ([time.md](spec/time.md#claims-and-heartbeats-signed-before-a-reset)). A worker's reset signed before is refused `reset_predates_coordinator_reset` while the worker's heartbeats naming it would be refused too; sign a new one.
5. **For a worker the coordinator cannot reach**, publish the reset to the coordinator as in step 4 all the same, once the coordinator's own is applied: after a reset of the coordinator's mark, the coordinator takes the worker's heartbeats again only for a reset of the worker it holds. Then hand the same file to the worker on its Mac: `cerebryte-worker clock-reset --state-dir <dir> --object <file>`, or `--object -` to read it from standard input ([cli.md](cli.md#clock-resets)). The command leaves it in the state directory and waits, 60 s by default (`--wait-seconds`), for the worker service to take it up, which it does at its next check or as it starts; a stopped worker takes it up when started. It exits 0 once the worker has applied the reset or refused it for good, and 1 if it has not within the wait, leaving it waiting: the worker is stopped, cannot read the file, or refused it for a reason that passes by itself and tries it again at each check until it expires ([time.md](spec/time.md#delivery)). The worker's log says which.
6. **Check the outcome** in the node's log: `clock_reset_applied`, then `clock_state_changed` to `quarantined` and back to `ok` once its quarantine completes; or `clock_reset_refused` with the reason. A refusal changes nothing, and a new reset can be signed for it. `clock_set_back` means the node's clock has gone back since the node fell behind, within this boot: find out why before anything else, since a clock set back to agree with an old reset is how a reset withheld on its way would be replayed. Once the clock is right, reboot the node and send a new reset ([time.md](spec/time.md#reset)).

After a reset the node carries out its quarantine before it takes work ([time.md](spec/time.md#quarantine)). A worker deletes the prekeys no unfinished attempt was sealed to and publishes a new one, so jobs sealed to it before the reset are refused there `prekey_not_held` and must be submitted again, and drops a checkpoint signed ahead of the new time; publish a current checkpoint if it holds none. The coordinator ends every session, so each client opens a new one, and drops prekeys and a checkpoint signed ahead of the new time; each worker then publishes its prekey again by itself. From then on it refuses, from each worker, every claim and heartbeat signed no later than the latest it took from that worker before the reset, `signed_before_reset`, since its clock running ahead pruned the replay records that would refuse a copy ([time.md](spec/time.md#claims-and-heartbeats-signed-before-a-reset)). A worker whose clock was right or behind is not refused. A worker whose clock ran ahead with the coordinator's has its claims refused with that reason until its clock passes the time it last signed while ahead: about as long as it ran ahead. It logs `claim_refused` once for them. Its heartbeats are taken again once it applies a reset of its own signed after the coordinator's was applied and held by the coordinator, so it stays alive and its running attempts go on. With a reset signed before, which the coordinator refuses to hold but a worker handed one applies, they are refused too (`heartbeat_refused` with `signed_before_reset`) until its clock passes that time, and it is taken for lost meanwhile, with its running attempts. A worker that applied a reset is no longer behind, so no second reset can take its place. For a worker that ran ahead for long, the way out is a new identity: enroll a new, empty state directory under a new node id, with a token that names the old id it supersedes ([Worker state](#worker-state)). The new id has no floor, but the old directory's prekeys, its attempts not yet ended and its results not yet delivered do not carry over.

A reset cannot be undone: a node that applied one holds the new mark, and is `ok` as its clock passes it. The reset's bytes, its signers and its hash stay in the node's `clock_events`, and the coordinator keeps every reset published to it in `clock_resets`.

Without a vault and console, a production fleet cannot sign a reset. The other recovery is then to stop the node and start it on a copy of its state directory taken before the mark was set, or on a new state directory. Either takes back what the node recorded since: see what that means for the coordinator ([Coordinator state](#coordinator-state)) and for a worker ([Worker state](#worker-state)).

What refusing new work means for each process is in [time.md](spec/time.md#in-the-coordinator-and-the-worker): the coordinator answers every operation but its health check, and a reset of its own mark, with 503, reason `clock_behind`, `clock_unconfirmed` or `clock_quarantined`, and `Retry-After`, and changes nothing in its queue at the sweep, which still raises a stale roster and reads the gauges, then makes up for the refusal once it takes work again, so no node is taken for lost and no offer or running attempt lapses for it; a worker claims nothing, and refuses offers and attempts it has not asked to start with the reason `clock_refused`, which the coordinator offers elsewhere at once, excluding the node from a job only once it has refused it so `clock_refusals_exclusion_threshold` times, while heartbeats, running attempts, relayed cancels and results go on. While a forward step settles, a worker holds a cancel that is not yet valid by its old timeline until the step settles. Both processes take the settings `clock_backwards_limit_seconds`, `clock_step_settle_seconds` and `clock_drift_drain_ppm` ([Coordinator settings](#coordinator-settings), [Worker settings](#worker-settings)).

Both processes log:

| Token | Level | Metadata |
|---|---|---|
| `clock_gap_at_start` | info | `gap_seconds` (the system clock less the stored mark; negative when behind it, `none` with no mark), `state` (the state the node starts in), `high_water` |
| `clock_state_changed` | warning, or info when back to `ok` | `from`, `to`, `behind_seconds`, `high_water` |
| `clock_stepped_forward` | warning | `step_seconds`, `settle_seconds`, `cause` (`step`, or `drift` for smaller steps that added up to one) |
| `clock_mark_write_failed` | error | `error`; the mark and its events are written again at the next checkpoint, and the mark only lags. An `error` of `SQLite rolled_back` is a [refused transaction](#refused-transactions) |
| `clock_reset_refused` | info on the coordinator, warning on a worker | `reason` ([time.md](spec/time.md#reset), or the reason any signed object is refused for); on the coordinator `node_id`, the path's, or `invalid` when it could be no roster id, and `suppressed`, logged at most once per reason within `clock_reset_refusal_log_window_seconds`; on a worker `source` (`heartbeat` or `handoff`), and logged once per reset relayed, every time for one handed over |
| `dated_ahead_dropped` | info | `object_type`, `issued_at`; on the coordinator `node_id` for a node's prekey. Dropped by the quarantine after a reset ([time.md](spec/time.md#quarantine)) |
| `dated_ahead_moved` | info | `column`, `count`. The coordinator's quarantine brought back that many times it stamped after the new time ([time.md](spec/time.md#quarantine)) |
| `clock_quarantine_failed` | error | `reason` on the coordinator, `error` on a worker; the quarantine is carried out again at the next sweep or check, and the node takes no work until it completes |
| `node_clock_unmeasured` | warning | on the coordinator: `node_id`, `unmeasured_seconds`, `after_seconds`; an alive node left `unmeasured` for longer than `clock_offset_unmeasured_after_seconds`. Once per node: again only for a node the coordinator has forgotten and heard anew, after a restart or after it left the roster and returned |
| `clock_unmeasured_nodes_cleared` | info | on the coordinator: no alive node is left `unmeasured` past that time; `node_clock_unmeasured_firing` returns to 0 |

The coordinator also logs `clock_reset_published` (info) with `node_id`, `replaces_high_water` and `outcome` (`held` or `applied`) for every reset it takes, the same one again included, and a worker `clock_reset_handoff_unreadable` (error, `reason`: `wrong_owner`, `insecure_permissions`, `not_a_regular_file`, `symbolic_link_in_path`, `io_error` or `storage_error`; `path`; `fix`) once for a reset handed over that it cannot read, or cannot remove, which it leaves in place: remove the file and hand the reset over again.

They are logged when the event is written to the clock's event log: at once at start, then at the coordinator's next sweep, or a worker's next check, every 15 s. A start whose clock cannot be told from a step logs only `clock_gap_at_start`, with `state` `unconfirmed`, and raises nothing. The coordinator's `clock_behind` and `clock_stepped_forward` alerts go through its alert sink ([Coordinator metrics](#coordinator-metrics)), a worker's as its other alerts ([Worker log](#worker-log)), and the coordinator exports the guard's state ([Coordinator metrics](#coordinator-metrics)).

A worker also logs `clock_unmeasured` (info, `refuse_milliseconds`) once after a start when it would claim but its estimate is not yet within its refuse limit, `clock_offset_measured` (info, `offset_milliseconds`, `bound_milliseconds`, `refuse_milliseconds`) when it is, `clock_step_vetoed` (warning, `step_seconds`, `high_water`) when a settled forward step is not adopted because its estimate does not agree, and `clock_standing_changed` (warning into `unmeasured` or `refused`, info otherwise; `from`, `none` for the first, `to`, `offset_milliseconds`, `bound_milliseconds`, `refuse_milliseconds`) for each move of the standing the coordinator reports. The coordinator logs `node_clock_standing_changed` (info; `node_id`, `from`, `to`, `offset_milliseconds`, `bound_milliseconds`, `refuse_milliseconds`) for each move of a node's standing, and `clock_offset_offers_kept` (warning; `node_id`, `reason`) when the move into `refused` could not end the node's offers, which then end at the node's next start or heartbeat, each refused for its standing.

### Clock offset limits

The coordinator stands each node `unmeasured`, `ok`, `warning` or `refused` against its offset limits, three readings in a row moving it either way ([time.md](spec/time.md#limits)), and shows it as `node_clock_standing`. While a node is `refused`, its claims and starts are answered 403 `clock_offset_exceeded` with the reading, its unstarted offers end `clock_offset` and go back to the queue at once, but a lapsed `side_effects` offer, which waits for its next heartbeat as ever, with no retry counted and nothing toward excluding it, and it is offered nothing; what it runs goes on, and its heartbeats and results are taken. After a coordinator restart every node is `unmeasured`, offered nothing, until the heartbeat after its first, which a worker sends at once. A worker shows the coordinator's word as `clock_standing`, and its own measure as `clock_offset_seconds` and `clock_offset_measured`.

A node that stays `unmeasured` is alive and heartbeating but offered no work, because no reading has put its clock within the refuse limit. There are three causes. No exchange has completed: its worker is not echoing the times in the coordinator's answers, or something between them, such as a proxy, is removing `clock` from the answers. Or exchanges complete, but their readings straddle the refuse limit, neither certainly within it nor certainly beyond it, as when slow exchanges leave a wide bound or the offset is close to the limit. Or its readings are certainly beyond the limit, but not yet `clock_offset_samples` of them in a row, the number that stands a node `refused`, as when they alternate with readings that straddle it. Once the node has been heard for longer than `clock_offset_unmeasured_after_seconds`, the coordinator logs `node_clock_unmeasured` for it and raises `clock_unmeasured_nodes`. Look at the node's `node_clock_offset_seconds` and `node_clock_offset_bound_seconds`: with neither present, no exchange has completed (check `node_clock_samples_total`, and the worker's `clock_offset_measured` and `clock_samples_total`); with both, compare the offset and its bound with `clock_offset_refuse_milliseconds`, or the vault limit for a vault node. The alert clears once every such node is measured, or is no longer alive. Nothing is checked while the coordinator's own clock refuses new work, and afterwards a node not yet logged is timed from when work is taken again.

When `clock_offset_warning` or `clock_offset_refused` is raised for a node:

1. **Read both sides.** The alert's `offset_milliseconds` is the node's clock less the coordinator's, and `bound_milliseconds` how uncertain that is, `none` for a reading that has only a lower bound. Compare the worker's own `clock_offset_seconds` and `clock_offset_bound_seconds`, which should be about the same offset negated.
2. **A wide bound, a small offset.** A bound near or past the limit means slow exchanges, not a wrong clock: a node too uncertain to show within a limit is judged beyond it. Look at `clock_round_trip_seconds` and the load on the node and the coordinator.
3. **Find the wrong clock.** Check the node's and the coordinator's clocks against a trusted time source. When the coordinator's is wrong, every node reads out of step at once, and `clock_offset_refused_share` is raised: more than half of the alive nodes measured stand `refused`, and its `median_offset_milliseconds`, those nodes' clocks less the coordinator's, is about how far the coordinator's is behind them, or ahead, if negative. Check the coordinator's clock first then. Fix the time service of the one that is wrong; never set a clock by hand to match the other. The alert stands, and `node_clock_refused_share_firing` is 1, until the share is no longer past its threshold, logged as `clock_offset_refused_share_cleared` (info; `refused`, `measured`).
4. **Wait for it to clear.** Once the clock is right, three readings within the warn limit, about 45 s, bring the node back to `ok`, and it is offered work again. Nothing is done by hand. A worker whose step forward was vetoed (`clock_step_vetoed`) settles once its estimate agrees, and adopts its time `clock_step_settle_seconds` after.
5. **A mark left in the future** by a clock that ran ahead with the coordinator's needs a reset ([Recovering a mark in the future](#recovering-a-mark-in-the-future)).

Both checks measure from heartbeats and answers that travel in the worker's session with the coordinator ([worker.md](spec/worker.md#sessions)), so a party on the path can forge neither side's times: it can only delay or drop the exchanges. Delay widens a reading's bound rather than moving it, so it can neither make a node whose clock is out of step read within the limits nor make a worker agree with such a clock. Held long or often enough, an honest node's bound grows until it reads beyond a limit and is refused work, or its worker is kept from claiming after a start, or from adopting a correct step: a denial of service, as dropping its traffic is ([time.md](spec/time.md#what-a-party-on-the-path-can-do)).

### Clock faults in development

A debug build of `cerebryte-coordinator serve` and `cerebryte-worker run`, as `swift build` makes it ([Getting started](getting-started.md)), takes `--clock-offset-seconds`: the node reads its system clock that many seconds ahead, or behind when negative, from -315 360 000 to 315 360 000, 10 years either way. It injects a clock fault into a real process without changing the Mac's clock, for testing the guard and its recovery. It is never for production:

- Only a debug build has it. A release build (`swift build -c release`) has no such option and refuses it as unknown (exit code 64), which CI checks. A debug build leaves it out of `--help`; `--help-hidden` shows it.
- A node refuses to start with an offset other than 0 unless it trusts a development fleet: under a production fleet's trust, or a worker's with no trust yet because it is not enrolled, it stops before it opens anything.
- An offset other than 0 is logged at start as `coordinator_setting_changed` or `worker_setting_changed`, with `setting` `clock_offset_seconds`.

Only the node's raw time moves. Its monotonic and boot clocks are the machine's, so to the guard an offset is the system clock stepped ([time.md](spec/time.md#forward-steps)): a node started at +3 600 s on a state directory that holds a mark settles before it adopts that time, and one started again at 0 is a clock corrected, `behind` the mark it left. The offset is read once, as the process starts; changing it means a restart. Everything else on the Mac reads the machine's clock, the clients, `cerebryte-dev` and the other node included, so an offset of more than the 120 s tolerance has the node's signed requests refused by its peers, and theirs by it, as a clock that far out would.

#### Checking clock resets end to end

`scripts/clock-reset-check.sh [work directory]` runs the recovery above on real processes of a debug build on this Mac, in a new development fleet, and stops at the first step that does not turn out as expected:

1. It builds the debug executables, makes the fleet, starts a coordinator, enrolls it, a worker and an operator device, each with a software key, and runs a job.
2. It restarts the worker at +8 s: a step of more than `clock_backwards_limit_seconds`, so the worker starts `unconfirmed`. Its own estimate puts it 8 s ahead, past its 5 s refuse limit, so it vetoes the step when it settles (`clock_step_vetoed`) and stays `unconfirmed`. The coordinator, after three heartbeats past its own 5 s refuse limit, stands it `refused`: it logs `node_clock_standing_changed` and raises `clock_offset_refused`, its scrape shows `node_clock_standing` `refused`, the worker raises `clock_offset_refused` for the standing it is told, and the job waiting is offered to no one.
3. It restarts the worker at 0. Its mark never moved, so it starts `ok`; the coordinator refuses its heartbeats signed before its last, `stale_heartbeat`, for a few seconds, then stands it `ok` again after three heartbeats within its warn limit, and the waiting job runs.
4. It restarts the worker at -30 s: `behind`, still so 20 s on, until its clock passes its mark. The coordinator refuses its heartbeats signed before its last, `stale_heartbeat`, but counts them toward its liveness (`node_heartbeat_credited`). It stands it `refused`, and the worker claims nothing for its own estimate (`clock_unmeasured`), so the job waiting for it is not offered.
5. It restarts the worker at 0: 30 s ahead of its mark, it settles once more, its estimate agreeing with the coordinator's clock, with no veto. The coordinator stands it `ok` again, and the waiting job runs.
6. It restarts the coordinator at +3 600 s, with `clock_step_settle_seconds` at 30, until the coordinator adopts that time, then at 0. The coordinator starts `behind`, answers 503 `clock_behind` but for its health check, its scrape listener shows `clock_state` `behind`, and the device opens no session.
7. It signs and publishes a reset naming a mark one second lower, which the coordinator refuses (`mark_mismatch`), then a reset of the coordinator's mark with `cerebryte-dev clock reset --send`: `applied`, and the coordinator completes its quarantine. After a new checkpoint the device opens a new session and a job runs on the worker, which carried on through it all.
8. It restarts the worker at +50 s with `clock_offset_refuse_milliseconds` at 60 000, so that its estimate agrees with its step, until the worker adopts that time; the coordinator, at its own 5 s limit, stands it `refused`. A worker at its default refuse limit vetoes any step this far, which is what the step at +8 s shows; 50 s is within the 120 s tolerance, so the coordinator takes the worker's heartbeats meanwhile. It then restarts the worker at 0: `behind`.
9. It publishes a reset of the worker's mark. The coordinator holds it and relays it in a heartbeat answer; the worker applies it, deletes its prekey, completes its quarantine and publishes a new prekey. The coordinator stands it `ok` again, and a job runs.

It needs a git checkout of the repository, as it finds the package to build with `git` from its own path. It takes about 7 minutes once built, most of it the four settles and the waits for heartbeats, which is why it is a script and not a test: a test has 1 minute, and CI does not run it. It never changes the Mac's clock, listens on loopback ports 23740 to 23742 (`CEREBRYTE_CHECK_PORT` sets the first), and stops only the processes it started, by the PIDs it lists in `pids` in the work directory, each with its program, and only while that PID still runs that program. The work directory, by default a new one under `$TMPDIR`, is kept with every process's log; remove it when done.

A worker set back keeps heartbeating, but the coordinator refuses each heartbeat signed before the last one it took, `stale_heartbeat`, until the worker's clock passes it: after 30 s back, for about 30 s. Each one whose signed `clock` shows the worker `holding` or `behind` a mark at or past that last heartbeat still counts toward the node's liveness, logged as `node_heartbeat_credited`, so a worker set back by up to about 240 s is not taken for lost ([job-queue.md](spec/job-queue.md#node-liveness)). The coordinator judges only the heartbeats it takes, so its standing of a worker set back moves once those refusals end. The check expects both.

One step of the quarantine it cannot show: the coordinator ending every open session (`session_closed` with `reason` `clock_reset`). The coordinator holds sessions in memory alone, so the restart that corrects its clock has already ended them, and while it is `behind` it opens none. The coordinator's tests cover that step.

## Vault-node hardening

- A dedicated macOS user runs the vault; key blobs are mode 0600.
- No remote logins into the vault's own account. Restrict SSH on every node to named accounts with `AllowUsers`.
- FileVault on, protecting a powered-off machine.
- Only the vault service raises Touch ID prompts.
- Pin at least two release keys.
- Public-repository code never runs on a vault node.

Full hardening guide: to be written.

## RDMA and vault nodes

RDMA over Thunderbolt lets cabled peers access each other's memory directly, and a vault node holds unwrapped keys while unsealed.

| Deployment | Guidance |
|---|---|
| Small, vault node must also be a cluster member | Enabling RDMA on it is an accepted, documented risk. |
| Larger | Keep vault nodes out of RDMA-enabled cluster membership; run cluster jobs on non-vault nodes. |

While any vault node reports RDMA enabled, the vault console shows a standing warning naming the node and linking this guidance.

## Observability

Structured logs and basic job metrics exist from the first milestone. With the scheduling milestone, before the vault, the engine provides:

- a standard metrics endpoint,
- a ready-made Grafana dashboard,
- alert rules,
- a generic alert webhook.

Nodes report detected capacity, load, memory pressure, disk and heartbeat freshness; the coordinator reports queue health.

Core alerts decided so far:

- clock offset outside tolerance,
- disk space on log stores and partitions,
- lost node, outcome-unknown job, frequent retries in a class,
- a node reporting a result for an attempt it was never told to start,
- a new roster or engine default moving a scheduling setting in force, or a roster bounding one node liveness threshold so that the pair falls back to the engine defaults,
- secret age past the per-tier maximum,
- a roster older than a staleness bound: the coordinator has not heard from the vault within it,
- a published roster or checkpoint refused, and a fork (two rosters at one version),
- a coordinator refusing to start because its stored roster chain failed re-verification,
- a node that nothing can be sealed to, a job that no recipient can run, and a payload that fails to open ([Sealing](#sealing)),
- a frame refused in an open session, a run of refused handshakes, the session limit reached, and a hello below the suite floor ([Sessions](#sessions)).

### Coordinator metrics

The coordinator keeps its metrics in one registry, made at start and shared by the queue, the sessions and the alert sink ([metrics](spec/metrics.md)). A counter of a change in the database counts once the change is committed, so a change rolled back counts nothing. Gauges that need the database are set by each sweep, so reading the metrics runs no query and is as old as the last sweep. The coordinator's families:

| Family | Labels | Counts or reads |
|---|---|---|
| `queue_transitions_total` | `to`, `reason` | every job state change, and every attempt fenced as superseded, by the reasons of the decision log |
| `queue_rejections_total` | `operation`, `reason` | every request the queue refused, counted where the API answers it, once per request |
| `queue_roster_changed_total` | `object_type` | requests refused as `roster_changed` |
| `store_errors_total` | `kind` | every storage error answered as `store_unavailable`, by the SQLite kind (`busy`, `constraint`, `corrupt`, `full`, `read_only`, `not_a_database`, `cannot_open`, `type_mismatch`, `unsupported_version`, `rolled_back`, `misuse`) or `other`, whether or not it was logged |
| `queue_jobs` | `state` | jobs in each open state, at the last sweep |
| `queue_oldest_wait_seconds` | `band` | the oldest queued job's wait in each band, from the later of its submission and its not-before time |
| `queue_jobs_without_recipient` | none | queued jobs no recipient could be offered |
| `nodes` | `liveness` | nodes the roster lists as nodes and that have sent a heartbeat, by liveness |
| `node_heartbeat_age_seconds`, `node_capacity_memory_bytes`, `node_capacity_cpu_millis` | `node` | each node's last heartbeat, a heartbeat counted toward its liveness included, and reported capacity; a node the roster no longer lists leaves the metrics with its series |
| `node_offers_lapsed_total` | `node` | offers that ended as `offer_timed_out` or `node_suspect`; not those ended as `node_lost` or `spec_expired` |
| `node_over_capacity_total` | `node` | starts refused for the node's own capacity report |
| `node_clock_refusals_total` | `node` | offers the node refused with `clock_refused`, its clock refusing new work |
| `node_exclusions_total` | `node` | times the node became excluded from a job, by a refusal, too many abandoned offers or too many clock refusals |
| `node_protocol_violations_total` | `node`, `reason` | `started_without_acknowledgment`, `fenced_not_assigned_to_node` |
| `node_clock_offset_seconds`, `node_clock_offset_bound_seconds` | `node` | the node's clock less the coordinator's, as the coordinator estimates it from heartbeat exchanges, and how far the offset can be from the estimate, including the drift allowed since the estimate's exchange, both as of the node's latest heartbeat; absent until an exchange is taken and after a heartbeat that echoes nothing, a node's first after it starts, and lost at a restart ([time.md](spec/time.md#measurement)). Past the 64 nodes a family holds, the series under `node="other"` holds whichever such node's estimate was set last, and stays when that node's estimate is dropped ([metrics.md](spec/metrics.md#labels-and-cardinality)) |
| `node_clock_samples_total` | `node`, `result` | heartbeats taken, by what each did to the node's estimate: `taken`, `discarded` (no offset fits its exchange), `unmatched` (it echoes an answer the coordinator does not hold: lost on the way, or given before a restart), or `reset` (the estimate started again: its exchange is further from the estimate than the floor and the drift allow, or it echoes nothing, as a node's first heartbeat after it starts, while an estimate was held) |
| `node_clock_standings` | `standing` | Nodes heard since the coordinator started in each clock standing, `unmeasured` included; set as a standing moves, a node is first heard, or one leaves the roster. The share `clock_offset_refused_share` is raised for counts fewer: only alive nodes |
| `node_clock_refused_share_firing` | | 1 from a raise of `clock_offset_refused_share` until it clears, 0 otherwise; 0 from the start |
| `node_clock_unmeasured_nodes` | | alive nodes left `unmeasured` for longer than `clock_offset_unmeasured_after_seconds`; 0 from the start |
| `node_clock_unmeasured_firing` | | 1 from a raise of `clock_unmeasured_nodes` until it clears, 0 otherwise; 0 from the start |
| `node_clock_standing` | `node`, `standing` | 1 for the node's clock standing against the offset limits ([time.md](spec/time.md#limits)), 0 for every other: `unmeasured`, `ok`, `warning` or `refused`; set at each heartbeat, and lost at a restart |
| `node_clock_offset_withheld_total` | `node` | claims and starts refused `clock_offset_exceeded`, offers ended `clock_offset` and waiting claims ended with no work, each for the node's clock standing |
| `node_heartbeats_credited_total` | `node` | heartbeats refused `stale_heartbeat` whose signed `clock` showed the node set back, `holding` or `behind` a mark at or past its last heartbeat taken, each counted toward the node's liveness alone ([job-queue.md](spec/job-queue.md#node-liveness)) |
| `node_heartbeat_credit_failures_total` | `node` | such heartbeats whose credit could not be recorded, as when the store fails; each still refused `stale_heartbeat` |
| `authz_decisions_total` | `verifier`, `permission`, `result`, `reason` | every grant decision the coordinator made |
| `enrollment_attempts_total` | `result` | enrollment requests, by `received`, `repeated` or `refused` |
| `enrollment_pending` | none | requests held without a response whose slot has not expired |
| `alerts_total`, `alert_last_raised_timestamp_seconds` | `alert` | alerts raised, and when each was last |
| `clock_state` | `state` | 1 for the clock guard's state (`ok`, `holding`, `behind`, `unconfirmed`, `quarantined`), 0 for each other, at each sweep ([Time sync](#time-sync)) |
| `clock_high_water_timestamp_seconds`, `clock_behind_seconds` | none | the guard's mark, and how far the system clock is behind it, at each sweep |
| `clock_events_total` | `event` | events the guard wrote to its event log, by kind |
| `clock_work_refused_total` | `operation` | requests answered 503 while the guard refuses new work, by API operation id |
| `clock_reset_published_total` | none | resets the coordinator took that it did not hold already: held for their node, or applied to its own mark ([Time sync](#time-sync)) |
| `clock_reset_refused_total` | `reason` | resets refused, by reason, whether published or naming the coordinator |
| `clock_reset_applied_total` | none | resets of the coordinator's own mark it applied |
| `metrics_reads_total` | `operation`, `result` | reads of the metrics inside a session, `getMetrics`, `getMetricsText` or `getNodeMetricsReport`, by `accepted` or `refused`; a read refused because the clock refuses new work is counted in `clock_work_refused_total` only |
| `node_metrics_reports_total` | `result` | workers' metrics reports, by `accepted` or `refused` ([Worker metrics](#worker-metrics)) |
| `node_metrics_report_age_seconds` | `node` | the time since the coordinator took the node's newest report, at each sweep, on its monotonic clock, so it keeps growing while the clock is behind; only for the reports it holds, of active nodes |
| `node_metrics_samples_dropped_total` | `node` | samples of the node's reports not kept: unknown to the catalog, outside their label sets, negative, repeated, or past the caps |
| `node_metrics_run_changes_total` | `node` | reports that replaced the node's held report of another run: each restart of its worker, a run its worker began because its clock read before the run's start, as after a clock reset, or, rising every interval, two processes reporting under one identity |
| `metrics_scrapes_total` | `result` | every request to the scrape listener, by `served` or the reason it was refused ([Scraping the metrics](#scraping-the-metrics)) |
| `listener_connections` | `listener` | the connections the listener holds open, `api` or `scrape`, as they open and close ([Connection limits](#connection-limits)) |
| `listener_accept_paused_total` | `listener` | times the listener reached its connection limit and stopped accepting, once per pause however long it lasts |
| `listener_read_deadline_closed_total` | `listener` | connections the listener closed because a request had not arrived whole within `request_read_seconds` of its first byte ([Connection limits](#connection-limits)) |
| `listener_write_stall_closed_total` | `listener` | connections the listener closed because bytes of their answers had waited `write_stall_seconds`, or the scrape listener's `metrics_scrape_write_stall_seconds`, with none of them sent, `api` or `scrape` ([Connection limits](#connection-limits)) |
| `listener_connections_unserved_total` | `listener` | connections the listener accepted as it stopped and closed without serving them, `api` or `scrape` ([Connection limits](#connection-limits)) |
| `listener_idle_closed_total` | `listener` | connections the listener closed because they had been idle for `connection_idle_seconds`, `api` ([Connection limits](#connection-limits)) |
| `listener_peer_limit_refused_total` | `listener` | connections the listener closed unserved because their peer address already held `connections_per_peer_max`, `api` ([Connection limits](#connection-limits)) |
| `listener_accept_errors_total` | `listener`, `kind` | errors the listener met as it accepted a connection, `api` or `scrape`: `recoverable`, on which it stays open, or `closing`, which close it and stop the process ([Accept errors](#accept-errors)) |
| `rate_limit_refusals_total` | `scope` | requests and hellos refused over their identity's budget, `request` or `handshake` ([Rate limits](#rate-limits)) |
| `verification_busy_total` | `operation` | hellos, and outside a session directory reads and roster, roster checkpoint and clock reset publications, refused `verification_busy`, as more checks of unauthenticated signatures ran than `verifications_max` allows, by operation ([Rate limits](#rate-limits)) |
| `session_required_total` | `operation` | reads and signed requests refused `session_required` outside a session, by operation ([Sessions](#sessions)); a worker of an older release counts here ([Going back to an older engine](#going-back-to-an-older-engine)) |
| `coordinator_key_load_failures_total` | `reason` | loads of the coordinator's key for a session operation that failed: `transient`, after which the key is loaded again, or `definite`, which keeps it unusable until a restart ([The coordinator's identity](#the-coordinators-identity)) |

Per-node families keep at most 64 nodes ([metrics](spec/metrics.md)); the coordinator keeps the series of the nodes its roster lists, so the per-node counters of a node that leaves the roster are dropped, and start again from zero if it returns.

The sweep reads the database for the gauges after its own work and never fails for it: when the read fails, the gauges keep their last values and the coordinator logs `metrics_refresh_failed` (warning) with the `reason`. So does a node's clock standing move whose read of the nodes' liveness fails: `clock_offset_refused_share` and `node_clock_refused_share_firing` are left as they were, not checked against nodes that may not be alive, until the next sweep reads them. A grant decision made inside a transaction counts once the transaction commits, except a denial, which counts whether or not it does.

The coordinator's decision log is the history of each job: every state change, and every attempt the coordinator fenced, with its time, node, attempt and a stable reason ([job queue](spec/job-queue.md#transitions)). The reasons are the planned labels for queue metrics.

Until the alert webhook exists, every alert of the coordinator goes through one sink: it is logged as a warning whose message is the alert's stable token, with `alert` `true` among its metadata and its details beside it, and counted in `alerts_total{alert}`, with the time of the last in `alert_last_raised_timestamp_seconds{alert}`. The tokens are a fixed list, and every alert in this document is on it. The coordinator's scheduling alerts:

| Alert | Metadata | When |
|---|---|---|
| `started_without_acknowledgment` | `node_id`, `job_id`, `attempt` | a node reported a result for an attempt it was never told `started`; once per attempt |
| `scheduling_setting_changed` | `reason` (`bounds_clamped`, `bounds_widened`, `tuning_pinned_by_roster`, `engine_default_changed`), `setting`, `old_value`, `new_value`, `roster_version` | a new roster or a new engine default moved a setting in force; once per setting moved ([Tuning the queue](#tuning-the-queue)) |
| `liveness_thresholds_at_engine_defaults` | `roster_version` | the roster bounds one node liveness threshold so that no valid pair exists, and both fall back to the engine defaults |
| `clock_behind` | `behind_seconds`, `high_water` | the system clock went more than `clock_backwards_limit_seconds` behind the mark, at start or while running; once per episode, which ends once the clock is `ok` ([Time sync](#time-sync)) |
| `clock_stepped_forward` | `step_seconds`, `settle_seconds` | the system clock stepped forward by the backwards limit or more, or smaller steps added up to it; every time |
| `clock_reset_applied` | `replaced_high_water`, `high_water`, `reset_hash` | a signed clock reset naming the coordinator replaced its mark ([Time sync](#time-sync)); every time |
| `clock_refusals_repeated` | `node_id`, `job_id`, `refusals` | a node refused one job's offers with `clock_refused` `clock_refusals_exclusion_threshold` times, which an honest worker rarely does (only across that many separate times its clock refused work), and is excluded from the job; once per node and job |
| `clock_offset_warning` | `node_id`, `offset_milliseconds`, `bound_milliseconds`, `refuse_milliseconds` | a node's clock standing moved to `warning`: by the coordinator's reading, its clock is beyond the warn limit, or its bounds too wide to show it within ([time.md](spec/time.md#limits)); once per move |
| `clock_offset_refused` | `node_id`, `offset_milliseconds`, `bound_milliseconds`, `refuse_milliseconds` | as `clock_offset_warning`, against the refuse limit: the node gets no new work until it is back within it; once per move |
| `clock_offset_refused_share` | `refused`, `measured`, `median_offset_milliseconds` (`none` with no reading), `fix` | more than `clock_offset_refused_share_percent` of the alive nodes measured: `ok`, `warning` or `refused`, neither suspect nor lost, and at least `clock_offset_refused_share_min_nodes` of them, stand `refused` at once: the coordinator's own clock may be the one wrong ([Clock offset limits](#clock-offset-limits), step 3); once per crossing, raised again only after the share has fallen back to the threshold or below; checked at each move of a standing and at each sweep |
| `clock_unmeasured_nodes` | `nodes`, `fix` | an alive node has been left `unmeasured` for longer than `clock_offset_unmeasured_after_seconds`, so it is offered no work ([Clock offset limits](#clock-offset-limits)); raised once while any node is, and again only after none has been; checked at each move of a standing and at each sweep |

The roster, sealing, session and enrollment alerts are in their own sections below.

The three scheduling alerts were logged as prose messages (for example `a node reported a result for an attempt it was never told to start`, and one for each cause of a moved setting, now the `reason` metadata); they are now these tokens, so a log rule keyed on the old text must change to the token.

The coordinator also logs `coordinator_setting_changed` (warning) at start, with `setting`, `value` and `default`, for each `serve` setting not at its default ([Coordinator settings](#coordinator-settings)), `metrics_report_refused` (info), with `node_id` and `reason`, for each worker report refused once its signature verified ([Worker metrics](#worker-metrics)), `node_heartbeat_credited` (info), with `node_id`, `issued_at`, `last_heartbeat_issued_at` and `high_water`, for each heartbeat of a node set back counted toward its liveness, and `heartbeat_credit_failed` (warning), with `node_id` and `reason`, for each such heartbeat whose credit could not be recorded ([job-queue.md](spec/job-queue.md#node-liveness)). It logs `store_error` (warning) for a storage error it answers as `store_unavailable`, at most once per `kind` every 60 seconds, so a full disk does not flood the log; every one is counted in `store_errors_total{kind}`. The line carries `kind`, `code`, `message` and `suppressed`, the number of that kind not logged since the last line. `kind`, `code` and `message` are: the SQLite kind (such as `busy`, `full`, `cannot_open`, `corrupt`, `constraint`, or `rolled_back`, which is a defect to report, see [Refused transactions](#refused-transactions); `other` for an error that is not SQLite's), its extended result code (left out when there is none), and its message cut to 200 characters. SQLite's message may quote statement text but never a value of the request. The client's answer stays `store_unavailable`.

Roster log lines carry a stable token as their message:

| Token | Level | Metadata |
|---|---|---|
| `roster_loaded` | info | `version` (`none` before the first roster), `epoch`, `chain_length`, `checkpoint_age_seconds`, `development`, `load_ms` |
| `roster_load_failed` | error | `version`, `reason`; the coordinator does not start |
| `roster_apply_failed` | error | `version`, `reason`: the stored roster verified, but computing the policy under it or dropping the jobs of submitters it suspends failed; the coordinator does not start |
| `roster_adopted` | info | `version`, `epoch`, `content_hash`, `source` (`publish`), `development` |
| `roster_publication_refused` | info | `reason`; every refused `PUT /roster` |
| `roster_checkpoint_publication_refused` | info | `reason`; every refused `PUT /roster/checkpoint` |
| `roster_refused` | warning (alert) | `reason`, `source` (`publish`), `claimed_version`; only once the roster's signatures verified, and not for a copy of a stored roster |
| `roster_checkpoint_refused` | warning (alert) | `reason`, `source` (`load`: dropped at start; or `publish`, only once its signature verified, and not for a copy of a genuine checkpoint) |
| `roster_fork_detected` | warning (alert) | `version`, `held_hash`, `published_hash` |
| `roster_stale` | warning (alert) | `age_seconds` (`none` with no checkpoint), `bound_seconds`; once each time the age crosses 15 minutes or 24 hours, or with no checkpoint for the current roster |
| `request_refused_roster_changed` | info | `operation` (the API operation id), `object_type` (the signed object's type, such as `attempt-start`; `none` for the policy read), `checked_version`, `current_version`; every request refused as `roster_changed` because a roster was adopted between its check and its application ([job queue](spec/job-queue.md#what-the-coordinator-checks)). Its client sends it again, so this is not an alert |

A refused publication raises an alert only when it is refused after its signatures verified, so a key the roster names made it: out of order, from the wrong signers, misaddressed, or a fork. Anyone who can reach the API can send objects refused before that (malformed, unknown or invalid signatures, the development key under production trust); those are only logged at info and counted, so they cannot flood the alerts. A copy of a genuine object is also only logged and counted, whatever it is refused for (`replayed`, `stale_epoch`, `roster_not_current` and so on): anyone holding a genuine roster or checkpoint can send one, and a mirrored ECDSA signature makes new bytes that still verify. A roster is a copy when a roster with its content hash is stored. A checkpoint is a copy only when it could be an old genuine one: it is refused as `replayed`, `expired`, `stale_epoch` or `roster_not_current`; a vault node of the roster it names signed it (the development key under development trust); it names a stored roster at the version and epoch its header claims; and, refused as `stale_epoch` or `roster_not_current`, it was issued no later than 120 s after the next roster, since a vault node signs a checkpoint with every roster. Any other refused checkpoint is a key holder's doing and raises an alert. Each refused object raises its alert once, by content hash, however often it is sent (a mirrored copy has the same content hash): while the coordinator is behind, anyone holding a genuine later roster or checkpoint could otherwise repeat it. The coordinator remembers the last 4096 objects it raised, in memory, so after a restart, or 4096 other refused objects, the same one raises again. Every refusal is still counted and logged, and `roster_fork_detected` is raised every time. A replay that is not a copy reuses a genuine object's unique id, so a key holder made it: it raises an alert and is checked for a fork. The queue counts every refusal in `roster_rejections_total{source,reason}` and `roster_checkpoint_rejections_total{source,reason}`, and requests refused as `roster_changed` in `queue_roster_changed_total{object_type}`, policy reads under `none`. It sets `authz_roster_version{verifier}` and `authz_roster_age_seconds{verifier}` (the time since the newest checkpoint naming the held roster was issued; absent when none names it) at each sweep. Reserved metric names, not yet counted (workers export the roster ones too, with `verifier` `worker` and `source` `heartbeat`, or `directory` for what a worker catches up through the directory before its session opens): `roster_epoch`, `roster_chain_length`, `roster_load_seconds`, `roster_adoptions_total{source}`, `roster_delivered_total` and `roster_delivery_bytes`. Retention defaults are in [data-lifecycle.md](data-lifecycle.md). Metric names and alert thresholds: to be written.

### Scraping the metrics

The coordinator's metrics are read three ways ([metrics](spec/metrics.md#export)): from an operator device with `cerebryte metrics`, inside an encrypted session, under `metrics.read` ([cli.md](cli.md#fleet)); by a file-based collector fed from that command on a schedule; or by a scraper on the coordinator's own Mac, from the scrape listener.

The scrape listener is off unless `serve` is given `--metrics-listen` ([Coordinator settings](#coordinator-settings)). It is a second listener, on a literal loopback address only, by a check of its own, and it serves one operation, described by the node-local API document (`Sources/CerebryteLocalAPI/openapi.yaml`, [permissions.md](permissions.md#node-local-operations)): `GET /metrics`, the metrics in the Prometheus text format, version 0.0.4. It is never relayed, its requests never travel in a session, and nothing of the control API is served on it; nor is the scrape served on the API's listener, whose `GET /metrics` is the session read.

Every request presents the scrape token as a bearer credential: `Authorization: Bearer <token>`. The token is the 64 lowercase hex characters, 32 random bytes, of `metrics-scrape-token` in the state directory. The coordinator makes the file on the first start with `--metrics-listen`, mode 0600, and keeps it after; it refuses to start when the file is not a regular file owned by its user with no group or other permissions, is reached through a symbolic link, or holds anything but a token. A scraper that runs as another user needs a copy of the token in a file of its own, owner-only. To change the token, stop the coordinator, remove the file, start the coordinator again and give every scraper the new one. Whoever holds the token can read the metrics: counts, node ids and the engine's version, never a job id, key or secret.

The token is checked first, compared in constant time, so a request without it learns only that it is required, whatever its method or path. Then:

| Answer | `metrics_scrapes_total{result}` | When |
|---|---|---|
| 200, the text | `served` | `GET /metrics` with the token, no query and no body |
| 401 `scrape_token_required`, `WWW-Authenticate: Bearer` | `token_required`, `token_mismatch` | no bearer credential, or another one; any method or path |
| 404 `not_found` | `not_found` | any other path |
| 405 `method_not_allowed`, `Allow: GET` | `method_not_allowed` | any other method |
| 400 `query_not_allowed` | `query_not_allowed` | a query |
| 400 `body_not_allowed` | `body_not_allowed` | a body |
| 406 `not_acceptable` | `not_acceptable` | an `Accept` header that excludes `text/plain` |
| 500 `internal_error` | `failed` | the text could not be served |

A refusal's body is `{"reason": "<reason>"}` and nothing else. Every request is counted. Each refusal is also logged, at most once per reason per `metrics_scrape_refusal_log_window_seconds`:

| Token | Level | Metadata |
|---|---|---|
| `metrics_scrape_refused` | info | `reason` (the `result` above), `suppressed`: the refusals for that reason not logged since the last line |

The answer is cached for `metrics_scrape_cache_seconds`, so a scrape sees series up to that much older than the registry.

The port is the listener's only while the coordinator runs. While it is stopped or restarting, any user on the Mac can bind the same address and port, and a scraper that keeps scraping sends that process the token with its next request. The token never rotates on its own. What it reaches is limited: it reads the metrics and nothing else, it signs nothing and it opens no session, so a stolen token tells its holder the fleet's counts, node ids and engine version, and grants no other access. After any suspected exposure (the port taken while the coordinator was down, a copy of the token left readable, a scraper's configuration leaked), rotate it: stop the coordinator, remove `metrics-scrape-token`, start the coordinator again and give every scraper the new token. On a Mac shared with users you do not trust, prefer `cerebryte metrics` on a schedule, which needs a roster grant rather than a file, over a scraper.

A Prometheus on the coordinator's Mac, with the token copied to a file only its user can read:

```yaml
scrape_configs:
  - job_name: cerebryte-coordinator
    static_configs:
      - targets: ["127.0.0.1:9464"]
    authorization:
      type: Bearer
      credentials_file: /path/to/its/copy-of-metrics-scrape-token
```

A file-based collector, such as a text-file collector, from an operator device holding `metrics.read`, run on a schedule; the file is written whole, then moved into place:

```sh
cerebryte metrics --format text > "$DIR/cerebryte.prom.tmp" && mv "$DIR/cerebryte.prom.tmp" "$DIR/cerebryte.prom"
```

Each run opens a session, so it counts a handshake and logs `session_opened` and `session_closed`; once a minute or less often is enough.

### Worker metrics

The worker keeps a registry of its own, made at start, of the catalog's worker families: `worker_offers_total{result,reason}`, `worker_verification_failures_total{object_type,reason}`, `worker_outbox_results`, `worker_outbox_retries_total{reason}`, `worker_restart_recoveries_total{kind}`, `worker_attempts_running`, `worker_capacity_memory_bytes`, `worker_capacity_cpu_millis`, `worker_system_reserve_bytes`, `worker_coordinator_unanswered_seconds`, `worker_memory_pressure_events_total{level}`, `worker_swap_used_bytes`, `worker_requests_resent_total{object_type,reason}`, `worker_sessions_opened_total{session,result}` and `worker_session_reopens_total{session,reason}`, each by `session`, `control` or `claim`. When each is counted is in [worker.md](spec/worker.md#metrics-reports). It also keeps the clock guard's families, as the coordinator does: `clock_state{state}`, `clock_high_water_timestamp_seconds` and `clock_behind_seconds`, set at each check, `clock_events_total{event}`, `clock_reset_refused_total{reason}`, counted once per reset relayed and every time for one handed over, and `clock_reset_applied_total`; and its measure of its clock against the coordinator's ([time.md](spec/time.md#measurement)): `clock_offset_seconds`, the coordinator's clock less its own, `clock_offset_bound_seconds`, including the drift allowed since the estimate's exchange, and `clock_round_trip_seconds`, set at each answer with the coordinator's times, and `clock_samples_total{result}`, by `taken`, `discarded` (an answer no offset fits), `stale` (an answer to a heartbeat signed before a step its guard saw) or `reset` (the estimate started again, after a step its guard saw or an exchange further from it than the floor and the drift allow). The three gauges are absent until an exchange is taken and after a step its guard saw, and lost at a restart. `clock_offset_measured` is 0 after a start until its estimate has been within its refuse limit, and the worker claims nothing meanwhile; `clock_standing{standing}` is 1 for the standing the coordinator last reported, absent before its first ([time.md](spec/time.md#the-worker)). Those are on its scrape listener only, not in its reports, so a worker whose clock refuses work is read where it runs. Its counters start from zero with each start, and its series carry its node id as the `node` label. They leave the worker two ways:

- **Its own scrape listener**, off unless `cerebryte-worker` is given `--metrics-listen` ([Worker settings](#worker-settings)). It is the coordinator's listener in every respect ([Scraping the metrics](#scraping-the-metrics)): one operation, `GET /metrics`, behind the token in `metrics-scrape-token` in the worker's state directory, made on the first start with the option, counted in `metrics_scrapes_total`, its connections in `listener_connections{listener="scrape"}`, `listener_accept_paused_total{listener="scrape"}`, `listener_connections_unserved_total{listener="scrape"}`, `listener_write_stall_closed_total{listener="scrape"}` ([Connection limits](#connection-limits)) and `listener_accept_errors_total{listener="scrape"}` ([Accept errors](#accept-errors)). It answers whether or not the coordinator does. It binds first, before the worker settles what its last process left or sends the coordinator anything, so a listener that cannot bind stops the worker, logged as `metrics_listener_failed`, before it has done anything else.
- **Signed reports to the coordinator**, every `metrics_report_interval_seconds` ([metrics](spec/metrics.md#worker-reports)). The coordinator holds each node's newest report in memory; its JSON lists them under `nodes`, and its text output, read in a session or scraped, carries the series of each report not older than `node_metrics_stale_after_seconds`, labeled with the node, unless `metrics_export_node_reports` is off. A stale report's series leave the text, so its scraper sees them end; `node_metrics_report_age_seconds{node}` keeps the age. A refusal is logged by the coordinator as `metrics_report_refused` once the report's signature verified; one before that is only counted in `node_metrics_reports_total{result}`.

Scrape the workers, or the coordinator's aggregate, not both, or every worker count is summed twice. Either a Prometheus on each Mac scrapes its own worker, with the coordinator started with `--metrics-export-node-reports off`:

```yaml
scrape_configs:
  - job_name: cerebryte-worker
    static_configs:
      - targets: ["127.0.0.1:9465"]
    authorization:
      type: Bearer
      credentials_file: /path/to/its/copy-of-the-workers-metrics-scrape-token
```

Or one Prometheus scrapes the coordinator alone, as in [Scraping the metrics](#scraping-the-metrics), and the workers' series come with its own, each labeled with its `node`, up to an interval old, and absent while a worker's report is stale. Its text is the coordinator's word: to check a worker's report against the worker's own signature, read it with `cerebryte metrics --node <id> --verify` ([cli.md](cli.md#fleet)), which refuses one the worker did not sign.

### The conversational client

The library behind the conversational client (`CerebryteAgent`) counts what it does in a registry of its own process. The registry is not exported: there is no scrape listener and no report to the coordinator, and the counts end with the process. The `/stats` command of [`cerebryte tui`](tui.md) shows them ([metrics](spec/metrics.md#client)).

| Family | Labels | Counts or reads |
|---|---|---|
| `tui_model_requests_total` | `route`, `provider`, `outcome` | requests to a model; `fallback` is one given up for the next route; an interrupted one is not counted |
| `tui_model_request_seconds` | `route` | how long those requests took, as a count and a sum |
| `tui_tokens_total` | `route`, `kind` | tokens the provider reported |
| `tui_tool_calls_total` | `tool`, `outcome` | the model's tool calls, whether or not they ran |
| `tui_tool_call_seconds` | `tool` | how long the tools that ran took, as a count and a sum |
| `tui_approvals_total` | `tool`, `decision` | permission decisions, by the operator or a rule |
| `tui_turns_total` | `outcome` | turns of a conversation, by how each ended |
| `tui_provider_errors_total` | `provider`, `reason` | model requests that failed; a failure another route took over counts only as a `fallback` request |
| `tui_audit_write_failures_total` | `line` | lines the audit journal could not be written: `started`, the line before a change runs, or `outcome` |

A route, provider or tool the catalog does not name counts as `other`. Apart from the counts, the library keeps an audit journal, which a conversation with any tool that changes state cannot be made without: a file only its owner can read or write (mode 0600) and with no other name (no hard link), refused otherwise, of JSON lines that never holds what the model said. It covers the tool calls the permission rules judged. Among those, a change of state that runs gets a `started` line before it and a line with its outcome after; a call that a rule denies, that the operator declines or that the tool refuses gets one line with that outcome. These are only counted, never journaled:

- a call that is not run because the turn reached its limit of tool calls, or because the response ended without asking for it;
- a call with invalid input, and one naming an unknown tool;
- a call interrupted before it ran, including while the operator was being asked about it;
- a read that the tool did not refuse, whether it returned a result or its outcome is unknown;
- a change held back because its `started` line could not be written.

Each line is flushed to disk as it is written (on macOS through the drive's cache too, where the filesystem can), and a line that cannot be written or flushed leaves no part of itself. A write waits at most two seconds for another writer's lock, then fails. Once a line is flushed it counts as written, so a failure to close the file afterwards is only logged, as a warning `tui_audit_close_failed`. A change does not run if its `started` line cannot be written, and the operator is told when that happens or when an outcome line cannot be written.

The client raises its alerts as the rest of the engine does: a warning under the token, with `alert` `true` among its metadata, counted in its own registry in `alerts_total{alert}` and `alert_last_raised_timestamp_seconds{alert}`.

| Alert | Metadata | When |
|---|---|---|
| `tui_audit_write_failed` | `line`, `reason` | a line of the audit journal could not be written; every time |

The client's Anthropic provider takes its credential from the first of these that has one: the keychain item `cerebryte.provider.anthropic`, `ant auth print-credentials --access-token`, then `ANTHROPIC_API_KEY` in its environment ([tui.md](tui.md#credentials)). A refused keychain prompt, and an `ant` that is signed out or takes more than 10 s, move on to the next. An empty value of the variable counts as none; a value that is not 1 to 4096 visible ASCII characters is refused. A source that holds a credential but cannot give it ends the search, so a less preferred credential is never used in its place. It is logged as a warning `tui_credential_source_failed` with its `provider` and `source`, never the value or the error. When the API answers 401, the client asks its sources once for another credential and sends the request once more, never with the refused value. Until that reply begins, any failure fails the turn as a refused credential would, and no other route is tried. A value the API answers 401 to, the replacement included, is never sent again while the client runs, whichever source gives it. The client's record of refusals keeps only a SHA-256 of each value, in memory, and never logs it. A 403 fails the turn at once and asks no source for another.

The provider contacts only `https://api.anthropic.com`, with the credential in the `authorization` header and nowhere else. It follows no redirect, answers no authentication challenge (it only checks the server's certificate), and offers no stored credential, cookie or cache. A response's lines are at most 1 MiB each and its error body at most 64 KiB. Its blocks are at most 256: the deltas of one block add at most 4 MiB of content, and the blocks' starts and deltas together at most 16 MiB. A reply that goes past a limit, that has a kind of delta the client does not recognize, or that has content out of place ends the turn, and nothing in it is run. Kinds of event the client does not know are passed over, as the API asks. A kind of block it does not know, which no delta adds to, is kept and sent back as it came, and `stop_sequence`, or a stop reason it does not know, ends the reply as a normal end would, except that a block left unfinished is dropped, apart from text, which is kept as far as it came unless it is only whitespace. A reply the model pauses also ends the turn, with a notice; the operator can ask it to continue.

`cerebryte tui` shows its log lines in the conversation. Beside `tui_audit_write_failed` and the [client log](#client-log)'s tokens, it writes:

| Token | Level | Metadata | When |
|---|---|---|---|
| `tui_credential_source_failed` | warning | `provider`, `source` | a credential source could not give what it holds |
| `tui_keychain_access_refused` | warning | `status` | access to the keychain item was refused at macOS's prompt; once per run |
| `tui_ant_timed_out` | warning | `timeout_milliseconds` | `ant` did not answer in time; once per run |
| `tui_ant_output_held` | warning | none | `ant` exited, but a process it left still held its output open 250 ms later, so the client stopped reading and took what `ant` had printed; once per run |
| `tui_ant_not_started` | warning | none | `ant` was not started: the client holds 64 of its process groups, still running what earlier runs left, or the system had no process to give; once per run |
| `tui_transcript_write_failed` | warning | `conversation`, `reason` | a transcript line could not be written; the conversation goes on unkept |
| `tui_transcript_cut` | notice | `messages`, `changes_state` | a resumed transcript ended in calls with no results, and was cut back to before them |
| `tui_transcripts_not_pruned` | warning | `reason` | old transcripts could not be deleted |
| `tui_transcripts_pruned` | info | `count` | old transcripts were deleted at start |

`tui_audit_close_failed`, a warning that the journal file could not be closed after its line was written, is shown as a notice like the others.

The `tui_..._unusable` reasons it stops with are listed in [tui.md](tui.md#files-in-the-state-directory).

### Refused transactions

An `error` of `SQLite rolled_back (…)` is a transaction the engine refused because code went on running past the transaction's end. After some errors, such as an interrupted write or a full database, SQLite rolls the whole transaction back by itself. Code that swallowed such an error and carried on would otherwise store its later writes one at a time, so while a transaction's code runs, the engine refuses every commit but the one that ends it:

- `531` is a refused commit while the code still ran: a write after SQLite's rollback, which SQLite then undoes, or the code trying to commit the transaction itself.
- `516` is the transaction refused when its code returned, because it had been rolled back meanwhile, even if the code had begun another since.

Either way nothing the transaction wrote is stored: not what came before the rollback, and not what came after. The error is not retried, and it is a defect, so report it.

### Worker log

The worker logs with a stable token as each line's message:

| Token | Level | Metadata |
|---|---|---|
| `worker_started` | info | `node_id`, `coordinator`, `roster_version` (`none` before the first roster), `physical_memory_bytes`, `system_reserve_bytes`, `memory_bytes`, `cpu_millis`, `gpus` |
| `worker_setting_changed` | warning | `setting`, `value`, `default`; at start, for each setting not at its default |
| `worker_stopping` | info | `signal` |
| `worker_recovery_failed` | error | `error`; the worker does not start. An `error` of `SQLite rolled_back` is a [refused transaction](#refused-transactions) |
| `roster_load_failed` | error | `version`, `reason`; the worker does not start |
| `roster_adopted` | info | `version`, `epoch`, `content_hash`, `source` (`heartbeat`, or `directory` before a session opens), `development` |
| `roster_delivery_refused`, `roster_checkpoint_delivery_refused` | info | `reason`, `source`; a roster or checkpoint from a reply that is refused before its signatures verified, or is a copy, so it is no alert |
| `roster_store_unavailable` | warning | `source`; the worker tries again with the next reply |
| `heartbeat_refused`, `claim_refused` | warning | `reason`. A heartbeat refused as `stale_epoch` while the worker holds no roster yet is logged at info: a new worker's first heartbeat always is, and it catches up from the rosters the refusal carries. A claim refused as `signed_before_reset` is logged once until a claim is answered otherwise, since every claim is refused so until the worker's clock passes its floor ([time.md](spec/time.md#claims-and-heartbeats-signed-before-a-reset)); the coordinator counts each in `queue_rejections_total` |
| `request_resent_roster_changed` | info | `object_type`; a request sent again as the same bytes after a `roster_changed` refusal, counted, no alert |
| `coordinator_reachable` | info | `unanswered_seconds`; the first heartbeat accepted, refused for the node's standing, or refused `stale_heartbeat` when signed while the worker was `holding` or `behind`, after `coordinator_unreachable` |
| `standing_refused` | warning | `reason` (`signer_not_active`, `signer_expired`, or `stale_epoch` with no rosters while the worker holds one); the coordinator refused a heartbeat for the node's standing. Once until a heartbeat is accepted; meanwhile the worker claims nothing, and logs no `heartbeat_refused` for these ([worker.md](spec/worker.md#claiming)) |
| `standing_restored` | info | `reason` (the last standing refusal); a heartbeat accepted after `standing_refused`. The worker claims again |
| `coordinator_request_failed` | warning, then debug | `error`; a request that got no answer, or that no session could be opened for, sent again after a back-off. For a request in a session the `error` is the session's stable reason, such as `outcome_unknown` or `client_roster_stale`, otherwise the error's type. The first since the coordinator last answered is a warning; the rest are debug until it answers again. Outside a session the claims count apart from the rest |
| `session_opened`, `session_closed`, `session_refused` | info | as the client logs them ([Client log](#client-log)), with `session`, `control` or `claim`: the worker's sessions with the coordinator ([worker.md](spec/worker.md#sessions)) |
| `offer_admitted` | info | `job_id`, `attempt` |
| `offer_refused` | info | `job_id`, `attempt`, `reason`, `detail`. While the clock refuses new work ([Time sync](#time-sync)), the reason is `clock_refused` and the detail the clock's state (`clock_behind`, `clock_unconfirmed` or `clock_quarantined`), for an offer, and for an admitted attempt not yet asked to start; the coordinator offers the job again, and excludes the node from it only at `clock_refusals_exclusion_threshold` such refusals |
| `duplicate_offer` | info | `job_id`, `attempt` |
| `development_key_accepted` | warning | `object_type`, `job_id`; every job spec or cancel acted on under a development roster |
| `attempt_dropped` | info | `job_id`, `attempt`, `reason`; a start the coordinator refused, so it never ran |
| `attempt_refused` | info | `job_id`, `attempt`, `reason` (`job_expired`); an attempt told `started` that the worker never began, its spec having expired beyond the 120 s tolerance on the worker's clock. Its `refused` result is queued ([worker.md](spec/worker.md#running-an-attempt)) |
| `attempt_finished` | info | `job_id`, `attempt`, `outcome`, `reason` |
| `attempt_fenced` | warning | `job_id`, `attempt`, `reason` |
| `attempt_execution_failed` | error | `job_id`, `attempt`, `error` |
| `stop_not_obeyed` | info | `job_id`, `attempt`, `reason`; for example a `job_expired` stop before the spec's expiry plus 120 s on the worker's clock, or, with `clock_unconfirmed` as the reason, a cancel not yet valid while a forward step settles, held and checked again when it comes once the step settles |
| `unexpected_attempt_reply` | info | `job_id`, `attempt`; a reply for an attempt the heartbeat did not list |
| `cancel_refused` | warning | `job_id`, `attempt`, `reason`, `refusals`; every cancel not obeyed |
| `result_kept` | info or warning | `job_id`, `attempt`, `reason`; a result refused for the node's standing (info) or its time window (warning), kept to send again |
| `result_refused` | warning | `job_id`, `attempt`, `reason`; a result refused for good |
| `result_after_fencing` | info | `job_id`, `attempt`, `reason`; the refusal of an attempt fenced before it started, which the coordinator had moved on from |
| `result_delivery_failed`, `outbox_prune_failed`, `standing_not_applied`, `worker_event_not_recorded`, `worker_loop_failed` | error | `error`; the worker carries on and tries again. An `error` of `SQLite rolled_back` is a [refused transaction](#refused-transactions) |
| `memory_pressure` | warning | `level` (`warning` or `critical`); each memory-pressure event the system signals while an attempt runs |
| `metrics_listener_failed` | error | `error`; the scrape listener could not start or stopped, and the worker stops with it. One closed by an accept error logs `listener_closed` first, with the cause ([Accept errors](#accept-errors)) |
| `metrics_scrape_refused` | info | `reason`, `suppressed`; as the coordinator's ([Scraping the metrics](#scraping-the-metrics)) |
| `metrics_report_refused` | warning | `reason`; a metrics report refused for good, once for each reason until a report is taken; past 32 reasons, the rest once as `other` |
| `metrics_report_trimmed` | warning | `samples`, `sent`; the worker has more series than a report holds, so it sends the first that fit. Once per start |
| `outbox_not_gauged` | error | `error`; the outbox could not be read for `worker_outbox_results`, which keeps its last value |
| `swap_in_use` | info | `bytes`; with each heartbeat while an attempt runs and swap is in use |

Until the alert webhook exists, the worker logs each alert as a warning under its token, with `alert` `true` among its metadata:

| Alert | Metadata | When |
|---|---|---|
| `coordinator_unreachable` | `unanswered_seconds` | no heartbeat accepted, refused for the node's standing, or refused `stale_heartbeat` when signed while the worker was `holding` or `behind` its mark, for `coordinator_unreachable_after_seconds`; once per outage, and not while the last heartbeat was held back for a roster past its bound (below). A heartbeat is held back only when the worker holds a roster and no session opened for it being past the bound: the directory answered with no fresher one, at the read or at one within the 15 s its answer is reused for, or the roster crossed the bound while the responder hint came back. A heartbeat that goes unanswered with the roster stale still raises it, and so does one not sent because the directory read or the handshake got no answer, or sent by a worker that holds no roster. Every such stale refusal counts as an answer here, including those the coordinator gives no credit for: a node already lost, a heartbeat below its node's floor, a mark below the last heartbeat taken for any reason, and a credit not recorded ([worker.md](spec/worker.md#outages)). A worker `behind` raises `clock_behind` all the same, and one `holding` is set back by no more than its backwards limit |
| `attempts_fenced_repeatedly` | `count`, `window_seconds` | `fenced_attempts_count` attempts fenced within the window; once per window |
| `clock_skew_suspected` | `reason` | a heartbeat, result or prekey publication refused as `expired` or `not_yet_valid`; once until a heartbeat is answered or a result accepted, or, for a publication, until a publication is accepted. Raised once while both episodes last |
| `roster_stale` | `age_seconds` (`none` with no checkpoint), `bound_seconds` | the worker's checkpoint crosses 15 minutes or 24 hours; once per crossing |
| `cancel_refused` | `job_id`, `attempt`, `reason` | a cancel relayed for a running attempt failed its checks; at most once per attempt within `cancel_refused_alert_interval_seconds` |
| `result_delivery_unconfirmed` | `job_id`, `attempt`, `reason` | the coordinator answered a result `stale_attempt` or `outcome_not_allowed`, so the worker cannot tell whether it landed |
| `identity_key_mismatch` | `roster_version` | the roster lists this node under another key than its node key |
| `roster_refused` | `reason`, `source`, `claimed_version` | a roster from a reply refused once its signatures verified, and not a copy |
| `roster_checkpoint_refused` | `reason`, `source` | likewise for a checkpoint, or the stored one dropped at start (`source` `load`) |

A worker whose newest checkpoint for its roster is more than 24 hours old, or that holds a roster no checkpoint names, raises `roster_stale` with `bound_seconds` 86 400 and claims nothing ([worker.md](spec/worker.md#sessions)). Its open session carries on, so what it runs still reports its results and its heartbeats are still taken, until it is older than `stale_roster_session_maximum_age_seconds` (12 hours by default): then the worker ends it itself, logging `session_closed` with `client_session_aged`. Once that session ends, for that, a coordinator restart or the coordinator's maximum age among others, it opens no other: each try counts under `worker_sessions_opened_total{result="roster_stale"}` and logs `session_refused` with `client_roster_stale`, its heartbeats stop, and the coordinator stands it suspect, then lost. While the directory answers, those heartbeats are held back and raise no `coordinator_unreachable`; once it gets no answer either, the outage is raised as any other. Restore the checkpoints: have the vault sign a checkpoint of the current roster and publish it to the coordinator. At its next try, with its heartbeats held back tried again at most 30 s apart and the directory read at most once every 15 s, the worker reads it from the directory, opens a session and claims again.
| `roster_fork_detected` | `version`, `held_hash`, `published_hash` | two rosters with valid signatures at one version; every time |
| `clock_behind` | `behind_seconds`, `high_water` | as the coordinator's ([Time sync](#time-sync)); once per episode |
| `clock_stepped_forward` | `step_seconds`, `settle_seconds` | as the coordinator's; every time |
| `clock_offset_warning` | `offset_milliseconds`, `bound_milliseconds` (`none` when not reported), `refuse_milliseconds` | the coordinator reported this node's clock standing moved to `warning` ([Clock offset limits](#clock-offset-limits)); its word only, on which the worker refuses nothing; once per move |
| `clock_offset_refused` | as `clock_offset_warning` | likewise, to `refused`: the coordinator gives the node no new work until it is back within its limit; once per move |
| `clock_reset_applied` | `replaced_high_water`, `high_water`, `reset_hash` | a signed clock reset naming the worker, relayed by the coordinator or handed over, replaced its mark ([Time sync](#time-sync)); every time |

The worker's metrics, its scrape listener and its reports to the coordinator are in [Worker metrics](#worker-metrics). The roster metric names above are reserved for the worker too.

### Sealing

The coordinator logs:

| Token | Level | Metadata |
|---|---|---|
| `prekey_published` | info | `node_id`, `prekey_id` (the one sent), `held_prekey_id` (the one now held, newer if the coordinator already held a newer one), `expires_at`; every accepted `PUT /prekeys` |
| `prekey_publication_refused` | info | `reason`; every refused `PUT /prekeys` |
| `prekey_dropped` | info | `node_id`, `prekey_id`, `reason`: `expired`, `epoch_raised` or `node_not_active` ([job queue](spec/job-queue.md#prekeys)) |
| `directory_request_refused` | info | `reason`; every refused `POST /directory` but one refused `rate_limited` or `verification_busy`, which are logged at most once a minute as `rate_limited` and `verification_busy` ([Rate limits](#rate-limits)) |
| `sealing_check_failed` | warning (alert) | `check` (`drop_prekeys`, `nodes_without_prekey`, `jobs_without_recipient`), `reason`; a sealing check that failed, after the sweep's own work, a roster's adoption or a submit, none of which it holds up. Served prekeys never depend on it, and the next sweep runs it again. Once per check until that check next succeeds; every failure is counted |
| `submission_refused` | info | `reason`: `payload_not_sealed`, `invalid_sealed_payload` or `unknown_suite`; a job whose payload is not a sealed box with a header that parses |
| `node_without_prekey` | warning (alert) | `node_id`, `missing_seconds`; an alive node holding `node.jobs.run` has had no valid prekey for `node_without_prekey_after_seconds` (two heartbeat intervals by default), so nothing can be sealed to it. Once until it holds one again |
| `job_without_recipient` | warning (alert) | `job_id`; a queued job none of whose recipients could be offered it ([job queue](spec/job-queue.md#recipients)). Once per job, checked at submit and every sweep |

The worker logs:

| Token | Level | Metadata |
|---|---|---|
| `prekey_created` | info | `prekey_id`, `expires_at` |
| `prekey_published` | info | `prekey_id`, `expires_at`; once the coordinator names it as held. Also recorded as an event in `worker.sqlite` |
| `prekey_publish_refused` | warning | `prekey_id`, `reason`; a definitive refusal, not sent again under the same roster, or one for its time window (`not_yet_valid`, `expired`), sent again once the coordinator takes a request's time. `newer_prekey_held`, with `held_prekey_id`, when the coordinator kept a different prekey of this node, one it takes as newer than the one sent. From the next heartbeat the worker treats that one as the coordinator's: if it does not hold it, it makes a new prekey under the unknown-id rule ([worker.md](spec/worker.md#prekeys)); if it holds it, issued beyond the clock tolerance ahead of its clock, it sends its current prekey again with each heartbeat until that one is current |
| `unknown_prekey_named` | warning | `coordinator_prekey_id`; a heartbeat reply named a prekey of this node the worker does not hold, and the worker made a new one for it ([worker.md](spec/worker.md#prekeys)) |
| `prekey_publication_failed` | error | `error`; publishing stopped on a local error, and resumes with the next heartbeat |
| `prekey_deleted` | info | `prekey_id`, `expired_at`, and `cause` `clock_reset` when the quarantine after a reset deleted it before it expired ([Time sync](#time-sync)). Also recorded as an event |
| `prekey_deletion_failed` | error | `error`; the worker tries again in its next pass |

`offer_refused` carries the sealing reasons of [worker.md](spec/worker.md#opening-the-payload): `payload_not_sealed`, `invalid_sealed_payload`, `unknown_suite`, `suite_below_floor`, `payload_not_for_this_node`, `prekey_not_held` and `payload_unseal_failed`. The worker's sealing alerts, logged as above with `alert` `true`:

| Alert | Metadata | When |
|---|---|---|
| `prekey_unpublished` | `unpublished_seconds` | the coordinator has held no valid prekey of this node, one the worker holds, for `prekey_unpublished_after_seconds` (15 minutes by default) of the worker's uptime, while the roster keeps the node in service and the coordinator does not refuse its heartbeats for its standing; once until it is published again |
| `prekey_churn` | `coordinator_prekey_id`, `reason` (`rate_limited`, `too_many_prekeys`) | the coordinator names prekeys of this node the worker does not hold faster than one per `unknown_prekey_replacement_interval_seconds` (15 minutes by default), or while the worker holds eight; at most once per `prekey_churn_alert_interval_seconds` (15 minutes by default). Suspect the coordinator |
| `payload_unseal_failed` | `job_id`, `attempt` | a payload sealed to this node's prekey that did not open under its job spec's binding; every time. An honest submitter never causes it: suspect a lifted or altered box |

The coordinator logs its sealing alerts through the alert sink, with `alert` `true`. It counts prekey publications under `prekey_publications_total{result,reason}` (`result` `accepted` or `refused`, `reason` the refusal's or `none`), directory requests under `directory_requests_total{result}` (`accepted` or `refused`; the refusal's reason is in `directory_request_refused`), failed sealing checks under `sealing_checks_failed_total{check}`, and the queued jobs without a recipient under `queue_jobs_without_recipient`, refreshed by the sweep. Reserved metric names, not yet counted: `prekey_age_seconds{node}`, `prekeys_held`, `sealed_payload_rejects_total{verifier,reason}` and `seal_recipients`.

### Sessions

The coordinator holds its sessions in memory only, so a restart ends them all; the hellos it took stay recorded against replay in `coordinator.sqlite`, so none opens a second session ([session.md](spec/session.md#over-the-api)). A worker holds two sessions, its control session and its claim session, and counts the session it opens next under `worker_session_reopens_total`, by `session` and by why the last one of it ended. After most coordinator restarts that is `reason="unreachable"` for the control session, not `session_unknown`: the worker's next frame goes out on a connection it kept open to the stopped coordinator and fails before the restarted one reads it. Each answer to a claim closes its connection, so the claim session's next frame goes on a new one, and is answered `session_unknown`. Both are expected after a restart; the worker opens a new session and sends what it must again ([worker.md](spec/worker.md#sessions)). A claim session also ends, `exchange_abandoned` here and `unreachable` at the worker, when the connection of a claim waiting for work closes: the claim is withdrawn, and the worker claims again in a new session. A session ends when it is idle or old past its limit, when a pending one waits past its own ([Coordinator settings](#coordinator-settings)), and when its peer's roster entry or the roster's epoch changes: checked on each of its frames, after each roster adopted, and with each sweep of the queue. It logs, never a key, a frame's plaintext or a fingerprint word:

| Token | Level | Metadata |
|---|---|---|
| `session_opened` | info | `session_id`, `peer`, `kind`, `roster_version`, `handshake_ms` (from the hello to the finish) |
| `session_refused` | notice | `reason`: a hello's or finish's own reason, `capacity`, `roster_unavailable`, or why the coordinator cannot answer sessions (`not_enrolled`, `key_unusable`, `store_unavailable`, or the standing of its identity, as in `coordinator_identity_not_current`); `peer` once the hello verified: the roster id whose key signed it, never the address it came from. One anyone can cause, before any signature verified (a malformed hello, a finish frame that does not open, a coordinator that cannot answer), is logged once per reason per `session_refusal_alert_window_seconds`, with `suppressed`, the number not logged since. A hello refused after its signatures verified can still be a copy anyone who saw it sends again, so it is logged once per window per (`peer`, `reason`), with `suppressed`; the copies of a hello whose session is held are logged once while it is held, without `suppressed`. At most 1 024 (`peer`, `reason`) pairs are windowed at once: one more ends the pair logged longest ago, which loses only the count of its lines not logged. A refused finish, `capacity`, and a hello the coordinator failed to answer once it had recorded it (`key_generation_failed`, `signing_failed`, `sealing_failed`) are logged every time, as a copy of any of them is refused for another reason. Every refusal is counted, logged or not |
| `session_closed` | info | `session_id`, `peer`, `reason` (`peer_closed`, `idle`, `max_age`, `pending_expired`, `roster_entry_changed`, `epoch_changed`, `frame_rejected`, `frame_limit`, `sealing_failed`, `evicted`, `shutdown`, `clock_reset` when a reset of the coordinator's mark ended every session, `exchange_abandoned` when the connection of a claim in the session closed before its answer, which withdrew the claim and left the session with no response to send), `frames_in`, `frames_out`, `age_seconds`. A session that ends while a claim in it waits withdraws the claim; an offer made to it just before is answered to the same claim sent again |
| `session_read` | info | `session_id`, `peer`, `operation`, `status`, and `reason` when refused; each read answered inside a session |
| `session_required` | notice | `operation`, `suppressed` (the refusals of that operation not logged since its last line); a read or signed request refused outside a session, at most once a minute per operation, since anyone can send one as often as they like. Every refusal is counted in `session_required_total{operation}` |

And raises, as warnings:

| Alert | Metadata | When |
|---|---|---|
| `session_frame_rejected` | `session_id`, `peer`, `reason`, and `suppressed` for a frame that did not open | a frame naming an open session was refused. One that did not open (out of order, altered, of a type the session does not take now) changed nothing, and the session goes on: raised at most once per `session_refusal_alert_window_seconds`, whatever session the frame names, as anyone who has seen a session id can send one, and `suppressed` counts those not raised since the last. One that opened and broke the rules (`invalid_padding`, `invalid_message`) ended its session: only the peer can seal it, so it is raised every time, apart from that window. Every one is counted in `envelope_rejects_total` under its own reason, though a frame refused before it opened is answered `frame_refused` whatever its reason ([session.md](spec/session.md#over-the-api)). A frame of no session held only counts |
| `session_handshake_refusals` | `threshold`, `window_seconds` | more handshakes than the threshold were refused within the window; at most once per window |
| `session_capacity_reached` | `limit` (`sessions_total` or `sessions_pending`), `value` | a hello was refused at a limit; not again until a hello is held |
| `session_suite_below_floor` | `suppressed` | a hello was signed with a suite below the roster's floor; at most once per window, as this is checked before the signature, so anyone can cause it. `suppressed` counts those not raised since the last |

Counted in the coordinator's metric registry, which it exports ([Scraping the metrics](#scraping-the-metrics)): `handshakes_total{result}` (`opened`, or `refused` for a hello or finish refused), `handshake_seconds`, `sessions_active` (open sessions, not pending ones; set when a session opens or ends and by each sweep), `envelope_rejects_total{reason}` (hellos, finishes and frames that failed their checks), `replay_rejects_total`, and each read's grant decision under `authz_decisions_total{verifier,permission,result,reason}`, with `verifier` `coordinator`. The four alerts above go through the alert sink, with `alert` `true`. `suite_in_use` is reserved too; with one suite, the coordinator counts none yet. A client measures its clock offset from the handshake itself; the coordinator's measure of each node's is `node_clock_offset_seconds`, and a worker's own `clock_offset_seconds` ([Worker metrics](#worker-metrics)).

### Enrollment

The coordinator logs, for the enrollment it routes ([enrollment.md](spec/enrollment.md#routing)), never a token, a bundle or a fingerprint word:

| Token | Level | Metadata |
|---|---|---|
| `enrollment_token_opened` | info | `token_id`, `expires_at`; a slot opened by an accepted `PUT /enrollment/tokens/{tokenId}` |
| `enrollment_request_received` | info | `token_id`, `request_id`; a request taken under its slot |
| `enrollment_request_refused` | info | `reason`, `suppressed`; a refused `POST /enrollment/requests`, at most once per reason per window (below), with the count of those refused for that reason and not logged since. Every attempt is counted |
| `enrollment_response_stored` | info | `request_id`; a response stored for its device |
| `enrollment_without_token` | warning (alert) | `token_id`, `suppressed`; a request under a token id with no open slot, at most once per window (below), whatever token id it names. `suppressed` counts those not raised since the last; every attempt is counted |

The window for both is 900 seconds unless set with `serve --enrollment-alert-window-seconds`, from 60 to 86,400 ([Coordinator settings](#coordinator-settings)).

The queue counts enrollment requests under `enrollment_attempts_total{result}` (`received`, `repeated` or `refused`; the reason is in `enrollment_request_refused`) and sets `enrollment_pending`, the requests held with no response whose slot has not expired, at each sweep.

A device's first directory request, signed while it holds no roster yet, is answered `stale_epoch` with the roster chain attached, so each enrollment logs one `directory_request_refused` with that reason ([worker.md](spec/worker.md#enrollment)).

The worker logs, while it enrolls, never a bundle, a token or a fingerprint word:

| Token | Level | Metadata |
|---|---|---|
| `preflight_overridden` | warning | `checks` (the failed checks, comma-separated: `network_time`, `clock_offset`), `flag` (`accept-clock-risk`); logged by `cerebryte-worker enroll`, not the worker service, when `--accept-clock-risk` lets it go on after `preflight` failed ([Deployment](deployment.md#enroll-the-node)) |
| `awaiting_enrollment` | info | `state_dir`; a state directory with no node id and no trust file, waiting for `enroll`. Once until a bundle is taken up |
| `enrollment_started` | info | `node_id`, `key_storage` (`hardware` or `software`), `confirmation` (`remote` or `at_console`); a bundle taken up |
| `enrollment_clock_offset` | info, or warning when it ends the enrollment | `offset_milliseconds` (the coordinator's clock less the worker's), `bound_milliseconds`, `limit_milliseconds`; measured as it reads the authority, before it sends anything ([time.md](spec/time.md#enrollment)). Beyond the limit, the enrollment ends as `clock_offset_exceeded` |
| `enrollment_clock_unmeasured` | info | `reason`: `absent`, an answer to the read of the authority without the coordinator's times, or `impossible`, times no offset fits; nothing is measured, and the enrollment goes on |
| `enrollment_fingerprint_ready` | info | `request_id`; the coordinator holds the request, and `enroll` can show the words |
| `roster_adopted` | info | as in the [worker log](#worker-log), with `source` `enrollment`, for each roster of the adopted chain |
| `enrollment_completed` | info | `node_id`, `request_id`, `roster_version`. Also recorded as an event in `worker.sqlite` |
| `enrollment_failed` | error | `reason`, `request_id` (`none` before a request was made); the enrollment ended and its files were removed ([worker.md](spec/worker.md#enrollment)) |

And raises, logged with `alert` `true` as its other alerts:

| Alert | Metadata | When |
|---|---|---|
| `enrollment_response_refused` | `request_id`, `reason` | a response that fails its signature, trust, request or chain checks; every time. The enrollment ends: suspect the coordinator, or an authority other than the bundle's |

The coordinator logs the same tokens while it enrolls itself ([enrollment.md](spec/enrollment.md#the-coordinator)), with these differences: `awaiting_enrollment` while its queue has pinned no identity, beside the trust file it always holds; no `roster_adopted` for the adopted chain, which it already stores as published; `enrollment_completed` is not recorded as an event; `enrollment_response_refused`, raised also for `fleet_trust_mismatch`, goes through the coordinator's alert sink, like its other alerts; and `preflight_overridden` is logged by `cerebryte-coordinator enroll`, with the same metadata, not by the coordinator service. It also logs:

| Token | Level | Metadata |
|---|---|---|
| `enrollment_paused` | error | `error`; a step failed for a local reason, such as a file it cannot write or a queue it cannot reach. It takes the step again 30 s later, and serves meanwhile |
| `enrollment_call_failed` | error | `error`; one of its own handlers answered a step with an answer the API does not define. Waited out as an unreachable coordinator is |
| `coordinator_identity` | info | `node_id`, `key_storage` (`hardware` or `software`); at start, once enrolled, when the key in its state directory is the one pinned and the current roster lists the id, active, under it |
| `coordinator_identity_not_current` | warning | `node_id`, `reason` (`identity_not_active`: suspended, revoked or expired; `identity_key_mismatch`; `identity_not_listed`; `roster_unavailable`); at start, once enrolled, when the current roster no longer lists the pinned id, active, under its key. It serves on |
| `coordinator_key_unusable` | error | `node_id` (`unknown` when the queue could not be read), `reason` (`key_missing`, `key_not_pinned`, or the error); at start, once enrolled, when the key in its state directory cannot sign as the id pinned, for a definite reason (a load that failed for a reason that passes is `coordinator_key_load_failed`). It serves on |
| `coordinator_key_load_failed` | warning when `transient`, error when `definite` | `node_id`, `reason` (`transient`: a system call failed with `EMFILE`, `ENFILE`, `EINTR`, `EAGAIN`, `ENOMEM` or `EIO`, and the key is loaded again by a later session operation, at most once a second; `definite`: any other failure, which keeps the key unusable until a restart), `cause` (the errno's name, `errno_<n>` for one not named, or why the key was refused: `malformed`, `key_not_pinned`, `insecure_permissions`, `wrong_owner`, `not_a_regular_file`, `hardware_key_file`, `hardware_key_storage`, or `other`), `suppressed` (the failures of that cause not logged since its last line), `failures` (the loads that failed so far, this one included, so a definite failure after transient ones not logged still says how many there were); a load of the coordinator's key for a session operation that failed, at most once per cause per `session_refusal_alert_window_seconds`, since anyone can cause one. Every failure is counted in `coordinator_key_load_failures_total`. Also logged at start, once enrolled, as a warning with `reason` `transient`, `suppressed` `0` and `failures` `1`, when the key could not be loaded for a reason that passes; that load is not counted, in the metric or in the `failures` of the lines after it. Never the key's path or anything of the key |
| `coordinator_key_loaded` | info | `node_id`, `failures` (the loads that failed before it); the coordinator's key loaded for a session operation after loads that failed, so sessions are served again |

The development authority (`cerebryte-dev enrollment`) keeps, in the fleet directory, `enrollment-ledger.json`, the authority's prekeys in `enrollment-prekeys/` (each private key in `<name>.key` beside its signed object in `<name>.cbo`, all mode 0600 in a directory of mode 0700), and `enrollment-record.jsonl`, an append-only record of each token issued, request taken in or refused, approval refused, approval and denial, with ids and reasons and never a token or a word. One command uses them at a time (`enrollment.lock`), and `roster sign` and `fleet set-status` take the same lock. Never edit the ledger: a token it no longer records as spent can be used again.

`enrollment approve` keeps the whole approval, the roster, its checkpoint, the response and the ledger it leaves, in `enrollment-approval.json` (mode 0600) before it writes any of them, and removes it once all are written. If a run stops in between, every enrollment command, `roster sign` and `fleet set-status` refuse, naming the request; run `enrollment approve --request <request id>` again. It finishes the approval as decided, without asking for the words, and keeps what was already written; the record marks the line it then writes `resumed`. Never remove that file by hand: the roster it holds may already have been published.

### Client log

`cerebryte` logs to standard error, one event per line, as `<level> <token> <key>=<value> ...`: warnings and errors always, and the info lines too with `--verbose` ([cli.md](cli.md#logging)). It never logs a key, a frame's plaintext, a bundle, a token or a fingerprint word, nor what a coordinator sent in an error. Every value is printed with control and format characters replaced.

| Token | Level | Metadata |
|---|---|---|
| `session_opened` | info | `session_id`, `responder`, `roster_version`, `epoch`, `clock_offset_seconds` (the coordinator's clock less this one's, from the handshake), `clock_offset_bound_seconds` (how far either way it may be: [time.md](spec/time.md#sessions)) |
| `session_closed` | info | `session_id`, `responder`, `reason`: `closed` (at exit), `peer_closed`, `frame_rejected`, `session_unknown`, `roster_entry_changed`, `epoch_changed`, `responder_not_routing`, `client_roster_stale`, `client_session_aged` (a worker's session kept past the roster's bound, at the worker's maximum age for it), `frame_limit`, `exchange_refused` or `unreachable` |
| `session_refused` | info | `reason`; a session the client did not open, for its own reason (such as `client_roster_stale` or `responder_not_routing`) or the coordinator's |
| `roster_adopted` | info | `version`, `epoch`, `content_hash`, `source` (`directory`, or `enrollment` for each roster of the chain enrollment adopted), `development` |
| `roster_delivery_refused`, `roster_checkpoint_delivery_refused` | info, or warning when a key the roster names made it | `reason`, `source` (`directory`) |
| `roster_checkpoint_refused` | warning | `reason`, `source` (`load`); the checkpoint stored does not verify, and is dropped |
| `roster_fork_detected` | error | `version`, `held`, `published`; two rosters at one version. Suspect the coordinator, or the authority |
| `coordinator_request_failed` | warning, then debug | `error`, the error's type only; a request to the coordinator that got no answer. The first since the coordinator last answered is a warning |
| `job_specs_pruned` | info | `count`, the records of submitted job specs `submit` pruned, logged only when it pruned any; `retention_days` ([cli.md](cli.md#job-specs-kept)) |
| `job_specs_prune_failed` | warning | `error`; the database could not prune, and the records are as they were. The job is sent all the same |

While it enrolls, the client logs the worker's enrollment tokens ([Enrollment](#enrollment)): `enrollment_started`, `enrollment_clock_offset`, against `--clock-offset-limit-seconds`, or `enrollment_clock_unmeasured`, `enrollment_fingerprint_ready`, `roster_adopted` with `source` `enrollment`, and `enrollment_failed`, which ends `enroll` with exit code 1 and its `reason`. `enrollment_completed` carries `identity_id` in place of `node_id`. `enrollment_response_refused` is a warning.

Every command that opens a session also writes a `clock_offset` warning, not a log line, once for each session it opens, when the coordinator's clock is further from this one than `--clock-offset-warning-seconds`, 5 s by default ([cli.md](cli.md#sessions)). `enroll` writes the offset it measured, not a log line either, on standard error ([cli.md](cli.md#enrollment)).

## Environment hardening

Control-plane governance covers only work submitted through it; direct logins are covered by node hardening. Until network-policy enforcement is implemented and tested, only first-party code runs on the fleet. Container network guidance: `--network none` for jobs without secrets; allowlisted egress via a host-side proxy. Detailed guide: to be written.
