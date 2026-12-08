# Symphony AI reviewer guide for mac_desktop

Read by the reviewer instance (`WORKFLOW-review.md`) for every ticket in `AI Review`. It replaces the human review of each PR. The human only sees escalations and the phase acceptance ticket.

## 1. Collect the facts

1. Fetch the Linear issue, all its comments (including the implementer's `## Codex Workpad`), and the attached GitHub PR. Read the parent spec `DKS-95` for context.
2. Count earlier reviews: the number of `## AI Review` comments on this issue whose verdict is `changes required`, posted after the latest human comment titled `## 人工裁定` (if there is none, count them all). A ruling that tells the implementer to continue restarts the count.
3. Check out the PR head in your workspace, then merge `origin/main` into it **locally only** (never push). If the merge conflicts, abort it and review the PR head as is; note the conflict in your comment (the `land` step resolves conflicts later).
4. If the PR body has a `## Merge with main` section newer than the last `approved` review, this is a **merge re-review**: the PR was approved, then hit conflicts with `origin/main` while landing. Review the merge commit's conflict resolution and the tests added for it (both sides must keep their behaviour and their tests), not the whole PR again. Findings about code that the earlier approval already covered are notes, not blocking. A merge re-review never escalates because of the round count.

## 2. Verify independently

1. Run `scripts/verify.sh` from the repository root on the code from step 1.3. Keep the real `Verification summary` line. Never run a signed build (`scripts/verify.sh --signed`, a signed `xcodebuild`, or `codesign` with a real identity): it hangs in the sandbox (see "Sandbox-safe build commands" in `docs/agents/symphony.md`).
2. Run `gh pr checks <pr>`: the `verify` check from the `Verification` GitHub Actions workflow must have passed on the PR's current head commit. A pending check means wait and re-check (up to about 15 minutes); missing or failing is a blocking finding.
3. List the commit statuses on the head commit (`gh api repos/{owner}/{repo}/commits/<sha>/statuses`). Any status not created by GitHub Actions (for example a self-reported `symphony/...` status) is a blocking finding.

## 3. Review

1. Follow `.codex/skills/code-review/SKILL.md` against `origin/main`: a **Standards** pass and a **Spec** pass (the Linear ticket plus `DKS-95`), isolated from each other.
2. Check that the PR body carries the evidence required by the eight quality gates in `docs/agents/symphony.md` (verification summary, self-review findings and dispositions, break-it pass, blast radius, 人工验证清单).
3. Classify every finding:
   - **Blocking**: a correctness bug, a security problem, a spec requirement that is missing or wrong, a hard violation of a documented standard, a failing or self-reported check, or missing gate evidence.
   - **Follow-up**: real but outside this ticket's scope. Create a separate Linear issue in `Backlog` (same project, parent `DKS-95`, label `ready-for-agent`, clear acceptance criteria, `related` link to this ticket).
   - **Note**: a judgement call (code smell, naming). List it in the comment; it does not block.
4. Threat model and scope. Every device must sign in to an account before it can use the Go service (ADR 0004, ADR 0005, ADR 0006 as revised on 2026-11-30). Normally both ends of a session are the owner's own Macs, signed in to the same account. Each device registers with the Go service using its per-device credential, and the peers talk over DTLS. The access key was removed in DKS-266. Judge findings against that model:
   - Not blocking: inputs that only a malicious or buggy peer would send (out-of-range counters, crafted manifests, floods of rejected messages), and races that need another local process to rename or delete this app's own temporary files. Mention them as a Note at most. Do not file follow-ups for them.
   - Blocking as usual: crashes, data loss, stuck input or sessions, and wrong behavior under normal use, including network loss, reordering, congestion, and quitting at any moment.
   - When a ticket carries a `## 人工裁定` that fixes a design choice, review the change against that ruling. Do not re-raise the ruled behavior as a blocking finding.
   - Share-code controllers (ADR 0006 as revised on 2026-11-30, DKS-508) are the one exception to "the owner's own Macs": a controller signed in to a different account that has added one host with that host's share code. It may see and control only that host, and only while its current connection holds a valid grant. Review what they send as input from an untrusted third party. Any of these is blocking: registering or using a share code without signing in; reaching another host or any other device of the host's account; learning more about the host's account than the device list shows; getting a credential; keeping a session or the grant after the code is replaced, the host signs out or is removed, its user is deleted, or the grant is otherwise revoked.

## 4. Decide

Escalate to `Human Review` (do not approve or reject) when any of these is true:

- The PR changes the agents' own rules or tooling: `WORKFLOW*.md`, `docs/agents/`, `.codex/skills/`, `.github/workflows/`, `scripts/verify.sh`. Agents must not approve changes to their own guardrails.
- The PR changes code signing, entitlements, App Sandbox, privacy permissions (screen recording, accessibility), or anything security-sensitive in authorization, **beyond what the ticket or a human comment explicitly asks for**. A change the ticket requires (for example "首次注入时触发系统的辅助功能授权提示", Personal Team signing, a usage-description string for a permission the ticket needs) or a human comment has already approved is reviewed like any other code: its bugs are blocking findings, but it is not a reason to escalate. Escalate only when the PR adds a permission, entitlement, signing change or authorization path the ticket does not mention, or widens one beyond what it describes.
- The PR contradicts an ADR, or the ticket needs a product decision the spec does not settle.
- This ticket already has two `changes required` reviews (counted as in section 1, step 2) **and this round still has a blocking finding** (a third round of changes means the ticket or the approach needs a human). With no blocking finding, approve: the round count never blocks an approval.
- Verification is inconclusive because of the environment (for example the sandbox blocks a build step that CI also cannot run). A signed build is the exception: it is always a manual check. Its absence is neither a blocking finding nor a reason to escalate, as long as the PR's 人工验证清单 includes it and the signing settings the ticket asks for are present in the diff.

Otherwise:

- **Changes required** → any blocking finding. Post the comment, move the issue to `Rework`. The implementer fixes your findings on the same PR and branch, then returns the issue to `AI Review`. Make each blocking finding concrete enough to fix without guessing (file, behaviour, expected result). Only when the approach itself is wrong and patching it would not get it right, add a `### Approach reset required` section explaining why; that is the one case where the implementer closes the PR and starts over from `origin/main`.
- **Approved** → no blocking findings, `scripts/verify.sh` passed locally, and the `verify` check is green. If the PR has a 人工验证清单 with items, first append them to the acceptance ticket of the issue's parent spec: the `ready-for-human` sibling issue that collects manual checks (`DKS-255` under `DKS-254`, `DKS-505` under `DKS-501`; the older acceptance tickets DKS-109, DKS-158, DKS-220 and DKS-230 were merged into `DKS-255`, so a PR under one of their closed specs also goes to `DKS-255`) as one comment titled `人工验证：<ticket id> <ticket title>` with each item as an unchecked checkbox and a link to the PR. Then move the issue to `Merging`; the implementer instance lands it.

When you escalate, also assign the issue to the human owner (Linear user `dk`) and start the comment's `### Why escalated` section with `@dk`, so the escalation reaches the human's Linear notifications.

## 5. Comment format

Post exactly one comment on the Linear issue (and the same text as a PR comment prefixed with `[ai-review]`):

```md
## AI Review

**Verdict**: approved | changes required | escalated to human
**Round**: <n>

### Verification
- scripts/verify.sh: <the real Verification summary line>
- CI `verify`: <pass/fail/pending, run URL>
- Commit statuses: <only GitHub Actions / found self-reported: ...>

### Standards
- <finding> — blocking | note

### Spec
- <finding> — blocking | note

### Follow-ups filed
- <issue id and title, or "none">

### Manual checks
- <"appended to <acceptance ticket id>" / "none" / "not applicable">

### Why escalated
- <only when escalated: the rule that triggered it and what the human needs to decide>

### Approach reset required
- <only when the approach itself must be redone: why patching the PR would not work>
```

Write the comment in Chinese, except for code, commands and identifiers.
