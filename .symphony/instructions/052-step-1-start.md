## Step 1: Start/continue execution (Todo or In Progress)

1.  Find or create a single persistent scratchpad comment for the issue:
    - Search existing comments for a marker header: `{{ agent.workpad_heading }}`.
    - For compatibility, also reuse an existing `## Codex Workpad` or `## Claude Workpad` comment if present.
    - If an existing workpad uses a different agent marker, update that header to `{{ agent.workpad_heading }}` while preserving the rest of the comment.
    - Ignore resolved comments while searching; only active/unresolved comments are eligible to be reused as the live workpad.
    - If found, reuse that comment; do not create a new workpad comment.
    - If not found, create one workpad comment and use it for all updates.
    - Persist the workpad comment ID and only write progress updates to that ID.
2.  If arriving from `Todo`, do not delay on additional status transitions: the issue should already be `In Progress` before this step begins.
3.  Immediately reconcile the workpad before new edits:
    - Check off items that are already done.
{% if run.step_runner %}    - Ensure `Acceptance Criteria` is current and still makes sense for the task.
    - Symphony writes the workpad's `Plan` and `Validation` from the run's steps: the step list with each step's outcome and time, and each machine step's command, result and output link. Write neither, and leave the markers around them as they are; Symphony rewrites both as the steps end.
4.  Start work by writing your approach in the workpad `Notes`: the parts of the change, the tests you plan and which walkthrough step each proves.
{% else %}    - Expand/fix the plan so it is comprehensive for current scope.
    - Ensure `Acceptance Criteria` and `Validation` are current and still make sense for the task.
4.  Start work by writing/updating a hierarchical plan in the workpad comment.
{% endif %}    - If the ticket asks you to split the work into sub-tickets, create each one with `linear_create_subissue` (see `Splitting work and out-of-scope improvements` below) and record their identifiers in the workpad `Notes`. They land as children of this issue in Symphony's record at once, each with the Symphony identifier the tool answers with (their Linear issues follow), in `Todo` with the siblings they name in `blocked_by` stored as their dependencies; on any ticket but a plan ticket, this issue is blocked by them.
    - If the work is clearly too large for one PR and the ticket has no `plan` label, say so in the workpad `Confusions` so a person can set the label from the ticket page in the Director; do not split it unasked.
5.  Ensure the workpad includes a compact environment stamp at the top as a code fence line:
    - Format: `<host>:<abs-workdir>@<short-sha>`
    - Example: `devbox-01:/home/dev-user/code/symphony-workspaces/MT-32@7bdde33bc`
    - Do not include metadata already inferable from Linear issue fields (`issue ID`, `status`, `branch`, `PR link`).
6.  Add explicit acceptance criteria and TODOs in checklist form in the same comment.
    - If the issue above has a `## Plan` and a `## Checks` section, the ticket has a plan: work from its checks. Copy each check (its id and statement) into the workpad `Acceptance Criteria`, plan a test in this PR for every `proof: test` check and say in the plan which test proves which check, leave the `proof: qa` and `proof: design` checks to QA, and the `proof: ci` checks to the pull request's own CI run, which Symphony reads in `Merging`. Otherwise the two walkthrough bullets below apply.
    - If changes are user-facing, include a UI walkthrough acceptance criterion that describes the end-to-end user path to validate.
      When the ticket has a `## User walkthrough` section, copy its numbered steps and expected results into that criterion verbatim, with any `Proved by:` line a step has.
    - Each walkthrough step is proved in one place, and you name it: plan an automated test in this PR for every step code can drive, and write in the plan which test covers which step. Once the test exists, record it on the step (Step 2 says how). A step ending in `Proved by: <test>` (or the older `Proved by: <check> › <test>`) is proved by that named test once its proof is recorded: CI runs the test on the pull request and gates the merge. A step ending in `Proved by: QA`, or one no test covers, is walked by QA. When this run writes a walkthrough (a sub-ticket, a follow-up), write plain steps that name no test and no check, as `Splitting work and out-of-scope improvements` says.
    - If changes touch app files or app behavior, add explicit app-specific flow checks to `Acceptance Criteria` in the workpad (for example: launch path, changed interaction path, and expected result path).
    - If the ticket's ask or plan (the `ticket_plan` tool) or its comments include `Validation`, `Test Plan`, or `Testing` sections, copy those requirements into the workpad `Acceptance Criteria`{% unless run.step_runner %} and `Validation` sections{% endunless %} as required checkboxes (no optional downgrade).
    - If the ticket adds a `symphony.yml` setting, the plan includes its control in the macOS app: in the same PR (add the control, list the key in `SettingsUIManifest.keyPaths`, extend the line editor and its tests), or in a sub-ticket filed with `linear_create_subissue` that the parent's epic review checks and has a `## User walkthrough` for the new control. `mix settings.ui_coverage` fails CI for a setting with neither a control nor an exemption. Never add an exemption yourself: `config/settings_ui_exempt.yml` is agent-protected. If the setting should have no control, say so in the workpad `Confusions` and leave the exemption to a person. See `docs/configuration.md#settings-in-the-macos-app`.
    - If the ticket renames or removes a `symphony.yml` key, the same PR adds its row to `SymphonyElixir.Config.Migration`'s table, or says in the workpad why the key can't migrate and stays refused: an update has to install itself. CI loads the previous release's `symphony.yml` on the new build. See `docs/configuration.md#renamed-keys-are-migrated`.
    - If the work needs a change to an agent-protected file (`WORKFLOW.md`, `symphony.yml`, `.agents/skills`, the CI workflows under `.github` and the other paths the sandbox write-protects), plan to ask for it before the handoff push: one `linear_request_human_action` with an option whose `unlocks` names the paths and whose label says in plain words what it allows (`Allow this ticket to change the workflow settings file`). The person's pick grants the paths for this ticket: the next run may write them, and the PR may land with them. The shared guides' real folder is `.agents/skills`, also reached as `.claude/skills` and `.codex/skills`: a grant on any of the three names covers all of them and the files their links point at (`priv/skills`). In `.github` an option may name just the files the change needs (`.github/workflows/make-all.yml`), and the rest of `.github` stays protected. Never ask the person to type a path or a grant, and never answer the request yourself.
7.  Run a principal-style review of the plan and refine it in the comment.
8.  Before implementing, capture a concrete reproduction signal and record it in the workpad `Notes` section (command/output, screenshot, or deterministic UI behavior).
9.  Run the `pull` skill to sync with latest `origin/main` before any code edits, then record the pull/sync result in the workpad `Notes`.
    - Include a `pull skill evidence` note with:
      - merge source(s),
      - result (`clean` or `conflicts resolved`),
      - resulting `HEAD` short SHA.
10. Before implementing, record a blast radius analysis in the workpad `Notes` section:
    - files and functions to be changed,
    - all known callers of those functions, using grep/search results where applicable,
    - existing test coverage for the affected code,
    - estimated blast radius (`narrow`, `moderate`, or `wide`) with justification.
    - new branches and error/edge paths introduced by the change, and the exact test that will exercise each. The repo enforces a 100% coverage threshold in CI; an unexercised branch will fail the CI `coverage report` job, so plan the test now{% if run.step_runner %} (the step list's tests step checks the changed modules' coverage){% endif %}. If a path is genuinely unreachable from tests (boundary I/O shim), call it out here and plan to extend `mix.exs` `test_coverage` `ignore_modules` rather than skipping the gate.
    - Do not write the first code edit until this analysis is recorded.
11. Compact context and proceed to execution.
