# Getting started

How to get from nothing to a built and tested checkout of the engine. For standing up a fleet, continue with [Deployment](deployment.md).

Status: the engine is at its first milestone (M0). What exists today builds, tests and runs a coordinator with its job queue and API, which stores the rosters published to it and delivers them to nodes. Enrollment does not exist yet, so the only fleet you can set up is an insecure development fleet. This page grows with each milestone.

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

Only the Mac you build on needs Xcode; nodes that only run the engine do not. After installing Xcode, open it once, then select it for command-line builds and accept its licence:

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

The coordinator keeps its queue in a state directory you create, owned by you and closed to everyone else. It also needs the fleet's trust file there before it starts. Until enrollment exists, create an **insecure development fleet**, whose rosters are signed by a development key alone, with `cerebryte-dev` (macOS only, never part of a release):

```sh
mkdir -m 700 "$HOME/cerebryte-state"
swift run cerebryte-dev fleet init --dir "$HOME/cerebryte-dev-fleet" --coordinator-state-dir "$HOME/cerebryte-state"
```

This writes, in `$HOME/cerebryte-dev-fleet`, the development key (mode 0600), roster version 1 as an editable document (`roster-1.json`) and signed (`roster-1.cbo`), and a checkpoint for it (`checkpoint-1.cbo`, valid 10 minutes), and writes `fleet-trust.json` into the state directory. If any of them exists already, or either directory exists but is open to anyone else, it writes nothing; if a later step fails, it removes what it wrote, so it can simply be run again. Then start the coordinator and publish the roster and its checkpoint:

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

The coordinator listens on the loopback address by default. Use `--host` and `--port` to change that. The state directory's rules, the trust file and restoring from a snapshot are in [Operations](operations.md#coordinator-state).

The job API is described by `Sources/CerebryteAPI/openapi.yaml` and specified in [the job queue](spec/job-queue.md). Until a roster is published, every job endpoint answers HTTP 503 `roster_unavailable`. Job requests must be signed by identities in the roster; the tests exercise them with a generated throwaway fleet.

## Repository layout

| Path | Contents |
|---|---|
| `Sources/CerebryteCore` | Shared types. Linux-portable. |
| `Sources/CerebryteProtocol` | Signed objects, envelope and roster. Linux-portable. |
| `Sources/CerebryteAPI` | The OpenAPI spec (source of truth) and generated types, server stubs and client. Linux-portable. |
| `Sources/CSQLite` | Module map for the system SQLite library. |
| `Sources/CerebryteStorage` | SQLite wrapper, migrations, snapshots, the persistent replay store, the roster chain and the fleet trust file. Linux-portable. |
| `Sources/CerebryteJobs` | The job objects and their rules, shared by the coordinator and the worker. Linux-portable. |
| `Sources/CerebryteQueue` | The job queue: state machine, placement, fencing. Linux-portable. |
| `Sources/CerebryteCoordinator` | Coordinator API handlers and server. Linux-portable. |
| `Sources/cerebryte-coordinator` | Coordinator executable. macOS only. |
| `Sources/CerebryteTestSupport` | Throwaway test fleets, clocks and fixtures, for tests only. |
| `Sources/CerebryteWorker`, `Sources/cerebryte-worker` | Worker agent library and executable. macOS only. |
| `Sources/cerebryte` | The `cerebryte` CLI. macOS only. |
| `Sources/cerebryte-dev` | Insecure development tooling: create a development fleet, sign rosters and checkpoints with its development key. macOS only; never a release product. |
| `Tests/` | Swift Testing suites, one per target. |
| `docs/` | Design reference, this guide and the deployment guide. `docs/spec/` holds the wire-format specifications. |
| `spec/vectors/` | Language-neutral JSON test vectors for the wire formats, loaded by the Swift tests. |
