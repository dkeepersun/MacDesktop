# AGENTS.md

Run `scripts/verify.sh` from the repository root as the single verification entry point.

会弹窗口的测试默认不跑；代理只有在 dk 明确同意时才能运行 `scripts/verify.sh --window-tests`。

## Agent skills

### Issue tracker

Issues live in Linear, team `DKS`, project `mac_desktop`, accessed through the Linear MCP tools. See `docs/agents/issue-tracker.md`.

### Triage labels

The five default labels (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`), which already exist in team `DKS`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root, created as they're needed. See `docs/agents/domain.md`.
