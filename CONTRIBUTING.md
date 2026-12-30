# Contributing to Cerebryte

Thanks for your interest. Cerebryte is in its design and early implementation phase; read [the design reference](docs/README.md) before proposing changes, and open an issue to discuss anything larger than a small fix.

## Set up

Follow [Getting started](docs/getting-started.md) to install the toolchain, clone, build and test. Then run once:

```sh
scripts/setup-dev.sh
```

It installs [gitleaks](https://github.com/gitleaks/gitleaks) and enables the repo's git hooks. The pre-commit hook blocks any commit whose staged changes contain a secret.

When bumping gitleaks, keep the local version and `GITLEAKS_VERSION` in `.github/workflows/gitleaks.yml` in step.

## Matching CI's toolchains

This is optional: the Xcode toolchain from [Getting started](docs/getting-started.md) is fine day to day. CI builds with particular Swift versions, though. It runs the macOS tests with one Swift, in a single test bundle that a busy runner's CPU is shared across, and builds the Linux-portable targets with another. So a test that waits on background work, or code that only one compiler accepts, can pass locally and fail in CI. `scripts/ci-toolchains.sh` builds and tests with CI's versions, read from `.github/workflows/swift.yml`:

```sh
scripts/ci-toolchains.sh check                   # what is installed, and how to install what is not
scripts/ci-toolchains.sh macos-test --shard 2/4  # CI's test shard 2 of 4; without --shard, every test
scripts/ci-toolchains.sh linux-build             # each target Package.swift has on Linux, one at a time
scripts/ci-toolchains.sh default-build           # optional: every target and test, compiled with your own `swift`
```

It needs [swiftly](https://www.swift.org/install/macos/) and the two toolchains, and installs neither: `check` prints the commands for you to run. Both toolchains build against the newest SDK of the macOS version CI runs (a Command Line Tools or Xcode SDK, found by `xcrun` or in their SDK directories), since a newer SDK passes options these compilers do not know. The script passes the SDK as `SDKROOT` and selects each toolchain with `swiftly run`, so your default `swift` and shell profile are untouched. Each toolchain builds in a scratch path of its own under `.build-ci/`, which git ignores; delete it to start again.

`linux-build` compiles with the Linux job's Swift on macOS. It shows what that compiler accepts, not that the code builds or passes on Linux, whose Foundation differs; CI's Linux build and test shards do that. The macOS-only targets are left out: that compiler crashes on some of them.

`default-build` needs neither swiftly nor CI's toolchains. It compiles with the `swift` on your PATH, in `.build-ci/default`, and runs no tests. CI does not run it and no check requires it. Run it after a change if your Swift is newer than CI's: a newer compiler can give up on an expression CI's accept.

## Tests that fail only under load

Some failures show only when the CPU is busy, as on a shared CI runner: a wait that runs out, or a process that outlives its test. `scripts/stress_run.py` runs chosen tests many times, side by side, while processes it starts keep the CPU busy. It runs on macOS only, and exits 2 anywhere else:

```sh
scripts/stress_run.py --filter 'ChildProcess'                                   # the defaults below
scripts/stress_run.py --filter 'quittingKills' --lanes 8 --burners 32 --runs 100
scripts/stress_run.py --filter 'ChildProcess' --swift 'swiftly run swift +6.3.3' # CI's macOS Swift, with SDKROOT set as above
```

| Option | Default | Range | |
|---|---|---|---|
| `--filter` | required | | The tests to run, as for `swift test --filter`. |
| `--lanes` | 4 | 1 to 16 | Test runs side by side. |
| `--burners` | 16 | 0 to 64 | Processes that keep the CPU busy. |
| `--runs` | 16 | 1 to 1000 | Batches. |
| `--time-limit` | 30 | 1 to 240 | Minutes for the whole run, the build included. |
| `--swift` | `swift` | | The command that runs Swift. |

It builds the tests once in `.build-ci/stress`, then runs the test bundle through the toolchain's testing helper, as CI's test shards do, so the load doesn't land on the compiler. Each run's output is kept in `.build-ci/stress/logs`.

After each batch it lists any process the batch started that is still running, and ends it. A process is known by its id and its start time together, never its id alone or its id and command line: under load an id is reused, and a new process with the same command line is not one left running. The script finds a batch's processes by their parents and their process groups, looking every 100 ms. A process that leaves its parent between two looks is still found while it stays in a group the script has seen; one that also leaves for a group of its own is not. At its time limit, and when it finishes, it ends only the processes it started, each checked by its start time first, and says what it ended.

It prints each failed test with its log, and a summary at the end. It exits 0 when every run passed and left nothing running, and 1 when a test failed, a run left a process running, or the time limit came before every run finished.

## Sign your commits off (DCO)

Every commit must carry a [Developer Certificate of Origin](https://developercertificate.org/) sign-off, certifying that you have the right to submit the change under the project's license:

```sh
git commit -s -m "feat: add queue lease expiry"
```

This adds `Signed-off-by: Your Name <you@example.com>`, matching your git author identity. The `dco` check fails any pull request with an unsigned commit; fix it with `git rebase --signoff origin/main` and a force-push to your branch.

## Rules for changes

- **Spec first.** Every API change starts in `Sources/CerebryteAPI/openapi.yaml`. Every operation declares its required permission in `x-cerebryte-authz`; a guard test enforces this.
- **Tests first** where practical, with [Swift Testing](https://developer.apple.com/documentation/testing). Secure Enclave tests are tagged `hardware` and run on real hardware only, when asked for: `CEREBRYTE_HARDWARE_TESTS=1 swift test`. They create keys with no access-control condition, keep them only as blobs in temporary directories, and leave nothing in the keychain. CI and virtual machines skip them.
- **Live model tests** are tagged `live` and run only when asked for: `CEREBRYTE_LIVE_MODEL_TESTS=1 swift test`. Each makes a real, paid call to the Anthropic API with the developer's own `ANTHROPIC_API_KEY` from the environment. They are skipped by default, and CI never runs them.
- **The live preflight test** is tagged `live` too and runs only when asked for: `CEREBRYTE_LIVE_PREFLIGHT_TESTS=1 swift test --filter preflightReadsThisMac`. It runs the real `sntp` against a time server over the network, and `systemsetup` only when run as root; it changes nothing. It is skipped by default, and CI never runs it.
- **CI shards the tests** across four parallel jobs on macOS and four on Linux, which the required checks `macos (format, build, test)` and `linux (portable core)` gather. A shard fails if any test is in none or two of them. Reproduce one as described in [Getting started](docs/getting-started.md#run-one-ci-test-shard).
- **Real-process tests** of how `cerebryte-coordinator serve` and `cerebryte-worker run` hand their settings to the engine start those executables from the products directory, on macOS only, and read back what they log. `swift test` builds them; before `swift test --skip-build`, build with `swift build --build-tests`. A missing executable fails these tests rather than skipping them. The child-process tests start `cerebryte-own-group`, test tooling that is never a product, from there in the same way.
- **CI also runs the storage tests under the address sanitizer**, in `storage (address sanitizer)`. It is advisory, not a required check, but a failure there is a memory error to fix. Reproduce it with `swift test --sanitize=address --scratch-path .build-asan --filter CerebryteStorageTests`.
- **Format:** `swift format lint --strict --recursive Sources Tests Package.swift Plugins` must pass (config in `.swift-format`). `swift format format --in-place --recursive Sources Tests Package.swift Plugins` fixes most issues.
- **Warnings are errors** in our targets.
- **Portability:** `CerebryteCore`, `CerebryteProtocol`, `CerebryteAPI`, `CerebryteStorage`, `CerebryteJobs`, `CerebryteSession`, `CerebryteEnrollment`, `CerebryteQueue`, `CerebryteSessionServer`, `CerebryteCoordinator`, `CerebrytePreflight`, `CerebryteTerminal`, `CerebryteAgent`, `CerebryteFleetModel` and `cerebryte-tool-catalog` must build and test on Linux. Apple-only frameworks belong in the macOS-only targets.
- **State changes go through the API.** Database schema changes are new numbered migrations, never edits to applied ones (their checksums are verified). There is one recorded exception, made before any deployment: see [operations.md](docs/operations.md#going-back-to-an-older-engine). Job state changes go through the single transition function and are logged.
- **Dependencies:** prefer the standard library and existing dependencies. New packages need a reason in the pull request.
- **Docs:** a change that adds a build or runtime requirement, or changes setup or deployment, updates [Getting started](docs/getting-started.md) or [Deployment](docs/deployment.md) in the same pull request.
- **Diagrams** are Mermaid, kept narrow: GitHub draws pan and zoom controls over the right-hand edge of a wide diagram. Lay chains of more than three boxes out top-down (`flowchart TD`), and break long labels with `<br/>`. Sequence diagrams stretch to the full width, so give them side margin: `%%{init: {"sequence": {"diagramMarginX": 160}}}%%`. Check the rendered page before merging.
- **Spelling:** American English, in names, wire values and docs alike. A guard test, and `scripts/spelling_guard.py` on every pull request, fail on the British spellings the engine once used, outside a short list of names others own. Both read their rules from `scripts/spelling-rules.json`.
- **Commits:** [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `chore:` …), imperative mood.
- **Never commit secrets**, credentials or real fleet configuration.

## Releasing

The engine's version is the constant in `Sources/CerebryteCore/CerebryteVersion.swift`, a [SemVer 2.0.0](https://semver.org/spec/v2.0.0.html) version that is never injected at build time. On `main` it ends in `-dev` and names the next release. A release is one pull request of two commits:

```sh
scripts/set-engine-version.sh 0.2.0      # the release commit
git commit -s -am "chore: release 0.2.0"
scripts/set-engine-version.sh 0.2.1-dev  # development of the next one
git commit -s -am "chore: start 0.2.1-dev"
```

Merge it with a merge commit, never squashed, so that the release commit stays on `main` as it is. Then tag the release commit itself, the `chore: release 0.2.0` one, not the merge commit (whose constant ends in `-dev`), and push the tag. These commands tag only if the commit after it on `main` is the `-dev` one:

```sh
git fetch origin
release=$(git log origin/main --no-merges --format='%H %s' |
  awk '$2 == "chore:" && $3 == "release" && $4 == "0.2.0" && NF == 4 { print $1; exit }')
next=$(git log --topo-order --reverse --ancestry-path --format=%s "$release..origin/main" | head -n 1)
[ "$next" = "chore: start 0.2.1-dev" ] &&
  git tag -a v0.2.0 -m "Release 0.2.0" "$release" &&
  git push origin v0.2.0
```

The `version` workflow fails on a `v*` tag that is not `v` followed by the constant at that commit. On a pull request or a push to `main` that changes the constant or the script, it fails when the constant does not end in `-dev`. It is not a required check.

## Issues

Search the open issues first. Use the issue forms (**Bug** or **Enhancement**); they set the type label and the body sections.

**Titles** read `Area: plain sentence`, in sentence case, with no trailing period:

- A bug states the symptom: `Queue: a lapsed held offer is re-offered before its node reports`.
- An enhancement states the outcome: `Workers: verify job specs and cancels against roster grants`.
- A follow-up names its parent: `Authorization (#9): follow-ups` or `… (#9 follow-up)`.

The area is the part of the system the issue is about, such as `Queue`, `Storage`, `Protocol`, `Authorization`, `API`, `Workers`, `CI` or `Docs`.

**Labels.** Every issue carries exactly one type label, plus any that fit:

| Label | Use |
|---|---|
| `bug` | Something isn't working |
| `enhancement` | New or changed behavior |
| `documentation` | Docs only, or a reference or watch item |
| `security` | Remediates a vulnerability or hardens the system (reports go through private reporting, below) |
| `github-actions` | CI workflows |
| `deferred` | Planned but deliberately put off |

**Bodies** open with where the issue came from ("Found during …", "Follow-up from #N"), then:

- **Bug:** What happens (with steps), Expected, Not affected, To investigate.
- **Enhancement:** Today, Plan (a checklist), Checks (how we'll know it works).

Record decisions in the issue as they're made, dated. A pull request that resolves an issue says `Closes #N`; one that only touches it says `Refs #N`.

## Security issues

Do not open a public issue for a vulnerability. Use GitHub's private vulnerability reporting on this repository.
