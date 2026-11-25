# Source of these skills

The `commit`, `push`, `pull`, `land` and `linear` skills are copied from [openai/symphony](https://github.com/openai/symphony) at commit `be10a1b79df723d6d7612b5651c8522704dafb2e` (`.codex/skills/`), licensed under Apache-2.0.

Changes made for mac_desktop:

- `push/SKILL.md`: validation runs the ticket's `## Validation` commands (Go, SwiftPM, `xcodebuild`) instead of `make -C elixir all`. The PR body follows a fixed Chinese structure (关联工单 / 改动 / 验证 / 人工验证清单) instead of Symphony's PR template and `mix pr_body.check`.
- `land/SKILL.md`: merges with `--delete-branch`, because this repo does not auto-delete head branches. Documents that the repo has no CI yet.
- `land/land_watch.py`: when no CI checks appear within 120 seconds, treats the PR as green and relies on local validation, instead of exiting with code 3.
- `commit`, `pull`, `linear`: unchanged.
