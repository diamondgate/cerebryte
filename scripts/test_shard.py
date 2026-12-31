#!/usr/bin/env python3
"""Splits the Swift tests into disjoint, complete shards for CI.

SwiftPM has no --shard, so this reads the output of `swift test list` and prints a `--filter` regular expression
that selects one shard. The last shard holds the tests that drive a real coordinator or worker, so those keep a
test process of their own; the others share the rest by a stable hash of each test's suite (or, for a test
outside any suite, the test itself). The hash does not depend on the other tests, so adding a test never moves
another one. See the comment on the macos-shard job in .github/workflows/swift.yml.

Usage:
  swift test list --skip-build > tests.txt
  scripts/test_shard.py --total 4 --index 1 tests.txt   # prints the filter for shard 1 of 4
  scripts/test_shard.py --total 4 --check tests.txt     # fails unless every test is in exactly one shard
  scripts/test_shard.py --total 4 --members 1 tests.txt # prints the tests of shard 1, to compare with SwiftPM
"""

import argparse
import hashlib
import re
import sys

# The groups that drive a real coordinator or worker: two whole modules, and the gateway's suite that serves a
# coordinator on a loopback port and dials it.
REAL_PROCESS = re.compile(
    r"^(?:(?:CerebryteWorkerTests|CerebryteCoordinatorTests)\.|CerebryteGatewayTests\.GatewayLinkEndToEndTests$)"
)
# `swift test list` shows a test outside any suite as `Module.name()`, with `/File.swift:line:column` appended
# only when two files declare the same name.
SOURCE_LOCATION = re.compile(r"/[^/]*\.swift:\d+:\d+$")


def outside_a_suite(test_id):
    return "/" not in test_id or bool(SOURCE_LOCATION.search(test_id))


def group_of(test_id):
    """A suite's tests share a group (`Module.Suite`); a test outside any suite is its own group, without its
    source location, which moves when the file is edited."""
    return test_id.split("/", 1)[0]


def shard_of(group, total):
    """The 1-based shard of a group; the last shard is reserved for the real-process tests."""
    if REAL_PROCESS.match(group):
        return total
    digest = hashlib.sha256(group.encode()).digest()
    return int.from_bytes(digest[:8], "big") % (total - 1) + 1


def read_tests(lines):
    tests = [line.strip() for line in lines if line.strip()]
    if not tests:
        raise ValueError("no tests listed")
    return tests


def members(tests, total, index):
    return [t for t in tests if shard_of(group_of(t), total) == index]


def filter_for(tests, total, index):
    """A regular expression matching exactly the tests of one shard.

    A suite's tests match on `Module.Suite/`. SwiftPM matches a test outside any suite without its source
    location, so it matches on `Module.name()`: a function's name ends at its closing parenthesis, so no other
    test starts the same way.
    """
    if total < 2:
        raise ValueError("at least two shards are needed: one for the real-process tests, one for the rest")
    if not 1 <= index <= total:
        raise ValueError(f"shard {index} is outside 1..{total}")
    alternatives = sorted(
        {
            re.escape(group_of(t)) + ("" if outside_a_suite(t) else "/")
            for t in members(tests, total, index)
        }
    )
    if not alternatives:
        raise ValueError(f"shard {index} of {total} would run no tests")
    return "^(?:" + "|".join(alternatives) + ")"


def check(tests, total):
    """Matches every test against every shard's filter: each must match exactly one, its own."""
    if len(set(tests)) != len(tests):
        raise ValueError("a test is listed twice")
    patterns = [re.compile(filter_for(tests, total, i)) for i in range(1, total + 1)]
    counts = [0] * total
    for test in tests:
        hits = [i + 1 for i, pattern in enumerate(patterns) if pattern.search(test)]
        if hits != [shard_of(group_of(test), total)]:
            raise ValueError(f"{test} is in shards {hits}, not exactly its own")
        counts[hits[0] - 1] += 1
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--total", type=int, required=True, help="number of shards")
    parser.add_argument("--index", type=int, help="print the --filter pattern of this shard (1-based)")
    parser.add_argument("--members", type=int, help="print the tests of this shard (1-based)")
    parser.add_argument("--check", action="store_true", help="check the shards are disjoint and complete")
    parser.add_argument("list", help="output of `swift test list`")
    args = parser.parse_args()
    if [args.check, args.index is not None, args.members is not None].count(True) != 1:
        parser.error("give exactly one of --index, --members and --check")
    with open(args.list, encoding="utf-8") as f:
        tests = read_tests(f)
    try:
        if args.check:
            counts = check(tests, args.total)
            for i, n in enumerate(counts, 1):
                print(f"shard {i}/{args.total}: {n} tests")
            print(f"{sum(counts)} of {len(tests)} tests, each in exactly one shard")
        elif args.members is not None:
            filter_for(tests, args.total, args.members)
            print("\n".join(members(tests, args.total, args.members)))
        else:
            print(filter_for(tests, args.total, args.index))
    except ValueError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
