## Step 0: Determine current ticket state and route

1. Fetch the issue by explicit ticket ID.
2. Read the current state.
3. Route to the matching flow:
   - `Backlog` -> do not modify issue content/state; stop and wait for a person to move it to `Todo` (Move to… in the Director).
   - `Todo` -> immediately move to `In Progress`, then start execution flow.
     - If PR is already attached, start by reviewing all open PR comments and deciding required changes vs explicit pushback responses.
   - `In Progress` -> continue execution flow from the ticket's plan and events (`{{ "ticket_plan" | tool_name }}`, `{{ "ticket_events" | tool_name }}`).
   - `Code Review` -> the reviewer agent judges the PR on its head, whatever CI says; do not change the issue or PR, stop and wait for the verdict.
   - `QA` -> a QA agent walks the change's user journeys end to end; do not change the issue or PR, stop and wait for the verdict.
   - `CI Fix` -> run the mechanical lane in the `CI failure triage protocol`: fix the red check at its cause on the same branch (never a rerun), `Rework` when the repair is substantive, or a request for a person when no change can fix it.
{% if run.kind == "ci_fix" %}     - A run runs the failed check again before it pushes a CI fix. {% if run.step_runner %}This run follows a step list: once you end the `fix` step, Symphony checks and builds the change, runs again what failed on GitHub on your commit (`The failed check`), then runs the test files the branch changes; a failure comes back to `fix` with its output. It skips the related and the wider tests, which CI runs on the pushed head. A run for a merge conflict has no failed check to run again: merge the base branch and commit the merge (never rebase), and Symphony runs the related tests of the files that conflicted. A check Symphony has no way to run here is left to CI: the step says so and the push goes ahead.{% else %}Run again what failed on GitHub (its failed step, and its failed tests as `Tests` says) on your commit, and when you have no way to run it, stop and say so with the question tool instead of pushing.{% endif %}
{% endif %}   - `Waiting on sub-tickets` -> a parent waiting on its sub-tickets; do nothing and stop. Symphony moves it to `Epic Review` itself once every sub-ticket is terminal.
   - `Epic Review` -> Symphony's epic review checks the epic against what shipped; do nothing and stop.
   - `Merging` -> Symphony lands the PR with GitHub auto-merge and does not start an agent. If you are running in `Merging`, auto-merge could not be used: open and follow `.agents/skills/land/SKILL.md`; do not call `gh pr merge` directly.
   - `Rework` -> continue the existing PR with the rework flow (Step 4).
   - `Done` -> do nothing and shut down.
   - A `Blocked` or `Needs Decision` label on the ticket -> a hold pauses it in its phase; do not change the issue or PR, stop and wait for it to clear.
4. Check whether a PR already exists for the current branch and whether it is closed.
   - If a branch PR exists and is `CLOSED` or `MERGED`, treat prior branch work as non-reusable for this run.
   - Create a fresh branch from `origin/main` and restart execution flow as a new attempt.
5. For `Todo` tickets, do startup sequencing in this exact order. The state transition must be the first tool call of the run, before any other reads, planning, or analysis:
   - `{{ "linear_update_state" | tool_name }}("In Progress")`
   - only then begin analysis/planning/implementation work.
6. Add a short comment if state and issue content are inconsistent, then proceed with the safest flow.
