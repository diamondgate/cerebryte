# The `cerebryte` command-line client

Status: implemented at M0 for an enrolled operator device on a Mac. It names its coordinator by an IP address: on the same Mac, or on another Mac whose coordinator listens on an address beyond loopback ([Operations](operations.md#coordinator-settings)). The commands below are all it has: `logs`, `drain`, `seal` and `unseal` do not exist yet.

`cerebryte` is how an operator works with a fleet from their own Mac. It enrolls the Mac as an `operator-device` identity, then submits, lists, reads and cancels that identity's jobs and reads the scheduling policy and the coordinator's metrics. It holds no authority of its own: every job and cancel it sends is signed by the device's key and checked by the workers that act on it ([architecture.md](architecture.md#principle-the-coordinator-holds-no-authority)), and every read is answered under the grants the roster gives the device ([permissions.md](permissions.md)).

Build it with the rest of the engine ([Getting started](getting-started.md#clone-and-build)) and run it as `swift run cerebryte <command>`, or as `.build/debug/cerebryte`. It runs on macOS only.

## Commands

| Command | Does | API |
|---|---|---|
| `enroll --bundle <file or ->` | Makes the identity key, sends the enrollment request, prints the 12 words, waits for the answer and adopts it | enrollment operations, outside a session |
| `whoami` | The device's id, kind, key protection, roster version and checkpoint age, and the clock offset from one handshake | the session handshake only |
| `submit` | Reads the prekey directory, seals a diagnostic job's payload to the nodes that may run it, signs and submits it; `--wait` follows it to the end | `readDirectory`, `submitJob` (with `getJob` for `--wait`) |
| `status <job id>` | One of the device's jobs, with its result verified or marked unverified | `getJob` |
| `jobs` | The device's jobs, a page at a time, with `--state`, `--band`, `--limit` and `--cursor` | `listJobs` |
| `cancel <job id>` | Signs a cancel and sends it | `cancelJob` |
| `policy` | Every scheduling setting in force, its bounds and the tuning applied | `getSchedulingTuning` |
| `metrics` | The coordinator's metrics, as Prometheus text, or as JSON with `--format json` or `--json`; with `--node <id>`, that worker's newest report, and with `--verify`, only once its signature checks out | `getMetricsText`, `getMetrics`, `getNodeMetricsReport` (with `readDirectory` for `--verify`) |
| `tui` | A conversation with a model that reads the fleet and submits and cancels jobs; changes are approved at a prompt unless a rule of yours allows them ([below](#conversational-client)) | the operations its [tools](tui.md#tools) call |
| `tui credentials set\|unset anthropic` | Stores the model provider's key in the login keychain, read from a prompt that does not echo, or removes it | none |

Every command takes `--help`. `cerebryte help <command>` shows the same.

### Options every command takes

| Option | Default | Meaning |
|---|---|---|
| `--state-directory <path>` | `$CEREBRYTE_STATE_DIRECTORY`, else `~/Library/Application Support/cerebryte` | The client's state directory ([below](#state-directory)). An absolute path. |
| `--coordinator <url>` | `http://127.0.0.1:23732`; for `enroll` with `--bundle`, the address the bundle names, and resumed, the address saved with its request | The coordinator: plain HTTP to an IP address and its port, such as `http://127.0.0.1:<port>` on this Mac, or `http://192.0.2.10:<port>` or `http://[2001:db8::10]:<port>` on another. An IPv4 address is written out in full, in plain decimal. Names, including `localhost`, are refused, and so are `https`, credentials, a path, a query, a zone id, and an unspecified, multicast, broadcast or IPv4-mapped address, all before anything is sent. `enroll` sends to it too, given; otherwise to the address its bundle names, or resumed, to the address it saved with its request, each checked by the same rules; a saved-address file that is not owner-only, or is a symbolic link, is `state_directory_unusable`, exit code 4 ([Enrollment](#enrollment)). The address carries no authority: every other command travels in an encrypted session, and enrollment is checked against the bundle ([Sessions](#sessions), [Enrollment](#enrollment)). |
| `--json` | off | Print the API's JSON answer, unchanged, instead of text ([Output](#output)). |
| `--verbose` | off | Log the client's session and roster events to standard error ([Logging](#logging)). |
| `--clock-offset-warning-seconds <n>` | 5 | Warn on standard error when a session shows the coordinator's clock further than this from this one ([Sessions](#sessions)). 2 to 120. `enroll`, which opens no session, checks it but has its own limit, `--clock-offset-limit-seconds` ([Enrollment](#enrollment)). |
| `--job-spec-retention-days <n>` | `$CEREBRYTE_JOB_SPEC_RETENTION_DAYS`, else 90 | How long the client keeps the spec of a job it submitted, counted from when it recorded it, before `submit` may prune it once the job can no longer run ([Job specs kept](#job-specs-kept)). 1 to 3 650. A value outside that, from the option or the variable, is refused (exit code 2). |

## Exit codes

| Code | Meaning | Standard error |
|---|---|---|
| 0 | Done. For `submit --wait`, the job ended; how it ended is in the output, not the exit code. | nothing, or a warning |
| 1 | Refused, by the coordinator or before anything was signed, such as `presence_required` or `no_recipients`. | `cerebryte: refused: <reason> (HTTP <status>)`, or `cerebryte: refused: <reason>` for a local refusal |
| 2 | Usage: an option or argument the command does not take, a job the job rules refuse, or a bundle that does not parse. Nothing was sent. | the problem; for an option or argument, also the usage line. A command line the parser cannot read, such as an unknown command or option, an extra argument or a value that does not parse, is not repeated, in case it holds a key typed in the wrong place: the message names the subcommands, or the usage line, and the command's `--help` instead |
| 3 | The coordinator could not be reached, or the connection to it was refused or its host not found before a request left. Nothing was carried out, and the request may be sent again. | `cerebryte: coordinator_unreachable: no answer from <url>; nothing was carried out` |
| 4 | The client's own state or trust: the state directory is unusable or not enrolled, the identity key cannot sign, the roster held is too old even after asking the coordinator for a newer one, or the coordinator's identity is not one the roster lets route. | `cerebryte: <reason>: <what to do>` |
| 5 | Outcome unknown: a request may have left this Mac inside the session, but no authenticated answer came back, for any failure after the connection was made, a timeout included, or a request sent again in a new session was refused for any reason but `roster_changed`. It may have been carried out. Also `submit --wait` giving up on a job that had not ended by the time it could no longer be running (`wait_ended`). | `` cerebryte: outcome_unknown (<reason>): no answer came back, so the request may have run; check with `cerebryte jobs` ``; for a read (`status`, `jobs`, `policy`, a directory read), which changes nothing, `cerebryte: outcome_unknown (<reason>): the answer was lost; a read changes nothing, so ask again` |

Only exit code 5 leaves the result open, and only for a `submit` or `cancel`. Before running a `submit` or `cancel` again after it, look for the job with `cerebryte jobs` or `cerebryte status`: `submit` signs a new job spec each time, so running it again submits a second job.

`submit` computes the job id itself, so every failure once the job is signed ends by naming it and saying what became of it: `job <id> was not submitted` (refused, or nothing reached the coordinator, including a request whose connection was refused), ``job <id> may have been submitted: check with `cerebryte status <id>` `` (exit code 5), or, for a failure while it reports or waits, ``job <id> was submitted; see it with `cerebryte status <id>` ``.

A reason the coordinator sends is printed only when it is 1 to 64 lowercase letters, digits and underscores, starting with a letter; any other is printed as `unrecognized_reason`. The problem's `detail` is never printed.

## State directory

The client keeps everything in one state directory, for one fleet ([session.md](spec/session.md#the-client)):

- `client.sqlite`: the identity pinned at enrollment, the roster chain from version 1, the newest checkpoint, the replay records of its rosters, and the job specs it submitted, each kept from just before it is sent. Mode 0600.
- `fleet-trust.json`: the fleet's trust file, written by enrollment ([roster.md](spec/roster.md#the-fleet-trust-file)).
- `node-hardware-key`, or `node-key` with `--software-key`: the identity key, mode 0600 ([enrollment.md](spec/enrollment.md#operator-devices)). `node-hardware-key` holds blobs only this Mac's Secure Enclave can use; `node-key` is a software key readable by this user.
- While it enrolls, the enrollment files a worker keeps, removed when enrollment completes or ends ([operations.md](operations.md#client-state)).
- `tui-*` files and `transcripts/`, which `cerebryte tui` keeps ([tui.md](tui.md#files-in-the-state-directory)). Its three settings files are yours to edit, unlike the files above.

It is chosen by `--state-directory`, else by `CEREBRYTE_STATE_DIRECTORY` when that is set and not empty, else `~/Library/Application Support/cerebryte`. A relative path is refused. The directory must be owned by this user, mode 0700, with no symbolic link in its path. `enroll` creates it, mode 0700, if it is missing, once the bundle has parsed; a bundle that does not parse, or a run without `--bundle` and no enrollment under way, creates nothing. Every other command needs it enrolled, and on a directory that holds no client database it stops with `not_enrolled` and writes nothing. Nothing of a session is written to it. Apart from those three, never edit its files or copy them to another Mac: to move to a new Mac, or from a software key to the Secure Enclave, enroll a new directory under a new id that supersedes the old ([enrollment.md](spec/enrollment.md#replacement)).

## Enrollment

The device enrolls through the same ceremony as a node ([enrollment.md](spec/enrollment.md#operator-devices)). The authority issues a single-use token for an `operator-device`, and its bundle is handed to `enroll`, which never takes the bundle itself on the command line, where other users' process listings would show it:

```sh
cerebryte enroll --bundle - --id <id> < bundle-from-the-authority   # or --bundle <owner-only file>
```

In a development fleet the bundle can be piped straight from the authority, under a random id that the shell keeps and gives to both ([Getting started](getting-started.md#use-the-fleet-from-an-operator-device)):

```sh
id=$(cerebryte-dev enrollment random-id)
cerebryte-dev enrollment token --dir <fleet> --kind operator-device --id "$id" --tier routine --send \
  | cerebryte enroll --bundle - --id "$id"
```

Without `--coordinator`, `enroll` sends to the address the bundle names, which the authority wrote into it when it issued the token. An address with no scheme, such as `192.0.2.10:23732`, is taken as `http://192.0.2.10:23732`. It must pass the same rules as `--coordinator` ([Options](#options-every-command-takes)): a bundle address that is a name, such as `localhost`, or any other form `--coordinator` refuses, stops `enroll` with exit code 2 before anything is sent or created:

```text
cerebryte: the bundle's coordinator address, <address>, is refused: <why>; nothing was sent: give the coordinator's address with --coordinator
```

`--coordinator` wins over the bundle's address, which is then not checked. Just before it saves its request, `enroll` saves the coordinator address it sends the request to, with the request's id, beside it in the state directory (`enrollment-coordinator.json`, mode 0600). A resumed enrollment, run without `--bundle`, sends there again, so it needs no `--coordinator`. One stopped before its request was saved, as while the coordinator cannot be reached, sends to the address the bundle it was handed names, and says so as the bundle's. An address saved for another request is not used: the resumed enrollment sends to the default, as below. The saved address is read only once `enroll` holds the state directory, and is checked again by the same rules. One they refuse, or a file that is not the one `enroll` wrote, stops `enroll` with exit code 2 before anything is sent, and the enrollment stays under way, to resume with `--coordinator`:

```text
cerebryte: the coordinator address saved with the request, <address>, is refused: <why>; nothing was sent: give the coordinator's address with --coordinator
```

A file there that is not this user's owner-only file, such as one open to others or a symbolic link, stops `enroll` with exit code 4 as `state_directory_unusable`, with nothing sent. A symbolic link there is never replaced: a resume with `--coordinator` that would replace it stops the same way.

`--coordinator` wins over the saved address too, which is then not read. Once the coordinator at a given `--coordinator` holds the request or answers it, its address replaces the saved one, in one rename of a new owner-only file over the old, so the next resume sends there without `--coordinator`. A coordinator there that cannot be reached, fails (a 5xx answer) or answers `roster_changed` (409), all of which `enroll` waits out, replaces nothing; one that does not hold the request ends the enrollment (`request_not_held`, below), and the saved address with it. An enrollment saved by an earlier `enroll`, which saved no address, sends to the default, `http://127.0.0.1:23732`, unless given `--coordinator`. Before it sends anything, `enroll` says on standard error where it sends, and why there:

```text
cerebryte: coordinator: sending to <url>, the address the bundle names
cerebryte: coordinator: sending to <url>, as --coordinator gives
cerebryte: coordinator: sending to <url>, the address saved with the request
cerebryte: coordinator: sending to <url>, the default
```

With `--json` that line is `{"coordinator":"<url>","coordinator_source":"bundle"}`, still on standard error, with `option`, `saved` or `default` in place of `bundle`.

`--id` is the id the token grants. It is readable by others: every session hello shows it to anyone who can see the hello, such as a relay, and the rosters show it, with the device's owner, device class and labels, to anyone who can see a direct connection's traffic outside a session ([session.md](spec/session.md)). So it should tell nothing about the device: draw it with `cerebryte-dev enrollment random-id` in a development fleet. An id that describes the device is for local development only ([enrollment.md](spec/enrollment.md#token)). The authority issues no token for an id with a `:` or for a reserved id ([roster.md](spec/roster.md#reserved-ids)); `enroll` with such an id is refused like any id that does not match the grant. A mistyped id is refused at the authority, which shows the id the token is for. The mistyped request uses up the coordinator's slot for the token, so the same bundle sent again is `token_used`: issue a new token for the right id and enroll with it from a fresh `--state-directory`. `enroll` makes the identity key in this Mac's Secure Enclave, with no access condition, unless given `--software-key`. It reports the words as compared remotely unless given `--confirmed-at-console`. Either a software key or a remote confirmation keeps the approval under the [ceiling](spec/enrollment.md#ceiling), so in a development fleet issue the token with `--tier routine`. Once the coordinator holds the request, `enroll` prints:

```text
Request <request id> is waiting for approval. Compare these words with the authority's:

  <12 words, in four groups of three>

If the first six match, type the last six at the authority to approve.
```

It then waits. Once the request is approved it checks the answer, adopts the fleet's rosters and exits with `Enrolled as <id>, an operator device, at roster version <n>, with relay marks: <marks>.`, the marks being those the roster gives the id, such as `client`, or `none`: the bundle carries none, so the roster is where the device learns them. A denied, expired or refused request ends with exit code 1 and the reason. If `enroll` is stopped while it waits, run `cerebryte enroll` again with no `--bundle` to resume it: it sends to the coordinator its request was sent to. Resuming at another coordinator can end the enrollment: one that answers that it does not hold the request ends it as `request_not_held`. A directory that is enrolled refuses another bundle (`already_enrolled`).

With `--json`, `enroll` prints `{"request_id": ..., "words": [[...], ...]}` once the request is held and `{"identity_id": ..., "relay": [...], "roster_version": ...}` once enrolled, `relay` empty for no mark, one line each.

Before it makes a key or sends anything, `enroll` measures the coordinator's clock against this Mac's as it reads the authority ([time.md](spec/time.md#enrollment)), and says so on standard error:

```text
cerebryte: clock_offset: the coordinator's clock is <n> ms from this one (bound <b> ms, limit <l> ms)
```

With `--json` that line is `{"clock_offset_bound_milliseconds":<b>,"clock_offset_limit_milliseconds":<l>,"clock_offset_milliseconds":<n>}`, still on standard error. When the offset is certainly further than `--clock-offset-limit-seconds` either way, 5 by default, 2 to 120, `enroll` stops with exit code 1, having sent nothing:

```text
cerebryte: refused: clock_offset_exceeded; nothing was sent: set this Mac's clock right, then enroll again with the same bundle
```

The token is not used, so the same bundle enrolls once the clock is set right, until the token expires. `--clock-offset-warning-seconds` plays no part here. A coordinator that does not send its times, or sends times no offset fits, is not measured, and `enroll` says nothing of the clock on standard error; with `--verbose` the log says why (`enrollment_clock_unmeasured`).

The device has no presence key, so its grants are used without a touch. A request the roster allows only with Touch ID is refused before anything is signed (`presence_required`, exit code 1).

## Jobs

`submit` sends a `cerebryte.diagnostic` job, the built-in task that waits and then reports an exit code:

| Option | Default | Meaning |
|---|---|---|
| `--run-seconds` | 5 | How long the task waits, 0 to 86 400 |
| `--exit-code` | 0 | The exit code it reports, 0 to 255 |
| `--max-runtime-seconds` | 60 | Past this, the worker stops the job as failed (`max_runtime_exceeded`) |
| `--memory-bytes` | 1 GiB | The memory the job asks for |
| `--retry-safety` | `idempotent` | `idempotent`, `side_effects` or `checkpointed` ([failure-and-retries.md](failure-and-retries.md)) |
| `--band` | `batch` | `interactive`, `ci`, `batch` or `background`. `urgent` is assigned by job class and never asked for |
| `--wait` | off | Poll the job every 2 s until it succeeds, fails, is canceled, expires or has an unknown outcome, then print it as `status` does |
| `--poll-retries` | 3 | While waiting, how many times in a row a poll that got no answer, or did not reach the coordinator, is asked again, 2 s apart, 0 to 10. A read changes nothing, so asking again is safe; the job is never signed or sent again |

`--wait` gives up once the job could no longer be running, the same bound [pruning](#job-specs-kept) keeps the spec's record to: past the spec's `expires_at` (an hour after it is signed) plus 480 s, plus its `max_runtime_seconds`, plus 300 s, the coordinator's default runtime grace. A coordinator tuned to a longer grace settles a job no worker reported later than that, so at that time `--wait` reads the job once more, and while a running attempt's [`settles_by`](spec/job-queue.md#runtime-deadline) is still to come it waits until the latest one, then reads again. `settles_by` is in the coordinator's time, so `--wait` compares it with that time as the session handshake showed it (the offset `whoami` prints, less its bound), and a Mac whose clock is ahead does not give up early. It ignores a `settles_by` more than 86 400 s plus the job's `max_runtime_seconds` ahead. With no such time, or if that read fails, it ends with exit code 5 and ``wait_ended: job <id> was submitted, but had not ended by <time>, when it could no longer be running; see it with `cerebryte status <id>` ``. A wait stopped some other way ends with `wait_stopped`, naming the job too. Were the first bound past the end of the integers, the wait would have no deadline, and would end only as the job does or as it is stopped.

The job is sealed before it is signed, so that only the nodes that may run it can read its payload ([sealed-box.md](spec/sealed-box.md)):

```mermaid
flowchart TD
  A["cerebryte submit"] --> B["open a session<br/>with the coordinator"]
  B --> C["read the prekey directory<br/>(a signed request)"]
  C --> D["adopt the rosters it delivers<br/>that verify from the trust file"]
  D --> E{"does the roster allow<br/>the job without a touch?"}
  E -- "no" --> F["refused: presence_required<br/>nothing signed or sent"]
  E -- "yes" --> G["check each prekey<br/>against the client's roster"]
  G --> H{"any node whose grant<br/>covers the job?"}
  H -- "no" --> I["refused: no_recipients<br/>nothing signed or sent"]
  H -- "yes" --> J["seal the payload<br/>to those nodes"]
  J --> K["sign the job spec"]
  K --> L["submit it"]
  L --> M["print the job id,<br/>sealed_to and left_out"]
  M --> N["close the session"]
```

Every step after the first travels inside the encrypted session. The directory and the rosters it delivers are checked against the client's own roster chain, never taken on the coordinator's word. `submit` prints:

```text
job_id: <64 hex digits>
state: queued
sealed_to: <node>, <node>
left_out: <node> (<reason>)
prekey_refused: <node> (<reason>)
```

`left_out` and `prekey_refused` lines appear only for nodes that were not sealed to. A node joined since the last directory read is not among the recipients; submit again to include it.

`status <job id>` prints the job:

```text
job_id: <job id>
state: succeeded (succeeded)
class: cerebryte.diagnostic
band: batch
submitter: <id>
submitted_at: <time>
expires_at: <time>
attempt 1: <node> succeeded (succeeded) ended <time>
result: verified, signed by <node> for attempt 1: succeeded, exit code 0
```

The state is the coordinator's word, which is advisory. An answer about any other job than the one asked for is refused (`invalid_response`, exit code 5), and so is an answer to `submit` or `cancel` that names another job than the one signed: `submit` prints the job id it computed itself, the content hash of the job spec it signed. The result is the worker's own signed `attempt-result`. It is called verified only when all of these hold:

1. It verifies against the client's roster, as of its signing time, for the job asked about and for an attempt the job lists as that node's.
2. Its signer is a node the job's payload was sealed to. The client reads that from its own record of the job spec it signed, kept in `client.sqlite` when it submitted the job ([State directory](#state-directory)): the spec's content hash must be the job id, and it must verify as signed by the client itself. The coordinator's account of the job is never used for this.
3. The signer's `node.jobs.run` grant and roster labels covered that spec's job class and labels when it signed, as the worker itself checks before it runs a job. `node.jobs.run` is scoped by job class and node labels only; a job's tiers bind its submitter's `jobs.submit`, not the node.
4. The signer may report results (`node.results.report`).

Otherwise the line reads `result: unverified (<reason>): this client could not verify it; do not trust it`, the reason saying which check failed. A job this client holds no spec of, such as one submitted from another state directory, or before the client kept them, or one whose spec it has pruned ([below](#job-specs-kept)), is `unverified (job_spec_not_held)`. Times are UTC.

Before judging a result, the client reads the directory and adopts any newer roster it serves, even while its own is within the freshness bound, so a node enrolled since is known and a node suspended or revoked since it signed leaves its results unverified (`signer_not_active`). A directory read that fails for want of an answer is asked again, 2 s apart, up to `--poll-retries` times in a row (3 by default, 0 to 10, for `status` as for `submit --wait`). If it still fails, the result is judged under the roster the client holds, which the session found within its bound, and the command does not fail for that read: the text adds `roster: not refreshed (<reason>); the result was judged under the roster held, version <n>`, and the JSON verdict has `"roster_refreshed": false` with `"roster_refresh_failure": "<reason>"`.

Every signed object carries the vault epoch it was signed under, and nothing signed under an epoch below the roster's verifies. So after an epoch change, every result signed before it, and every result of a job whose spec was signed before it, reads `unverified (stale_epoch)`, including results that were verified until then. The coordinator still holds them; this client no longer vouches for them.

`jobs` lists the device's jobs, oldest submission first, one per line: `<job id>  <state>  <band>  <class>  <submitted at>`. It prints `no jobs` for an empty page and a `next_cursor: <cursor>` line when there are more; give that to `--cursor` for the next page. `--limit` takes 1 to 100.

`cancel <job id>` signs a cancel, valid 5 minutes, and sends it. A queued or offered job is canceled at once. A running job moves to `cancel_requested`, and its worker, which checks the cancel itself, stops it. It prints the job's id and state.

A job or cancel refused because the roster changed while it was sent (`roster_changed`) is sent once more, as the same signed bytes, which the coordinator then checks under the roster it holds now; a job sent again keeps its job id. A directory read refused so is signed again under the roster the client holds and sent once more: a read changes nothing.

### Job specs kept

The client keeps the spec of every job it submits in `client.sqlite`, about 7 KB for a job sealed to one node and more for each further node, so that `status` can judge the job's result against it. Each record keeps, beside the spec, the last second its job could still run, worked out from the spec when it is recorded. `submit` prunes them, once it has recorded the spec of its own job and before it sends it: it removes the 256 oldest records that meet both conditions below. Both must hold, so the record of a job that could still be queued or running is never pruned, however old, and records that may not go yet never hold up those that may:

1. **The retention has passed** since the record was made: `--job-spec-retention-days`, else `CEREBRYTE_JOB_SPEC_RETENTION_DAYS` when it is set and not empty, else 90 days; 1 to 3 650 days. A variable set to anything else is refused, with exit code 2, by every command that opens the state directory, `enroll` aside, before it reads anything there; in `tui`, every tool call that opens the state directory fails with that refusal.
2. **The job can no longer run**, by this client's clock: it is past that last second, the spec's `expires_at` plus 480 s, plus its `max_runtime_seconds`, plus 300 s. No worker begins a job later than 120 s past its spec's expiry on its own clock, which may be up to 240 s behind the coordinator's while the coordinator still takes its heartbeats ([job-queue.md](spec/job-queue.md#fencing)), and this client's clock is at most 120 s ahead of the coordinator's as it prunes: `submit` prunes only once its session is open, and the coordinator refuses a session hello issued further ahead than that (`not_yet_valid`). The worker stops a run at its maximum runtime; the 300 s, the coordinator's default runtime grace, is a margin.

A record whose spec does not parse, or whose last second would be past the end of a 64-bit count of seconds, has no last second and is never pruned, since nothing shows that its job has ended. Records made by a client from before it kept the last second get it from their specs as `submit` prunes, the 256 oldest at a time; until then they are never pruned. The status of a pruned job reads `unverified (job_spec_not_held)`, as for a job submitted elsewhere. So does a result that reaches the coordinator only after its spec was pruned, such as the late result of an `outcome_unknown` job: the shorter the retention, the likelier that is.

With `--verbose`, `submit` logs `job_specs_pruned` with the count; a failure to prune is logged as a warning, `job_specs_prune_failed`, and the job is sent all the same ([operations.md](operations.md#client-log)). The conversational client, `cerebryte tui`, prunes the same way when it submits a job. No other command prunes, and nothing prunes in the background. This client's clock decides: a clock more than about 420 s ahead of the coordinator's would prune early, but one that far ahead fails the session hello before anything is recorded, so only a step of this clock after the session opened can. Results whose specs were pruned early read unverified, never verified wrongly.

## Fleet

`whoami` opens a session, sending no request, and prints:

```text
identity_id: <id>
kind: operator-device
status: active
key_protection: mldsa hardware, ecdsa hardware
roster_version: <n>
roster_checkpoint: <n> s old, bound 86400 s
coordinator: <the coordinator's id>
clock_offset_seconds: <n>
clock_offset_bound_seconds: <b>
```

The clock offset is the coordinator's clock less this one's, as the handshake showed it, and its bound how far either way it may be, at least 1 s ([time.md](spec/time.md#sessions)). `whoami` warns of an offset further than `--clock-offset-warning-seconds`, as every command does ([Sessions](#sessions)).

`policy` prints the roster version, the tuning applied (`tuning: none; every setting is its default`, or its signer, time and content hash), and each setting with the value in force and its bounds, or `(not tunable)`. It needs `policy.read`, which the built-in `operator-submit` role holds ([job-queue.md](spec/job-queue.md#tunable-values)).

`metrics` prints every series the coordinator counts ([metrics](spec/metrics.md)). It needs `metrics.read`, which a development fleet's `operator-submit` role holds. `--format text`, the default, prints the Prometheus text exposition format, version 0.0.4, one line per line of the answer, for a person or a file-based collector ([Operations](operations.md#scraping-the-metrics)); `--format json`, or `--json`, prints the API's JSON. `--json` with `--format text` is a usage error. Reading the metrics runs no query on the coordinator, so the gauges are as old as its last sweep. The coordinator's metrics include the workers' reports it holds: under `nodes` in the JSON, and in the text unless the coordinator was started with `--metrics-export-node-reports off` ([metrics](spec/metrics.md#worker-reports)). They are the coordinator's word.

`metrics --node <id>` reads that worker's newest report, as the worker signed it, and prints its series with the `node` label: as Prometheus text, or with `--json` as `{"node_id", "started_at", "sequence", "collected_at", "signed_at", "verified", "families"}`, the families as in the API's JSON. A sample of a name or label value the client's catalog does not hold is left out. In every format, standard error says when the report was signed, how long ago on this client's clock, its `sequence` and its `started_at`: `report_verified: node <id> signed at <time> (<n> s ago), sequence <s>, started_at <time>` with `--verify`, and without it `report_not_verified: node <id>'s report as the coordinator holds it: ...`, since the report is printed unchecked. A report signed more than `--max-age-seconds` ago, 180 by default (60 to 3 600; the coordinator's default stale bound), adds `report_old`: the node may have stopped reporting, or the coordinator may be serving an older report than its newest. Neither line changes the exit code. `--verify` reads the directory, so the roster is current, then verifies the report against it, as of when it was signed: the node asked about signed it, active, of kind `node` and holding `node.heartbeat`. A report that does not verify is not printed: the command fails with `report_unverified` and the reason (exit code 1), whatever the coordinator served in its place, altered, another node's or signed by the coordinator itself. The coordinator can withhold a report, answered 404 `not_found`, or serve an older genuine one, whose `sequence` and `signed_at` say so, but cannot forge one. `--verify` or `--max-age-seconds` without `--node` is a usage error, as is a `--node` that is no roster id, or `other`.

## Conversational client

`cerebryte tui` opens a terminal chat; [tui.md](tui.md) describes it. It takes the options every command takes except `--json`, plus `--continue` (go on with the conversation written to last) or `--resume` (list the kept ones). It needs a terminal. It exits 0 when you quit, 2 without a terminal or for `--continue` or `--resume` while transcripts are off, and 4 when the state directory or one of its files is not as it must be.

`tui credentials set anthropic` reads the key from a prompt that does not echo, never from an argument, and `tui credentials unset anthropic` removes it. Where else the client looks for a credential is in [tui.md](tui.md#credentials).

## Output

Text output is for people; scripts should use `--json`, which prints the API's JSON answer as the coordinator sent it, as described in `Sources/CerebryteAPI/openapi.yaml`. `whoami` and `enroll` make no API read, so their JSON is the client's own, with the fields of the text output. Beside the API's JSON on standard output, `submit` and `status` write what only the client knows to standard error, each as one line of JSON:

- `submit --json`, once the job is submitted and before any wait: `{"job_id": "<id>", "left_out": [{"node": "<node>", "reason": "<reason>"}], "prekey_refused": [{"node": "<node> or null", "reason": "<reason>"}], "sealed_to": ["<node>"], "submitted": true}`. The job id is the one the client computed.
- `status --json`, and `submit --json --wait` once the job ends: the verdict on its result, `{"result": null}` when it has none, `{"result": {"verdict": "verified", "node": "<node>", "attempt": 1, "outcome": "succeeded", "exit_code": 0, "roster_refreshed": true}}` (with `reason` when the worker gave one), or `{"result": {"verdict": "unverified", "reason": "<reason>", "roster_refreshed": true}}`. `roster_refreshed` is false, with `roster_refresh_failure`, when the directory could not be read before the verdict ([Jobs](#jobs)).

`submit --json --wait` prints only the job's final JSON on standard output.

`metrics --format text` prints the coordinator's text, which is not JSON, one line for each line feed in it, each line as every text line is below; text that is not UTF-8 is refused as `invalid_response`.

Everything the coordinator sends is printed with every character a terminal would act on replaced: control and format characters, the line and paragraph separators, and code points not yet assigned. They become `?` in text, and `\u` escapes inside JSON strings, keys the schema does not define included, so no answer can move the cursor, rewrite earlier output, forge a line or hide text. An answer that is not JSON in UTF-8, such as one with a raw line break inside a string, is not printed: it is refused as `invalid_response` (exit code 5). So is one that repeats a key in any object, however the key is escaped: the client checks the first of a repeated key, as decoders keep it, while a tool such as `jq` keeps the last, which could show another job than the one checked.

## Sessions

Every command but `enroll` and `tui` opens one encrypted session with the coordinator ([session.md](spec/session.md#the-client)), sends everything through it, and closes it at exit, whatever the outcome. Before the handshake it checks that its roster is fresh, catching up through the directory when it is not, and that its roster lists the coordinator as an active node that may route. Nothing of a session is written to disk. A coordinator restarted while a command runs costs one new handshake: it answers the next request `session_unknown`, and the command sends the request again once in a new session. A `close` the coordinator answers with, once the session was idle too long, reached its maximum age or the roster changed under it, has the request sent again once in the same way, as does a request frame the coordinator refuses or an answer that does not open ([session.md](spec/session.md#the-client)). What is sent again is the same bytes, so a signed request is never carried out twice. A read sent again may run twice, which changes nothing but is charged to the request budget twice. A request sent again and then refused, `replayed` or for any reason but `roster_changed`, may have run the first time, so the command reports `outcome_unknown` (exit code 5). Running the command again signs a new request: a second `submit` queues a second job. `tui` opens one for each tool call ([tui.md](tui.md#starting-it)), and `tui credentials` opens none.

Each session opened shows the coordinator's clock against this one's ([time.md](spec/time.md#sessions)). When the offset is further than `--clock-offset-warning-seconds`, 5 by default, 2 to 120, the command warns on standard error, once for each session it opens, since every signed request carries its time and verifiers refuse those too far from their own (`tui` shows it in its status line):

```text
cerebryte: clock_offset: the coordinator's clock is <n> s from this one (bound <b> s), more than <w> s; check both clocks
```

## Clock resets

`cerebryte` signs no clock reset: a reset is the fleet authority's, signed as a roster is, and replaces the mark a clock that ran ahead left in the future on one node ([time.md](spec/time.md#reset)). Two other tools carry one, as [Operations](operations.md#recovering-a-mark-in-the-future) describes:

| Command | Does |
|---|---|
| `cerebryte-dev clock reset --dir <fleet> --node <id> --replaces <mark> --reason <why> --output <file>` | Development fleets only. Signs a reset with the development key, under the newest signed roster in the fleet directory, for a node it lists, a worker or the coordinator, valid for 300 s; an identity of any other kind keeps no mark and is refused. Never replaces `--output`. `--send` also publishes it with `PUT /nodes/<id>/clock-reset` to the coordinator on this Mac at `--coordinator` and prints the answer, exiting 1 if it is refused. A reason is 1 to 256 printable ASCII characters, and the mark is the node's exactly |
| `cerebryte-worker clock-reset --state-dir <dir> --object <file or ->` | Hands a signed reset to the worker service on that state directory, for a worker no coordinator can relay it to. Checks only that it is a `clock-reset` object, at most 64 KiB (exit code 64 otherwise), leaves it as `clock-reset.object`, and waits up to `--wait-seconds` (60 by default) for the worker to take it up, removing the file once it has applied it or refused it for good: exit code 0 once it has, 1 if it has not, the reset still waiting, or if another handed over is still waiting. A reset still waits when no worker runs on the directory, when the worker cannot read the file (`clock_reset_handoff_unreadable`), or when it refused it for a reason that passes by itself, such as no roster held yet, which it tries again at each check until the reset expires. The worker's log says which, and whether it applied it |

## Node preflight

`cerebryte` runs no preflight: an operator device is not a node, and `cerebryte enroll` checks its clock against the coordinator's instead ([Enrollment](#enrollment)). The node executables check the Mac they run on ([Deployment](deployment.md#check-the-mac-with-preflight)):

| Command | Does |
|---|---|
| `cerebryte-worker preflight [--time-server <host>] [--json]`, and `cerebryte-coordinator preflight` | Checks the macOS version floor, network time, and the clock's offset from a time server, and prints the report. Exit code 1 when a check fails, 0 otherwise, and 64 for a command line it refuses. Network time is checked only under `sudo`, and must be before a node enrolls: only `preflight` can check it ([Deployment](deployment.md#check-the-mac-with-preflight), which also says what to run it from) |
| `cerebryte-worker enroll ... [--time-server <host>] [--accept-clock-risk]`, and `cerebryte-coordinator enroll` | Runs the same checks first and writes the report on standard error. A check that fails stops it with exit code 1, before the bundle is read or anything is created, unless every check that failed is a clock check, `network_time` or `clock_offset`, and `--accept-clock-risk` is given. It then logs `preflight_overridden`, a warning ([operations.md](operations.md#enrollment)), writes `preflight failed (<checks>); going on as --accept-clock-risk asks`, and goes on. A Mac below the version floor is never enrolled. It runs as the node's user, as it must, since it refuses a state directory that user does not own, so it cannot read the network time setting: `network_time` is always `unknown` there, and network time off never stops it |

Each check passes, warns, fails, or is unknown, neither passed nor failed:

| Check | Passes | Warns | Fails | Unknown |
|---|---|---|---|---|
| `macos_version` | macOS 26 or later | | older | |
| `network_time` | on, as `systemsetup -getusingnetworktime` reports it | | off | the setting could not be read: it needs administrator rights, so `preflight` without them does not run systemsetup. Within `enroll`, which runs as the node's user and so always reports it unknown, the message says to check it with `sudo <executable> preflight` |
| `clock_offset` | the clock certainly within `clock_offset_warn_milliseconds` of the server | not certainly within it, or no answer from the server | certainly beyond `clock_offset_refuse_milliseconds`, or too uncertain to show within it | |

The text report is a line for each check, `<check>: <status>: <message>`, then `preflight: <status>`, the most severe status of the checks (`fail`, then `warn`, then `unknown`, then `pass`), with the checks that failed in parentheses.

The limits are the coordinator's, at their defaults: 1 000 and 5 000 ms ([Coordinator settings](operations.md#coordinator-settings)). A vault node's tighter limits are not applied. The clock is measured with `/usr/bin/sntp -t 2 <host>`, which only queries the server: no option that sets the clock is ever given. Without `--time-server` it measures against the server the Mac is set to use (`systemsetup -getnetworktimeserver`, the first it names, which also needs administrator rights), and otherwise against `time.apple.com`. `--time-server` takes a host name or an IP address: 1 to 253 letters, digits, dots, hyphens and colons, starting with a letter, a digit or a colon. Preflight changes no setting.

`--json` prints one object, on one line, with its keys sorted. Every key below is always present, null where it has no value. `schema_version` is raised for any change to the keys or to the values they take; `message` is text for a person, and may change in any release.

| Key | Value |
|---|---|
| `schema_version` | `1` |
| `status` | the report's status, as in the text |
| `checks` | an array of the three checks, in the order above, each an object with `name`, `status` (`pass`, `warn`, `fail` or `unknown`), `message`, and its own keys below |

| Check | Its own keys |
|---|---|
| `macos_version` | `version`, as `26.1.0`; `minimum_major_version`, `26` |
| `network_time` | `setting`: `on`, `off`, or null when it could not be read |
| `clock_offset` | `source`, the server's host; `source_from`: `option`, `system` or `default`; `offset_microseconds`, this Mac's clock less the server's, and `bound_microseconds`, how far the offset may be from that either way, each null when the server gave no answer; `warn_milliseconds` and `refuse_milliseconds`, the limits judged by |

For example, run without `sudo` (wrapped here):

```json
{"checks":[{"message":"macOS 26.1.0, at least 26","minimum_major_version":26,"name":"macos_version","status":"pass","version":"26.1.0"},
{"message":"reading the setting needs administrator rights; rerun with sudo to check it","name":"network_time","setting":null,"status":"unknown"},
{"bound_microseconds":59359,"message":"this Mac's clock is -2.389 ms from time.apple.com's (the default, as this Mac's own time server could not be read), give or take 59.359 ms; within clock_offset_warn_milliseconds, 1000 ms","name":"clock_offset","offset_microseconds":-2389,"refuse_milliseconds":5000,"source":"time.apple.com","source_from":"default","status":"pass","warn_milliseconds":1000}],
"schema_version":1,"status":"unknown"}
```

## Logging

With `--verbose`, the client logs to standard error, one event per line: `<level> <token> <key>=<value> ...`. Without it, only warnings and errors appear. The tokens are in [operations.md](operations.md#client-log). The client never logs a key, a frame's plaintext, a bundle or a fingerprint word.
