---
name: land
description:
  Land a PR for a Linear issue in Merging. Monitor the latest head, resolve
  conflicts, and squash-merge after verification and GitHub review gates pass.
---

# Land

## Preconditions

- The Linear issue is in `Merging`. This state records approval by the reviewer
  or a human.
- `gh` is authenticated and the workspace is on the open PR's branch.

## Steps

1. Sync the local PR branch. For local changes, run `scripts/verify.sh` before
   every push and use the `commit` and `push` skills. Start the watcher with a
   clean working tree.
2. Record the PR number and its current head SHA. Run the watcher from the
   repository root.

   ```sh
   pr_number=$(gh pr view --json number --jq .number)
   head_sha=$(gh pr view "$pr_number" --json headRefOid --jq .headRefOid)
   python3 .codex/skills/land/land_watch.py
   ```

3. Handle the watcher result.

   | Exit | Action |
   | --- | --- |
   | 0 | Proceed when the watcher reports success for the recorded SHA. |
   | 1 | Check whether the PR closed or the watcher could not read GitHub. |
   | 2 | Address GitHub reviews in `CHANGES_REQUESTED` and resolve open inline review threads. Recheck the Linear state before resuming. |
   | 3 | Inspect the `Verification` run for this SHA. Fix a failing run, verify locally, and push. Retry when the expected check is available. |
   | 4 | Sync the updated head, record its SHA and restart the watcher. |
   | 5 | Merge `origin/main` using the `pull` skill. Follow the conflict rules below. |

   Use the manual fallback if the watcher cannot run.

4. Read the PR title and body for the squash commit.

   ```sh
   pr_title=$(gh pr view "$pr_number" --json title --jq .title)
   pr_body=$(gh pr view "$pr_number" --json body --jq .body)
   ```

   Immediately before merging, run the watcher again and require success for
   the recorded SHA.
   If using the manual fallback, repeat its gate checks. Then read the Linear
   state again and proceed only while it is `Merging`.

   ```sh
   gh pr merge "$pr_number" --squash --delete-branch --match-head-commit "$head_sha" \
     --subject "$pr_title" --body "$pr_body"
   ```

   If GitHub rejects the head match, sync and restart verification. Keep
   auto-merge disabled. GitHub Actions alone publishes the verification check.
5. Confirm the PR is merged, run `scripts/verify.sh` locally on the merged
   result, and move the Linear issue to `Done`.

## Review gates

Top-level PR comments are discussion. To stop landing, move the issue out of
`Merging` in Linear or submit a GitHub `CHANGES_REQUESTED` review. GitHub
formal change requests and unresolved inline review threads block landing.
Reply to actionable inline feedback in its thread with a `[codex]` comment.
State the intended fix or a reasoned response, then record the fix and commit
when available. Confirm the review state and thread resolution in GitHub.

## Conflicts

Merge the latest `origin/main` with the `pull` skill and preserve both sides'
behavior. If Git reported any conflict outside Markdown, follow the conflict
re-review steps in `WORKFLOW.md` Step 3. After local verification, push the
resolved branch, wait for its `Verification / verify`, and return the issue to
`AI Review`. For a clean merge or Markdown-only conflicts, verify, push, and
restart the watcher on the new head.

## Manual fallback

Apply the same gates and use the recorded SHA for `--match-head-commit`.

1. Query the PR's `headRefOid`, `state`, `mergeable` and `mergeStateStatus`.
   Require an open PR and `MERGEABLE`. Wait and recheck `UNKNOWN`. Follow the
   conflict steps for `CONFLICTING` or `DIRTY`.
2. List runs from the `repos/{owner}/{repo}/actions/workflows/verify.yml/runs`
   endpoint filtered by `head_sha`. For the latest `Verification` run for the
   recorded SHA, inspect `actions/runs/<id>/attempts/<attempt>/jobs`. Require the
   `verify` job's `head_sha` to match and its status and conclusion to be
   `completed` and `success`. Wait for pending checks. Stop and diagnose a
   missing or unsuccessful check.
3. Query GitHub GraphQL for all pages of the PR's `latestOpinionatedReviews`
   and `reviewThreads`. Require no `CHANGES_REQUESTED` state and
   `isResolved: true` on every thread. The watcher includes the query shape.
4. Recheck the SHA and mergeability, then refresh the native review and thread
   state. Read Linear again before merging the recorded SHA.
