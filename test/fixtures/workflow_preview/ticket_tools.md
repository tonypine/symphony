## implementation

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This implementation run records the ticket's brief first, as a `brief.written` (what it does and why, and its walkthrough, in a person's words), and again at the handoff when the work changed what the ticket does; `step.completed` for each delegated step as it ends it, `evidence` for every screenshot or output it attaches (the files as the tool's top-level `artifacts`, never inside `payload`; a measured value in `measures`), and each walkthrough step's proof as `evidence` with `proof` (the step and its tests), which `linear_record_walkthrough_proofs` records. Record the proof of every open `test` check of the plan with the same tool, the check's id as `step`, before you end the code step; a `note` keeps a choice worth knowing later.
- This run follows a step list: Symphony runs its build, checks and tests itself between turns and brings a failure back to the step it names, with the output. Never run them through the shell (`run_checks` and `run_tests` are your tools for what you changed; `run_tests` takes test files, or single tests by the names `list_tests` gives, and `run_e2e_tests` runs a failing end-to-end test alone): write the code, record what you changed, and end the turn; the handoff step pushes.

## rework

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This rework run reads `ticket_events` with `open_findings: true` before it plans, records `finding.resolved` for each finding it fixes (Symphony fills the head that fixes it), `evidence` for every screenshot or output it attaches (the files as the tool's top-level `artifacts`, never inside `payload`; a measured value in `measures`), `step.completed` for each delegated step and a walkthrough proof again as `evidence` with `proof` when it changes the test, and a new `brief.written` at the handoff when the change altered what the ticket does.
- This run follows a step list: Symphony runs its build, checks and tests itself between turns and brings a failure back to the step it names, with the output. Never run them through the shell (`run_checks` and `run_tests` are your tools for what you changed; `run_tests` takes test files, or single tests by the names `list_tests` gives, and `run_e2e_tests` runs a failing end-to-end test alone): write the code, record what you changed, and end the turn; the handoff step pushes.

## landing

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This landing run records a `note` for what held the merge and how it landed, and `evidence` for every screenshot or output it attaches (the files as the tool's top-level `artifacts`, never inside `payload`; a measured value in `measures`).

## code_review

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This code review run records `evidence` for every screenshot or output it attaches (the files as the tool's top-level `artifacts`, never inside `payload`; a measured value in `measures`) and a `note` for each risk it weighed; its verdict is the verdict tool's.

## epic_review

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This epic review run records `evidence` for each requirement and walkthrough step it checked against what shipped; its outcome is Symphony's.

## ci_fix

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This CI-fix run records a `note` naming the red check's cause, `step.completed` for each delegated step as it ends it, `evidence` for every screenshot or output it attaches (the files as the tool's top-level `artifacts`, never inside `payload`; a measured value in `measures`), and `finding.resolved` for an open finding the repair fixes.
- This run follows a step list: Symphony runs its build, checks and tests itself between turns and brings a failure back to the step it names, with the output. Never run them through the shell (`run_checks` and `run_tests` are your tools for what you changed; `run_tests` takes test files, or single tests by the names `list_tests` gives, and `run_e2e_tests` runs a failing end-to-end test alone): write the code, record what you changed, and end the turn; the handoff step pushes.

## review_feedback

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This review-feedback run reads `ticket_events` with `open_findings: true` before it plans, records `finding.resolved` for each finding it fixes (Symphony fills the head that fixes it), `evidence` for every screenshot or output it attaches (the files as the tool's top-level `artifacts`, never inside `payload`; a measured value in `measures`), `step.completed` for each delegated step and a walkthrough proof again as `evidence` with `proof` when it changes the test, and a new `brief.written` at the handoff when the change altered what the ticket does.
- This run follows a step list: Symphony runs its build, checks and tests itself between turns and brings a failure back to the step it names, with the output. Never run them through the shell (`run_checks` and `run_tests` are your tools for what you changed; `run_tests` takes test files, or single tests by the names `list_tests` gives, and `run_e2e_tests` runs a failing end-to-end test alone): write the code, record what you changed, and end the turn; the handoff step pushes.

## qa

- `ticket_events` reads this ticket's history (Symphony's ledger) and `ticket_record` adds an event to it. Symphony fills the run, phase and head; verdicts, moves, pauses and questions are Symphony's, and `ticket_record` refuses them.
- `ticket_plan` reads what the ticket works from when it has a plan: the ask, the plan and its checks, each with its state. A run records a check it proves as `check.proved`, and something it finds that is not this ticket's to solve as a `note` with the `tag` `discovery` (`base_fault` for a fault of the base branch).
- This QA run records `evidence` for each walkthrough step it proves, with the environment it proved it in, and `finding.recorded` for each defect, before its verdict; the verdict is the verdict tool's.
