import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS = os.path.dirname(os.path.abspath(__file__))
SCRIPT = "set-engine-version.sh"
CONSTANT = os.path.join("Sources", "CerebryteCore", "CerebryteVersion.swift")

SOURCE = """/// The engine's release version, reported by every component.
public enum CerebryteVersion {
  public static let current = "%s"
}
"""


class SetEngineVersionTests(unittest.TestCase):
    """The script on a copy of itself and of the constant, so that no test touches the checkout."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = directory.name
        os.makedirs(os.path.join(self.root, "scripts"))
        os.makedirs(os.path.join(self.root, os.path.dirname(CONSTANT)))
        shutil.copy(os.path.join(SCRIPTS, SCRIPT), os.path.join(self.root, "scripts", SCRIPT))
        self.write(SOURCE % "0.1.0-dev")

    def write(self, text):
        with open(os.path.join(self.root, CONSTANT), "w", encoding="utf-8") as file:
            file.write(text)

    def read(self):
        with open(os.path.join(self.root, CONSTANT), encoding="utf-8") as file:
            return file.read()

    def run_script(self, *arguments):
        return subprocess.run(
            [os.path.join(self.root, "scripts", SCRIPT), *arguments],
            capture_output=True,
            text=True,
            cwd=tempfile.gettempdir(),
        )

    def test_a_version_rewrites_the_constant_and_nothing_else(self):
        for version in ["0.1.0", "0.2.1-dev", "1.0.0-alpha.1", "1.0.0-rc.1+build.5", "10.20.30", "1.0.0+001"]:
            with self.subTest(version=version):
                result = self.run_script(version)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.read(), SOURCE % version)

    def test_an_argument_that_is_not_semver_is_refused_and_nothing_changes(self):
        refused = [
            "", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.3-", "1.2.3+", "1.2.3-01", "1.2.3-a..b", "v1.2.3",
            "1.2.3 ", "1.2.3\n", "1.2.3\n2.0.0", '1.2.3"', "1.2.3/e", "1.2.3&",
        ]
        for version in refused:
            with self.subTest(version=version):
                result = self.run_script(version)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("not a SemVer 2.0.0 version", result.stderr)
                self.assertEqual(self.read(), SOURCE % "0.1.0-dev")

    def test_a_version_longer_than_a_roster_may_require_is_refused(self):
        longest = "1.0.0+" + "a" * 249
        self.assertEqual(self.run_script(longest).returncode, 0)
        self.assertEqual(self.read(), SOURCE % longest)
        for arguments, constant in [([longest + "a"], longest), (["--show"], longest + "a")]:
            with self.subTest(arguments=arguments):
                self.write(SOURCE % constant)
                result = self.run_script(*arguments)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("longer than 255 bytes", result.stderr)
                self.assertEqual(self.read(), SOURCE % constant)

    def test_it_takes_exactly_one_argument(self):
        for arguments in [[], ["1.0.0", "2.0.0"]]:
            with self.subTest(arguments=arguments):
                self.assertNotEqual(self.run_script(*arguments).returncode, 0)
                self.assertEqual(self.read(), SOURCE % "0.1.0-dev")

    def test_show_prints_the_constant(self):
        self.write(SOURCE % "0.3.0-dev")
        result = self.run_script("--show")
        self.assertEqual((result.returncode, result.stdout), (0, "0.3.0-dev\n"), result.stderr)

    def test_show_refuses_a_constant_that_is_not_semver(self):
        self.write(SOURCE % "0.3")
        result = self.run_script("--show")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("not a SemVer 2.0.0 version", result.stderr)

    def test_a_file_without_the_constant_is_refused(self):
        for text in ["public enum CerebryteVersion {}\n", SOURCE % "1.0.0" + SOURCE % "2.0.0"]:
            for argument in ["--show", "3.0.0"]:
                with self.subTest(text=text, argument=argument):
                    self.write(text)
                    result = self.run_script(argument)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("exactly one", result.stderr)
                    self.assertEqual(self.read(), text)

    def test_the_checked_in_constant_is_one_the_script_reads(self):
        script = os.path.join(SCRIPTS, SCRIPT)
        result = subprocess.run([script, "--show"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
