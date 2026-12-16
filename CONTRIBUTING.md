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
- **Tests first** where practical, with [Swift Testing](https://developer.apple.com/documentation/testing). Secure Enclave tests are tagged and run on real hardware only.
- **Format:** `swift format lint --strict --recursive Sources Tests Package.swift` must pass (config in `.swift-format`). `swift format format --in-place --recursive Sources Tests Package.swift` fixes most issues.
- **Warnings are errors** in our targets.
- **Portability:** `CerebryteCore`, `CerebryteProtocol`, `CerebryteAPI`, `CerebryteStorage`, `CerebryteQueue` and `CerebryteCoordinator` must build and test on Linux. Apple-only frameworks belong in the macOS-only targets.
- **State changes go through the API.** Database schema changes are new numbered migrations, never edits to applied ones (their checksums are verified). Job state changes go through the single transition function and are logged.
- **Dependencies:** prefer the standard library and existing dependencies. New packages need a reason in the pull request.
- **Docs:** a change that adds a build or runtime requirement, or changes setup or deployment, updates [Getting started](docs/getting-started.md) or [Deployment](docs/deployment.md) in the same pull request.
- **Diagrams** are Mermaid, kept narrow: GitHub draws pan and zoom controls over the right-hand edge of a wide diagram. Lay chains of more than three boxes out top-down (`flowchart TD`), and break long labels with `<br/>`. Sequence diagrams stretch to the full width, so give them side margin: `%%{init: {"sequence": {"diagramMarginX": 160}}}%%`. Check the rendered page before merging.
- **Commits:** [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `chore:` …), imperative mood.
- **Never commit secrets**, credentials or real fleet configuration.

## Security issues

Do not open a public issue for a vulnerability. Use GitHub's private vulnerability reporting on this repository.
