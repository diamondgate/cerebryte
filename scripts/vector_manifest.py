#!/usr/bin/env python3
"""Shows that a regenerated vector file only appends cases to the one at a base revision.

The session vectors' generator draws fresh keys and signatures each time it writes, so adding cases rewrites every
object. This compares the file in the working tree with the one at `--base` and passes only when every case of the base
is still there, at the same index, with the same name, side, steps (object names and expectations) and every other
member unchanged, but that a step of a `requests` or `responses` case may gain a member of PINNED that no step of the
base holds, which is reported, and the only other cases come after the last of them; the file's settings that name no
key and its top-level and handshake members are the same; its seeds and development key are present; the handshake's
hashes, session id and `info` strings are what its objects give; and every object of the base is still there and reads
the same once what each generation draws is set aside. For a signed object that is its header but the unique id, and its
body with each value of the members in DRAWN read by its spelling alone: for a string, its length, its alphabet, its `=`
padding, each whitespace character and where it is, and the unused low bits of its last character; for any other value,
the value. For a frame it is its header, whether it names the handshake's session, and its length. A base object in
ALLOWED_CHANGES may read otherwise, which is reported.

What it does not cover:
- Signatures, body digests and salts: it verifies none. The Swift vector tests do.
- What frames seal: it opens no frame. Each step of a `requests` or `responses` case whose frame opens there holds
  the digest of the frame's plaintext; one whose frame opens there only with another type in its header, as
  `request-retyped-as-close` does, holds that type and the digest of what it opens to; and one whose ciphertext is
  fixed, as `close-forged`'s is, holds its ciphertext's digest. A frame given in place of another there, where either
  step holds such a member, fails the second decoder of the Swift vector tests, unless the members are moved with
  it. Moved members fail this check against a base that has them, but not against one that has none, over which a
  step may gain them. The Swift test that the generator makes the file's manifest, every such member included,
  catches them against any base: that test, not this check, is what pins them.
- Frames with none of those members: those of `finish` cases, whose plaintexts hold signed objects drawn afresh, and
  those that do not open where they are given, even with another type. They are read by their header, session and
  length alone, so two of them alike in those and expected alike could trade places unnoticed by every check; no two
  in the file are.
- The bytes a drawn value holds: one replaced by other bytes of the same spelling reads the same, whether a key, an
  encapsulation or a hash, and whether valid or not. Characters outside both base64 alphabets are lumped together as
  the alphabet `other`. The spellings are in the Swift tests' manifest too, which the generator must make, so a value
  spelled otherwise fails there on every run, not only when this is run.
- The content of an object that is neither a signed object nor a frame, of which it reads the length alone, or that
  is not base64.
- The description: whether it changed is reported, not checked.

Usage:
  scripts/vector_manifest.py --base <revision> spec/vectors/session.json

Prints one line per check and exits non-zero when any fails.
"""

import argparse
import base64
import binascii
import hashlib
import json
import re
import subprocess
import sys

# Top-level members that hold no key, object or result that changes each time the file is generated.
SETTINGS = ("fleet_id", "now", "rosters", "initiator", "responder")
# The handshake's members that name objects, rather than hold what they derive.
HANDSHAKE_NAMES = ("hello", "accept", "finish")
# Top-level members holding a key or seed, base64, with the length each decodes to (None for any non-empty length).
KEYS = {"ki_seed": 32, "kr_seed": 32, "development_public_key": None}


# Body members whose values each generation draws afresh: keys, encapsulations, and hashes over drawn bytes. Each is
# read by its spelling.
DRAWN = ("public_key", "encapsulation", "hello_hash", "transcript_hash", "previous_hash")
DRAWN_VALUE = re.compile(rb'"(' + b"|".join(name.encode() for name in DRAWN) + rb')"(\s*:\s*)"([^"]*)"')
BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
DIGITS = {character: value for value, character in enumerate(BASE64 + "+/")} | {"-": 62, "_": 63}
# The step members that pin what a frame seals, which the Swift vector tests check: its plaintext's digest, the type
# it opens as when that is not its own, and its fixed ciphertext's digest.
PINNED = ("plaintext_sha256", "opens_as", "ciphertext_sha256")
# Base objects whose decoded content may differ from the base's, each with why. Every entry hides a change from this
# check, so keep it empty.
ALLOWED_CHANGES = {}
FRAME_TYPES = {1: "finish", 2: "request", 3: "response", 4: "close"}


