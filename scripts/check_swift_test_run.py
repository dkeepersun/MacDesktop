#!/usr/bin/env python3
"""Check that `swift test` reported the end of every test run it started.

A test process that calls `exit(0)` (or is otherwise ended with status 0)
before its suite finishes makes `swift test` exit 0 as well. The only trace
is a log with a run that started and never reported its result.

    check_swift_test_run.py targets < package.json   # test target names
    check_swift_test_run.py check TARGET LOG         # exit 1 if a run is cut off
"""

import json
import re
import sys

ANSI = re.compile(r"\x1b\[[0-9;]*m")
SWIFT_TESTING_START = re.compile(r"◇ Test run started\.")
SWIFT_TESTING_END = re.compile(r"Test run with (\d+) tests?\b.*\b(?:passed|failed) after ")
XCTEST_START = re.compile(r"Test Suite '(?:All|Selected) tests' started at ")
XCTEST_END = re.compile(r"Test Suite '(?:All|Selected) tests' (?:passed|failed) at ")
XCTEST_COUNT = re.compile(r"Executed (\d+) tests?, with ")


def test_targets(package_description):
    return [t["name"] for t in package_description["targets"] if t["type"] == "test"]


def check_log(lines):
    """Return (problems, tests reported) for one `swift test` log."""
    problems = []
    tests = 0
    open_run = {"Swift Testing": False, "XCTest": False}
    counting_xctest = False

    def start(framework):
        if open_run[framework]:
            problems.append(f"a {framework} run started before the previous one reported its result"
                            " (the test process probably exited before its suite finished)")
        open_run[framework] = True

    for raw in lines:
        line = ANSI.sub("", raw)
        if SWIFT_TESTING_START.search(line):
            start("Swift Testing")
        elif match := SWIFT_TESTING_END.search(line):
            if open_run["Swift Testing"]:
                open_run["Swift Testing"] = False
                tests += int(match.group(1))
        elif XCTEST_START.search(line):
            start("XCTest")
        elif XCTEST_END.search(line):
            counting_xctest = open_run["XCTest"]
            open_run["XCTest"] = False
            continue
        elif counting_xctest and (match := XCTEST_COUNT.search(line)):
            tests += int(match.group(1))
        counting_xctest = False

    for framework, still_open in open_run.items():
        if still_open:
            problems.append(f"the {framework} run started but never reported its result"
                            " (the test process probably exited before its suite finished)")
    if not problems and tests == 0:
        problems.append("no test run reported any tests (check the --filter and the test process)")
    return problems, tests


def main(argv):
    if argv[1:] == ["targets"]:
        print("\n".join(test_targets(json.load(sys.stdin))))
        return 0
    if len(argv) == 4 and argv[1] == "check":
        target, log = argv[2], argv[3]
        with open(log, encoding="utf-8", errors="replace") as file:
            problems, _ = check_log(file)
        for problem in problems:
            print(f"Swift test target {target}: {problem}.", file=sys.stderr)
        return 1 if problems else 0
    print("Usage: check_swift_test_run.py targets < package.json\n"
          "       check_swift_test_run.py check TARGET LOG", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
