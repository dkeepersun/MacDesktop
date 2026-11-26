#!/usr/bin/env python3
from __future__ import annotations

import asyncio
import json
import random
import time
from dataclasses import dataclass
from typing import Any

POLL_SECONDS = 10
CHECKS_APPEAR_TIMEOUT_SECONDS = 120
MAX_GH_RETRIES = 5
BASE_GH_BACKOFF_SECONDS = 2


@dataclass
class PrInfo:
    number: int
    state: str
    head_sha: str
    mergeable: str
    merge_state: str


class RateLimitError(RuntimeError):
    pass


def is_rate_limit_error(error: str) -> bool:
    return "HTTP 429" in error or "rate limit" in error.lower()


async def run_gh(*args: str) -> str:
    max_delay = BASE_GH_BACKOFF_SECONDS * (2 ** (MAX_GH_RETRIES - 1))
    delay_seconds = BASE_GH_BACKOFF_SECONDS
    last_error = "gh command failed"
    for attempt in range(1, MAX_GH_RETRIES + 1):
        proc = await asyncio.create_subprocess_exec(
            "gh",
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout, stderr = await proc.communicate()
        if proc.returncode == 0:
            return stdout.decode()
        error = stderr.decode().strip() or "gh command failed"
        if not is_rate_limit_error(error):
            raise RuntimeError(error)
        last_error = error
        if attempt >= MAX_GH_RETRIES:
            break
        jitter = random.uniform(0, delay_seconds)
        await asyncio.sleep(min(delay_seconds + jitter, max_delay))
        delay_seconds = min(delay_seconds * 2, max_delay)
    raise RateLimitError(last_error)


async def get_pr_info(pr_number: int | None = None) -> PrInfo:
    pr_args = () if pr_number is None else (str(pr_number),)
    data = await run_gh(
        "pr", "view", *pr_args, "--json",
        "number,state,headRefOid,mergeable,mergeStateStatus",
    )
    parsed = json.loads(data)
    return PrInfo(
        number=parsed["number"],
        state=parsed["state"],
        head_sha=parsed["headRefOid"],
        mergeable=parsed["mergeable"],
        merge_state=parsed["mergeStateStatus"],
    )


async def graphql_repositories(query: str, **variables: str) -> list[dict[str, Any]]:
    args = ["api", "graphql", "--paginate", "--slurp", "-f", f"query={query}",
            "-F", "owner={owner}", "-F", "repo={repo}"]
    for key, value in variables.items():
        args.extend(("-F", f"{key}={value}"))
    pages = json.loads(await run_gh(*args))
    return [page["data"]["repository"] for page in pages]


async def get_verify(head_sha: str) -> dict[str, Any] | None:
    repositories = await graphql_repositories(
        """
        query($owner: String!, $repo: String!, $head: GitObjectID!, $endCursor: String) {
          repository(owner: $owner, name: $repo) {
            object(oid: $head) {
              ... on Commit {
                oid
                statusCheckRollup {
                  contexts(first: 100, after: $endCursor) {
                    nodes {
                      ... on CheckRun {
                        databaseId
                        name
                        status
                        conclusion
                        checkSuite { workflowRun { workflow { name resourcePath } } }
                      }
                    }
                    pageInfo { hasNextPage endCursor }
                  }
                }
              }
            }
          }
        }
        """,
        head=head_sha,
    )
    matching = []
    for repo in repositories:
        commit = repo["object"]
        if not commit or commit["oid"] != head_sha or not commit["statusCheckRollup"]:
            continue
        for check in commit["statusCheckRollup"]["contexts"]["nodes"]:
            if not check or check.get("name") != "verify":
                continue
            suite = check.get("checkSuite") or {}
            run = suite.get("workflowRun") or {}
            workflow = run.get("workflow") or {}
            if (
                workflow.get("name") == "Verification"
                and workflow.get("resourcePath", "").endswith("/actions/workflows/verify.yml")
            ):
                matching.append(check)
    # A rerun can register a new check for the same commit. Use the latest one.
    return max(matching, key=lambda check: check["databaseId"], default=None)


async def get_review_nodes(
    pr_number: int, connection: str, fields: str,
) -> list[dict[str, Any]]:
    repositories = await graphql_repositories(
        f"""
        query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {{
          repository(owner: $owner, name: $repo) {{
            pullRequest(number: $number) {{
              {connection}(first: 100, after: $endCursor) {{
                nodes {{ {fields} }}
                pageInfo {{ hasNextPage endCursor }}
              }}
            }}
          }}
        }}
        """,
        number=str(pr_number),
    )
    return [
        node
        for repo in repositories
        for node in repo["pullRequest"][connection]["nodes"]
    ]


def pr_exit_code(pr: PrInfo, head_sha: str) -> int | None:
    if pr.state != "OPEN":
        print(f"PR is {pr.state.lower()}.")
        return 1
    if pr.mergeable == "CONFLICTING" or pr.merge_state == "DIRTY":
        print("PR has merge conflicts. Merge origin/main into the branch before retrying.")
        return 5
    if pr.head_sha != head_sha:
        print("PR head updated. Sync the branch and restart verification.")
        return 4
    return None


async def watch_pr() -> int:
    pr = await get_pr_info()
    head_sha = pr.head_sha
    missing_since = None
    print(f"Watching PR #{pr.number} at {head_sha} for Verification / verify and GitHub reviews.",
          flush=True)
    while True:
        stop = pr_exit_code(pr, head_sha)
        if stop is not None:
            return stop

        verify, reviews, threads = await asyncio.gather(
            get_verify(head_sha),
            get_review_nodes(pr.number, "latestOpinionatedReviews", "state"),
            get_review_nodes(pr.number, "reviewThreads", "isResolved"),
        )
        if any(review["state"] == "CHANGES_REQUESTED" for review in reviews):
            print("A GitHub review requests changes. Address before merge.")
            return 2
        if any(not thread["isResolved"] for thread in threads):
            print("Unresolved GitHub review threads. Resolve them before merge.")
            return 2

        if verify is None:
            now = time.monotonic()
            if missing_since is None:
                missing_since = now
            if now - missing_since >= CHECKS_APPEAR_TIMEOUT_SECONDS:
                print(
                    f"No Verification / verify check detected for {head_sha} "
                    f"after {CHECKS_APPEAR_TIMEOUT_SECONDS}s."
                )
                return 3
        else:
            missing_since = None
            if verify["status"] == "COMPLETED" and verify["conclusion"] != "SUCCESS":
                print(f"Checks failed: Verification / verify: {verify['conclusion']}")
                return 3

        if verify and verify["status"] == "COMPLETED" and pr.mergeable == "MERGEABLE":
            # Recheck after the CI and review requests before handing this head to land.
            current = await get_pr_info(pr.number)
            stop = pr_exit_code(current, head_sha)
            if stop is not None:
                return stop
            if current.mergeable == "MERGEABLE":
                print(f"Checks passed: Verification / verify for {head_sha}")
                return 0

        await asyncio.sleep(POLL_SECONDS)
        pr = await get_pr_info(pr.number)


if __name__ == "__main__":
    raise SystemExit(asyncio.run(watch_pr()))
