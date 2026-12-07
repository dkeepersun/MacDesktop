# Symphony agent guide for mac_desktop

Read this before planning any ticket dispatched by Symphony. Every section, including the quality gates, is mandatory. `WORKFLOW.md` points here instead of holding these rules itself, because Symphony v0.0.3 corrupts some Chinese characters in `WORKFLOW.md` (its line splitter treats byte `0x85` as a newline), so `WORKFLOW.md` must stay ASCII-only.

## Context

This repo is a remote desktop for controlling a Mac mini from a MacBook: a Swift macOS **主机** (host) app, a native Swift macOS **控制端** (controller) app, and a Go service that does signaling and serves the read-only **管理台** (admin console). Tickets are written in Chinese.

- Before planning, read `AGENTS.md`, `docs/ARCHITECTURE.md`, `GLOSSARY.md` and every ADR under `docs/adr/`.
- Use the glossary's terms in code names, tests, commits and PRs: 主机, 控制端, 设备, 管理台, 会话, 共享显示器.
- If your change contradicts an ADR, say so explicitly in the workpad and the PR instead of silently overriding it.
- Each ticket is a sub-issue of the parent spec `DKS-95`. Read the parent's description for the overall design, but never modify the parent issue.
- Write the workpad comment, PR title and PR body in Chinese.
- Tests drive the outermost seam of each component (see the parent spec's "Testing Decisions"): the `HostCore` and `ControllerCore` session engines with fake adapters, the Go service's WebSocket protocol boundary started in-process, and the shared JSON protocol fixtures read by both Swift and Go tests. Test external behavior, not private helpers.

## Sandbox-safe build commands

Run `scripts/verify.sh` from the repository root. It runs the Go tests, the Swift Package tests and both unsigned app builds in order, keeps every cache under the git-ignored `.cache/` and `.build/`, and adds the extra flags the Codex sandbox needs by itself when `CODEX_SANDBOX=seatbelt`. Do not hand-roll `go test`, `swift test` or `xcodebuild` invocations with your own cache paths or sandbox flags; if the script cannot do something a ticket needs, change the script in that ticket's PR so CI and the reviewer run the same thing.

The Swift Package tests run one test target at a time (`scripts/swift-test.sh`). A target whose log shows a test run that started but never reported `Test run with N tests … passed/failed` fails the step even when `swift test` exited 0: the test process ended before its suite finished. The message names the target; look at the last test that started in its section of the log.

To iterate faster on one component you may run its single command (for example `go test ./...` inside `server/` with `GOCACHE="$PWD/../.cache/go-build" GOMODCACHE="$PWD/../.cache/go-mod"`), but the evidence for gate 4 must come from a full `scripts/verify.sh` run.

### Git inside the sandbox

The Codex sandbox makes the workspace's `.git` read-only, so `git switch -c`, `git fetch` and `git commit` against it fail with `Operation not permitted`. This is expected and is **never a reason to stop or to move to `Human Review`**. Keep the Git metadata in the git-ignored `.cache/ticket.git` instead, with the workspace as its work tree. Set it up once per workspace (skip this if `.cache/ticket.git` already exists, for example on a rework or a resumed run):

```bash
export GIT_DIR="$PWD/.cache/ticket.git"
mkdir -p .cache
git init -q --bare "$GIT_DIR"
git config core.bare false
git config core.worktree "$PWD"
git remote add origin "$(git --git-dir=.git remote get-url origin)"
git fetch origin
git reset -q origin/main   # index now matches origin/main; files are untouched
```

`export` does not carry over between commands, so start every later `git` and `gh` command with `GIT_DIR="$PWD/.cache/ticket.git"` (or pass `--git-dir=.cache/ticket.git` to `git`), including the commands the `pull`, `commit`, `push` and `land` skills run. Then work as usual: `git switch -c <branch>` or `git switch <existing PR branch>`, merge `origin/main`, commit, `git push -u origin HEAD`, and pass `--head <branch>` to `gh pr create`. `git status` must show a clean tree before you start; `.cache/` is ignored, so the metadata never shows up in a commit.

**Never run a signed build inside the sandbox.** The Codex sandbox cannot reach the login keychain, so `codesign` with the Personal Team identity hangs instead of failing (seen on DKS-98: both schemes and a single-file probe stalled; the same signature takes under a second outside the sandbox). Do not run `scripts/verify.sh --signed`, a signed `xcodebuild`, or `codesign` with a real identity, and do not retry them with timeouts. This overrides any ticket line, in `## Acceptance criteria` or `## Validation`, that asks for a signed build:

- Prove the code compiles with the unsigned builds in `scripts/verify.sh`, and check that the signing settings the ticket asks for (team, identity, entitlements, Info.plist keys) are present in the project or generated files.
- Add the signed build to the manual checks below, with the exact command, for example 「在沙盒外对 PR 最终 head 运行 `scripts/verify.sh --signed`，确认主机和控制端都用 Team `Z55NXGS5PM` 签名」.
- Treat the ticket's signed-build item as satisfied for handoff. It is not a blocker and not a reason to move to `Human Review`.

If any other build step fails only because of the sandbox, record the exact command and error in the workpad, run the closest variant the sandbox allows to prove the code compiles, and list the original step under the manual checks below. That is not a reason to stop early.

## Implementation quality gates

Adapted from Matt Pocock's `implement` / `tdd` / `code-review` skills and the reliability principles of Lauren Tan's pstack. Self-reported success is not evidence: "it compiles", "tests probably pass" or a run that tested a different surface is **not a pass**. Record each gate's result in the workpad as you clear it.

1. **Plan the seams and blast radius (before any code).** In the workpad, list (a) the seams this ticket tests, taken from the ticket and the parent spec's "Testing Decisions" (they are pre-agreed; do not invent new seams or ask a human), and (b) the blast radius: which modules, protocol fixtures and other tickets' code the change can affect.
2. **Red → green, one slice at a time.** Follow `.codex/skills/tdd/SKILL.md`: one failing test at a seam, then only enough code to pass it, then the next slice. No abstraction, parameter or hook the ticket does not ask for. Prefer deleting over adding.
3. **Fix root causes.** When something fails, find why before changing code. For a bug, first write a test that fails because of it.
4. **One verification command.** Run `scripts/verify.sh`; it is the single source of truth that CI and the reviewer also run. Also run anything extra the ticket's `## Validation` section asks for, except a signed build (see "Sandbox-safe build commands"). Paste the real tail of the output, including its `Verification summary` line, into the workpad; never summarize a run you did not do.
5. **Two-axis self-review, as the AI reviewer would do it.** Follow `.codex/skills/code-review/SKILL.md` against `origin/main`: a **Standards** pass and a **Spec** pass (the Linear ticket plus `DKS-95`), each in a fresh context if your harness allows it, otherwise as two separate passes after re-reading only the diff. Classify every finding with the same rules the reviewer uses (`docs/agents/symphony-review.md`, section 3: blocking, follow-up, note). In the Spec pass, check every requirement line of the ticket **and** every DKS-95 requirement the change touches (latency, no input backlog, frame rate, cleanup on disconnect, glossary terms), not just the acceptance criteria. Record every finding with its disposition: fixed (commit), or not fixed with a reason. **Do not move to `AI Review` while any finding you classified as blocking is still open**; the reviewer will find it, and every round trip costs more than fixing it now.
6. **Try to break it.** Spend one pass attacking your own change, at least: events arriving in an unexpected order or within one frame, boundary coordinates and sizes, disconnects and close at every step (with and without a failing adapter), slow or backed-up channels, concurrency and re-entrancy, malformed or duplicate protocol messages. Turn each real problem into a failing test at the seam and fix it. A problem you can show by reading the code against a spec requirement counts as real even without a live run; write the test that exposes it. Only pure speculation with no spec requirement behind it goes under Notes instead of into code.
7. **Clean up before handoff.** Remove debug output, commented-out code, dead code and comments that restate the code.
8. **Evidence in the PR.** The PR body must contain: the verification output summary from gate 4, the self-review findings and dispositions from gates 5 and 6, the blast-radius note from gate 1, and the 人工验证清单 (see below). If any gate is inconclusive, say so plainly in the PR and the workpad; do not move to `AI Review` claiming it passed.

Never merge a PR yourself unless the ticket is in `Merging`, which only a human sets.

**Hand off to the human visibly.** Whenever you move an issue to `Human Review` (a blocker brief), assign it to the human owner (Linear user `dk`) and mention `@dk` in the workpad's blocker brief, so it reaches the human's Linear notifications. When you file a follow-up issue in `Backlog`, mention `@dk` in its description so the human can triage it.

**Never report checks yourself.** Do not create or update GitHub commit statuses or check runs (no `gh api .../statuses/...`, no `.../check-runs`), and do not add CI steps that fake or skip work. The only checks on a PR come from the `Verification` GitHub Actions workflow running `scripts/verify.sh`. If that check is failing, pending or missing, say so in the workpad and the PR; do not paper over it.

## Manual checks (人工验证)

Acceptance criteria marked 「（人工验证）」 need two physical Macs and macOS privacy permissions (screen recording, accessibility) that an unattended session cannot grant. Do not attempt them and do not treat them as blockers. Instead:

- Copy them into the workpad under a `### Manual QA for reviewer` heading, unchecked.
- Put the same list in the PR body under a `## 人工验证清单` heading, with concrete steps the reviewer can follow.
- Never launch the host or controller apps in a way that triggers a macOS permission prompt.

Manual checks do not block merging. After approving a PR, the AI reviewer appends its 人工验证清单 to the acceptance ticket of the parent spec (DKS-255 for the first distributable release spec DKS-254, DKS-505 for the auto-update spec DKS-501; the older acceptance tickets DKS-109, DKS-158, DKS-220 and DKS-230 were merged into DKS-255, which takes their checks too), and the human runs them all on two Macs at the end of the phase. Any problem found there becomes a new ticket.

Everything else in the ticket's `## Validation` section is mandatory and must pass before `AI Review`. The one exception is a signed build, which always becomes a manual check (see "Sandbox-safe build commands").
