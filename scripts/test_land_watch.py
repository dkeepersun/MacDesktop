import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
LAND_WATCH = REPO_ROOT / ".codex/skills/land/land_watch.py"
AI_APPROVAL = "[ai-review]\n\n## AI Review\n\n**Verdict**: approved\n**Round**: 1"
AI_CHANGES_REQUIRED = AI_APPROVAL.replace("approved", "changes required")

FAKE_GH = """#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    print(json.dumps({
        "number": 26,
        "url": "https://github.com/example/repo/pull/26",
        "headRefOid": "test-head",
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "CLEAN",
    }))
elif args[:3] == ["api", "--method", "GET"]:
    responses = json.loads(os.environ["LAND_WATCH_TEST_RESPONSES"])
    response = responses[args[3]]
    print(json.dumps(response if "page=1" in args else []))
else:
    sys.exit(f"Unexpected gh invocation: {args}")
"""


def comment(body, login="reviewer", user_type="User"):
    return {
        "body": body,
        "created_at": "2026-11-27T00:00:00Z",
        "user": {"login": login, "type": user_type},
    }


class LandWatchTests(unittest.TestCase):
    def run_watch(
        self, issue_comments, *, inline_comments=(), reviews=(), check_conclusion="success"
    ):
        responses = {
            "repos/{owner}/{repo}/issues/26/comments": issue_comments,
            "repos/{owner}/{repo}/pulls/26/comments": inline_comments,
            "repos/{owner}/{repo}/pulls/26/reviews": reviews,
            "repos/{owner}/{repo}/commits/test-head/check-runs": {
                "total_count": 1,
                "check_runs": [
                    {
                        "name": "verify",
                        "status": "completed",
                        "conclusion": check_conclusion,
                    },
                ],
            },
        }
        cache = REPO_ROOT / ".cache"
        cache.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="land-watch-", dir=cache) as directory:
            fake_gh = Path(directory) / "gh"
            fake_gh.write_text(FAKE_GH, encoding="utf-8")
            fake_gh.chmod(0o755)
            return subprocess.run(
                [sys.executable, str(LAND_WATCH)],
                cwd=REPO_ROOT,
                env={
                    **os.environ,
                    "PATH": os.pathsep.join([directory, os.environ["PATH"]]),
                    "LAND_WATCH_TEST_RESPONSES": json.dumps(responses),
                },
                capture_output=True,
                text=True,
                timeout=30,
            )

    def test_ai_approval_exits_successfully_after_ci_passes(self):
        result = self.run_watch([
            comment("<!-- linear-linkback -->", "linear-code[bot]", "Bot"),
            comment(AI_APPROVAL + "\n\n### Verification\n- CI verify passed."),
            comment(AI_APPROVAL.replace("\n", "\r\n"), "codex-gc-app[bot]", "Bot"),
        ])

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Checks passed", result.stdout)

    def test_ai_approval_does_not_override_failed_ci(self):
        result = self.run_watch([comment(AI_APPROVAL)], check_conclusion="failure")

        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("Checks failed:", result.stdout)

    def assert_feedback_blocks(self, issue_comments=(), **feedback):
        result = self.run_watch(
            [*issue_comments, comment(AI_APPROVAL)],
            **feedback,
        )
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_ai_changes_required_blocks_even_with_ai_approval(self):
        self.assert_feedback_blocks([comment(AI_CHANGES_REQUIRED)])

    def test_ai_changes_required_can_quote_the_review_request_command(self):
        body = AI_CHANGES_REQUIRED + "\n\n### Spec\n- Fix the `@codex review` handling."
        self.assert_feedback_blocks([comment(body)])

    def test_ai_changes_required_blocks_when_posted_by_a_bot(self):
        self.assert_feedback_blocks([
            comment(AI_CHANGES_REQUIRED, "review-agent[bot]", "Bot"),
        ])

    def test_conflicting_verdicts_do_not_count_as_approval(self):
        body = AI_APPROVAL.replace(
            "**Round**: 1", "**Verdict**: changes required\n**Round**: 1"
        )
        self.assert_feedback_blocks([comment(body)])

    def test_human_feedback_blocks_even_with_ai_approval(self):
        self.assert_feedback_blocks([comment("Please fix the failing layout.")])

    def test_inline_feedback_blocks_even_with_ai_approval(self):
        self.assert_feedback_blocks(inline_comments=[comment(AI_APPROVAL)])

    def test_formal_changes_requested_blocks_even_with_ai_approval(self):
        self.assert_feedback_blocks(reviews=[{
            "user": {"login": "reviewer"},
            "submitted_at": "2026-11-27T00:00:00Z",
            "state": "CHANGES_REQUESTED",
        }])


if __name__ == "__main__":
    unittest.main()
