#!/usr/bin/env python3
"""Reads what scripts/ci-toolchains.sh needs to follow CI: the Swift versions .github/workflows/swift.yml runs,
the macOS SDK they build against, and the targets Package.swift declares on Linux.

Usage:
  scripts/ci_toolchains.py macos-swift WORKFLOW     # the Swift of the macOS shard job's runner, e.g. 6.3.3
  scripts/ci_toolchains.py sdk-major WORKFLOW       # the macOS major version of that runner, e.g. 26
  scripts/ci_toolchains.py linux-swift WORKFLOW     # the Swift of the Linux jobs' image tag, e.g. 6.2
  scripts/ci_toolchains.py installed WANTED < LIST  # the newest Swift in `swiftly list` output matching WANTED
  scripts/ci_toolchains.py sdk MAJOR DIR...         # the newest MacOSX<MAJOR>.x SDK in the directories
  scripts/ci_toolchains.py portable-targets PACKAGE # the targets declared before `#if os(macOS)`, one per line
  scripts/ci_toolchains.py warn-swift-drift WORKFLOW < VERSION  # a ::warning:: if `swift --version` output differs
                                                    # from MACOS_RUNNER_SWIFT; always exits 0

Each prints its answer, or a message saying what is missing and exits 1.
"""

import os
import re
import sys

# The Swift each macOS runner image ships, as CI's own `swift --version` step reports it. swift.yml names the
# image, not the version, so a new image needs a line here; the script then fails, naming the image, until it has
# one.
MACOS_RUNNER_SWIFT = {"macos-26": "6.3.3"}

MACOS_BUILD_JOB = "macos-build"
MACOS_JOB = "macos-shard"


class Missing(Exception):
    """What the workflow, the machine or the package lacks, worded for the user."""


def job_lines(workflow, job):
    """The lines of `job` under `jobs:`, which swift.yml indents by two spaces and its keys by four."""
    lines = workflow.splitlines()
    start = None
    for index, line in enumerate(lines):
        if line == f"  {job}:":
            start = index + 1
        elif start is not None and re.match(r"^  [A-Za-z0-9_-]+:", line):
            return lines[start:index]
    if start is None:
        raise Missing(f"swift.yml has no job '{job}'")
    return lines[start:]


def job_value(workflow, job, key):
    """The value of `key` in `job`, at any depth, without quotes or a trailing comment."""
    for line in job_lines(workflow, job):
        found = re.match(rf"^\s+{re.escape(key)}:\s*(.+?)\s*(?:#.*)?$", line)
        if found:
            return found.group(1).strip("'\"")
    raise Missing(f"swift.yml's job '{job}' has no '{key}'")


def workflow_env(workflow, key):
    """The value of `key` in the workflow-level `env:`, which all jobs share."""
    found = re.search(rf"^env:\n(?:(?:  .*)?\n)*?  {re.escape(key)}:[ \t]*(\S+)", workflow, re.MULTILINE)
    if not found:
        raise Missing(f"swift.yml has no workflow-level '{key}'")
    return found.group(1).strip("'\"")


def macos_runner(workflow):
    return job_value(workflow, MACOS_JOB, "runs-on")


def macos_swift(workflow):
    runner = macos_runner(workflow)
    if runner not in MACOS_RUNNER_SWIFT:
        raise Missing(
            f"swift.yml runs the macOS shards on '{runner}', whose Swift this script does not know: add it to "
            "MACOS_RUNNER_SWIFT in scripts/ci_toolchains.py, from that job's `swift --version` step"
        )
    return MACOS_RUNNER_SWIFT[runner]


def sdk_major(workflow):
    runner = macos_runner(workflow)
    found = re.fullmatch(r"macos-(\d+)(?:-.*)?", runner)
    if not found:
        raise Missing(f"swift.yml's macOS runner '{runner}' names no macOS version")
    return found.group(1)


def linux_swift(workflow):
    image = workflow_env(workflow, "SWIFT_IMAGE")
    found = re.match(r"^swift:(\d+\.\d+(?:\.\d+)?)\b", image)
    if not found:
        raise Missing(f"swift.yml's Linux image '{image}' names no Swift version")
    return found.group(1)


