#!/usr/bin/env python3
"""Shows that a regenerated vector file only appends cases to the one at a base revision.

The session vectors' generator draws fresh keys and signatures each time it writes, so adding cases rewrites every
object. What a reviewer needs to see is the manifest: each case's name, its order, its side and the expectation of
each step. This compares the file in the working tree with the one at `--base` and passes only when every case of
the base is still there, at the same index, with the same name, side, steps (object names and expectations) and every
other member unchanged, the file's settings that name no key are the same, its top-level members are the same and
its seeds and development key are present, every object a base case names is still there, and the only other cases
come after the last of them. It reports, without failing, how the rosters' bodies differ, their public keys and the
hash of the roster before aside, as each generation draws them afresh.

It reads no signature and opens no frame: the objects' bytes are checked by the Swift vector tests.

Usage:
  scripts/vector_manifest.py --base <revision> spec/vectors/session.json

Prints one line per check and exits non-zero when any fails.
"""

import argparse
import base64
import binascii
import json
import struct
import subprocess
import sys

# Top-level members that hold no key, object or result that changes each time the file is generated.
SETTINGS = ("fleet_id", "now", "rosters", "initiator", "responder")
# The handshake's members that name objects, rather than hold what they derive.
HANDSHAKE_NAMES = ("hello", "accept", "finish")
# Top-level members holding a key or seed, base64, with the length each decodes to (None for any non-empty length).
KEYS = {"ki_seed": 32, "kr_seed": 32, "development_public_key": None}


def roster_body(encoded):
    """The JSON body of a signed roster, base64 (docs/spec/signed-object.md, "Layout"); None if it is not one."""
    try:
        data = base64.b64decode(encoded, validate=True)
        (header,) = struct.unpack(">I", data[:4])
        start = 4 + header + 32
        (section,) = struct.unpack(">I", data[start:start + 4])
        if section < 32 or start + 4 + section > len(data):
            return None
        return json.loads(data[start + 4 + 32:start + 4 + section])
    except (binascii.Error, struct.error, ValueError):
        return None


# Roster body members that change each time the file is generated: the keys, and the hash of the roster before.
DRAWN = ("public_key", "previous_hash")


def differences(old, new, path=""):
    """Where `new` differs from `old`, the members in DRAWN aside: lists whose members all have an `id`, or all a
    `name`, are compared by it."""
    if isinstance(old, dict) and isinstance(new, dict):
        found = []
        for key in sorted(set(old) | set(new)):
            where = f"{path}.{key}" if path else key
            if key not in old:
                found.append(f"{where} added")
            elif key not in new:
                found.append(f"{where} removed")
            elif key not in DRAWN:
                found += differences(old[key], new[key], where)
        return found
    if isinstance(old, list) and isinstance(new, list):
        items = old + new
        label = next((key for key in ("id", "name") if all(isinstance(i, dict) and key in i for i in items)), None)
        if label:
            return differences({i[label]: i for i in old}, {i[label]: i for i in new}, path)
        if len(old) == len(new):
            pairs = enumerate(zip(old, new))
            return [found for index, pair in pairs for found in differences(*pair, f"{path}[{index}]")]
    return [] if old == new else [f"{path} changed"]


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

    check(set(base) == set(new), "top-level members unchanged" + (
        "" if set(base) == set(new)
        else f" (added: {sorted(set(new) - set(base))}, removed: {sorted(set(base) - set(new))})"))
    for key in SETTINGS:
        check(base.get(key) == new.get(key), f"setting {key} unchanged")
    for key, length in KEYS.items():
        try:
            decoded = base64.b64decode(new.get(key) or "", validate=True)
        except (binascii.Error, TypeError):
            decoded = b""
        check(
            len(decoded) == length if length else len(decoded) > 0,
            f"{key} present" + (f", {length} bytes" if length else ""))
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
    for name in new.get("rosters", []):
        old_body = roster_body(base.get("objects", {}).get(name, ""))
        new_body = roster_body(new.get("objects", {}).get(name, ""))
        if old_body is None or new_body is None:
            lines.append(f"info roster {name}: body not readable at the {'base' if old_body is None else 'file'}")
            continue
        changed = differences(old_body, new_body)
        lines.append(f"info roster {name} body, keys and hashes aside: " + ("; ".join(changed) or "unchanged"))
    lines.append("info object bytes (signatures, sealed frames) are checked by the Swift vector tests, not here")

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
