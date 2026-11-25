# Source of these skills

The `commit`, `push`, `pull`, `land` and `linear` skills are copied from [openai/symphony](https://github.com/openai/symphony) at commit `be10a1b79df723d6d7612b5651c8522704dafb2e` (`.codex/skills/`), licensed under Apache-2.0.

Changes made for mac_desktop:

- `push/SKILL.md`: validation runs the ticket's `## Validation` commands (Go, SwiftPM, `xcodebuild`) instead of `make -C elixir all`. The PR body follows a fixed Chinese structure (关联工单 / 改动 / 验证 / 人工验证清单) instead of Symphony's PR template and `mix pr_body.check`.
- `land/SKILL.md`: merges with `--delete-branch`, because this repo does not auto-delete head branches. Documents that the repo has no CI yet.
- `land/land_watch.py`: when no CI checks appear within 120 seconds, treats the PR as green and relies on local validation, instead of exiting with code 3.
- `commit`, `pull`, `linear`: unchanged.

The `tdd` (with `tests.md`, `mocking.md`) and `code-review` skills are copied from [mattpocock/skills](https://github.com/mattpocock/skills) at commit `6f7f7831a625f040a8e06a0e7954826b87ce775a`, licensed under MIT. Changes made for unattended Symphony runs:

- `tdd/SKILL.md`: seams are taken from the parent spec `DKS-95` and the ticket instead of being confirmed with a human; a genuinely new seam is proposed in the workpad and PR.
- `code-review/SKILL.md`: the fixed point defaults to `origin/main`; the spec source is the Linear ticket plus `DKS-95`; a missing spec skips the Spec axis instead of asking a human; if sub-agents are unavailable, the two axes run as two isolated passes.
