import json
import os
import tempfile
import unittest

import spelling_guard


def rules_data():
    with open(spelling_guard.RULES, encoding="utf-8") as file:
        return json.load(file)


class SelfCheckTests(unittest.TestCase):
    """The cases in spelling-rules.json, which the Swift guard checks too."""

    def setUp(self):
        self.rules = spelling_guard.load()

    def test_every_case_finds_exactly_its_words(self):
        for case in self.rules.self_check:
            with self.subTest(line=case["line"], path=case["path"]):
                self.assertEqual(spelling_guard.british_words(self.rules, case["line"], case["path"]), case["words"])

    def test_every_spelling_has_a_case_that_finds_it(self):
        found = " ".join(word.lower() for case in self.rules.self_check for word in case["words"])
        for stem in self.rules.stems:
            with self.subTest(stem=stem):
                self.assertIn(stem, found)

    def test_every_exception_has_a_case_it_blanks(self):
        for index, (where, pattern) in enumerate(self.rules.exceptions):
            with self.subTest(exception=index):
                self.assertTrue(
                    any(
                        pattern.search(case["line"]) and (where is None or where == case["path"])
                        for case in self.rules.self_check
                    )
                )

    def test_each_stem_is_where_its_pattern_starts(self):
        for spelling in rules_data()["spellings"]:
            with self.subTest(stem=spelling["stem"]):
                self.assertTrue(spelling["pattern"].lower().startswith(spelling["stem"]))


class TreeTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = self.dir.name
        data = rules_data()
        data["minimum_files"] = 0
        self.rules = spelling_guard.Rules(data)
        for name in self.rules.checked_paths:
            if "." in name:
                self.write(name, "")
            else:
                os.makedirs(os.path.join(self.root, name))
        # Keeps every exception in use, so only what a test adds is found.
        self.write("Sources/CerebryteEnrollment/FingerprintWords.swift", "art artefact\n")
        self.write("Sources/A.swift", "Task.isCancelled; group.isCancelled\n")

    def write(self, path, text, encoding="utf-8"):
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding=encoding) as file:
            file.write(text)

    def test_a_clean_tree_has_no_findings(self):
        self.assertEqual(spelling_guard.findings(self.rules, self.root), [])

    def test_a_hit_names_its_file_line_and_word(self):
        self.write("docs/guide.md", "one\nthe job is cancelled\n")
        self.assertEqual(spelling_guard.findings(self.rules, self.root), ["docs/guide.md:2: cancelled"])

    def test_hidden_files_and_directories_are_left_out(self):
        self.write("docs/.notes", "cancelled\n")
        self.write("docs/.cache/page.md", "cancelled\n")
        self.assertEqual(spelling_guard.findings(self.rules, self.root), [])

    def test_a_file_that_is_not_utf8_is_a_finding(self):
        with open(os.path.join(self.root, "spec", "blob"), "wb") as file:
            file.write(b"\xff\xfe")
        self.assertEqual(spelling_guard.findings(self.rules, self.root), ["spec/blob: not UTF-8"])

    def test_an_exception_that_matches_nothing_is_a_finding(self):
        self.write("Sources/A.swift", "Task.isCancelled\n")
        self.assertEqual(
            spelling_guard.findings(self.rules, self.root), ["exception 1 matches nothing any longer; remove it"]
        )

    def test_too_few_files_is_a_finding(self):
        data = rules_data()
        rules = spelling_guard.Rules(data)
        self.assertIn(
            f"found only {len(spelling_guard.checked_files(rules, self.root))} files under {self.root}",
            spelling_guard.findings(rules, self.root),
        )

    def test_a_missing_checked_path_fails(self):
        os.remove(os.path.join(self.root, "README.md"))
        with self.assertRaises(FileNotFoundError):
            spelling_guard.findings(self.rules, self.root)


class RepositoryTests(unittest.TestCase):
    def test_the_repository_has_no_findings(self):
        self.assertEqual(spelling_guard.main([]), 0)


if __name__ == "__main__":
    unittest.main()
