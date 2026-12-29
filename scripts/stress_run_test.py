import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest

import stress_run

START = "Tue Dec 29 08:12:01 2026"
LATER = "Tue Dec 29 08:12:09 2026"


class OptionTests(unittest.TestCase):
    def test_the_defaults(self):
        options = stress_run.parse_args(["--filter", "Suite"])
        self.assertEqual(
            (options.lanes, options.burners, options.runs, options.time_limit), (4, 16, 16, 30)
        )

    def test_each_setting_is_refused_outside_its_range(self):
        for option, low, high in (
            ("--lanes", 1, 16),
            ("--burners", 0, 64),
            ("--runs", 1, 1000),
            ("--time-limit", 1, 240),
        ):
            for value in (low, high):
                stress_run.parse_args(["--filter", "Suite", option, str(value)])
            for value in (low - 1, high + 1):
                with self.subTest(option=option, value=value), self.assertRaises(SystemExit):
                    stress_run.parse_args(["--filter", "Suite", option, str(value)])

    def test_a_filter_is_required(self):
        with self.assertRaises(SystemExit):
            stress_run.parse_args([])


class ProcessTableTests(unittest.TestCase):
    def test_reads_pid_parent_and_start(self):
        table = stress_run.read_table(f"  10     1    10 {START}    \n  11    10    10 {LATER}\n\n")
        self.assertEqual(table, {10: (1, 10, START), 11: (10, 10, LATER)})

    def test_descendants_follow_parents_from_the_roots(self):
        table = stress_run.read_table(f"10 1 10 {START}\n11 10 10 {START}\n12 11 12 {LATER}\n13 1 13 {START}\n")
        self.assertEqual(
            stress_run.descendants(table, {10}), {(11, START), (12, LATER)}
        )

    def test_a_process_that_left_its_parent_is_found_by_its_group(self):
        # 12 led its own group under 11 and was reparented; 13 is in 12's group, under launchd.
        table = stress_run.read_table(f"10 1 10 {START}\n12 1 12 {LATER}\n13 1 12 {LATER}\n14 1 14 {LATER}\n")
        self.assertEqual(stress_run.descendants(table, {10, 12}), {(13, LATER)})

    def test_a_reused_id_with_the_same_command_is_not_counted(self):
        recorded = {(12, START)}
        now = stress_run.read_table(f"12 1 12 {LATER}\n")
        self.assertEqual(stress_run.still_running(recorded, now), set())

    def test_one_still_running_with_its_recorded_start_is_counted(self):
        recorded = {(12, START), (14, START)}
        now = stress_run.read_table(f"12 1 12 {START}\n")
        self.assertEqual(stress_run.still_running(recorded, now), {(12, START)})


class FailureTests(unittest.TestCase):
    def test_names_swift_testing_and_xctest_failures(self):
        output = "\n".join(
            [
                '✘ Test killedChildIsWaitedFor() recorded an issue at A.swift:3:2: Expectation failed',
                '✘ Test killedChildIsWaitedFor() failed after 2.1 seconds with 1 issue.',
                '✔ Test fine() passed after 0.1 seconds.',
                "Test Case '-[CerebryteCoreTests.OldTests testOne]' failed (0.01 seconds).",
                '✘ Test run with 3 tests in 1 suite failed after 2.2 seconds with 1 issue.',
            ]
        )
        self.assertEqual(
            stress_run.failed_tests(output),
            ["killedChildIsWaitedFor()", "-[CerebryteCoreTests.OldTests testOne]"],
        )


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # A zombie of ours still answers; reap it if so.
    try:
        done, _ = os.waitpid(pid, os.WNOHANG)
        return done == 0
    except ChildProcessError:
        return True


class RunTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)

    def run_with(self, lane, runs=1, lanes=2, burners=1, seconds=20):
        lines = []
        result = stress_run.run(
            lane_command=lane,
            lanes=lanes,
            burners=burners,
            runs=runs,
            seconds=seconds,
            work=self.work.name,
            say=lines.append,
        )
        return result, "\n".join(lines)

    def test_a_clean_run_passes(self):
        result, text = self.run_with([sys.executable, "-c", "print('✔ Test fine() passed')"], runs=2)
        self.assertEqual(result.exit_code, 0, text)
        self.assertEqual(result.runs, 2)
        self.assertEqual(result.failures, [])
        self.assertEqual(result.left_running, [])

    def test_a_failing_lane_names_its_test(self):
        lane = [sys.executable, "-c", "print('✘ Test broken() failed after 1 seconds with 1 issue.'); exit(1)"]
        result, text = self.run_with(lane)
        self.assertEqual(result.exit_code, 1)
        self.assertIn("broken()", text)

    def test_a_process_a_lane_leaves_running_is_counted_and_ended(self):
        lane = ["/bin/sh", "-c", "sleep 30 & sleep 1"]
        result, text = self.run_with(lane, lanes=1, burners=0)
        self.assertEqual(result.exit_code, 1, text)
        self.assertEqual(len(result.left_running), 1, text)
        pid, _ = result.left_running[0]
        self.assertFalse(alive(pid))
        self.assertIn("ended", text)

    def test_the_environment_given_reaches_the_runs(self):
        lane = [sys.executable, "-c", "import os, sys; sys.exit(0 if os.environ.get('STRESS_RUN_PROBE') == '1' else 1)"]
        lines = []
        result = stress_run.run(
            lane_command=lane, lanes=1, burners=0, runs=1, seconds=20, work=self.work.name, say=lines.append,
            env={**os.environ, "STRESS_RUN_PROBE": "1"},
        )
        self.assertEqual(result.exit_code, 0, "\n".join(lines))
        self.assertNotIn("STRESS_RUN_PROBE", os.environ)

    def test_main_refuses_other_platforms(self):
        real = sys.platform
        sys.platform = "linux"
        try:
            self.assertEqual(stress_run.main(["--filter", "Suite"]), 2)
        finally:
            sys.platform = real

    def test_the_time_limit_ends_only_its_own_processes(self):
        bystander = subprocess.Popen(["/bin/sleep", "30"], start_new_session=True)
        self.addCleanup(lambda: (bystander.kill(), bystander.wait()))
        lane = ["/bin/sh", "-c", "sleep 30 & sleep 30"]
        started = time.monotonic()
        result, text = self.run_with(lane, runs=5, lanes=2, burners=2, seconds=3)
        self.assertLess(time.monotonic() - started, 15, text)
        self.assertTrue(result.timed_out, text)
        self.assertNotEqual(result.exit_code, 0)
        self.assertGreaterEqual(len(result.ended), 6, text)
        for pid, _ in result.ended:
            self.assertFalse(alive(pid), text)
        self.assertIsNone(bystander.poll())
        self.assertNotIn(bystander.pid, [pid for pid, _ in result.ended])


if __name__ == "__main__":
    unittest.main()
