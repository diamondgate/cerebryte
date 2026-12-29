#!/usr/bin/env python3
"""Runs chosen tests many times, side by side, under load it makes itself, to bring out failures that only show
on a busy Mac. It runs on macOS only. It builds the tests once, then runs batches of the test bundle through the
toolchain's testing helper, as CI's shard job does. While it runs, processes busy-loop on the CPU (the burners).

After each batch it lists every process the batch started that is still running. A process is known by its id and
its start time together: an id alone, or an id with its command line, is reused under load, and a new process with
the same command line is not one left running. A process is found by its parent or its process group while the batch
runs, looked at every 100 ms, so one that leaves both its parent and every group seen between two looks is missed.

It stops at its time limit. Whether it stops there or finishes, it ends only the processes it started (its
burners, its test runs and the processes they started), each checked by its start time first, and says what it
ended.

Usage:
  scripts/stress_run.py --filter 'CerebryteCommandTests.ChildProcessTests'
  scripts/stress_run.py --filter 'quittingKills' --lanes 8 --burners 32 --runs 100 --time-limit 60
  scripts/stress_run.py --filter 'Suite' --swift 'swiftly run swift +6.3.3'

It exits 0 when every run passed and left nothing running, 1 when a test failed, a run left a process running, or
the time limit came before every run finished, and 2 for a usage error or when it is not run on macOS.
"""

import argparse
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import time
from dataclasses import dataclass, field

SETTINGS = {
    # option: (default, lowest, highest, help)
    "lanes": (4, 1, 16, "test runs side by side"),
    "burners": (16, 0, 64, "processes that keep the CPU busy"),
    "runs": (16, 1, 1000, "batches"),
    "time_limit": (30, 1, 240, "minutes for the whole run, the build included"),
}
POLL_SECONDS = 0.1
# A process the batch started gets this long after the batch's runs exit before it counts as left running.
SETTLE_SECONDS = 0.5
SCRATCH = ".build-ci/stress"
BUNDLE = "cerebrytePackageTests.xctest/Contents/MacOS/cerebrytePackageTests"
BURNER = "while True: pass"

FAILED_SWIFT_TESTING = re.compile(r"^✘ Test (?!run with )(.+?) failed after ")
FAILED_XCTEST = re.compile(r"^Test Case '(.+?)' failed ")


def in_range(name):
    _, low, high, _ = SETTINGS[name]

    def parse(text):
        value = int(text)
        if not low <= value <= high:
            raise argparse.ArgumentTypeError(f"must be {low} to {high}")
        return value

    return parse


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Run chosen tests side by side under load.", allow_abbrev=False
    )
    parser.add_argument("--filter", required=True, help="the tests to run, as for `swift test --filter`")
    for name, (default, low, high, text) in SETTINGS.items():
        parser.add_argument(
            "--" + name.replace("_", "-"),
            type=in_range(name),
            default=default,
            help=f"{text}, {low} to {high} (default {default})",
        )
    parser.add_argument("--swift", default="swift", help="the command that runs swift (default `swift`)")
    return parser.parse_args(argv)


def read_table(text):
    """{pid: (parent pid, process group, start time)} from `ps -A -o pid=,ppid=,pgid=,lstart=`."""
    table = {}
    for line in text.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4:
            table[int(parts[0])] = (int(parts[1]), int(parts[2]), parts[3].strip())
    return table


def snapshot():
    output = subprocess.run(
        ["ps", "-A", "-o", "pid=,ppid=,pgid=,lstart="],
        capture_output=True,
        text=True,
        check=True,
        env={**os.environ, "LC_ALL": "C"},
    ).stdout
    return read_table(output)


def descendants(table, roots):
    """The (pid, start) of every process in the table below one of the root pids, or in the process group of one
    of them or of a process found: a group keeps its id after its leader's parent changes, so a process that leaves
    its parent between two looks is still found by its group."""
    found = set()
    parents = set(roots)
    while True:
        new = {
            (pid, start)
            for pid, (ppid, pgid, start) in table.items()
            if (ppid in parents or pgid in parents) and pid not in parents
        } - found
        if not new:
            return found
        found |= new
        parents |= {pid for pid, _ in new}


def still_running(keys, table):
    """The keys whose process is in the table with the same start time: a reused id does not match."""
    return {(pid, start) for pid, start in keys if pid in table and table[pid][2] == start}


def failed_tests(output):
    names = []
    for line in output.splitlines():
        match = FAILED_SWIFT_TESTING.match(line) or FAILED_XCTEST.match(line)
        if match and match.group(1) not in names:
            names.append(match.group(1))
    return names


def end(keys, wait_seconds=2.0):
    """Kills each process that is still the one recorded, and returns those it killed."""
    ended = sorted(still_running(keys, snapshot()))
    for pid, _ in ended:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + wait_seconds
    while still_running(ended, snapshot()) and time.monotonic() < deadline:
        time.sleep(POLL_SECONDS)
    return ended


@dataclass
class Result:
    runs: int = 0
    failures: list = field(default_factory=list)
    left_running: list = field(default_factory=list)
    ended: list = field(default_factory=list)
    timed_out: bool = False

    @property
    def exit_code(self):
        return 1 if self.failures or self.left_running or self.timed_out else 0


def start_child(command, output, env=None):
    process = subprocess.Popen(
        command, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT, start_new_session=True, env=env
    )
    # Our own child: its id is not reused before we reap it, so its start time now is its own.
    start = snapshot().get(process.pid, (None, None, None))[2]
    return process, (process.pid, start)


