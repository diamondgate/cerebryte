import base64
import copy
import hashlib
import json
import os
import struct
import unittest

import vector_manifest


def case(name, expect="accepted", side="hello", **members):
    return dict(name=name, description=f"{name}.", side=side, steps=[{"object": name, "expect": expect}], **members)


def key(byte, count=32):
    return base64.b64encode(bytes([byte]) * count).decode()


def short(data):
    return bytes([len(data)]) + data


def long(data):
    return struct.pack(">I", len(data)) + data


def label(signer):
    return b"\x01" + short(signer.encode()) + b"\x01"


def signed(object_type, audience, members, draw, signer="laptop", issued_at=1, roster_version=2):
    """A signed object laid out as docs/spec/signed-object.md has it, its signature bytes made up. `draw` stands for
    what each generation draws afresh: the unique id, the salt, the signature, and the order of the body's members."""
    header = (
        struct.pack(">HHH", 1, 0, 1) + short(object_type.encode()) + b"\x6f" * 16 + bytes([draw]) * 16
        + struct.pack(">qqQQ", issued_at, issued_at + 120, 1, roster_version) + b"\x01" + label(signer)
        + short(audience.encode()))
    ordered = dict(members if draw % 2 else reversed(list(members.items())))
    section = bytes([draw]) * 32 + json.dumps(ordered).encode()
    return long(header) + hashlib.sha256(section).digest() + long(section) + b"\x01" + label(signer) + long(
        bytes([draw]) * (70 + draw))


def frame(frame_type, session, counter, draw, encapsulation=False):
    sealed = long(bytes([draw]) * 1120) if encapsulation else b""
    return struct.pack(">HB", 1, frame_type) + session + struct.pack(">I", counter) + sealed + long(
        bytes([draw]) * 1040)


def content_hash(data):
    (length,) = struct.unpack(">I", data[:4])
    return hashlib.sha256(data[4:4 + length + 32]).digest()


def generated(draw):
    """A file as the generator might write it: its keys, objects and derived values drawn with `draw`."""
    kr = bytes([draw + 1]) * 1216
    hello = signed("session-hello", "coordinator", {"responder": "mac-2", "public_key": key(draw)}, draw)
    hello_hash = content_hash(hello)
    accept = signed(
        "session-accept", "laptop",
        {"hello_hash": base64.b64encode(hello_hash).decode(), "public_key": base64.b64encode(kr).decode(),
         "encapsulation": key(draw, 1120)},
        draw, signer="mac-2")
    accept_hash = content_hash(accept)
    finish = frame(1, hello_hash[:16], 0, draw, encapsulation=True)
    routed = signed("session-hello", "linux-1", {"responder": "linux-1", "public_key": key(draw)}, draw)
    objects = {
        "roster-1": signed("roster", "roster", roster(key(draw + 4), previous_hash=key(draw)), draw, signer="vault"),
        "roster-2": signed(
            "roster", "roster", roster(key(draw + 4), previous_hash=key(draw + 1), role="router"), draw,
            signer="vault", roster_version=1),
        "hello": hello, "hello-replayed": hello, "accept": accept, "finish": finish,
        "request": frame(2, hello_hash[:16], 1, draw), "routed-hello": routed,
    }
    return {
        "description": "Vectors.",
        "fleet_id": "f",
        "now": 1,
        "development_public_key": key(draw, 97),
        "rosters": ["roster-1", "roster-2"],
        "initiator": "laptop",
        "responder": "mac-2",
        "ki_seed": key(draw),
        "kr_seed": key(draw + 1),
        "handshake": {
            "hello": "hello", "accept": "accept", "finish": "finish",
            "hello_hash": hello_hash.hex(), "accept_hash": accept_hash.hex(), "session_id": hello_hash[:16].hex(),
            "r2i_info": (short(b"cerebryte/v1/session/r2i") + hello_hash + hashlib.sha256(kr).digest()).hex(),
            "i2r_info": (short(b"cerebryte/v1/session/i2r") + hello_hash + accept_hash).hex(),
            "transcript_hash": hashlib.sha256(
                hello_hash + accept_hash + hashlib.sha256(bytes([draw]) * 1120).digest()).hexdigest(),
        },
        "objects": {name: base64.b64encode(data).decode() for name, data in objects.items()},
        "cases": [
            case("hello"), case("hello-replayed", "replayed"), case("accept", side="accept", hello="hello"),
            case("request", "opened", side="requests"),
        ],
    }


