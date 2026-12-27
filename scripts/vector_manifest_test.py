import copy
import unittest

import vector_manifest


def case(name, expect="accepted", side="hello", **members):
    return dict(name=name, description=f"{name}.", side=side, steps=[{"object": name, "expect": expect}], **members)


BASE = {
    "description": "Vectors.",
    "fleet_id": "f",
    "now": 1,
    "rosters": ["roster-1"],
    "initiator": "laptop",
    "responder": "mac-2",
    "ki_seed": "a",
    "handshake": {"hello": "hello", "accept": "accept", "finish": "finish", "hello_hash": "00"},
    "objects": {"hello": "AA==", "hello-replayed": "AA==", "accept": "AA=="},
    "cases": [case("hello"), case("hello-replayed", "replayed"), case("accept", side="accept", hello="hello")],
}


def regenerated():
    """BASE as the generator writes it again: every key and object changed, nothing of the manifest."""
    new = copy.deepcopy(BASE)
    new["ki_seed"] = "b"
    new["handshake"]["hello_hash"] = "11"
    new["objects"] = {name: "BB==" for name in new["objects"]}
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


if __name__ == "__main__":
    unittest.main()
