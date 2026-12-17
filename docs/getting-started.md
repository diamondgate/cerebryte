# Getting started

How to get from nothing to a built and tested checkout of the engine. For standing up a fleet, continue with [Deployment](deployment.md).

Status: the engine is at its first milestone (M0). What exists today builds, tests and runs a coordinator with its job queue and API; it cannot load a roster yet, so its job endpoints answer `roster_unavailable`. This page grows with each milestone.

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

The coordinator keeps its queue in a state directory you create, owned by you and closed to everyone else:

```sh
mkdir -m 700 "$HOME/cerebryte-state"
swift run cerebryte-coordinator --state-dir "$HOME/cerebryte-state"   # listens on 127.0.0.1:23732 (CEREB on a phone keypad)
curl http://127.0.0.1:23732/health          # returns {"status": "ok", "version": "0.1.0-dev"}
```

The coordinator listens on the loopback address by default. Use `--host` and `--port` to change that. The state directory's rules, and restoring from a snapshot, are in [Operations](operations.md#coordinator-state).

The job API is described by `Sources/CerebryteAPI/openapi.yaml` and specified in [the job queue](spec/job-queue.md). Until roster loading lands, every job endpoint answers HTTP 503 `roster_unavailable`; the tests exercise it with a generated throwaway fleet.

## Repository layout

| Path | Contents |
|---|---|
| `Sources/CerebryteCore` | Shared types. Linux-portable. |
| `Sources/CerebryteProtocol` | Signed objects, envelope and roster. Linux-portable. |
| `Sources/CerebryteAPI` | The OpenAPI spec (source of truth) and generated types, server stubs and client. Linux-portable. |
| `Sources/CSQLite` | Module map for the system SQLite library. |
| `Sources/CerebryteStorage` | SQLite wrapper, migrations, snapshots and the persistent replay store. Linux-portable. |
| `Sources/CerebryteJobs` | The job objects and their rules, shared by the coordinator and the worker. Linux-portable. |
| `Sources/CerebryteQueue` | The job queue: state machine, placement, fencing. Linux-portable. |
| `Sources/CerebryteCoordinator` | Coordinator API handlers and server. Linux-portable. |
| `Sources/cerebryte-coordinator` | Coordinator executable. macOS only. |
| `Sources/CerebryteTestSupport` | Throwaway test fleets, clocks and fixtures, for tests only. |
| `Sources/CerebryteWorker`, `Sources/cerebryte-worker` | Worker agent library and executable. macOS only. |
| `Sources/cerebryte` | The `cerebryte` CLI. macOS only. |
| `Tests/` | Swift Testing suites, one per target. |
| `docs/` | Design reference, this guide and the deployment guide. `docs/spec/` holds the wire-format specifications. |
| `spec/vectors/` | Language-neutral JSON test vectors for the wire formats, loaded by the Swift tests. |
