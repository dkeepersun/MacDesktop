import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))

from check_swift_test_run import check_log  # noqa: E402

XCTEST_EMPTY = """\
Test Suite 'All tests' started at 2026-11-29 15:29:40.985.
Test Suite 'All tests' passed at 2026-11-29 15:29:40.986.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
"""
RUN_STARTED = """\
◇ Test run started.
↳ Testing Library Version: 2403
↳ Target Platform: arm64e-apple-macos14.0
◇ Test sessionWindowForwardsPictureClickToHost(layout:) started.
"""
PASSED = "✔ Test run with 217 tests in 1 suite passed after 6.633 seconds.\n"


def lines(text):
    return text.splitlines(keepends=True)


class CheckLogTest(unittest.TestCase):
    def test_complete_run_passes(self):
        self.assertEqual(check_log(lines(XCTEST_EMPTY + RUN_STARTED + PASSED)), ([], 217))

    def test_failed_and_skipped_tests_still_count_as_a_complete_run(self):
        log = RUN_STARTED + textwrap.dedent("""\
            ➜ Test hostOnlyCase() skipped: "needs a display"
            ✘ Test sessionWindowForwardsPictureClickToHost(layout:) failed after 0.2 seconds with 1 issue.
            ✘ Test run with 3 tests in 1 suite failed after 0.302 seconds with 1 issue.
            """)
        self.assertEqual(check_log(lines(log)), ([], 3))

    def test_known_issues_and_single_test_summaries_are_recognised(self):
        log = RUN_STARTED + "✔ Test run with 1 test passed after 0.001 seconds with 1 known issue.\n"
        self.assertEqual(check_log(lines(log)), ([], 1))

    def test_colour_codes_do_not_hide_the_summary(self):
        log = "\x1b[1;90m◇\x1b[0m Test run started.\n\x1b[1;32m✔\x1b[0m Test run with 2 tests in 0 suites passed after 0.05 seconds.\n"
        self.assertEqual(check_log(lines(log)), ([], 2))

    def test_run_cut_off_after_a_test_started_is_reported(self):
        # Shape of the DKS-258 CI logs: the native full-screen case starts, then nothing.
        problems, _ = check_log(lines(XCTEST_EMPTY + RUN_STARTED + "(webrtc_video_engine.cc:3273): ResetUnsignaledRecvStream.\n"))
        self.assertEqual(len(problems), 1)
        self.assertIn("Swift Testing run started but never reported its result", problems[0])

    def test_second_run_starting_before_the_first_ends_is_reported(self):
        problems, _ = check_log(lines(RUN_STARTED + RUN_STARTED + PASSED))
        self.assertEqual(len(problems), 1)
        self.assertIn("started before the previous one reported its result", problems[0])

    def test_cut_off_xctest_run_is_reported(self):
        problems, _ = check_log(lines("Test Suite 'Selected tests' started at 2026-11-29 15:29:40.985.\n" + RUN_STARTED + PASSED))
        self.assertEqual(problems, ["the XCTest run started but never reported its result"
                                    " (the test process probably exited before its suite finished)"])

    def test_xctest_only_run_counts_its_tests(self):
        log = XCTEST_EMPTY.replace("Executed 0 tests", "Executed 4 tests")
        self.assertEqual(check_log(lines(log)), ([], 4))

    def test_log_without_any_tests_is_reported(self):
        self.assertEqual(check_log(lines("Build complete!\n")),
                         (["no test run reported any tests (check the --filter and the test process)"], 0))
        problems, _ = check_log(lines(XCTEST_EMPTY + RUN_STARTED + "✔ Test run with 0 tests passed after 0.0 seconds.\n"))
        self.assertEqual(len(problems), 1)


FAKE_SWIFT = """#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

args = sys.argv[1:]
with open(os.environ["FAKE_SWIFT_CALLS"], "a", encoding="utf-8") as calls:
    calls.write(json.dumps(args) + "\\n")
if args[0] == "build":
    sys.exit(0)
if args[0] == "package":
    print(json.dumps({"targets": [
        {"name": "RemoteCoreTests", "type": "test"},
        {"name": "RemoteCore", "type": "library"},
        {"name": "AppKitHelper", "type": "executable"},
        {"name": "ControllerCoreTests", "type": "test"},
    ]}))
    sys.exit(0)
target = args[args.index("--filter") + 1][1:].split("\\\\")[0]
behaviour = json.loads(os.environ["FAKE_SWIFT_BEHAVIOUR"]).get(target, "pass")
print("◇ Test run started.")
print(f"◇ Test {target}Case() started.")
if behaviour == "exit-early":
    sys.exit(0)
if behaviour == "fail":
    print("✘ Test run with 2 tests failed after 0.1 seconds with 1 issue.")
    sys.exit(1)
print("✔ Test run with 2 tests in 0 suites passed after 0.1 seconds.")
"""


class SwiftTestScriptTest(unittest.TestCase):
    def run_script(self, behaviour):
        with tempfile.TemporaryDirectory() as work:
            work = Path(work)
            (work / "bin").mkdir()
            swift = work / "bin/swift"
            swift.write_text(FAKE_SWIFT, encoding="utf-8")
            swift.chmod(0o755)
            calls = work / "calls"
            env = dict(os.environ,
                       PATH=f"{work / 'bin'}{os.pathsep}{os.environ['PATH']}",
                       FAKE_SWIFT_CALLS=str(calls),
                       FAKE_SWIFT_BEHAVIOUR=json.dumps(behaviour))
            result = subprocess.run([str(SCRIPTS / "swift-test.sh"), "--cache-path", "/c"], cwd=work, env=env,
                                    capture_output=True, text=True, check=False)
            recorded = [json.loads(line) for line in calls.read_text(encoding="utf-8").splitlines()]
            self.assertFalse(list((work / ".build").glob("swift-test-logs.*")))
            return result, recorded

    def test_every_test_target_runs_on_its_own(self):
        result, calls = self.run_script({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [
            ["build", "--build-tests", "--cache-path", "/c"],
            ["package", "--cache-path", "/c", "describe", "--type", "json"],
            ["test", "--skip-build", "--cache-path", "/c", "--filter", "^RemoteCoreTests\\."],
            ["test", "--skip-build", "--cache-path", "/c", "--filter", "^ControllerCoreTests\\."],
        ])
        self.assertIn("--- ControllerCoreTests", result.stdout)
        self.assertIn("✔ Test run with 2 tests in 0 suites passed", result.stdout)

    def test_target_that_exits_early_with_status_zero_fails_and_is_named(self):
        result, calls = self.run_script({"ControllerCoreTests": "exit-early"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("Swift test target ControllerCoreTests: the Swift Testing run started but never reported its result",
                      result.stderr)
        self.assertIn("exited early: ControllerCoreTests\n", result.stderr)
        self.assertNotIn("RemoteCoreTests:", result.stderr)

    def test_failing_target_keeps_its_status_and_later_targets_still_run(self):
        result, calls = self.run_script({"RemoteCoreTests": "fail"})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(calls[-1][-1], "^ControllerCoreTests\\.")
        self.assertIn("✘ Test run with 2 tests failed", result.stdout)
        self.assertIn("exited early: RemoteCoreTests\n", result.stderr)


if __name__ == "__main__":
    unittest.main()
