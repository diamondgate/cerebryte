import os
import tempfile
import unittest

import gitleaks_gate


class GateTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.report = os.path.join(self.dir.name, "results.sarif")
        self.output = os.path.join(self.dir.name, "output")
        os.environ["GITHUB_OUTPUT"] = self.output
        self.addCleanup(os.environ.pop, "GITHUB_OUTPUT")

    def run_gate(self, outcome, report_exists, final=False):
        if report_exists:
            open(self.report, "w").close()
        args = ["--outcome", outcome, "--report", self.report] + (["--final"] if final else [])
        code = gitleaks_gate.main(args)
        with open(self.output) as handle:
            return code, handle.read().strip()

    def test_clean_scan_passes_without_retry(self):
        self.assertEqual(self.run_gate("success", True), (0, "retry=false"))

    def test_outage_before_the_scan_is_retried(self):
        self.assertEqual(self.run_gate("failure", False), (0, "retry=true"))

    def test_finding_fails_at_once_without_retry(self):
        self.assertEqual(self.run_gate("failure", True), (1, "retry=false"))

    def test_outage_on_the_last_attempt_fails(self):
        self.assertEqual(self.run_gate("failure", False, final=True), (1, "retry=false"))

    def test_clean_scan_on_the_last_attempt_passes(self):
        self.assertEqual(self.run_gate("success", True, final=True), (0, "retry=false"))

    def test_finding_on_the_last_attempt_fails(self):
        self.assertEqual(self.run_gate("failure", True, final=True), (1, "retry=false"))

    def test_classify(self):
        self.assertEqual(gitleaks_gate.classify("failure", False), gitleaks_gate.UNAVAILABLE)
        self.assertEqual(gitleaks_gate.classify("success", False), gitleaks_gate.CLEAN)


if __name__ == "__main__":
    unittest.main()
