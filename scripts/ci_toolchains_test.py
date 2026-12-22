import contextlib
import io
import os
import tempfile
import unittest

import ci_toolchains

HERE = os.path.dirname(os.path.abspath(__file__))

WORKFLOW = """name: swift
jobs:
  changes:
    runs-on: ubuntu-latest
  macos-shard:
    name: macos shard
    runs-on: macos-26  # the runner
    steps:
      - run: swift --version
  macos:
    runs-on: ubuntu-latest
  linux:
    runs-on: ubuntu-24.04-arm
    env:
      SWIFT_IMAGE: swift:6.2-noble@sha256:0c3cb5ee
      SWIFT_LOCAL_IMAGE: cerebryte-ci/swift:6.2-noble
"""

SWIFTLY_LIST = """Installed release toolchains
----------------------------
Swift 6.3.3 (in use) (default)
Swift 6.2.4
Swift 6.2.10
Swift 6.20.1

Installed snapshot toolchains
-----------------------------
"""

PACKAGE = """var targets: [Target] = [
  .target(name: "Core", swiftSettings: strict),
  .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
  .target(
    name: "Storage",
    dependencies: ["Core", .product(name: "Crypto", package: "swift-crypto")]
  ),
  .executableTarget(
    name: "tool", dependencies: [.product(name: "Yams", package: "Yams")]),
  .plugin(name: "ToolPlugin", capability: .buildTool(), dependencies: ["tool"]),
  .testTarget(name: "CoreTests", dependencies: ["Core"]),
]

#if os(macOS)
  targets += [
    .target(name: "Worker"),
    .testTarget(name: "WorkerTests", dependencies: ["Worker"]),
  ]
#endif
"""


class WorkflowTests(unittest.TestCase):
    def test_the_macos_swift_follows_the_shard_jobs_runner(self):
        self.assertEqual(ci_toolchains.macos_swift(WORKFLOW), "6.3.3")
        self.assertEqual(ci_toolchains.sdk_major(WORKFLOW), "26")

    def test_an_unknown_runner_is_named(self):
        with self.assertRaisesRegex(ci_toolchains.Missing, "macos-27"):
            ci_toolchains.macos_swift(WORKFLOW.replace("macos-26", "macos-27"))
        self.assertEqual(ci_toolchains.sdk_major(WORKFLOW.replace("macos-26", "macos-27")), "27")

    def test_the_linux_swift_is_the_images_tag_not_the_local_one(self):
        self.assertEqual(ci_toolchains.linux_swift(WORKFLOW), "6.2")
        self.assertEqual(ci_toolchains.linux_swift(WORKFLOW.replace("swift:6.2-noble@", "swift:6.3.1-noble@")), "6.3.1")

    def test_a_missing_job_or_key_is_named(self):
        with self.assertRaisesRegex(ci_toolchains.Missing, "no job 'linux'"):
            ci_toolchains.linux_swift(WORKFLOW.replace("  linux:", "  ubuntu:"))
        with self.assertRaisesRegex(ci_toolchains.Missing, "no 'SWIFT_IMAGE'"):
            ci_toolchains.linux_swift(WORKFLOW.replace("SWIFT_IMAGE:", "IMAGE:"))

    def test_the_repositorys_workflow_is_read(self):
        with open(os.path.join(HERE, "..", ".github", "workflows", "swift.yml")) as file:
            workflow = file.read()
        self.assertIn(ci_toolchains.macos_runner(workflow), ci_toolchains.MACOS_RUNNER_SWIFT)
        self.assertRegex(ci_toolchains.linux_swift(workflow), r"^\d+\.\d+(\.\d+)?$")


