#!/usr/bin/env bash
# One-time (idempotent) setup for a clone of cerebryte: installs gitleaks and enables the repo's git hooks.
set -euo pipefail

repo_root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

if ! command -v gitleaks >/dev/null 2>&1; then
  if ! command -v brew >/dev/null 2>&1; then
    echo "setup-dev: install gitleaks (https://github.com/gitleaks/gitleaks#installing), then re-run this script." >&2
    exit 1
  fi
  brew install gitleaks
fi

git -C "$repo_root" config core.hooksPath .githooks
echo "setup-dev: gitleaks $(gitleaks version) installed; git hooks enabled from .githooks/"
