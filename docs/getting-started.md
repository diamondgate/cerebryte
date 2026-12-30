# Getting started

How to get from nothing to a built and tested checkout of the engine. For standing up a fleet, continue with [Deployment](deployment.md).

Status: the engine is at its first milestone (M0). What exists today builds, tests and runs a coordinator with its job queue and API, which stores the rosters published to it and delivers them to nodes, a worker agent that claims, verifies and runs the built-in diagnostic task, and the `cerebryte` command-line client, which submits and follows jobs from an operator device over encrypted sessions. Workers, the coordinator and operator devices join a fleet by enrollment, approved for now only by the development tooling's authority, so the only fleet you can set up is an insecure development fleet, whose authority runs on the coordinator's Mac. Workers and operator devices can run there, or on other Macs that reach the coordinator ([below](#reach-the-coordinator-from-another-mac)). This page grows with each milestone.

## Prerequisites

| Requirement | Version | Why |
|---|---|---|
| Mac with Apple silicon | any | The coordinator, worker, model gateway and vault are macOS-only. |
| macOS | 26 or later | Post-quantum Secure Enclave keys (CryptoKit) and the build's deployment target. |
| Swift toolchain | 6.2 or later | Xcode 26 or later from the App Store (recommended), set up as below. The Command Line Tools alone (`xcode-select --install`) can build, but need an extra flag to run the tests, and from M1, the macOS app needs full Xcode. Check with `swift --version`. |
| git | any recent | Clone and contribute. |
| [gitleaks](https://github.com/gitleaks/gitleaks) | 8.30.1 (CI) | Pre-commit secret scanning; installed by `scripts/setup-dev.sh` via Homebrew. |
| [Homebrew](https://brew.sh) | optional | Used by `scripts/setup-dev.sh` to install gitleaks. |
| SQLite | 3.37 or later | The coordinator's queue. macOS ships it; nothing to install. |

`swift-format` ships with the toolchain (`swift format`).

Only the Mac you build on needs Xcode; nodes that only run the engine do not. After installing Xcode, open it once, then select it for command-line builds and accept its license:

```sh
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
```

Linux (optional): the portable targets, the ones Package.swift declares before its `#if os(macOS)` block (`python3 scripts/ci_toolchains.py portable-targets Package.swift` lists them), also build and test on Linux with Swift 6.2+, for example in the `swift:6.2-noble` container image. They need the SQLite development package (SQLite 3.37 or later):

```sh
apt-get install libsqlite3-dev     # Debian and Ubuntu
```

`CerebryteProtocol`'s signatures use [swift-crypto](https://github.com/apple/swift-crypto) 5.2.0 or later, which SwiftPM fetches: it is CryptoKit on macOS and vendored BoringSSL on Linux, so no system crypto packages are needed.

## Clone and build

```sh
git clone https://github.com/diamondgate/cerebryte.git
cd cerebryte
scripts/setup-dev.sh        # only needed if you will commit
swift build
swift test
```

With Xcode selected, plain `swift test` works. With the Command Line Tools alone, `swift build` works, but `swift test` cannot find the Swift Testing macro plugin, which the Command Line Tools install in a subdirectory SwiftPM does not search. Pass its location instead:

```sh
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

The first build downloads Swift package dependencies (pinned in `Package.resolved`) and generates the API code from `Sources/CerebryteAPI/openapi.yaml`.

`swift build` makes a debug build, for development only. Production nodes run a release build, `swift build -c release`, which leaves out the development options ([Operations](operations.md#node-bootstrap-outline)).

### Run one CI test shard

CI runs the macOS tests as four parallel shards, each in a test process of its own, because one process for all of them drains too slowly on a 3-core runner. Shards 1 to 3 share every suite except the real coordinator and worker tests by a hash of the suite name; shard 4 holds those and the partitioner's own tests. The format check, the build and the test list run once, in a job before the shards, which download its products and the list. To reproduce shard 2 of 4:

```sh
swift build --build-tests
swift test list --skip-build > /tmp/tests.txt
scripts/test_shard.py --total 4 --check /tmp/tests.txt       # every test is in exactly one shard
swift test --skip-build --filter "$(scripts/test_shard.py --total 4 --index 2 /tmp/tests.txt)"
```

CI runs Swift 6.3, which runs all targets in one test process; a local Xcode run uses one process per target and does not show the load CI sees. A CI shard does not call `swift test`, which would first plan the package again, but runs the test bundle through SwiftPM's testing helper, the program `swift test` itself runs for Swift Testing, with the same filter; both run the same tests. For the same process layout, run the shard with that toolchain: `scripts/ci-toolchains.sh macos-test --shard 2/4` does all of the above with it, through the testing helper as CI does, and on the last shard also the format check and the partitioner's tests ([Contributing](../CONTRIBUTING.md#matching-cis-toolchains)). The partitioner's own tests run with `python3 -m unittest discover -s scripts -p '*_test.py'`.

CI runs the Linux tests the same way, as four shards of the portable targets after one build; shard 4 holds the coordinator's tests. To reproduce shard 2 of 4, run this on Linux, in the `swift:6.2-noble` image that `.github/workflows/swift.yml` pins, with the SQLite development package installed. The image may lack Python, so the second block can run on the host, on the same `tests.txt`:

```sh
swift build --build-tests -Xcc -O2
swift test list --skip-build -Xcc -O2 > tests.txt
```

```sh
scripts/test_shard.py --total 4 --check tests.txt            # every test is in exactly one shard
scripts/test_shard.py --total 4 --index 2 tests.txt          # prints the filter
```

```sh
swift test --skip-build -Xcc -O2 --filter '<the printed filter>'
```

## Run the coordinator

The coordinator keeps its queue in a state directory you create, owned by you and closed to everyone else. It also needs the fleet's trust file there before it starts. Until the vault and its console exist, create an **insecure development fleet**, whose rosters are signed by a development key alone, with `cerebryte-dev` (macOS only, never part of a release):

```sh
mkdir -m 700 "$HOME/cerebryte-state"
swift run cerebryte-dev fleet init --dir "$HOME/cerebryte-dev-fleet" --coordinator-state-dir "$HOME/cerebryte-state"
```

This writes, in `$HOME/cerebryte-dev-fleet`, the development key (mode 0600), roster version 1 as an editable document (`roster-1.json`) and signed (`roster-1.cbo`), and a checkpoint for it (`checkpoint-1.cbo`, valid 10 minutes), and writes `fleet-trust.json` into the state directory. Roster 1 holds the built-in `worker`, `coordinator` and `operator-submit` roles and no identity yet: the coordinator, the workers and operator devices join by enrollment (below). If any of them exists already, or either directory exists but is open to anyone else, it writes nothing; if a later step fails, it removes what it wrote, so it can simply be run again. Then start the coordinator and publish the roster and its checkpoint:

```sh
swift run cerebryte-coordinator --state-dir "$HOME/cerebryte-state"   # listens on 127.0.0.1:23732 (CEREB on a phone keypad)
curl http://127.0.0.1:23732/health          # returns {"status": "ok", "version": "..."}, the engine's version
curl -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
  --data-binary @"$HOME/cerebryte-dev-fleet/roster-1.cbo" http://127.0.0.1:23732/roster
curl -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
  --data-binary @"$HOME/cerebryte-dev-fleet/checkpoint-1.cbo" http://127.0.0.1:23732/roster/checkpoint
```

Each answers with the coordinator's roster state. The coordinator keeps what it accepted: after a restart it logs `roster_loaded` with the same version. To change the roster, copy the document to `roster-2.json` and edit it: raise `version`, and set `previous_hash` to the current roster's `content_hash` as base64 (`echo <content_hash> | xxd -r -p | base64`). Then sign it as the successor, sign a checkpoint for it, and publish both the same way:

```sh
F="$HOME/cerebryte-dev-fleet"
swift run cerebryte-dev roster sign --dir "$F" --document "$F/roster-2.json" --previous "$F/roster-1.cbo" \
  --output "$F/roster-2.cbo"
swift run cerebryte-dev checkpoint sign --dir "$F" --roster "$F/roster-2.cbo" --output "$F/checkpoint-2.cbo"
```

When the roster names a relay, `roster sign` also writes its relay admission record ([below](#sign-relay-admission-records)). A checkpoint is valid for 10 minutes after signing, so sign it just before publishing it. Without a current checkpoint, the coordinator logs `roster_stale` warnings; it still serves requests.

The coordinator listens on the loopback address by default. `--host` takes another address of this Mac, written out: another loopback address, such as `::1`, or one beyond loopback, for other Macs to reach it ([below](#reach-the-coordinator-from-another-mac)). `--port` takes another port. The state directory's rules, the trust file and restoring from a snapshot are in [Operations](operations.md#coordinator-state).

To let a scraper on this Mac read the coordinator's metrics, start it with `--metrics-listen`, a loopback address and port. On its first start with it, the coordinator writes a token to `metrics-scrape-token` in the state directory, mode 0600, and every scrape must present it. The header is read from a file descriptor here, so the token appears in no process listing:

```sh
swift run cerebryte-coordinator --state-dir "$HOME/cerebryte-state" --metrics-listen 127.0.0.1:9464
curl -sS -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$HOME/cerebryte-state/metrics-scrape-token")") \
  http://127.0.0.1:9464/metrics
```

Without the token it answers 401 `scrape_token_required`, whatever is asked ([Operations](operations.md#scraping-the-metrics)).

The job API is described by `Sources/CerebryteAPI/openapi.yaml` and specified in [the job queue](spec/job-queue.md). Until a roster is published, every job endpoint answers HTTP 503 `roster_unavailable`. Job requests must be signed by identities in the roster: an enrolled operator device sends them with `cerebryte` ([below](#use-the-fleet-from-an-operator-device)).

### Sign relay admission records

A roster that names a relay, in its `relay` record ([roster.md](spec/roster.md#relay)), needs a relay admission record as well: the list of the identities the relay admits ([relay.md](spec/relay.md#admission)). In production the vault signs one with every roster and every hour ([vault.md](vault.md#epochs-and-journal)); in a development fleet the development key signs it. Sign one for the newest roster in the fleet directory, and publish it after that roster:

```sh
swift run cerebryte-dev relay admission sign --dir "$F" --send
```

The record lists the identities the roster marks for the relay that are active and unexpired now, is addressed to `relay:<id>` of the roster's `relay` record, and is valid for an hour (`--lifetime`, 1 to 86 400 s). `--roster` signs one for another signed roster, which must verify in the fleet directory as the successor of the roster before it. A roster another key signed, a production roster among them, is refused, and so is a roster that names no relay (`no_relay`). The record is written to `relay-admission-<version>-<issued at>.cbo` in the fleet directory, and to `--output` as well when it is given, and no file is ever replaced. While that file exists, signing again is refused, with `--output` or without: another record of the same roster signed in the same second is `admission_conflict`. `--send` publishes it with `PUT /relay/admission` to the coordinator on this Mac and prints the coordinator's answer, the record it holds. A record refused `verification_busy` is sent again as the same bytes, up to three times. A record that is not published is named on standard error with what to do next. After a refusal of the moment (a 5xx, such as `verification_busy`, `store_unavailable`, `roster_unavailable` or `roster_stale`), or when the coordinator could not be reached, it prints the curl command that sends the same file again. After any other refusal, such as `roster_not_current`, `expired`, `admission_conflict` or `stale_admission`, the same bytes would be refused again, so it says so and suggests `cerebryte-dev relay admission sign --send` instead, which signs a new record of the newest roster. A record signed in a later second is a new record. A coordinator that adopts a newer roster drops the record it held, and while its roster names a relay and it holds no unexpired record, it raises `relay_admission_stale`, after a 120 s wait from the first such roster ([relay.md](spec/relay.md#the-coordinator)). So sign a record with each roster that names a relay, and a fresh one before the last expires.

Every command that writes a roster, `roster sign`, `enrollment approve` and `fleet set-status`, does this itself. When the roster it writes names a relay, it also writes that roster's record, issued as the roster is signed, and it writes nothing if the record's file exists already. `roster sign` sends nothing: publish its record after the roster and its checkpoint, with curl as above. With `--send`, `fleet set-status` publishes the record after the roster and its checkpoint, and `enrollment approve` publishes it last, after the response, so that a refused record leaves the device's enrollment whole. Each object refused `verification_busy` is sent again as the same bytes, up to three times. A refusal of anything before the record stops there; once the roster is adopted, the record is then named as not published, with the curl command that sends it. A record not published is named, with what to do next, as for `relay admission sign`. An approval stopped partway writes the record it decided when it is finished.

## Enroll the coordinator

The coordinator enrolls too, as a node of its own bound to the built-in `coordinator` role, under an id that is not a worker's ([enrollment.md](spec/enrollment.md#the-coordinator)). Encrypted sessions need its identity: until it is enrolled, every session operation answers `session_unavailable`, so no worker or operator device can reach it but to enroll. Until it is enrolled it logs `awaiting_enrollment` at start and serves as above. Each enrollment goes through the development fleet's authority: with the coordinator running, publish the authority's prekey once; it is renewed by the commands below when it has less than a day left:

```sh
F="$HOME/cerebryte-dev-fleet"
swift run cerebryte-dev enrollment prekey --dir "$F" --send
```

`--send` hands each signed object to the coordinator and fails the command on any refusal but one. While the coordinator runs as many signature checks as it allows, it refuses an object 503 `verification_busy` before checking it, and `--send` sends the same bytes again, up to three times, after the `Retry-After` the refusal gives, from one second to five ([Operations](operations.md#the-cap-on-verifications)).

Then issue a token for the coordinator and hand the bundle to it, on its own state directory. Give every device a random id: `enrollment random-id` prints one, alone on standard output, so that the shell keeps it and gives the same id to the token and to the device's `enroll`, and the bundle can be piped from one to the other. A roster id is readable by others: session hellos show it to anyone who can see them, such as a relay, and the rosters, which travel in the clear outside a session, show it to anyone who can see a direct connection's traffic, with each identity's owner, device class, labels and roles ([session.md](spec/session.md)). So keep anything you would not show there out of all of them. An id of your own that describes the device, such as `coordinator-1`, is for local development only. `enrollment token` without `--id` also issues the token for a random id, which it shows on standard error, but then the id must be carried to the device by hand.

```sh
coordinator=$(swift run cerebryte-dev enrollment random-id)
swift run cerebryte-dev enrollment token --dir "$F" --id "$coordinator" --role coordinator --send \
  | swift run cerebryte-coordinator enroll --state-dir "$HOME/cerebryte-state" --bundle - --node-id "$coordinator"
```

`enroll` first runs `preflight` and writes its report on standard error, as `cerebryte-worker enroll` does too ([Deployment](deployment.md#check-the-mac-with-preflight)). `enroll` runs as your user, so it cannot read the network time setting: `network_time` is `unknown`, which does not stop it, and only `sudo … preflight` checks it; on a Mac that cannot reach `time.apple.com`, `clock_offset` warns after about 10 s, which does not stop it either. The coordinator service makes its node key, in the Secure Enclave unless `enroll` is given `--software-key`, and sends the request to its own queue; `enroll` then prints the 12 words. Compare and approve them with `enrollment pending` and `enrollment approve`, as for a worker ([Run a worker](#run-a-worker)). The coordinator logs `enrollment_completed` and pins its id in its database, and at every start after that it logs `coordinator_identity` with the id. It holds that identity for good: a bundle handed to it later is refused (`already_enrolled`). The `coordinator` role holds no `node.jobs.run`, so the coordinator is never sent a job.

## Run a worker

A worker keeps its node key, its database and the fleet's trust file in a state directory of its own, under the same rules as the coordinator's ([Operations](operations.md#worker-state)). It joins the fleet by enrollment ([worker.md](spec/worker.md#enrollment)): the development fleet's authority issues a single-use token, the worker sends a request through the coordinator, and you approve it once the words on both sides match. It then sends its heartbeats and reports in an encrypted session with the coordinator ([worker.md](spec/worker.md#sessions)), so enroll the coordinator first (above): until it is, the worker enrolls, then logs `coordinator_request_failed` and waits.

Start the worker on a new, empty state directory. Not yet enrolled, it logs `awaiting_enrollment` and waits:

```sh
mkdir -m 700 "$HOME/cerebryte-worker"
swift run cerebryte-worker run --state-dir "$HOME/cerebryte-worker"
```

In another terminal, issue a token for the node and hand its bundle to the worker. `enrollment token` binds the node to the built-in `worker` role, with its labels and capacity caps (by default 64 GiB and 16 cores), announces the token to the coordinator with `--send`, and prints the bundle as the only line on standard output. The bundle is a secret until used and valid for 10 minutes. The authority never writes it to a file, so pipe it straight to `enroll`, which keeps it in the worker's state directory (`enrollment-bundle.json`, mode 0600) only until the worker has made its request:

```sh
node=$(swift run cerebryte-dev enrollment random-id)
swift run cerebryte-dev enrollment token --dir "$F" --id "$node" --label macos --send \
  | swift run cerebryte-worker enroll --state-dir "$HOME/cerebryte-worker" --bundle - --node-id "$node"
```

The worker makes its node key in the Mac's Secure Enclave, unless `enroll` is given `--software-key` (needed on a Mac without one, such as a virtual machine), and reports the request as confirmed remotely, unless given `--confirmed-at-console`. `enroll` prints 12 words in four groups once the coordinator holds the request. Show the request at the authority:

```sh
swift run cerebryte-dev enrollment pending --dir "$F" --send
```

It lists each request with what it asks for and the first six words. If they are the first six `enroll` printed, approve it, typing the last six when asked; a request is refused after three wrong attempts:

```sh
swift run cerebryte-dev enrollment approve --dir "$F" --request <request id> --send
```

Approval writes the next roster, which lists the node, its checkpoint and the response, and publishes them in that order. The worker adopts the response: it logs `roster_adopted` with `source` `enrollment` and `enrollment_completed`, writes `fleet-trust.json` and starts. `enrollment deny --request <request id>` refuses a request instead. No answer is sent: the worker ends its enrollment (`request_not_held` or `enrollment_expired`) once the coordinator no longer holds the request or its window has passed. Without `--send`, these commands write the files and you publish them with `curl` (`PUT /enrollment/authority`, `PUT /enrollment/tokens/<token id>`, `PUT /roster`, `PUT /roster/checkpoint`, `PUT /enrollment/requests/<request id>/response`); `pending` then lists only the requests already taken in. The authority's ledger and record live in the fleet directory ([Operations](operations.md#enrollment)).

It then logs `worker_started` with its capacity net of the [system reserve](scheduling.md#reserves), `roster_adopted` with `source` `directory` or `heartbeat` for each later roster it takes from the coordinator, `session_opened` once each of its two sessions with the coordinator opens, with `session` `control` for its heartbeats, starts, results, prekeys and reports and `claim` for its claims ([worker.md](spec/worker.md#sessions)), and `prekey_created` and `prekey_published`: its first prekey, which submitters seal jobs to ([worker.md](spec/worker.md#prekeys)). It keeps the private prekey in `prekeys/` in its state directory. It claims work, and opens its sessions, only while it holds a checkpoint for its roster within a day, and adopts a checkpoint only while it is valid: if the worker starts more than 10 minutes after the checkpoint was published, sign and publish a new one. The worker reaches the coordinator at `http://127.0.0.1:23732` unless given `--coordinator`, which takes an IP address: one of this Mac's, or the one address the coordinator listens on beyond loopback. It stops on Ctrl-C or SIGTERM; what it was running is settled when it starts again ([worker.md](spec/worker.md#restarts)).

The worker counts what it does in metrics of its own, and sends them to the coordinator every minute, signed ([Operations](operations.md#worker-metrics)). To let a scraper on this Mac read them from the worker itself, start it with `--metrics-listen` on a port of its own; it writes its own token to `metrics-scrape-token` in its state directory:

```sh
swift run cerebryte-worker run --state-dir "$HOME/cerebryte-worker" --metrics-listen 127.0.0.1:9465
curl -sS -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$HOME/cerebryte-worker/metrics-scrape-token")") \
  http://127.0.0.1:9465/metrics
```

It answers whether or not the coordinator does. Scrape the workers or the coordinator, not both: the coordinator's text carries the workers' series too, unless it was started with `--metrics-export-node-reports off`.

## Use the fleet from an operator device

An operator's Mac joins the fleet as an `operator-device` identity and works with it through `cerebryte` ([cli.md](cli.md)). Every command but `enroll` opens an encrypted session with the coordinator, so enroll the coordinator first (above). The client keeps its key, its database and the fleet's trust file in its own state directory: `~/Library/Application Support/cerebryte` unless given `--state-directory` or `CEREBRYTE_STATE_DIRECTORY` ([Operations](operations.md#client-state)). `enroll` creates it, mode 0700. Every command but `enroll` reaches the coordinator at `http://127.0.0.1:23732` unless given `--coordinator`, which takes an IP address, as the worker's does. `enroll` sends to the address the bundle names instead, unless given `--coordinator`, and says on standard error where it sends ([cli.md](cli.md#enrollment)). Resumed, it sends to the address it saved with its request; that file must be owner-only and no symbolic link, or `enroll` stops as `state_directory_unusable` (exit code 4). `enrollment token` writes its own `--coordinator`, by default `http://127.0.0.1:23732`, into the bundle as that address. With `--send` it reaches only a coordinator on this Mac: at a loopback address, or at an address of one of this Mac's own interfaces.

Issue a token for the device and hand its bundle to `enroll`, which, like the worker's, never takes the bundle on the command line. The device's key is made in the Secure Enclave unless `enroll` is given `--software-key`, and the words count as compared remotely unless it is given `--confirmed-at-console`; either keeps the approval under the [ceiling](spec/enrollment.md#ceiling), so hold the `operator-submit` binding to the `routine` tier:

```sh
device=$(swift run cerebryte-dev enrollment random-id)
swift run cerebryte-dev enrollment token --dir "$F" --kind operator-device --id "$device" --tier routine --send \
  | swift run cerebryte enroll --bundle - --id "$device"
```

`enroll` prints the 12 words once the coordinator holds the request, and waits. In another terminal, compare and approve them with `enrollment pending` and `enrollment approve`, as for the worker. `enroll` then adopts the fleet's rosters and prints `Enrolled as <id>, an operator device, at roster version <n>, with relay marks: none.`, with the id in `$device`. Check what the device holds, and that a session opens:

```sh
swift run cerebryte whoami
```

It prints the device's id and kind, how its key is protected, its roster version and checkpoint age, the coordinator's id, and the clock offset from the handshake; it warns on standard error when the two clocks are more than 30 s apart.

Submit a diagnostic job and wait for it. The task waits `--run-seconds`, then reports `--exit-code`:

```sh
swift run cerebryte submit --run-seconds 5 --exit-code 0 --wait
```

`submit` reads the prekey directory inside the session and checks every prekey against the device's own roster chain, verified from the trust file, never on the coordinator's word. It seals the payload to each node whose grant covers the job and whose prekey passes ([sealed boxes](spec/sealed-box.md)), signs the job spec and submits it, and prints the job id, the nodes it sealed to, and any node left out or prekey refused, with the reason. It signs nothing when no node is left (`no_recipients`), since a job is never sent in cleartext. The coordinator offers the job only to the nodes it was sealed to. The worker logs `offer_admitted` and then `attempt_finished` with the outcome: `succeeded` for exit code 0, `failed` otherwise, and `failed` with `max_runtime_exceeded` for a job that runs past `--max-runtime-seconds` (60 s by default). A job whose `--run-seconds` equals its `--max-runtime-seconds` may fail on the limit too, so leave headroom. A job spec is valid for an hour. With `--wait`, `submit` then prints the job as `status` does.

Read the job back, list the device's jobs, show the scheduling policy and the coordinator's metrics:

```sh
swift run cerebryte status <job id>
swift run cerebryte jobs --state succeeded --limit 10
swift run cerebryte policy
swift run cerebryte metrics
```

`status` shows the job's state and attempts, and its result: `verified` only once the worker's signed result checks out against the device's roster, for this job and an attempt the job lists as that worker's, from a node the job was sealed to and allowed to run it, as the device's own record of the spec it signed says; `unverified` with the reason otherwise. The state is the coordinator's word; the verified result is the worker's. `policy` shows each scheduling setting in force with its bounds. `metrics` prints every series the coordinator counts, as Prometheus text, or as JSON with `--json`: the job you submitted shows in `cerebryte_queue_transitions_total`, and, once the worker has reported, in `cerebryte_worker_offers_total` with the node's id, `node="<id>"`. To read the worker's report checked against its own signature rather than on the coordinator's word:

```sh
swift run cerebryte metrics --node "$node" --verify   # in the terminal that drew the node's id
```

Cancel a job (the cancel is valid 5 minutes):

```sh
swift run cerebryte submit --run-seconds 300 --max-runtime-seconds 600
swift run cerebryte cancel <job id>
```

A queued or offered job is canceled at once. For a running one, the coordinator relays the cancel with the worker's next heartbeat reply; the worker checks it was signed by the job's submitter, stops the task and reports it `canceled`. `cerebryte status` then shows it.

Each command exits 0 when done, 1 when refused (with the reason on standard error), 2 for a usage error, 3 when the coordinator cannot be reached, 4 for a problem with the client's own state or trust, and 5 when a request left but no answer came back, so it may have been carried out ([cli.md](cli.md#exit-codes)). To see the sessions, add `--verbose`. To stop the device from acting, suspend it: `cerebryte-dev fleet set-status --dir "$F" --id "$device" --status suspended --send`. Its next command is refused (`signer_not_active`) until it is set `active` again.

### Talk to the fleet

`cerebryte tui` is a terminal chat that reads the fleet and submits and cancels jobs; changes are approved at a prompt unless a rule of yours allows them ([tui.md](tui.md)). It needs a model credential: an Anthropic API key, or a sign-in with the `ant` command-line tool. It reaches `https://api.anthropic.com`, and its default model requires 30-day data retention on the Anthropic account, unless your organization qualifies to use it with zero data retention ([what leaves the Mac](tui.md#what-leaves-the-mac)).

Store an API key in the login keychain (it is read from a prompt that does not echo), then start:

```sh
swift run cerebryte tui credentials set anthropic
swift run cerebryte tui
```

With an `ant` sign-in or `ANTHROPIC_API_KEY` set, skip the first command ([order](tui.md#credentials)). After each rebuild, macOS asks again to allow access to the stored key.

## Reach the coordinator from another Mac

Above, everything reaches the coordinator over loopback, on its own Mac. To run a worker or an operator device on another Mac, start the coordinator on one address of its Mac instead, written out, here `192.0.2.10` (use one of your Mac's own):

```sh
swift run cerebryte-coordinator --state-dir "$HOME/cerebryte-state" --host 192.0.2.10
```

It logs `listener_started` with `scope` `direct`, and listens there alone: nothing reaches it over loopback now. A name such as `localhost`, a wildcard such as `0.0.0.0` and a zone id are refused ([Operations](operations.md#coordinator-settings)). It answers exactly what it answers on loopback: sessions are required on either. Give the address to everything else. The development tooling on the coordinator's Mac sends to it with `--coordinator http://192.0.2.10:23732`, and a token issued that way names it in its bundle, so the device's `enroll` sends there. A worker on another Mac runs with `--coordinator http://192.0.2.10:23732`, and `cerebryte` there takes the same `--coordinator`. Carry each bundle to the other Mac yourself, as the secret it is, within its 10 minutes, and hand it to `enroll` there on standard input. Allowing the connections through the firewall, a fixed address for the coordinator's Mac, and what someone on the network can and cannot do are in [Deployment](deployment.md#the-coordinators-address).

## Repository layout

| Path | Contents |
|---|---|
| `Sources/CerebryteCore` | Shared types. Linux-portable. |
| `Sources/CerebryteProtocol` | Signed objects, envelope and roster. Linux-portable. |
| `Sources/CerebryteAPI` | The OpenAPI spec (source of truth) and generated types, server stubs and client. Linux-portable. |
| `Sources/CerebryteLocalAPI` | The node-local OpenAPI document, the metrics scrape, and its generated types and server stubs. Linux-portable. |
| `Sources/CerebryteGatewayAPI` | The model gateway's OpenAPI document and its generated types, server stubs and client. Linux-portable. |
| `Sources/CSQLite` | Module map for the system SQLite library. |
| `Sources/CerebryteStorage` | SQLite wrapper, migrations, snapshots, the persistent replay store, the roster chain and the fleet trust file. Linux-portable. |
| `Sources/CerebryteJobs` | The job objects and their rules, shared by the coordinator and the worker. Linux-portable. |
| `Sources/CerebryteSession` | Encrypted sessions: the signed handshake, the two HPKE contexts and the frames. Linux-portable. |
| `Sources/CerebryteQueue` | The job queue: state machine, placement, fencing. Linux-portable. |
| `Sources/CerebryteMetrics` | The metric registry, its closed catalog and the JSON and Prometheus text encoders. Linux-portable. |
| `Sources/CerebryteScrape` | The metrics scrape listener: its loopback address, its token file and its answers. Linux-portable. |
| `Sources/CerebryteSessionServer` | The responder's side of sessions, shared by every process that answers them: the session table, its settings, alarms and close reasons, each identity's budgets, the cap on checks of signatures nothing has authenticated yet, the origin a request arrived from, and the alert sink. Linux-portable. |
| `Sources/CerebryteCoordinator` | Coordinator API handlers and server. Linux-portable. |
| `Sources/CerebrytePreflight` | A node's preflight: the macOS version floor, network time and the clock's offset from a time server, judged against the coordinator's limits. Linux-portable; the programs it reads them with run on macOS only. |
| `Sources/cerebryte-coordinator` | Coordinator executable. macOS only. |
| `Sources/CerebryteTestSupport` | Throwaway test fleets, clocks and fixtures, for tests only. |
| `Sources/CerebryteDeviceEnrollment` | The device's side of enrollment, shared by the worker and the coordinator: the steps from bundle to adoption, and the node key. macOS only. |
| `Sources/CerebryteWorker`, `Sources/cerebryte-worker` | Worker agent library and executable. macOS only. |
| `Sources/CerebryteSessionClient` | The initiator's side of a session with the coordinator, shared by every process that opens one: the session, the carriers that reach the coordinator, the roster it is checked against, and the API's generated client carried inside it. macOS only. |
| `Sources/CerebryteFleetModel` | The conversational client's model transport through the fleet's model gateway: each provider request a signed start, sent again as the same bytes while its outcome is unknown, its reply read back as the provider's stream, over sessions it is handed ([gateway.md](spec/gateway.md#model-requests)). Linux-portable. |
| `Sources/CerebryteGateway`, `Sources/cerebryte-gateway` | The model gateway's library and executable: a node of its own that answers routed sessions, for development fleets only: its enrollment and identity, its roster through its own session with the coordinator, its clock guard, its session table and its API's operations ([gateway.md](spec/gateway.md)). macOS only. |
| `Sources/CerebryteClient` | The client's side: its state and roster, enrollment as an operator device, sealing and signing job requests, and checking results. macOS only. |
| `Sources/cerebryte` | The `cerebryte` CLI ([cli.md](cli.md)). macOS only. |
| `Sources/cerebryte-dev` | Insecure development tooling that plays a development fleet's authority: create the fleet, issue enrollment tokens and approve enrollments, set identities' status, and sign rosters, checkpoints and relay admission records with its development key, sending them on request to a coordinator on its own Mac, at a loopback address or an address of one of its interfaces. macOS only; never a release product. |
| `Sources/cerebryte-own-group` | Test tooling, built and tested, never a product: runs a program in a process group of its own, as the same process, for the child-process tests' sleepers. macOS only. |
| `Tests/` | Swift Testing suites, one per target. |
| `scripts/` | `setup-dev.sh`, the one-time setup for committing, and `clock-reset-check.sh`, a local end-to-end check of clock resets, and of a running worker's clock stepped, on real processes, for development only ([Operations](operations.md#checking-clock-resets-end-to-end)). |
| `docs/` | Design reference, this guide and the deployment guide. `docs/spec/` holds the wire-format specifications. |
| `spec/vectors/` | Language-neutral JSON test vectors for the wire formats, loaded by the Swift tests. |