class Reader:
    """Reads big-endian fields off `data` (docs/spec/signed-object.md, "Conventions")."""

    def __init__(self, data):
        self.data, self.at = data, 0

    def take(self, count):
        if self.at + count > len(self.data):
            raise ValueError("short")
        taken = self.data[self.at:self.at + count]
        self.at += count
        return taken

    def int(self, count, signed=False):
        return int.from_bytes(self.take(count), "big", signed=signed)

    def short(self):
        return self.take(self.int(1))

    def long(self):
        return self.take(self.int(4))

    def label(self):
        kind = self.int(1)
        signer = {1: lambda: self.short().decode("latin-1"), 2: lambda: self.take(32).hex(), 3: lambda: None}
        if kind not in signer:
            raise ValueError("signer kind")
        return [kind, signer[kind](), self.int(1)]


class Number(str):
    """A JSON number as written, equal only to a number written alike, never to a string."""

    def __eq__(self, other):
        return type(other) is Number and str.__eq__(self, other)

    def __ne__(self, other):
        return not self == other

    __hash__ = str.__hash__

    def __repr__(self):
        return f"Number({str.__repr__(self)})"


MEMBER_NAME = re.compile(rb'"((?:[^"\\]|\\.)*)"\s*:')


def spelling(value):
    """How a drawn value is written, the bytes it holds set aside: for a string, its length, its alphabet (standard,
    url-safe or other), its `=` padding, each whitespace character and where it is, and the unused low bits of its
    last character (docs/spec/signed-object.md, "Conventions"); any other value as it is, as no generation draws one.
    The alphabet `other` lumps together every character outside the two, so one such character put for another reads
    the same."""
    if type(value) is not str:
        return value
    text = "".join(character for character in value if not character.isspace())
    digits = text.rstrip("=")
    marks = set(digits) - set(BASE64)
    last = DIGITS.get(digits[-1:])
    return {
        "length": len(value),
        "alphabet": "standard" if marks <= set("+/") else "url-safe" if marks <= set("-_") else "other",
        "padding": len(text) - len(digits),
        "whitespace": [[index, character] for index, character in enumerate(value) if character.isspace()],
        "unused_bits": None if last is None else last & ((1 << (6 * len(digits) % 8)) - 1),
    }


def pairs(members):
    """A JSON object as a tuple of its members in order of name, duplicates kept, the values of the members in DRAWN
    by their spelling; arrays stay lists."""
    drawn = ((name, spelling(value) if name in DRAWN else value) for name, value in members)
    return tuple(sorted(drawn, key=lambda member: (member[0], repr(member[1]))))


def masked(body):
    """What of `body` stays the same each time the file is generated: the JSON as members by name, numbers as written,
    with the names as spelled, since the generator's member order is drawn too; otherwise the text, with the values
    of the members in DRAWN, as written, by their spelling."""
    try:
        parsed = json.loads(
            body, object_pairs_hook=pairs, parse_float=Number, parse_int=Number, parse_constant=Number)
    except ValueError:
        def spelled(match):
            return b'"%s"%s%r' % (match[1], match[2], spelling(match[3].decode("latin-1")))

        return DRAWN_VALUE.sub(spelled, body).decode("latin-1")
    return {"json": parsed, "names": sorted(name.decode("latin-1") for name in MEMBER_NAME.findall(body))}


def read_signed(data):
    """A signed object's header and its body, the drawn members aside, leaving out its unique id, body digest, salt
    and signatures (docs/spec/signed-object.md, "Layout"); None if `data` is not one."""
    try:
        outer = Reader(data)
        header = Reader(outer.long())
        read = {
            "kind": "signed", "version": [header.int(2), header.int(2)], "suite": header.int(2),
            "type": header.short().decode("latin-1"), "fleet_id": header.take(16).hex(),
        }
        header.take(16)
        read.update(
            issued_at=header.int(8, signed=True), expires_at=header.int(8, signed=True), epoch=header.int(8),
            roster_version=header.int(8), signers=[header.label() for _ in range(header.int(1))],
            audience=header.short().decode("latin-1"), header_left=len(header.data) - header.at)
        outer.take(32)
        section = outer.long()
        if len(section) < 32:
            return None
        read["body"] = masked(section[32:])
        try:
            labels = []
            for _ in range(outer.int(1)):
                labels.append(outer.label())
                outer.long()
            read["signatures"] = labels if outer.at == len(data) else "unreadable"
        except ValueError:
            read["signatures"] = "unreadable"
        return read
    except (ValueError, UnicodeDecodeError):
        return None