def roster(public_key, previous_hash, role="worker"):
    return {
        "previous_hash": previous_hash,
        "identities": [{"id": "linux-1", "identity_key": {"public_key": public_key}, "bindings": [{"role": role}]}],
        "roles": [{"name": "worker", "grants": []}],
    }


BASE = generated(1)


def regenerated():
    """BASE as the generator writes it again: every key, object and derived value drawn again, nothing else."""
    return generated(2)


def replaced(file, name, data):
    file["objects"][name] = base64.b64encode(data).decode()


def spelled(data, form):
    """`data` in base64, canonical or in one of the spellings of NonCanonicalBase64."""
    canonical = base64.b64encode(data).decode()
    last = len(canonical.rstrip("=")) - 1
    return {
        "canonical": canonical,
        "unused-bits-set": canonical[:last] + chr(ord(canonical[last]) + 1) + canonical[last + 1:],
        "unpadded": canonical.rstrip("="),
        "line-break": canonical[:-4] + "\n" + canonical[-4:],
        "space": canonical[:-4] + " " + canonical[-4:],
        "url-safe": canonical.replace("+", "-").replace("/", "_"),
    }[form]


def with_key(file, public_key, draw):
    """`file` with hello-replayed's public_key `public_key`."""
    replaced(file, "hello-replayed", signed(
        "session-hello", "coordinator", {"responder": "mac-2", "public_key": public_key}, draw))
    return file