class InstalledTests(unittest.TestCase):
    def test_an_exact_version_is_found_only_as_itself(self):
        self.assertEqual(ci_toolchains.installed("6.3.3", SWIFTLY_LIST), "6.3.3")
        with self.assertRaisesRegex(ci_toolchains.Missing, "Swift 6.3.2 is not installed"):
            ci_toolchains.installed("6.3.2", SWIFTLY_LIST)

    def test_a_minor_version_is_its_newest_patch(self):
        self.assertEqual(ci_toolchains.installed("6.2", SWIFTLY_LIST), "6.2.10")
        with self.assertRaises(ci_toolchains.Missing):
            ci_toolchains.installed("6.1", SWIFTLY_LIST)


class SDKTests(unittest.TestCase):
    def test_the_newest_sdk_of_the_major_is_chosen_once_through_its_links(self):
        with tempfile.TemporaryDirectory() as tools, tempfile.TemporaryDirectory() as xcode:
            for name in ("MacOSX26.2.sdk", "MacOSX26.5.sdk", "MacOSX27.2.sdk"):
                os.mkdir(os.path.join(tools, name))
            os.symlink("MacOSX26.5.sdk", os.path.join(tools, "MacOSX26.sdk"))
            os.symlink("MacOSX27.2.sdk", os.path.join(tools, "MacOSX.sdk"))
            os.mkdir(os.path.join(xcode, "MacOSX.sdk"))
            os.symlink("MacOSX.sdk", os.path.join(xcode, "MacOSX27.3.sdk"))
            chosen = ci_toolchains.sdk("26", [xcode, tools, os.path.join(tools, "absent")])
            self.assertEqual(chosen, os.path.realpath(os.path.join(tools, "MacOSX26.5.sdk")))
            self.assertEqual(ci_toolchains.sdk("27", [xcode]), os.path.realpath(os.path.join(xcode, "MacOSX.sdk")))

    def test_no_sdk_of_the_major_names_where_it_looked(self):
        with tempfile.TemporaryDirectory() as tools:
            os.mkdir(os.path.join(tools, "MacOSX27.2.sdk"))
            os.mkdir(os.path.join(tools, "MacOSX260.sdk"))
            with self.assertRaisesRegex(ci_toolchains.Missing, f"no macOS 26 SDK .* in {tools}"):
                ci_toolchains.sdk("26", [tools])


class PortableTargetsTests(unittest.TestCase):
    def test_the_targets_before_the_macos_block_are_portable(self):
        self.assertEqual(ci_toolchains.portable_targets(PACKAGE), ["Core", "Storage", "tool", "CoreTests"])

    def test_a_package_without_the_block_is_refused(self):
        with self.assertRaisesRegex(ci_toolchains.Missing, "no `#if os\\(macOS\\)`"):
            ci_toolchains.portable_targets(PACKAGE.replace("#if os(macOS)", "#if true"))

    def test_the_repositorys_package_is_read_whole(self):
        """Every target declaration before the macOS block is found, so none is skipped by a layout the pattern
        does not expect."""
        with open(os.path.join(HERE, "..", "Package.swift")) as file:
            package = file.read()
        portable = package.partition("#if os(macOS)")[0]
        declared = portable.count(".target(") + portable.count(".testTarget(") + portable.count(".executableTarget(")
        names = ci_toolchains.portable_targets(package)
        self.assertEqual(len(names), declared)
        self.assertIn("CerebryteCore", names)
        self.assertNotIn("CerebryteWorker", names)
        self.assertNotIn("CerebryteWorkerTests", names)


def run(arguments, stdin=""):
    """`main` on `arguments`, with what it wrote to stderr."""
    stderr = io.StringIO()
    with contextlib.redirect_stderr(stderr):
        code = ci_toolchains.main(arguments, io.StringIO(stdin))
    return code, stderr.getvalue()


class CommandTests(unittest.TestCase):
    def test_a_missing_answer_exits_1_and_says_why(self):
        code, stderr = run(["installed", "6.1"], SWIFTLY_LIST)
        self.assertEqual(code, 1)
        self.assertIn("Swift 6.1 is not installed", stderr)

    def test_usage_is_exit_2(self):
        self.assertEqual(run(["sdk", "26"])[0], 2)


if __name__ == "__main__":
    unittest.main()