def end_children(processes):
    """Kills and reaps our own children, which cannot have been reused while unreaped."""
    ended = []
    for process, key in processes:
        if process.poll() is None:
            process.kill()
            process.wait()
            ended.append(key)
    return ended


def run(lane_command, lanes, burners, runs, seconds, work, say, env=None):
    """Runs `runs` batches of `lanes` copies of lane_command, in the environment `env` (this one's when None),
    beside `burners` burners, for at most `seconds`."""
    deadline = time.monotonic() + seconds
    result = Result()
    os.makedirs(work, exist_ok=True)
    burning = [start_child([sys.executable, "-c", BURNER], subprocess.DEVNULL) for _ in range(burners)]
    try:
        for batch in range(1, runs + 1):
            if time.monotonic() >= deadline:
                result.timed_out = True
                break
            logs = [os.path.join(work, f"run-{batch}-lane-{lane}.log") for lane in range(1, lanes + 1)]
            files = [open(path, "wb") for path in logs]
            try:
                started = [start_child(lane_command, f, env) for f in files]
            finally:
                for f in files:
                    f.close()
            seen = set()
            while any(process.poll() is None for process, _ in started):
                if time.monotonic() >= deadline:
                    result.timed_out = True
                    break
                table = snapshot()
                roots = {process.pid for process, _ in started} | {pid for pid, _ in still_running(seen, table)}
                seen |= descendants(table, roots)
                time.sleep(POLL_SECONDS)
            if result.timed_out:
                result.ended += end_children(started) + end(seen)
                break
            time.sleep(SETTLE_SECONDS)
            left = sorted(still_running(seen, snapshot()))
            result.runs = batch
            for (process, _), path in zip(started, logs):
                with open(path, encoding="utf-8", errors="replace") as f:
                    names = failed_tests(f.read())
                if process.returncode != 0 and not names:
                    names = [f"(no test named; status {process.returncode})"]
                for name in names:
                    result.failures.append((batch, name, path))
                    say(f"run {batch}: failed: {name} (log {path})")
            if left:
                result.left_running += left
                listed = ", ".join(f"{pid} started {start}" for pid, start in left)
                say(f"run {batch}: {len(left)} process(es) left running: {listed}")
                ended = end(left)
                result.ended += ended
                if ended:
                    say(f"run {batch}: ended " + ", ".join(str(p) for p, _ in ended))
            say(f"run {batch} of {runs} done")
    finally:
        result.ended += end_children(burning)
    if result.timed_out:
        say(f"stopped at the time limit; ended {len(result.ended)} process(es) it started")
    return result


def resolve_bundle(swift, scratch):
    info = json.loads(subprocess.run(swift + ["-print-target-info"], capture_output=True, check=True).stdout)
    usr = os.path.dirname(os.path.dirname(info["paths"]["runtimeResourcePath"]))
    triple = info["target"]["unversionedTriple"]
    helper = os.path.join(usr, "libexec/swift/pm/swiftpm-testing-helper")
    bundle = os.path.join(os.getcwd(), scratch, triple, "debug", BUNDLE)
    platform = subprocess.run(
        ["xcrun", "--sdk", "macosx", "--show-sdk-platform-path"], capture_output=True, text=True, check=True
    ).stdout.strip()
    env = {
        **os.environ,
        "NO_COLOR": "1",
        "DYLD_FRAMEWORK_PATH": (
            f"{platform}/Developer/Library/Frameworks:{platform}/Developer/Library/PrivateFrameworks"
        ),
        "DYLD_LIBRARY_PATH": f"{usr}/lib/swift/macosx/testing:{platform}/Developer/usr/lib",
    }
    return helper, bundle, env


def main(argv):
    options = parse_args(argv)
    if sys.platform != "darwin":
        print("stress_run: runs on macOS only: it finds the test bundle and its frameworks with xcrun", file=sys.stderr)
        return 2
    seconds = options.time_limit * 60
    started = time.monotonic()
    swift = shlex.split(options.swift)
    say = lambda line: print(f"stress_run: {line}", flush=True)
    say("building the tests")
    try:
        subprocess.run(swift + ["build", "--build-tests", "--scratch-path", SCRATCH], check=True, timeout=seconds)
    except subprocess.TimeoutExpired:
        say("stopped at the time limit while building")
        return 1
    except subprocess.CalledProcessError as error:
        say(f"the build failed with status {error.returncode}")
        return 1
    helper, bundle, env = resolve_bundle(swift, SCRATCH)
    for path, what in ((helper, "testing helper"), (bundle, "test bundle")):
        if not os.access(path, os.X_OK):
            say(f"there is no {what} at {path}")
            return 1
    lane = [helper, "--test-bundle-path", bundle, bundle, "--testing-library", "swift-testing"]
    lane += ["--filter", options.filter]
    result = run(
        lane_command=lane,
        lanes=options.lanes,
        burners=options.burners,
        runs=options.runs,
        seconds=max(1, seconds - (time.monotonic() - started)),
        work=os.path.join(SCRATCH, "logs"),
        say=say,
        env=env,
    )
    say(
        f"{result.runs} of {options.runs} runs, {len(result.failures)} failure(s), "
        f"{len(result.left_running)} process(es) left running, {time.monotonic() - started:.0f} s"
    )
    return result.exit_code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