def read_frame(data, session_id):
    """A frame's header, whether its session is the handshake's, and its length (docs/spec/session.md, "Frames")."""
    if len(data) < 23:
        return None
    frame = Reader(data)
    return {
        "kind": "frame", "version": frame.int(2), "type": FRAME_TYPES.get(frame.int(1), "other"),
        "session": "handshake" if frame.take(16).hex() == session_id else "other", "counter": frame.int(4),
        "length": len(data),
    }


def read_object(encoded, session_id):
    """What of an object, base64, stays the same each time the file is generated."""
    try:
        data = base64.b64decode(encoded, validate=True)
    except (binascii.Error, TypeError):
        return {"kind": "not base64"}
    return read_signed(data) or read_frame(data, session_id) or {"kind": "bytes", "length": len(data)}


def differences(old, new, path=""):
    """Where `new` differs from `old`: lists whose members all have an `id`, or all a `name`, are compared by it."""
    if isinstance(old, dict) and isinstance(new, dict):
        found = []
        for key in sorted(set(old) | set(new)):
            where = f"{path}.{key}" if path else key
            if key not in old:
                found.append(f"{where} added")
            elif key not in new:
                found.append(f"{where} removed")
            else:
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


def readable(read):
    """`read` with a JSON body as nested objects, so that differences name the members that changed."""
    def objects(value):
        if isinstance(value, tuple):
            if len({name for name, _ in value}) == len(value):
                return {name: objects(member) for name, member in value}
            return [[name, objects(member)] for name, member in value]
        return [objects(item) for item in value] if isinstance(value, list) else value

    body = read.get("body")
    return {**read, "body": objects(body["json"])} if isinstance(body, dict) else read


def content_hash(data):
    """SHA-256 over a signed object's protected header and body digest (docs/spec/signed-object.md)."""
    reader = Reader(data)
    header = reader.long()
    return hashlib.sha256(header + reader.take(32)).digest()


def derive(file):
    """The handshake block's hashes and `info` strings, worked out from its objects (docs/spec/session.md,
    "Contexts", "Transcript", "Frames")."""
    handshake, objects = file["handshake"], file["objects"]
    hello, accept, finish = (base64.b64decode(objects[handshake[key]], validate=True) for key in HANDSHAKE_NAMES)
    hello_hash, accept_hash = content_hash(hello), content_hash(accept)
    reader = Reader(accept)
    reader.long()
    reader.take(32)
    responder_key = base64.b64decode(json.loads(reader.long()[32:])["public_key"], validate=True)
    frame = Reader(finish)
    frame.take(3)
    finish_session = frame.take(16).hex()
    frame.take(4)
    encapsulation = frame.long()

    def label(text):
        return bytes([len(text)]) + text.encode()

    derived = {
        "hello_hash": hello_hash.hex(),
        "accept_hash": accept_hash.hex(),
        "session_id": hello_hash[:16].hex(),
        "r2i_info": (label("cerebryte/v1/session/r2i") + hello_hash + hashlib.sha256(responder_key).digest()).hex(),
        "i2r_info": (label("cerebryte/v1/session/i2r") + hello_hash + accept_hash).hex(),
        "transcript_hash": hashlib.sha256(
            hello_hash + accept_hash + hashlib.sha256(encapsulation).digest()).hexdigest(),
    }
    if finish_session != derived["session_id"]:
        raise ValueError("the finish frame names another session")
    return derived


# The sides whose steps may hold a pinned member (docs/spec/session.md, "Test vectors").
PINNED_SIDES = ("requests", "responses")


def pinned_members(file):
    """The members of PINNED that some step of `file` holds."""
    cases = file.get("cases") if isinstance(file.get("cases"), list) else []
    steps = (step for case in cases if isinstance(case, dict) and isinstance(case.get("steps"), list)
             for step in case["steps"])
    return {member for step in steps if isinstance(step, dict) for member in PINNED if member in step}


