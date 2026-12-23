#!/usr/bin/env python3
"""Decides what to do after one attempt of the gitleaks action in .github/workflows/gitleaks.yml.

The action fails the same way for a finding and for a GitHub outage (for example a 503 while it lists the pull
request's commits or downloads gitleaks). It always writes results.sarif once gitleaks itself has run, and never
before, so a failed attempt with no report means the scan did not start and is worth retrying. A failed attempt
with a report is a finding (or a gitleaks error) and is never retried.

Usage:
  scripts/gitleaks_gate.py --outcome <success|failure> --report results.sarif [--final]

Writes `retry=true|false` to $GITHUB_OUTPUT and exits non-zero when the job must fail now.
"""

import argparse
import os
import sys

CLEAN = "clean"
FINDING = "finding"
UNAVAILABLE = "unavailable"


def classify(outcome, report_exists):
    if outcome == "success":
        return CLEAN
    return FINDING if report_exists else UNAVAILABLE


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--outcome", required=True)
    parser.add_argument("--report", required=True)
    parser.add_argument("--final", action="store_true", help="the last attempt: do not ask for another")
    args = parser.parse_args(argv)

    verdict = classify(args.outcome, os.path.exists(args.report))
    retry = verdict == UNAVAILABLE and not args.final

    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a") as handle:
            handle.write(f"retry={str(retry).lower()}\n")

    if verdict == FINDING:
        print("::error::gitleaks ran and failed. This is a finding or a gitleaks error, not an outage; "
              "see the job summary. Not retrying.")
        return 1
    if verdict == UNAVAILABLE and args.final:
        print("::error::The gitleaks scan could not run: GitHub was unavailable on every attempt. "
              "Nothing was scanned. This is an outage, not a finding; re-run the job.")
        return 1
    if retry:
        print("::warning::The gitleaks scan did not start, most likely a transient GitHub failure. Retrying.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
