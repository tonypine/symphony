## Related skills

- `commit`: produce clean, logical commits during implementation.
- `push`: keep remote branch current and publish updates{% if run.step_runner %} (in the `handoff` step, and only when the run has the `{{ "github_push_branch" | tool_name }}` tool){% endif %}.
- `pull`: keep branch updated with latest `origin/main` before handoff.
- `land`: only when Symphony dispatches you for a ticket in `Merging` (GitHub auto-merge could not be used), explicitly open and follow `.agents/skills/land/SKILL.md`, which includes the `land` loop.