class ManifestTests(unittest.TestCase):
    def test_a_regenerated_file_with_cases_appended_passes(self):
        new = regenerated()
        new["objects"]["roster-3"] = "CC=="
        new["cases"].append(case("routed-hello", service="model", responder="linux-1", roster="roster-3"))
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed, lines)
        self.assertIn("info 1 objects added: roster-3", lines)
        self.assertIn("info 1 cases appended after the last base case:", lines)
        self.assertIn("       routed-hello (hello service=model responder=linux-1 roster=roster-3): accepted", lines)

    def test_a_changed_expectation_fails(self):
        new = regenerated()
        new["cases"][1]["steps"][0]["expect"] = "accepted"
        passed, _ = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)

    def test_a_case_inserted_before_the_end_fails(self):
        new = regenerated()
        new["cases"].insert(1, case("routed-hello"))
        passed, _ = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)

    def test_a_removed_case_fails(self):
        new = regenerated()
        del new["cases"][-1]
        passed, _ = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)

    def test_a_changed_side_or_name_fails(self):
        for key, value in (("side", "finish"), ("name", "hello-again")):
            new = regenerated()
            new["cases"][0][key] = value
            passed, _ = vector_manifest.compare(BASE, new)
            self.assertFalse(passed, key)

    def test_another_member_of_a_base_case_changed_fails(self):
        new = regenerated()
        new["cases"][2]["hello"] = "hello-replayed"
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)
        self.assertIn("FAIL case 2 'accept': members changed: hello", lines)

    def test_a_changed_setting_or_handshake_name_fails(self):
        for change in (lambda f: f.update(now=2), lambda f: f["handshake"].update(hello="hello-replayed")):
            new = regenerated()
            change(new)
            passed, _ = vector_manifest.compare(BASE, new)
            self.assertFalse(passed)

    def test_an_object_a_base_case_names_missing_fails(self):
        new = regenerated()
        del new["objects"]["hello-replayed"]
        passed, _ = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)

    def test_an_appended_case_repeating_a_name_fails(self):
        new = regenerated()
        new["cases"].append(case("hello"))
        passed, _ = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)

    def test_a_changed_description_is_reported_not_failed(self):
        new = regenerated()
        new["description"] = "Vectors, and routed ones."
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed)
        self.assertIn("info description changed", lines)

    def test_a_changed_top_level_member_set_fails(self):
        for change in (lambda f: f.update(routes=[]), lambda f: f.pop("rosters")):
            new = regenerated()
            change(new)
            passed, lines = vector_manifest.compare(BASE, new)
            self.assertFalse(passed)
            self.assertTrue(any(line.startswith("FAIL top-level members unchanged (") for line in lines), lines)

    def test_a_missing_empty_or_short_seed_or_key_fails(self):
        for member in ("ki_seed", "kr_seed", "development_public_key"):
            for value in (None, "", "not base64!"):
                new = regenerated()
                if value is None:
                    del new[member]
                else:
                    new[member] = value
                passed, lines = vector_manifest.compare(BASE, new)
                self.assertFalse(passed, (member, value))
                self.assertTrue(any(line.startswith(f"FAIL {member} present") for line in lines), lines)
        for member in ("ki_seed", "kr_seed"):
            new = regenerated()
            new[member] = key(9, 31)
            passed, _ = vector_manifest.compare(BASE, new)
            self.assertFalse(passed, member)

    def test_the_seeds_and_key_are_checked(self):
        passed, lines = vector_manifest.compare(BASE, regenerated())
        self.assertTrue(passed, lines)
        for member in ("ki_seed present, 32 bytes", "kr_seed present, 32 bytes", "development_public_key present"):
            self.assertIn(f"ok   {member}", lines)

    def test_a_base_object_replaced_by_another_fails(self):
        new = regenerated()
        new["objects"]["hello"] = new["objects"]["routed-hello"]
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)
        self.assertTrue(
            any(line.startswith("FAIL object hello reads as at the base: audience changed; body.responder changed")
                for line in lines), lines)

    def test_a_roster_replaced_by_another_fails(self):
        new = regenerated()
        new["objects"]["roster-1"] = new["objects"]["roster-2"]
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)
        self.assertTrue(
            any(line.startswith("FAIL object roster-1 reads as at the base: body.identities.linux-1.bindings")
                for line in lines), lines)

    def test_an_altered_derived_handshake_value_fails(self):
        for member in ("session_id", "hello_hash", "accept_hash", "r2i_info", "i2r_info", "transcript_hash"):
            new = regenerated()
            new["handshake"][member] = "00" + new["handshake"][member][2:]
            passed, lines = vector_manifest.compare(BASE, new)
            self.assertFalse(passed, member)
            self.assertIn(f"FAIL handshake {member} is what its objects give", lines)

    def test_a_finish_frame_of_another_session_fails(self):
        new = regenerated()
        finish = bytearray(base64.b64decode(new["objects"]["finish"]))
        finish[3] ^= 1
        replaced(new, "finish", bytes(finish))
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)
        self.assertTrue(any(line.startswith("FAIL handshake objects read") for line in lines), lines)

    def test_a_changed_header_field_or_body_member_fails(self):
        new = regenerated()
        replaced(new, "hello-replayed", signed(
            "session-hello", "coordinator", {"responder": "mac-2", "public_key": key(2)}, draw=2))
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed, lines)
        changes = {
            "issued_at": dict(issued_at=2), "roster_version": dict(roster_version=3), "signer": dict(signer="agent-1"),
            "type": dict(object_type="session-finish"), "member": dict(members={"responder": "mac-1"}),
        }
        for what, change in changes.items():
            new = regenerated()
            arguments = dict(
                object_type="session-hello", audience="coordinator",
                members={"responder": "mac-2", "public_key": key(2)})
            arguments.update(change)
            replaced(new, "hello-replayed", signed(draw=2, **arguments))
            passed, lines = vector_manifest.compare(BASE, new)
            self.assertFalse(passed, what)
            self.assertTrue(any(line.startswith("FAIL object hello-replayed") for line in lines), (what, lines))

    def test_a_changed_frame_header_or_length_fails(self):
        session = bytes.fromhex(regenerated()["handshake"]["session_id"])
        for what, data in {
            "type": frame(3, session, 1, 2), "counter": frame(2, session, 2, 2),
            "session": frame(2, bytes(16), 1, 2), "length": frame(2, session, 1, 2) + b"\x00",
        }.items():
            new = regenerated()
            replaced(new, "request", data)
            passed, lines = vector_manifest.compare(BASE, new)
            self.assertFalse(passed, what)

    def test_the_drawn_values_member_order_and_signatures_alone_changed_pass(self):
        passed, lines = vector_manifest.compare(BASE, regenerated())
        self.assertTrue(passed, lines)
        self.assertIn(
            "ok   8 of 8 base objects read as at the base: each signed object's header and body and each frame's "
            "header and length, the drawn values by their spelling", lines)

    def test_an_allowed_change_is_reported_not_failed(self):
        new = regenerated()
        new["objects"]["roster-1"] = new["objects"]["roster-2"]
        allowed = vector_manifest.ALLOWED_CHANGES
        vector_manifest.ALLOWED_CHANGES = {"roster-1": "a test"}
        try:
            passed, lines = vector_manifest.compare(BASE, new)
        finally:
            vector_manifest.ALLOWED_CHANGES = allowed
        self.assertTrue(passed, lines)
        self.assertTrue(any(line.startswith("info object roster-1 changed, as allowed (a test): ") for line in lines))

    def test_no_change_is_allowed(self):
        self.assertEqual(vector_manifest.ALLOWED_CHANGES, {})

    def test_a_body_whose_member_names_are_spelled_otherwise_fails(self):
        new = regenerated()
        data = base64.b64decode(new["objects"]["hello-replayed"]).replace(b'"responder"', b'"respond\\u0065r"')
        replaced(new, "hello-replayed", data)
        passed, _ = vector_manifest.compare(BASE, new)
        self.assertFalse(passed)

    def test_a_drawn_value_keeps_its_spelling(self):
        forms = ("canonical", "unused-bits-set", "unpadded", "line-break", "space", "url-safe")
        for old_form in forms:
            for new_form in forms:
                base = with_key(generated(1), spelled(b"\xfb\xef\xbe" * 10 + b"\x01\x02", old_form), 1)
                new = with_key(regenerated(), spelled(b"\xff\xbf\xfb" * 10 + b"\x03\x04", new_form), 2)
                passed, lines = vector_manifest.compare(base, new)
                self.assertEqual(passed, old_form == new_form, (old_form, new_form, lines))

    def test_a_drawn_member_that_is_not_a_string_reads_as_it_is(self):
        for old, new, same in ((1216, 1216, True), (1216, None, False), (None, key(2), False), (1216, 1217, False)):
            passed, lines = vector_manifest.compare(with_key(generated(1), old, 1), with_key(regenerated(), new, 2))
            self.assertEqual(passed, same, (old, new, lines))

    def test_a_number_and_a_string_read_apart(self):
        for old, new, same in ((0, 0, True), ("0", "0", True), (0, "0", False), ("0", 0, False)):
            base, now = generated(1), regenerated()
            for file, value, draw in ((base, old, 1), (now, new, 2)):
                members = {"responder": "mac-2", "public_key": key(draw), "max_age_seconds": value}
                replaced(file, "hello-replayed", signed("session-hello", "coordinator", members, draw))
            passed, lines = vector_manifest.compare(base, now)
            self.assertEqual(passed, same, (old, new, lines))
        self.assertNotEqual(vector_manifest.Number("0"), "0")
        self.assertNotEqual("0", vector_manifest.Number("0"))
        self.assertEqual(vector_manifest.Number("0"), vector_manifest.Number("0"))

    def test_the_spelling_of_a_drawn_value(self):
        self.assertEqual(
            vector_manifest.spelling("AR==\n"),
            {"length": 5, "alphabet": "standard", "padding": 2, "whitespace": [[4, "\n"]], "unused_bits": 1})
        self.assertEqual(vector_manifest.spelling("-_8")["alphabet"], "url-safe")
        self.assertEqual(vector_manifest.spelling("+_8=")["alphabet"], "other")
        self.assertEqual(vector_manifest.spelling("")["unused_bits"], None)

    def test_a_body_that_is_not_json_keeps_its_drawn_values_spelling(self):
        def read(public_key):
            return vector_manifest.masked(b'{"responder": "mac-2", "public_key": "' + public_key + b'"')

        self.assertEqual(read(b"AQ=="), read(b"Ag=="))
        self.assertNotEqual(read(b"AQ=="), read(b"AQ"))
        self.assertNotIn("AQ", read(b"AQ=="))

    def test_a_request_step_gaining_a_digest_over_a_base_with_none_passes(self):
        new = regenerated()
        new["cases"][3]["steps"][0]["plaintext_sha256"] = "ab" * 32
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed, lines)
        self.assertIn(
            "info the base has no plaintext_sha256, and 1 steps of its requests and responses cases gained one: the "
            "Swift vector tests check each against its frame and the generator's", lines)

    def test_a_step_gaining_a_digest_over_a_base_with_one_fails(self):
        base, new = generated(1), regenerated()
        for file in (base, new):
            file["cases"][3]["steps"] = [
                {"object": "request", "expect": "opened", "plaintext_sha256": "ab" * 32},
                {"object": "request", "expect": "counter_out_of_order"}]
        new["cases"][3]["steps"][1]["plaintext_sha256"] = "ab" * 32
        passed, lines = vector_manifest.compare(base, new)
        self.assertFalse(passed)
        self.assertIn("FAIL case 3 'request': members changed: steps", lines)
        self.assertIn("info the base has plaintext_sha256, so no base step may gain one", lines)

    def test_each_pinned_member_may_be_gained_only_over_a_base_without_it(self):
        for member, value in (("opens_as", "request"), ("ciphertext_sha256", "cd" * 32)):
            base, new = generated(1), regenerated()
            for file in (base, new):
                file["cases"][3]["steps"][0]["plaintext_sha256"] = "ab" * 32
            new["cases"][3]["steps"][0][member] = value
            passed, lines = vector_manifest.compare(base, new)
            self.assertTrue(passed, (member, lines))
            self.assertIn(
                f"info the base has no {member}, and 1 steps of its requests and responses cases gained one: the "
                "Swift vector tests check each against its frame and the generator's", lines)
            self.assertIn("info the base has plaintext_sha256, so no base step may gain one", lines)
            base["cases"][3]["steps"][0][member] = value
            new["cases"][3]["steps"].append({"object": "request", "expect": "ended", member: value})
            base["cases"][3]["steps"].append({"object": "request", "expect": "ended"})
            passed, lines = vector_manifest.compare(base, new)
            self.assertFalse(passed, member)
            self.assertIn(f"info the base has {member}, so no base step may gain one", lines)

    def test_a_step_of_another_side_gaining_a_digest_fails(self):
        for index in (0, 1, 2):
            new = regenerated()
            new["cases"][index]["steps"][0]["plaintext_sha256"] = "ab" * 32
            passed, lines = vector_manifest.compare(BASE, new)
            self.assertFalse(passed, index)
            self.assertTrue(any(line.endswith("members changed: steps") for line in lines), lines)

    def test_a_changed_or_dropped_plaintext_digest_fails(self):
        base = generated(1)
        base["cases"][3]["steps"][0]["plaintext_sha256"] = "ab" * 32
        for value in ("cd" * 32, None):
            new = regenerated()
            if value:
                new["cases"][3]["steps"][0]["plaintext_sha256"] = value
            passed, lines = vector_manifest.compare(base, new)
            self.assertFalse(passed, value)
            self.assertIn("FAIL case 3 'request': members changed: steps", lines)

    def test_the_output_says_what_the_swift_tests_check(self):
        _, lines = vector_manifest.compare(BASE, regenerated())
        self.assertIn(
            "info signatures, body digests, salts and what frames seal are checked by the Swift vector tests, not here",
            lines)


