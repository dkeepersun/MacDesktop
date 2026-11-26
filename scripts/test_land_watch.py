import json
import os
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
LAND_WATCH = REPO_ROOT / ".codex/skills/land/land_watch.py"
COMMENTS_FIXTURE = Path(__file__).with_name("fixtures") / "land-watch-top-level-comments.json"
HEAD = "a" * 40
OLD_HEAD = "b" * 40
VERIFICATION = {
    "name": "Verification",
    "resourcePath": "/example/repo/actions/workflows/verify.yml",
}

FAKE_GH = """#!/usr/bin/env python3
import json
import re
import sys
from pathlib import Path

directory = Path(__file__).parent
responses = json.loads((directory / "responses.json").read_text(encoding="utf-8"))
args = sys.argv[1:]

def next_response(name):
    counter = directory / name
    index = int(counter.read_text()) if counter.exists() else 0
    counter.write_text(str(index + 1))
    values = responses[name]
    return values[min(index, len(values) - 1)]

pr_fields = args[args.index("--json") + 1].split(",") if "--json" in args else []
top_level_query = re.search(r"\\bcomments\\s*[({]", " ".join(args))
if "/issues/" in " ".join(args) or "--comments" in args or "comments" in pr_fields or top_level_query:
    (directory / "top-level-request").touch()
    print(json.dumps(responses["issue_comments"]))
elif args[:2] == ["pr", "view"]:
    print(json.dumps(next_response("pr")))
elif args[:2] == ["api", "graphql"]:
    assert "--paginate" in args and "--slurp" in args, args
    query = next(arg for arg in args if arg.startswith("query="))
    assert "after: $endCursor" in query and "pageInfo { hasNextPage endCursor }" in query, query
    if "statusCheckRollup" in query:
        assert f"head={responses['pr'][0]['headRefOid']}" in args, args
        pages = [{"object": commit} for commit in next_response("checks")]
    else:
        assert f"number={responses['pr'][0]['number']}" in args, args
        connection = next(name for name in responses["reviews"] if name + "(" in query)
        late_feedback = responses["late_feedback"].get(connection)
        after_final_pr_check = (directory / "pr").read_text() != "1"
        pages = [
            {"pullRequest": {connection: {"nodes": nodes}}}
            for nodes in (
                [late_feedback] if late_feedback is not None and after_final_pr_check
                else responses["reviews"][connection]
            )
        ]

    print(json.dumps([{"data": {"repository": page}} for page in pages]))
else:
    sys.exit(f"Unexpected gh invocation: {args}")
"""


def check_run(
    name="verify", *, status="COMPLETED", conclusion="SUCCESS",
    workflow=VERIFICATION, database_id=1,
):
    return {
        "databaseId": database_id,
        "name": name,
        "status": status,
        "conclusion": conclusion,
        "checkSuite": {"workflowRun": {"workflow": workflow}},
    }


def commit_checks(*nodes, head=HEAD):
    return {
        "oid": head,
        "statusCheckRollup": {"contexts": {"nodes": nodes}} if nodes else None,
    }


