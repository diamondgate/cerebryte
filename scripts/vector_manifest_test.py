import base64
import copy
import json
import struct
import unittest

import vector_manifest


def case(name, expect="accepted", side="hello", **members):
    return dict(name=name, description=f"{name}.", side=side, steps=[{"object": name, "expect": expect}], **members)


def key(byte, count=32):
    return base64.b64encode(bytes([byte]) * count).decode()


def signed(body, header=b"header", salt=b"\x00" * 32):
    """`body` as a signed object's body, base64, framed as docs/spec/signed-object.md lays it out; no signature."""
    encoded = json.dumps(body).encode()
    section = salt + encoded
    framed = struct.pack(">I", len(header)) + header + b"\x11" * 32 + struct.pack(">I", len(section)) + section
    return base64.b64encode(framed + b"\x00").decode()


def roster(public_key, previous_hash="00", role="worker"):
    return {
        "previous_hash": previous_hash,
        "identities": [{"id": "linux-1", "identity_key": {"public_key": public_key}, "bindings": [{"role": role}]}],
        "roles": [{"name": "worker", "grants": []}],
    }


BASE = {
    "description": "Vectors.",
    "fleet_id": "f",
    "now": 1,
    "development_public_key": key(1, 97),
    "rosters": ["roster-1"],
    "initiator": "laptop",
    "responder": "mac-2",
    "ki_seed": key(2),
    "kr_seed": key(3),
    "handshake": {"hello": "hello", "accept": "accept", "finish": "finish", "hello_hash": "00"},
    "objects": {"roster-1": signed(roster(key(4))), "hello": "AA==", "hello-replayed": "AA==", "accept": "AA=="},
    "cases": [case("hello"), case("hello-replayed", "replayed"), case("accept", side="accept", hello="hello")],
}


def regenerated():
    """BASE as the generator writes it again: every key and object changed, nothing of the manifest."""
    new = copy.deepcopy(BASE)
    new["development_public_key"] = key(5, 97)
    new["ki_seed"] = key(6)
    new["kr_seed"] = key(7)
    new["handshake"]["hello_hash"] = "11"
    new["objects"] = {name: "BB==" for name in new["objects"]}
    new["objects"]["roster-1"] = signed(roster(key(8), previous_hash="11"), salt=b"\x01" * 32)
    return new


class ManifestTests(unittest.TestCase):
    def test_a_regenerated_file_with_cases_appended_passes(self):
        new = regenerated()
        new["objects"]["routed-hello"] = "CC=="
        new["cases"].append(case("routed-hello", service="model", responder="linux-1"))
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed, lines)
        self.assertIn("info 1 cases appended after the last base case:", lines)
        self.assertIn("       routed-hello (hello service=model responder=linux-1): accepted", lines)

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

    def test_a_roster_whose_keys_and_hash_alone_were_drawn_again_is_unchanged(self):
        passed, lines = vector_manifest.compare(BASE, regenerated())
        self.assertTrue(passed, lines)
        self.assertIn("info roster roster-1 body, keys and hashes aside: unchanged", lines)

    def test_a_roster_body_difference_is_reported_not_failed(self):
        new = regenerated()
        body = roster(key(8), previous_hash="11", role="model-gateway")
        body["roles"].append({"name": "model-gateway", "grants": []})
        new["objects"]["roster-1"] = signed(body)
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed, lines)
        self.assertIn(
            "info roster roster-1 body, keys and hashes aside: identities.linux-1.bindings[0].role changed; "
            "roles.model-gateway added",
            lines)

    def test_a_roster_that_does_not_read_is_reported_not_failed(self):
        new = regenerated()
        new["objects"]["roster-1"] = "AA=="
        passed, lines = vector_manifest.compare(BASE, new)
        self.assertTrue(passed, lines)
        self.assertIn("info roster roster-1: body not readable at the file", lines)

    def test_the_output_says_the_object_bytes_are_checked_by_the_swift_tests(self):
        _, lines = vector_manifest.compare(BASE, regenerated())
        self.assertIn(
            "info object bytes (signatures, sealed frames) are checked by the Swift vector tests, not here", lines)


if __name__ == "__main__":
    unittest.main()
