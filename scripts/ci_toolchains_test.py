import contextlib
import io
import os
import shutil
import subprocess
import tempfile
import unittest

import ci_toolchains

HERE = os.path.dirname(os.path.abspath(__file__))

# How the macOS shard runs its tests, without `swift test`: the parts the workflow and its mirror share.
HELPER_RUN = (
    "-print-target-info",
    '["target"]["unversionedTriple"]',
    "libexec/swift/pm/swiftpm-testing-helper",
    "xcrun --sdk macosx --show-sdk-platform-path",
    "--testing-library swift-testing --filter \"$filter\"",
)

WORKFLOW = """name: swift
env:
  # the pinned image
  SWIFT_IMAGE: swift:6.2-noble@sha256:0c3cb5ee
  SWIFT_LOCAL_IMAGE: cerebryte-ci/swift:6.2-noble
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
    runs-on: ubuntu-latest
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
        with self.assertRaisesRegex(ci_toolchains.Missing, "no job 'macos-shard'"):
            ci_toolchains.macos_swift(WORKFLOW.replace("  macos-shard:", "  apple:"))
        with self.assertRaisesRegex(ci_toolchains.Missing, "no workflow-level 'SWIFT_IMAGE'"):
            ci_toolchains.linux_swift(WORKFLOW.replace("SWIFT_IMAGE:", "IMAGE:"))

    def test_the_image_of_a_jobs_env_is_not_the_workflows(self):
        workflow = WORKFLOW.replace("  SWIFT_IMAGE:", "  IMAGE:").replace(
            "  linux:\n", "  linux:\n    env:\n      SWIFT_IMAGE: swift:6.2-noble\n"
        )
        with self.assertRaises(ci_toolchains.Missing):
            ci_toolchains.linux_swift(workflow)

    def test_the_repositorys_workflow_is_read(self):
        with open(os.path.join(HERE, "..", ".github", "workflows", "swift.yml")) as file:
            workflow = file.read()
        self.assertIn(
            ci_toolchains.macos_runner(workflow),
            ci_toolchains.MACOS_RUNNER_SWIFT,
            msg="swift.yml runs the macOS shards on a new runner image: add it to MACOS_RUNNER_SWIFT in "
            "scripts/ci_toolchains.py, from that job's `swift --version` step",
        )
        self.assertRegex(ci_toolchains.linux_swift(workflow), r"^\d+\.\d+(\.\d+)?$")


    def test_a_two_space_comment_does_not_end_a_job(self):
        workflow = WORKFLOW.replace("    steps:\n      - run: swift --version\n", "    steps:\n  # a comment\n      - run: swift --version\n")
        self.assertIn("      - run: swift --version", ci_toolchains.job_lines(workflow, "macos-shard"))
        self.assertNotIn("  macos:", ci_toolchains.job_lines(workflow, "macos-shard"))

    def test_the_shell_script_still_matches_the_shard_jobs_commands(self):
        with open(os.path.join(HERE, "..", ".github", "workflows", "swift.yml")) as file:
            workflow = file.read()
        job = "\n".join(
            ci_toolchains.job_lines(workflow, ci_toolchains.MACOS_BUILD_JOB)
            + ci_toolchains.job_lines(workflow, ci_toolchains.MACOS_JOB)
        )
        for command in (
            "swift format lint --strict --recursive Sources Tests Package.swift Plugins",
            "python3 -m unittest discover -s scripts -p '*_test.py'",
            "swift build --build-tests",
            "swift test list --skip-build",
            "test_shard.py --total \"$SHARD_TOTAL\" --check",
            "test_shard.py --total \"$SHARD_TOTAL\" --index",
            "test_shard.py --total \"$SHARD_TOTAL\" --members",
            *HELPER_RUN,
        ):
            self.assertIn(
                command,
                job,
                msg=f"the macos-build and macos-shard jobs in swift.yml no longer run `{command}`: update macos_test in "
                "scripts/ci-toolchains.sh, which mirrors it, and this list",
            )
        with open(SCRIPT) as file:
            script = file.read()
        for command in HELPER_RUN:
            self.assertIn(command, script, msg=f"macos_test in scripts/ci-toolchains.sh no longer runs `{command}`")

    def test_the_linux_jobs_run_the_commands_the_mirror_and_the_docs_rely_on(self):
        with open(os.path.join(HERE, "..", ".github", "workflows", "swift.yml")) as file:
            workflow = file.read()
        build = "\n".join(ci_toolchains.job_lines(workflow, "linux-build"))
        shard = "\n".join(ci_toolchains.job_lines(workflow, "linux-shard"))
        for job, command in (
            (build, "swift build --build-tests -Xcc -O2"),
            (shard, "swift test list --skip-build -Xcc -O2"),
            (shard, "test_shard.py --total \"$SHARD_TOTAL\" --check"),
            (shard, "test_shard.py --total \"$SHARD_TOTAL\" --index"),
            (shard, "test_shard.py --total \"$SHARD_TOTAL\" --members"),
            (shard, "swift test --skip-build -Xcc -O2 --filter"),
        ):
            self.assertIn(
                command,
                job,
                msg=f"the linux-build and linux-shard jobs in swift.yml no longer run `{command}`: update linux_build in "
                "scripts/ci-toolchains.sh, docs/getting-started.md and this list",
            )
        with open(SCRIPT) as file:
            self.assertIn("ci_swift build -Xcc -O2", file.read())

    def test_the_required_linux_check_gathers_the_build_and_the_shards(self):
        with open(os.path.join(HERE, "..", ".github", "workflows", "swift.yml")) as file:
            workflow = file.read()
        self.assertEqual(ci_toolchains.job_value(workflow, "linux", "name"), "linux (portable core)")
        self.assertEqual(ci_toolchains.job_value(workflow, "linux", "needs"), "[changes, linux-build, linux-shard]")
        self.assertEqual(ci_toolchains.job_value(workflow, "linux", "if"), "always()")


class SwiftDriftTests(unittest.TestCase):
    def test_the_tables_version_is_no_drift(self):
        self.assertIsNone(ci_toolchains.swift_drift("macos-26", "Apple Swift version 6.3.3 (swiftlang-6.3.3.1.1)"))

    def test_another_version_is_a_warning_naming_the_table(self):
        warning = ci_toolchains.swift_drift("macos-26", "Apple Swift version 6.3.4 (swiftlang-6.3.4.1.1)")
        self.assertTrue(warning.startswith("::warning::"))
        self.assertIn("MACOS_RUNNER_SWIFT in scripts/ci_toolchains.py", warning)
        self.assertIn("6.3.4", warning)

    def test_an_unknown_runner_or_unreadable_output_is_a_warning(self):
        self.assertIn("nothing", ci_toolchains.swift_drift("macos-99", "Apple Swift version 6.3.3"))
        self.assertIn("::warning::", ci_toolchains.swift_drift("macos-26", "no version here"))

    def test_the_command_warns_and_exits_0(self):
        with tempfile.NamedTemporaryFile("w", suffix=".yml") as file:
            file.write(WORKFLOW)
            file.flush()
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                code = ci_toolchains.main(["warn-swift-drift", file.name], io.StringIO("Apple Swift version 6.4.0"))
        self.assertEqual(code, 0)
        self.assertIn("::warning::", stdout.getvalue())


class InstalledTests(unittest.TestCase):
    def test_an_exact_version_is_found_only_as_itself(self):
        self.assertEqual(ci_toolchains.installed("6.3.3", SWIFTLY_LIST), "6.3.3")
        with self.assertRaisesRegex(ci_toolchains.Missing, "Swift 6.3.2 is not installed"):
            ci_toolchains.installed("6.3.2", SWIFTLY_LIST)

    def test_a_release_candidate_is_not_a_release(self):
        with self.assertRaises(ci_toolchains.Missing):
            ci_toolchains.installed("6.2", "Swift 6.2.0-RC1\n")
        self.assertEqual(ci_toolchains.installed("6.2", "Swift 6.2.0-RC1\nSwift 6.2.1\n"), "6.2.1")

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


SCRIPT = os.path.join(HERE, "ci-toolchains.sh")


class ScriptTests(unittest.TestCase):
    """The shell script's argument handling, with stub tools in place of swiftly, and nothing installed."""

    def setUp(self):
        self.home = tempfile.TemporaryDirectory()
        self.addCleanup(self.home.cleanup)
        self.bin = os.path.join(self.home.name, "bin")
        os.mkdir(self.bin)
        for tool in ("git", "python3", "dirname", "sed"):
            os.symlink(shutil.which(tool), os.path.join(self.bin, tool))
        for stub in ("xcrun", "xcode-select"):
            self.stub(stub, "exit 1")

    def stub(self, name, body):
        path = os.path.join(self.bin, name)
        with open(path, "w") as file:
            file.write(f"#!/bin/sh\n{body}\n")
        os.chmod(path, 0o755)

    def script(self, *arguments):
        environment = {"PATH": self.bin, "HOME": self.home.name}
        done = subprocess.run(
            [shutil.which("bash"), SCRIPT, *arguments], env=environment, capture_output=True, text=True, timeout=60
        )
        return done.returncode, done.stdout + done.stderr

    def test_shards_of_the_form_n_of_m_are_accepted(self):
        self.stub("swiftly", "exit 0")  # lists nothing, so the run stops at the missing toolchain
        code, output = self.script("macos-test", "--shard", "4/4")
        self.assertEqual(code, 1)
        self.assertNotIn("--shard", output)
        self.assertIn("is not installed", output)

    def test_other_shards_are_refused(self):
        for shard in ("5/4", "x", "0/4"):
            with self.subTest(shard=shard):
                code, output = self.script("macos-test", "--shard", shard)
                self.assertEqual(code, 1)
                self.assertIn("--shard", output)

    def test_an_unknown_subcommand_is_exit_2(self):
        self.assertEqual(self.script("nonsense")[0], 2)

    def test_default_build_compiles_the_tests_with_the_swift_on_the_path(self):
        self.stub("swift", 'echo "stub swift $*"')
        code, output = self.script("default-build")
        self.assertEqual(code, 0)
        self.assertIn("stub swift build --build-tests --scratch-path .build-ci/default", output)

    def test_check_without_swiftly_says_how_to_install_it(self):
        code, output = self.script("check")
        self.assertEqual(code, 1)
        self.assertIn("swiftly: not installed", output)
        self.assertIn("installer -pkg swiftly.pkg", output)
        self.assertIn("init --no-modify-profile --skip-install", output)


if __name__ == "__main__":
    unittest.main()