class LandWatchTests(unittest.TestCase):
    def run_watch(
        self, *, pr_number=35, issue_comments=(), check_snapshots=None,
        review_pages=((),), thread_pages=((),), pr_updates=({},), late_feedback=None,
    ):
        pr = {
            "number": pr_number,
            "headRefOid": HEAD,
            "state": "OPEN",
            "mergeable": "MERGEABLE",
            "mergeStateStatus": "CLEAN",
        }
        responses = {
            "pr": [{**pr, **update} for update in pr_updates],
            "issue_comments": issue_comments,
            "late_feedback": late_feedback or {},
            "checks": [[commit_checks(check_run())]] if check_snapshots is None else check_snapshots,
            "reviews": {
                "latestOpinionatedReviews": review_pages,
                "reviewThreads": thread_pages,
            },
        }
        cache = REPO_ROOT / ".cache"
        cache.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="land-watch-", dir=cache) as directory:
            fake_dir = Path(directory)
            fake_gh = fake_dir / "gh"
            fake_gh.write_text(FAKE_GH, encoding="utf-8")
            fake_gh.chmod(0o755)
            (fake_dir / "responses.json").write_text(
                json.dumps(responses), encoding="utf-8",
            )
            result = subprocess.run(
                [sys.executable, str(LAND_WATCH)],
                cwd=REPO_ROOT,
                env={
                    **os.environ,
                    "PATH": os.pathsep.join([directory, os.environ["PATH"]]),
                },
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertFalse((fake_dir / "top-level-request").exists(), result.stdout)
            return result

    def assert_exit(self, result, code):
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertEqual("Checks passed" in result.stdout, code == 0, result.stdout)

    def test_real_top_level_comments_do_not_affect_landing(self):
        fixtures = json.loads(COMMENTS_FIXTURE.read_text(encoding="utf-8"))
        for number, comments in fixtures.items():
            with self.subTest(pr=number):
                result = self.run_watch(pr_number=int(number), issue_comments=comments)
                self.assert_exit(result, 0)
                self.assertIn(f"Verification / verify for {HEAD}", result.stdout)

    def test_other_checks_do_not_gate_landing(self):
        result = self.run_watch(check_snapshots=[[
            commit_checks(check_run("lint", conclusion="FAILURE")),
            commit_checks(check_run()),
        ]])

        self.assert_exit(result, 0)

    def test_verify_completion_requires_success(self):
        for conclusion in ("SKIPPED", "NEUTRAL", "FAILURE", "CANCELLED"):
            with self.subTest(conclusion=conclusion):
                result = self.run_watch(check_snapshots=[[commit_checks(
                    check_run(conclusion=conclusion),
                )]])

                self.assert_exit(result, 3)
                self.assertIn(f"Verification / verify: {conclusion}", result.stdout)

    def test_missing_or_pending_verify_keeps_watching(self):
        other_workflow = {"name": "Other CI", "resourcePath": "/example/repo/actions/workflows/ci.yml"}
        scenarios = {
            "only lint": commit_checks(check_run("lint")),
            "missing": commit_checks(),
            "other workflow": commit_checks(check_run(workflow=other_workflow)),
            "same workflow name": commit_checks(check_run(workflow={
                **other_workflow, "name": "Verification",
            })),
            "old head": commit_checks(check_run(), head=OLD_HEAD),
            "queued": commit_checks(check_run(status="QUEUED", conclusion=None)),
            "newer attempt": commit_checks(
                check_run(status="IN_PROGRESS", conclusion=None, database_id=2),
                check_run(),
            ),
        }
        failed = commit_checks(check_run(conclusion="FAILURE"))

        with ThreadPoolExecutor() as pool:
            runs = {
                name: pool.submit(self.run_watch, check_snapshots=[[first], [failed]])
                for name, first in scenarios.items()
            }
            for name, run in runs.items():
                with self.subTest(check=name):
                    result = run.result()
                    self.assert_exit(result, 3)
                    self.assertIn("Verification / verify: FAILURE", result.stdout)

    def test_formal_changes_requested_blocks_landing(self):
        result = self.run_watch(review_pages=(
            [{"state": "APPROVED"}],
            [{"state": "CHANGES_REQUESTED", "body": "[codex] Please fix the layout."}],
        ))

        self.assert_exit(result, 2)
        self.assertIn("GitHub review requests changes", result.stdout)

    def test_unresolved_inline_thread_blocks_landing(self):
        result = self.run_watch(thread_pages=(
            [{"isResolved": True}],
            [{"isResolved": False}],
        ))

        self.assert_exit(result, 2)
        self.assertIn("Unresolved GitHub review threads", result.stdout)

    def test_resolved_threads_and_non_blocking_reviews_allow_landing(self):
        result = self.run_watch(
            review_pages=([{"state": "DISMISSED"}, {"state": "APPROVED"}, {
                "state": "COMMENTED", "body": "Review summary",
            }],),
            thread_pages=([{"isResolved": True}],),
        )

        self.assert_exit(result, 0)

    def test_feedback_added_during_final_pr_check_blocks_same_head(self):
        for connection, item in (
            ("latestOpinionatedReviews", {"state": "CHANGES_REQUESTED"}),
            ("reviewThreads", {"isResolved": False}),
        ):
            with self.subTest(connection=connection):
                result = self.run_watch(late_feedback={connection: [item]})

                self.assert_exit(result, 2)

    def test_conflicting_branch_uses_conflict_exit(self):
        result = self.run_watch(pr_updates=({"mergeable": "CONFLICTING"},))

        self.assert_exit(result, 5)
        self.assertIn("merge conflicts", result.stdout)

    def test_head_change_during_checks_requires_new_verification(self):
        for conclusion in ("SUCCESS", "FAILURE"):
            with self.subTest(conclusion=conclusion):
                result = self.run_watch(
                    check_snapshots=[[commit_checks(check_run(conclusion=conclusion))]],
                    pr_updates=({}, {"headRefOid": OLD_HEAD}),
                )

                self.assert_exit(result, 4)
                self.assertIn("PR head updated", result.stdout)

    def test_conflict_during_checks_uses_conflict_exit(self):
        result = self.run_watch(pr_updates=({}, {"mergeStateStatus": "DIRTY"}))

        self.assert_exit(result, 5)
        self.assertIn("merge conflicts", result.stdout)


if __name__ == "__main__":
    unittest.main()
