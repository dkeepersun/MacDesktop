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
# Top-level notice posted by the Codex connector on PR #35 (comment 7200252333).
CODEX_ENVIRONMENT_NOTICE = (
    "To use Codex here, [create an environment for this repo]"
    "(https://chatgpt.com/codex/cloud/settings/environments)."
)
PR_21_FIXTURE = Path(__file__).with_name("fixtures") / "land-watch-pr-21.json"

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


def comment(
    body, login="reviewer", user_type="User", *,
    created_at="2026-11-27T00:00:00Z", author_association="OWNER",
):
    return {
        "body": body,
        "created_at": created_at,
        "author_association": author_association,
        "user": {"login": login, "type": user_type},
    }


CODEX_ENVIRONMENT_COMMENT = comment(
    CODEX_ENVIRONMENT_NOTICE,
    "chatgpt-codex-connector[bot]",
    "Bot",
    created_at="2026-11-26T18:16:03Z",
    author_association="NONE",
)


class LandWatchTests(unittest.TestCase):
    def run_watch(
        self, issue_comments, *, inline_comments=(), reviews=(), check_runs=None
    ):
        responses = {
            "repos/{owner}/{repo}/issues/26/comments": issue_comments,
            "repos/{owner}/{repo}/pulls/26/comments": inline_comments,
            "repos/{owner}/{repo}/pulls/26/reviews": reviews,
            "repos/{owner}/{repo}/commits/test-head/check-runs": check_runs or {
                "total_count": 1,
                "check_runs": [
                    {
                        "name": "verify",
                        "status": "completed",
                        "conclusion": "success",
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
            comment(
                AI_APPROVAL.replace("\n", "\r\n"), "codex-gc-app[bot]", "Bot",
                created_at="2026-11-27T00:01:00Z", author_association="NONE",
            ),
        ])

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Checks passed", result.stdout)

    def test_ai_approval_does_not_override_failed_ci(self):
        result = self.run_watch([comment(AI_APPROVAL)], check_runs={
            "total_count": 1,
            "check_runs": [{"name": "verify", "status": "completed", "conclusion": "failure"}],
        })

        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("Checks failed:", result.stdout)

    def test_latest_ai_approval_supersedes_real_review_history(self):
        # GitHub issue comments and verify check from PR #21, head 6c2c644.
        result = self.run_watch(**json.loads(PR_21_FIXTURE.read_text(encoding="utf-8")))

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Checks passed", result.stdout)

    def test_unstructured_ai_review_feedback_survives_later_real_approval(self):
        replay = json.loads(PR_21_FIXTURE.read_text(encoding="utf-8"))
        for login, user_type, association in (
            ("dkeepersun", "User", "OWNER"),
            ("chatgpt-codex-connector[bot]", "Bot", "NONE"),
        ):
            with self.subTest(login=login):
                feedback = comment(
                    "[ai-review]\n\nPlease fix the failing layout.",
                    login,
                    user_type,
                    created_at="2026-11-26T12:25:00Z",
                    author_association=association,
                )
                result = self.run_watch(
                    [*replay["issue_comments"], feedback], check_runs=replay["check_runs"]
                )

                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_unstructured_ai_review_feedback_survives_unrelated_acknowledgment(self):
        self.assert_feedback_blocks([
            comment("[ai-review]\n\nPlease fix the failing layout."),
            comment(
                "[codex] Addressed the earlier documentation feedback.",
                created_at="2026-11-27T00:01:00Z",
            ),
        ])

    def assert_feedback_blocks(self, issue_comments=(), **feedback):
        result = self.run_watch(
            [comment(AI_APPROVAL, created_at="2026-11-26T23:00:00Z"), *issue_comments],
            **feedback,
        )
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_later_ai_changes_required_blocks_after_approval(self):
        result = self.run_watch([
            comment(AI_CHANGES_REQUIRED, created_at="2026-11-27T00:01:00Z"),
            {
                **comment(AI_APPROVAL, created_at="2026-11-27T00:00:00Z"),
                "updated_at": "2026-11-27T00:02:00Z",
            },
            comment("[codex] Addressed earlier feedback.", created_at="2026-11-27T00:03:00Z"),
        ])

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("Review comments detected", result.stdout)

    def test_latest_ai_escalation_blocks_after_approval(self):
        self.assert_feedback_blocks([
            comment(AI_APPROVAL.replace("approved", "escalated to human")),
        ])

    def test_unaffiliated_approval_cannot_supersede_ai_changes_required(self):
        real_review = comment(AI_CHANGES_REQUIRED, created_at="2026-11-26T23:00:00Z")
        other_comment = comment(AI_APPROVAL, "participant", author_association="NONE")

        result = self.run_watch([real_review, other_comment])

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_codex_environment_notice_does_not_block_approval(self):
        result = self.run_watch([
            comment("<!-- linear-linkback -->", "linear-code[bot]", "Bot"),
            CODEX_ENVIRONMENT_COMMENT,
            comment(AI_APPROVAL),
        ])

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Checks passed", result.stdout)

    def test_same_connector_with_actionable_feedback_blocks_approval(self):
        body = CODEX_ENVIRONMENT_NOTICE + "\n\nPlease fix the failing layout."
        result = self.run_watch([
            CODEX_ENVIRONMENT_COMMENT,
            comment(body, "chatgpt-codex-connector[bot]", "Bot", author_association="NONE"),
            comment(AI_APPROVAL, created_at="2026-11-27T00:01:00Z"),
        ])

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("Codex left comments", result.stdout)
        self.assertIn("Please fix the failing layout.", result.stdout)

    def test_environment_notice_text_posted_by_a_human_blocks_approval(self):
        self.assert_feedback_blocks([comment(CODEX_ENVIRONMENT_NOTICE)])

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