def without_gained(old, now, members):
    """`now`, a case, without each of `members` that a step holds and its step at the same index of `old` does not,
    when both are of a side that has them, and how many of each it dropped. `members` are those the base holds on no
    step at all, as in the one change to the vectors that adds a member: a step may then gain it, but not elsewhere
    or later."""
    gained = dict.fromkeys(members, 0)
    if not isinstance(now, dict) or not isinstance(now.get("steps"), list):
        return now, gained
    if not isinstance(old, dict) or old.get("side") not in PINNED_SIDES or now.get("side") != old.get("side"):
        return now, gained
    base_steps = old.get("steps") if isinstance(old.get("steps"), list) else []
    steps = []
    for index, step in enumerate(now["steps"]):
        base = base_steps[index] if index < len(base_steps) and isinstance(base_steps[index], dict) else {}
        if isinstance(step, dict):
            dropped = [member for member in members if member in step and member not in base]
            step = {key: value for key, value in step.items() if key not in dropped}
            for member in dropped:
                gained[member] += 1
        steps.append(step)
    return {**now, "steps": steps}, gained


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
    absent = [member for member in PINNED if member not in pinned_members(base)]
    members_gained = dict.fromkeys(absent, 0)
    for index, old in enumerate(base_cases):
        now, gained = without_gained(old, new_cases[index] if index < len(new_cases) else None, absent)
        for member, count in gained.items():
            members_gained[member] += count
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
    for member in PINNED:
        lines.append(
            f"info the base has {member}, so no base step may gain one" if member not in members_gained else
            f"info the base has no {member}, and {members_gained[member]} steps of its requests and responses cases "
            "gained one: the Swift vector tests check each against its frame and the generator's")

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
    base_handshake, new_handshake = base.get("handshake", {}), new.get("handshake", {})
    check(set(base_handshake) == set(new_handshake), "handshake members unchanged")
    try:
        derived = derive(new)
    except (KeyError, ValueError, binascii.Error, TypeError) as error:
        derived = {}
        check(False, f"handshake objects read ({error!r})")
    for key, value in derived.items():
        check(new_handshake.get(key) == value, f"handshake {key} is what its objects give")

    base_objects, new_objects = base.get("objects", {}), new.get("objects", {})
    sessions = base_handshake.get("session_id"), new_handshake.get("session_id")
    unchanged = 0
    for name in sorted(base_objects):
        if name not in new_objects:
            check(False, f"object {name} present")
            continue
        old_read = read_object(base_objects[name], sessions[0])
        new_read = read_object(new_objects[name], sessions[1])
        if old_read == new_read:
            unchanged += 1
            continue
        where = "; ".join(differences(readable(old_read), readable(new_read)))
        if name in ALLOWED_CHANGES:
            lines.append(f"info object {name} changed, as allowed ({ALLOWED_CHANGES[name]}): {where}")
            unchanged += 1
        else:
            check(False, f"object {name} reads as at the base: {where}")
    check(
        unchanged == len(base_objects),
        f"{unchanged} of {len(base_objects)} base objects read as at the base: each signed object's header and body "
        "and each frame's header and length, the drawn values by their spelling",
    )
    added = sorted(set(new_objects) - set(base_objects))
    lines.append(f"info {len(added)} objects added: {', '.join(added) or 'none'}")
    lines.append(
        "info signatures, body digests, salts and what frames seal are checked by the Swift vector tests, not here")
    lines.append(
        "info description " + ("unchanged" if base.get("description") == new.get("description") else "changed"))

    names = [case.get("name") for case in new_cases]
    duplicates = sorted({name for name in names if names.count(name) > 1})
    check(not duplicates, "case names are unique" + (f" (repeated: {duplicates})" if duplicates else ""))
    appended = new_cases[len(base_cases):]
    lines.append(f"info {len(appended)} cases appended after the last base case:")
    for case in appended:
        steps = ", ".join(expect for _, expect in manifest(case)["steps"])
        members = ("service", "responder", "roster", "hello", "accept")
        extra = "".join(f" {key}={case[key]}" for key in members if key in case)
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
