import re
import unittest

import test_shard

TESTS = [
    "CerebryteCoreTests.aFreeTest()/A.swift:3:2",
    "CerebryteCoreTests.aFreeTest()/B.swift:7:2",
    "CerebryteCoreTests.aFreeTestWithArguments(x:)",
    "CerebryteCoreTests.Suite/one()",
    "CerebryteCoreTests.Suite/two()",
    "CerebryteCoreTests.SuiteB/one()",
    "CerebryteCoreTests.Outer/Inner/deep()",
    "CerebryteQueueTests.Suite/one()",
    "CerebryteWorkerTests.aWorkerTest()/W.swift:1:2",
    "CerebryteWorkerTests.WorkerSuite/one()",
    "CerebryteCoordinatorTests.CoordinatorSuite/one()",
    "CerebryteGatewayTests.GatewayLinkEndToEndTests/one()",
    "CerebryteGatewayTests.GatewayLinkEndToEndTestsLater/one()",
    "CerebryteGatewayTests.Suite/one()",
] + [f"CerebryteProtocolTests.test{i}()" for i in range(40)]


class ShardTests(unittest.TestCase):
    def test_every_test_is_in_exactly_one_shard(self):
        for total in (2, 3, 4):
            counts = test_shard.check(TESTS, total)
            self.assertEqual(sum(counts), len(TESTS))

    def test_real_process_tests_have_the_last_shard_alone(self):
        shard = test_shard.filter_for(TESTS, 4, 4)
        matched = [t for t in TESTS if re.search(shard, t)]
        self.assertEqual(
            matched,
            [
                "CerebryteWorkerTests.aWorkerTest()/W.swift:1:2",
                "CerebryteWorkerTests.WorkerSuite/one()",
                "CerebryteCoordinatorTests.CoordinatorSuite/one()",
                "CerebryteGatewayTests.GatewayLinkEndToEndTests/one()",
            ],
        )

    def test_the_gateways_link_suite_is_a_real_process_one_and_its_other_suites_are_not(self):
        total = 4
        self.assertEqual(
            test_shard.shard_of(test_shard.group_of("CerebryteGatewayTests.GatewayLinkEndToEndTests/one()"), total),
            total,
        )
        for other in ("CerebryteGatewayTests.GatewayLinkEndToEndTestsLater/one()", "CerebryteGatewayTests.Suite/one()"):
            self.assertNotEqual(test_shard.shard_of(test_shard.group_of(other), total), total, other)

    def test_a_suite_stays_in_one_shard(self):
        patterns = [re.compile(test_shard.filter_for(TESTS, 3, i)) for i in (1, 2, 3)]
        suite = [t for t in TESTS if t.startswith("CerebryteCoreTests.Suite/")]
        self.assertEqual(len({i for t in suite for i, p in enumerate(patterns) if p.search(t)}), 1)

    def test_a_test_matches_only_the_shard_of_its_own_group(self):
        total = 4
        patterns = [re.compile(test_shard.filter_for(TESTS, total, i)) for i in range(1, total + 1)]
        for test in TESTS:
            expected = test_shard.shard_of(test_shard.group_of(test), total)
            self.assertEqual([i + 1 for i, p in enumerate(patterns) if p.search(test)], [expected], test)

    def test_a_function_outside_a_suite_matches_without_its_location(self):
        total = 3
        test = "CerebryteCoreTests.aFreeTest()/A.swift:3:2"
        index = test_shard.shard_of(test_shard.group_of(test), total)
        pattern = re.compile(test_shard.filter_for(TESTS, total, index))
        self.assertTrue(pattern.search("CerebryteCoreTests.aFreeTest()"))

    def test_moving_a_function_within_its_file_changes_no_filter(self):
        moved = [t.replace("A.swift:3:2", "A.swift:30:2") for t in TESTS]
        for index in (1, 2, 3):
            self.assertEqual(test_shard.filter_for(TESTS, 3, index), test_shard.filter_for(moved, 3, index))

    def test_members_are_the_tests_of_one_shard(self):
        listed = [t for i in (1, 2, 3, 4) for t in test_shard.members(TESTS, 4, i)]
        self.assertEqual(sorted(listed), sorted(TESTS))

    def test_a_new_test_moves_no_other_test(self):
        before = {t: test_shard.shard_of(test_shard.group_of(t), 4) for t in TESTS}
        after = {t: test_shard.shard_of(test_shard.group_of(t), 4) for t in TESTS + ["CerebryteCoreTests.added()"]}
        self.assertEqual({t: after[t] for t in TESTS}, before)

    def test_special_characters_in_names_are_escaped(self):
        tests = [
            "CerebryteCoreTests.a.b(c:)/A.swift:1:2",
            "CerebryteCoreTests.axb(c:)",
            "CerebryteWorkerTests.w()/W.swift:1:2",
        ]
        self.assertEqual(sum(test_shard.check(tests, 2)), 3)

    def test_an_empty_shard_is_refused(self):
        with self.assertRaises(ValueError):
            test_shard.filter_for(["CerebryteCoreTests.only()"], 3, 3)

    def test_an_empty_list_is_refused(self):
        with self.assertRaises(ValueError):
            test_shard.read_tests(["", "\n"])

    def test_a_duplicate_is_refused(self):
        with self.assertRaises(ValueError):
            test_shard.check(["A.Suite/b()", "A.Suite/b()"], 2)

    def test_shard_out_of_range_is_refused(self):
        for index in (0, 5):
            with self.assertRaises(ValueError):
                test_shard.filter_for(TESTS, 4, index)


if __name__ == "__main__":
    unittest.main()