class FileProbeTests(unittest.TestCase):
    """The probes above, on the session vectors in this tree."""

    @classmethod
    def setUpClass(cls):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "spec", "vectors", "session.json")
        with open(path) as handle:
            cls.file = json.load(handle)

    def probe(self, change):
        new = copy.deepcopy(self.file)
        change(new)
        return vector_manifest.compare(self.file, new)

    def test_the_file_passes_against_itself(self):
        passed, lines = self.probe(lambda new: None)
        self.assertTrue(passed, lines)

    def test_the_hello_swapped_for_the_routed_hello_fails(self):
        passed, _ = self.probe(lambda new: new["objects"].update(hello=new["objects"]["routed-hello"]))
        self.assertFalse(passed)

    def test_roster_1_swapped_for_roster_2_fails(self):
        passed, _ = self.probe(lambda new: new["objects"].update({"roster-1": new["objects"]["roster-2"]}))
        self.assertFalse(passed)

    def swapped(self, name, other):
        return self.probe(lambda new: new["objects"].update({name: new["objects"][other]}))

    def test_an_accept_key_swapped_for_one_spelled_otherwise_fails(self):
        for name, other in (
                ("accept-key-url-safe", "accept-key-unpadded"), ("accept-key-line-break", "accept-key-unused-bits-set"),
                ("accept-key-a-number", "accept-hello-hash-null")):
            passed, lines = self.swapped(name, other)
            self.assertFalse(passed, name)
            self.assertTrue(any(line.startswith(f"FAIL object {name} reads as at the base: body.") for line in lines))

    def test_an_accept_key_with_another_whitespace_character_fails(self):
        def retab(new):
            data = base64.b64decode(new["objects"]["accept-key-line-break"])
            self.assertEqual(data.count(b"\\n"), 1)
            new["objects"]["accept-key-line-break"] = base64.b64encode(data.replace(b"\\n", b"\\t")).decode()

        passed, lines = self.probe(retab)
        self.assertFalse(passed)
        self.assertTrue(any(
            line.startswith("FAIL object accept-key-line-break reads as at the base: body.public_key.whitespace")
            for line in lines), lines)

    def test_a_frame_swapped_with_its_pinned_members_fails(self):
        for name, other in (
                ("response-status-99", "response-status-600"), ("request-method-lowercase", "request-path-with-space"),
                ("request-truncated", "request-not-whole-buckets"), ("close-forged", "request-retyped-as-close"),
                ("request-retyped-as-close", "close-forged")):
            def swap(new):
                steps = {case["name"]: case["steps"] for case in new["cases"]}
                new["objects"][name] = new["objects"][other]
                for member in vector_manifest.PINNED:
                    steps[name][0].pop(member, None)
                    if member in steps[other][0]:
                        steps[name][0][member] = steps[other][0][member]

            passed, lines = self.probe(swap)
            self.assertFalse(passed, name)
            self.assertTrue(any(line.startswith("FAIL case ") and line.endswith(f"{name!r}: members changed: steps")
                                for line in lines), lines)

    def test_an_altered_session_id_fails(self):
        def alter(new):
            session_id = new["handshake"]["session_id"]
            new["handshake"]["session_id"] = ("0" if session_id[0] != "0" else "1") + session_id[1:]

        passed, lines = self.probe(alter)
        self.assertFalse(passed)
        self.assertIn("FAIL handshake session_id is what its objects give", lines)

if __name__ == "__main__":
    unittest.main()
