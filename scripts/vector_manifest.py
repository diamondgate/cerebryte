#!/usr/bin/env python3
"""Shows that a regenerated vector file only appends cases to the one at a base revision.

The session vectors' generator draws fresh keys and signatures each time it writes, so adding cases rewrites every
object. What a reviewer needs to see is the manifest: each case's name, its order, its side and the expectation of
each step. This compares the file in the working tree with the one at `--base` and passes only when every case of
the base is still there, at the same index, with the same name, side, steps (object names and expectations) and every
other member unchanged, the file's settings that name no key are the same, every object a base case names is still
there, and the only other cases come after the last of them.

Usage:
  scripts/vector_manifest.py --base <revision> spec/vectors/session.json

Prints one line per check and exits non-zero when any fails.
"""

import argparse
import json
import subprocess
import sys

# Top-level members that hold no key, object or result that changes each time the file is generated.
SETTINGS = ("fleet_id", "now", "rosters", "initiator", "responder")
# The handshake's members that name objects, rather than hold what they derive.
HANDSHAKE_NAMES = ("hello", "accept", "finish")


def manifest(case):
    """A case's name, side and each step's object and expectation."""
    return {
        "name": case.get("name"),
        "side": case.get("side"),
        "steps": [(step.get("object"), step.get("expect")) for step in case.get("steps", [])],
    }


def compare(base, new):
    """Returns (passed, lines): whether `new` only appends cases to `base`, and what was checked."""
    lines = []
    passed = True

    def check(condition, what):
        nonlocal passed
        lines.append(("ok   " if condition else "FAIL ") + what)
        passed = passed and condition

    base_cases, new_cases = base.get("cases", []), new.get("cases", [])
    check(len(new_cases) >= len(base_cases), f"cases: {len(base_cases)} at the base, {len(new_cases)} now")
    unchanged_manifests = 0
    identical = 0
    for index, old in enumerate(base_cases):
        now = new_cases[index] if index < len(new_cases) else None
        if now is not None and manifest(now) == manifest(old):
            unchanged_manifests += 1
        else:
            got = "nothing" if now is None else repr(manifest(now)["name"])
            check(False, f"case {index} {old.get('name')!r}: name, side or steps changed (now {got})")
        if now == old:
            identical += 1
        elif now is not None and manifest(now) == manifest(old):
            changed = sorted(key for key in set(old) | set(now) if old.get(key) != now.get(key))
            check(False, f"case {index} {old.get('name')!r}: members changed: {', '.join(changed)}")
    check(
        unchanged_manifests == len(base_cases),
        f"{unchanged_manifests} of {len(base_cases)} base cases keep their index, name, side and every step's "
        "object and expectation",
    )
    check(identical == len(base_cases), f"{identical} of {len(base_cases)} base cases are identical in every member")

    for key in SETTINGS:
        check(base.get(key) == new.get(key), f"setting {key} unchanged")
    for key in HANDSHAKE_NAMES:
        check(
            base.get("handshake", {}).get(key) == new.get("handshake", {}).get(key),
            f"handshake {key} still names {base.get('handshake', {}).get(key)!r}",
        )
    named = {step.get("object") for case in base_cases for step in case.get("steps", [])}
    named |= {case[key] for case in base_cases for key in ("hello", "accept") if key in case}
    missing = sorted(name for name in named if name not in new.get("objects", {}))
    check(not missing, "every object a base case names is present" + (f" (missing: {missing})" if missing else ""))
    lines.append(
        "info description " + ("unchanged" if base.get("description") == new.get("description") else "changed"))

    names = [case.get("name") for case in new_cases]
    duplicates = sorted({name for name in names if names.count(name) > 1})
    check(not duplicates, "case names are unique" + (f" (repeated: {duplicates})" if duplicates else ""))
    appended = new_cases[len(base_cases):]
    lines.append(f"info {len(appended)} cases appended after the last base case:")
    for case in appended:
        steps = ", ".join(expect for _, expect in manifest(case)["steps"])
        extra = "".join(f" {key}={case[key]}" for key in ("service", "responder", "hello", "accept") if key in case)
        lines.append(f"       {case.get('name')} ({case.get('side')}{extra}): {steps}")
    return passed, lines


def load_base(revision, path):
    shown = subprocess.run(
        ["git", "show", f"{revision}:{path}"], check=True, capture_output=True, text=True)
    return json.loads(shown.stdout)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--base", required=True, help="the revision whose file the cases must extend")
    parser.add_argument("path", help="the vector file, relative to the repository root")
    args = parser.parse_args(argv)

    base = load_base(args.base, args.path)
    with open(args.path) as handle:
        new = json.load(handle)
    passed, lines = compare(base, new)
    print(f"{args.path} against {args.base}:")
    for line in lines:
        print(line)
    print("passed: only cases appended" if passed else "FAILED")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
