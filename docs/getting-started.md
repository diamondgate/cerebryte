# Getting started

How to get from nothing to a built and tested checkout of the engine. For standing up a fleet, continue with [Deployment](deployment.md).

Status: the engine is at its first milestone (M0). What exists today builds, tests and runs a coordinator with its job queue and API, which stores the rosters published to it and delivers them to nodes, and a worker agent that claims, verifies and runs the built-in diagnostic task. Workers and the coordinator join a fleet by enrollment, approved for now only by the development tooling's authority, so the only fleet you can set up is an insecure development fleet. This page grows with each milestone.

## Prerequisites

| Requirement | Version | Why |
|---|---|---|
| Mac with Apple silicon | any | The coordinator, worker and vault are macOS-only. |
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

Linux (optional): the portable targets (`CerebryteCore`, `CerebryteProtocol`, `CerebryteAPI`, `CerebryteStorage`, `CerebryteJobs`, `CerebryteQueue`, `CerebryteCoordinator`) also build and test on Linux with Swift 6.2+, for example in the `swift:6.2-noble` container image. They need the SQLite development package (SQLite 3.37 or later):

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

## Run the coordinator

The coordinator keeps its queue in a state directory you create, owned by you and closed to everyone else. It also needs the fleet's trust file there before it starts. Until the vault and its console exist, create an **insecure development fleet**, whose rosters are signed by a development key alone, with `cerebryte-dev` (macOS only, never part of a release):

```sh
mkdir -m 700 "$HOME/cerebryte-state"
swift run cerebryte-dev fleet init --dir "$HOME/cerebryte-dev-fleet" --coordinator-state-dir "$HOME/cerebryte-state"
```

This writes, in `$HOME/cerebryte-dev-fleet`, the development key (mode 0600), roster version 1 as an editable document (`roster-1.json`) and signed (`roster-1.cbo`), and a checkpoint for it (`checkpoint-1.cbo`, valid 10 minutes), and writes `fleet-trust.json` into the state directory. Roster 1 holds the built-in `worker`, `coordinator` and `operator-submit` roles and a development submitter, `operator-1`, which may submit and cancel only `cerebryte.diagnostic` jobs, and read them and the scheduling policy inside a session; its key is created beside the development key (`operator-1-key`, mode 0600). If any of them exists already, or either directory exists but is open to anyone else, it writes nothing; if a later step fails, it removes what it wrote, so it can simply be run again. Then start the coordinator and publish the roster and its checkpoint:

```sh
swift run cerebryte-coordinator --state-dir "$HOME/cerebryte-state"   # listens on 127.0.0.1:23732 (CEREB on a phone keypad)
curl http://127.0.0.1:23732/health          # returns {"status": "ok", "version": "0.1.0-dev"}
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

A checkpoint is valid for 10 minutes after signing, so sign it just before publishing it. Without a current checkpoint, the coordinator logs `roster_stale` warnings; it still serves requests.

The coordinator listens on the loopback address by default, and on loopback only: `--host` takes another loopback address, such as `::1`, and `--port` another port. The state directory's rules, the trust file and restoring from a snapshot are in [Operations](operations.md#coordinator-state).

The job API is described by `Sources/CerebryteAPI/openapi.yaml` and specified in [the job queue](spec/job-queue.md). Until a roster is published, every job endpoint answers HTTP 503 `roster_unavailable`. Job requests must be signed by identities in the roster; the tests exercise them with a generated throwaway fleet.

## Run a worker

A worker keeps its node key, its database and the fleet's trust file in a state directory of its own, under the same rules as the coordinator's ([Operations](operations.md#worker-state)). It joins the fleet by enrollment ([worker.md](spec/worker.md#enrollment)): the development fleet's authority issues a single-use token, the worker sends a request through the coordinator, and you approve it once the words on both sides match. With the coordinator above running, publish the authority's prekey once; it is renewed by the commands below when it has less than a day left:

```sh
F="$HOME/cerebryte-dev-fleet"
swift run cerebryte-dev enrollment prekey --dir "$F" --send
```

Start the worker on a new, empty state directory. Not yet enrolled, it logs `awaiting_enrollment` and waits:

```sh
mkdir -m 700 "$HOME/cerebryte-worker"
swift run cerebryte-worker run --state-dir "$HOME/cerebryte-worker"
```

In another terminal, issue a token for the node and hand its bundle to the worker. `enrollment token` binds the node to the built-in `worker` role, with its labels and capacity caps (by default 64 GiB and 16 cores), announces the token to the coordinator with `--send`, and prints the bundle as the only line on standard output. The bundle is a secret until used and valid for 10 minutes. The authority never writes it to a file, so pipe it straight to `enroll`, which keeps it in the worker's state directory (`enrollment-bundle.json`, mode 0600) only until the worker has made its request:

```sh
swift run cerebryte-dev enrollment token --dir "$F" --id mac-1 --label macos --send \
  | swift run cerebryte-worker enroll --state-dir "$HOME/cerebryte-worker" --bundle - --node-id mac-1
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

