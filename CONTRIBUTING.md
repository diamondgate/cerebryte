# Contributing to Cerebryte

Thanks for your interest. Cerebryte is in its design and early implementation phase; read [the design reference](docs/README.md) before proposing changes, and open an issue to discuss anything larger than a small fix.

## Set up

Follow [Getting started](docs/getting-started.md) to install the toolchain, clone, build and test. Then run once:

```sh
scripts/setup-dev.sh
```

It installs [gitleaks](https://github.com/gitleaks/gitleaks) and enables the repo's git hooks. The pre-commit hook blocks any commit whose staged changes contain a secret.

When bumping gitleaks, keep the local version and `GITLEAKS_VERSION` in `.github/workflows/gitleaks.yml` in step.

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
- **CI shards the macOS tests** across four parallel jobs, which one required check, `macos (format, build, test)`, gathers. A shard fails if any test is in none or two of them. Reproduce one as described in [Getting started](docs/getting-started.md#run-one-ci-test-shard).
- **Format:** `swift format lint --strict --recursive Sources Tests Package.swift Plugins` must pass (config in `.swift-format`). `swift format format --in-place --recursive Sources Tests Package.swift Plugins` fixes most issues.
- **Warnings are errors** in our targets.
- **Portability:** `CerebryteCore`, `CerebryteProtocol`, `CerebryteAPI`, `CerebryteStorage`, `CerebryteJobs`, `CerebryteSession`, `CerebryteEnrollment`, `CerebryteQueue`, `CerebryteCoordinator`, `CerebryteTerminal`, `CerebryteAgent` and `cerebryte-tool-catalogue` must build and test on Linux. Apple-only frameworks belong in the macOS-only targets.
- **State changes go through the API.** Database schema changes are new numbered migrations, never edits to applied ones (their checksums are verified). Job state changes go through the single transition function and are logged.
- **Dependencies:** prefer the standard library and existing dependencies. New packages need a reason in the pull request.
- **Docs:** a change that adds a build or runtime requirement, or changes setup or deployment, updates [Getting started](docs/getting-started.md) or [Deployment](docs/deployment.md) in the same pull request.
- **Diagrams** are Mermaid, kept narrow: GitHub draws pan and zoom controls over the right-hand edge of a wide diagram. Lay chains of more than three boxes out top-down (`flowchart TD`), and break long labels with `<br/>`. Sequence diagrams stretch to the full width, so give them side margin: `%%{init: {"sequence": {"diagramMarginX": 160}}}%%`. Check the rendered page before merging.
- **Commits:** [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `chore:` …), imperative mood.
- **Never commit secrets**, credentials or real fleet configuration.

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