def version_key(version):
    return tuple(int(part) for part in version.split("."))


def installed(wanted, swiftly_list):
    """The newest installed release whose version is `wanted` or, for `wanted` of two parts, a patch of it."""
    versions = re.findall(r"^Swift (\d+\.\d+\.\d+)(?=\s|$)", swiftly_list, re.MULTILINE)
    matching = [v for v in versions if v == wanted or (wanted.count(".") == 1 and v.startswith(wanted + "."))]
    if not matching:
        raise Missing(f"Swift {wanted} is not installed with swiftly")
    return max(matching, key=version_key)


def swift_drift(runner, version_output):
    """A GitHub warning when the Swift `swift --version` reports differs from MACOS_RUNNER_SWIFT for `runner`, else
    None. GitHub can change an image's Swift without a change here, so this warns and never fails a job."""
    reported = re.search(r"Swift version (\d+\.\d+(?:\.\d+)?)", version_output)
    if not reported:
        return f"::warning::could not read a Swift version from `swift --version` on {runner}; check MACOS_RUNNER_SWIFT in scripts/ci_toolchains.py"
    expected = MACOS_RUNNER_SWIFT.get(runner)
    if reported.group(1) == expected:
        return None
    return (
        f"::warning::{runner} has Swift {reported.group(1)}, but MACOS_RUNNER_SWIFT in scripts/ci_toolchains.py "
        f"says {expected or 'nothing'}: update the table so scripts/ci-toolchains.sh matches CI"
    )


def sdk(major, directories):
    """The newest MacOSX<major>.x SDK in `directories`, as a real path; a link such as MacOSX26.sdk to the same
    SDK counts once."""
    found = {}
    for directory in directories:
        try:
            names = os.listdir(directory)
        except OSError:
            continue
        for name in names:
            version = re.fullmatch(rf"MacOSX({re.escape(major)}(?:\.\d+)*)\.sdk", name)
            if version:
                path = os.path.realpath(os.path.join(directory, name))
                found[path] = max(found.get(path, version.group(1)), version.group(1), key=version_key)
    if not found:
        raise Missing(
            f"no macOS {major} SDK (MacOSX{major}.x.sdk) in {', '.join(directories)}: install the Command Line Tools "
            f"or an Xcode that includes it"
        )
    return max(found, key=lambda path: version_key(found[path]))


DECLARATION = re.compile(r"\.(?:target|testTarget|executableTarget)\(\s*name:\s*\"([^\"]+)\"")


def portable_targets(package):
    """The buildable targets declared before Package.swift's `#if os(macOS)`, in order: the ones Linux has."""
    portable, separator, _ = package.partition("#if os(macOS)")
    if not separator:
        raise Missing("Package.swift has no `#if os(macOS)` block to tell the portable targets by")
    names = DECLARATION.findall(portable)
    if not names:
        raise Missing("Package.swift declares no target before `#if os(macOS)`")
    return names


def main(arguments, stdin):
    if not arguments:
        print(__doc__, file=sys.stderr)
        return 2
    command, rest = arguments[0], arguments[1:]
    try:
        if command in ("macos-swift", "sdk-major", "linux-swift") and len(rest) == 1:
            with open(rest[0]) as file:
                workflow = file.read()
            answer = {"macos-swift": macos_swift, "sdk-major": sdk_major, "linux-swift": linux_swift}[command](
                workflow
            )
            print(answer)
        elif command == "installed" and len(rest) == 1:
            print(installed(rest[0], stdin.read()))
        elif command == "warn-swift-drift" and len(rest) == 1:
            with open(rest[0]) as file:
                warning = swift_drift(macos_runner(file.read()), stdin.read())
            if warning:
                print(warning)
        elif command == "sdk" and len(rest) >= 2:
            print(sdk(rest[0], rest[1:]))
        elif command == "portable-targets" and len(rest) == 1:
            with open(rest[0]) as file:
                print("\n".join(portable_targets(file.read())))
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Missing as missing:
        print(f"ci-toolchains: {missing}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], sys.stdin))