It then logs `worker_started` with its capacity net of the [system reserve](scheduling.md#reserves), `roster_adopted` with `source` `heartbeat` for each later roster it takes from the coordinator, and `prekey_created` and `prekey_published`: its first prekey, which submitters seal jobs to ([worker.md](spec/worker.md#prekeys)). It keeps the private prekey in `prekeys/` in its state directory. It claims work only while it holds a checkpoint for its roster, and adopts a checkpoint only while it is valid: if the worker starts more than 10 minutes after the checkpoint was published, sign and publish a new one. The worker reaches the coordinator at `http://127.0.0.1:23732` unless given `--coordinator`, which takes only a loopback address on this Mac. It stops on Ctrl-C or SIGTERM; what it was running is settled when it starts again ([worker.md](spec/worker.md#restarts)).

Every job's payload is sealed to the nodes that may run it ([sealed boxes](spec/sealed-box.md)), so submitting takes two exchanges: read the prekey directory, then sign and submit the job. `--send` makes each exchange with the coordinator on this Mac, printing the answer, and still writes the files; it reaches only a loopback address literal, as the worker does (by default `http://127.0.0.1:23732`, otherwise give `--coordinator`), through no proxy, follows no redirect and keeps nothing between requests. Without it, send the files with `curl` to `POST /directory` and `POST /jobs`.

Read the directory as `operator-1`. The request is valid for 60 s and is accepted once:

```sh
swift run cerebryte-dev directory request --dir "$F" --output "$F/directory-request-1.cbo" \
  --send --reply "$F/directory-1.json"
```

Then sign a diagnostic job and submit it. The task waits `--run-seconds`, then reports `--exit-code`:

```sh
swift run cerebryte-dev job sign --dir "$F" --directory "$F/directory-1.json" \
  --run-seconds 5 --exit-code 0 --output "$F/job-1.cbo" --send
```

`job sign` checks every prekey in the directory against the fleet's signed rosters, verified as a chain from version 1, never on the coordinator's word. It seals the payload to each node whose grant covers the job and whose prekey passes, and prints the job id, the nodes it sealed to, and any node left out or prekey refused, with the reason. It signs nothing when no node is left, since a job is never sent in cleartext, and nothing until the newest signed roster in the fleet directory lists `operator-1` with the key in `operator-1-key`. A directory read before a roster change may be out of date: read it again. The coordinator answers with the job, and offers it only to the nodes it was sealed to. The worker logs `offer_admitted` and then `attempt_finished` with the outcome: `succeeded` for exit code 0, `failed` otherwise, and `failed` with `max_runtime_exceeded` for a job that runs past `--max-runtime-seconds`. A job whose `--run-seconds` equals its `--max-runtime-seconds` may fail on the limit too, so leave headroom. A job spec is valid for an hour. To cancel a job, sign a cancel (valid 5 minutes) and send it:

```sh
swift run cerebryte-dev job cancel --dir "$F" --job-id <job id> --output "$F/cancel-1.cbo"
curl -X POST -H 'Content-Type: application/vnd.cerebryte.signed-object' \
  --data-binary @"$F/cancel-1.cbo" http://127.0.0.1:23732/jobs/<job id>/cancel
```

The coordinator relays the cancel with the worker's next heartbeat reply; the worker checks it was signed by the job's submitter, stops the task and reports it `cancelled`. Reading a job back (`GET /jobs/<job id>`) needs an encrypted session with the enrolled coordinator (below). The coordinator serves sessions, but no command-line client opens one yet, so follow a job in the worker's log and in the coordinator's answers to the requests above.

## Enroll the coordinator

The coordinator enrolls too, as a node of its own bound to the built-in `coordinator` role, under an id that is not a worker's ([enrollment.md](spec/enrollment.md#the-coordinator)). Encrypted sessions need its identity: until it is enrolled, every session operation answers `session_unavailable`. Until it is enrolled it logs `awaiting_enrollment` at start and serves as above. With it running and the authority's prekey published (above), issue a token for it and hand the bundle to the coordinator, on its own state directory:

```sh
swift run cerebryte-dev enrollment token --dir "$F" --id coordinator-1 --role coordinator --send \
  | swift run cerebryte-coordinator enroll --state-dir "$HOME/cerebryte-state" --bundle - --node-id coordinator-1
```

The coordinator service makes its node key, in the Secure Enclave unless `enroll` is given `--software-key`, and sends the request to its own queue; `enroll` then prints the 12 words. Compare and approve them with `enrollment pending` and `enrollment approve`, as for the worker. The coordinator logs `enrollment_completed` and pins its id in its database, and at every start after that it logs `coordinator_identity` with the id. It holds that identity for good: a bundle handed to it later is refused (`already_enrolled`). The `coordinator` role holds no `node.jobs.run`, so the coordinator is never sent a job.

## Repository layout

| Path | Contents |
|---|---|
| `Sources/CerebryteCore` | Shared types. Linux-portable. |
| `Sources/CerebryteProtocol` | Signed objects, envelope and roster. Linux-portable. |
| `Sources/CerebryteAPI` | The OpenAPI spec (source of truth) and generated types, server stubs and client. Linux-portable. |
| `Sources/CSQLite` | Module map for the system SQLite library. |
| `Sources/CerebryteStorage` | SQLite wrapper, migrations, snapshots, the persistent replay store, the roster chain and the fleet trust file. Linux-portable. |
| `Sources/CerebryteJobs` | The job objects and their rules, shared by the coordinator and the worker. Linux-portable. |
| `Sources/CerebryteSession` | Encrypted sessions: the signed handshake, the two HPKE contexts and the frames. Linux-portable. |
| `Sources/CerebryteQueue` | The job queue: state machine, placement, fencing. Linux-portable. |
| `Sources/CerebryteCoordinator` | Coordinator API handlers and server. Linux-portable. |
| `Sources/cerebryte-coordinator` | Coordinator executable. macOS only. |
| `Sources/CerebryteTestSupport` | Throwaway test fleets, clocks and fixtures, for tests only. |
| `Sources/CerebryteDeviceEnrollment` | The device's side of enrollment, shared by the worker and the coordinator: the steps from bundle to adoption, and the node key. macOS only. |
| `Sources/CerebryteWorker`, `Sources/cerebryte-worker` | Worker agent library and executable. macOS only. |
| `Sources/cerebryte` | The `cerebryte` CLI. macOS only. |
| `Sources/cerebryte-dev` | Insecure development tooling: create a development fleet, issue enrollment tokens and approve enrollments as its authority, set identities' status, sign rosters and checkpoints with its development key, read the prekey directory, and sign sealed diagnostic jobs and cancels as a development submitter, sending them to a loopback coordinator on request. macOS only; never a release product. |
| `Tests/` | Swift Testing suites, one per target. |
| `docs/` | Design reference, this guide and the deployment guide. `docs/spec/` holds the wire-format specifications. |
| `spec/vectors/` | Language-neutral JSON test vectors for the wire formats, loaded by the Swift tests. |
