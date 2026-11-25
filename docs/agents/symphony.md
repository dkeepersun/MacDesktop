# Symphony agent guide for mac_desktop

Read this before planning any ticket dispatched by Symphony. `WORKFLOW.md` points here instead of holding these rules itself, because Symphony v0.0.3 corrupts some Chinese characters in `WORKFLOW.md` (its line splitter treats byte `0x85` as a newline), so `WORKFLOW.md` must stay ASCII-only.

## Context

This repo is a remote desktop for controlling a Mac mini from a MacBook: a Swift macOS **主机** (host) app, a native Swift macOS **控制端** (controller) app, and a Go service that does signaling and serves the read-only **管理台** (admin console). Tickets are written in Chinese.

- Before planning, read `AGENTS.md`, `docs/ARCHITECTURE.md`, `GLOSSARY.md` and every ADR under `docs/adr/`.
- Use the glossary's terms in code names, tests, commits and PRs: 主机, 控制端, 设备, 管理台, 会话, 共享显示器.
- If your change contradicts an ADR, say so explicitly in the workpad and the PR instead of silently overriding it.
- Each ticket is a sub-issue of the parent spec `DKS-95`. Read the parent's description for the overall design, but never modify the parent issue.
- Write the workpad comment, PR title and PR body in Chinese.
- Tests drive the outermost seam of each component (see the parent spec's "Testing Decisions"): the `HostCore` and `ControllerCore` session engines with fake adapters, the Go service's WebSocket protocol boundary started in-process, and the shared JSON protocol fixtures read by both Swift and Go tests. Test external behavior, not private helpers.

## Sandbox-safe build commands

The Codex sandbox can only write inside the workspace. Keep every build cache inside it; these paths are already in `.gitignore`:

- Go: run with `GOCACHE="$PWD/.cache/go-build" GOMODCACHE="$PWD/.cache/go-mod"`.
- Xcode: always pass `-derivedDataPath .build/DerivedData` to `xcodebuild`, and `-clonedSourcePackagesDirPath .build/SourcePackages` when resolving packages.
- SwiftPM: use the default `.build` scratch directory inside the package; if the global SwiftPM cache is not writable, pass `--cache-path .cache/swiftpm`.

If a build step still fails only because of the sandbox (for example, code signing cannot reach the keychain), record the exact command and error in the workpad, run the unsigned variant (`CODE_SIGNING_ALLOWED=NO`) to prove the code compiles, and list the signed build under the manual checks below. That is not a reason to stop early.

## Manual checks (人工验证)

Acceptance criteria marked 「（人工验证）」 need two physical Macs and macOS privacy permissions (screen recording, accessibility) that an unattended session cannot grant. Do not attempt them and do not treat them as blockers. Instead:

- Copy them into the workpad under a `### Manual QA for reviewer` heading, unchecked.
- Put the same list in the PR body under a `## 人工验证清单` heading, with concrete steps the reviewer can follow.
- Never launch the host or controller apps in a way that triggers a macOS permission prompt.

Everything in the ticket's `## Validation` section is mandatory and must pass before `Human Review`.
