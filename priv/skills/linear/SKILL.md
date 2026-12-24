---
name: linear
description: |
  Use Symphony's scoped Linear tools for narrow current-issue writes
  and the issue's documents.
---

# Linear Tools

Use the scoped Linear tools of Symphony's session: your tool list holds them, each
named for what it does. These tools inject the current issue id server-side and do
not accept issue id arguments from prompts. This guide names none of them, since a
harness spells a tool's name its own way: it says what each does and what it takes.

## Tools

- The tool that updates the issue's state, with `{"state_name_or_id": "Rework"}`: resolves the
  state against the current issue team's workflow. Unknown states are a no-op.
- The tool that sets the assignee, with `{"assignee": "self"}`, `{"assignee": "unassign"}`,
  or `{"assignee": "<user_id>"}`.
- The tool that adds a comment, with `{"body": "..."}`: adds a comment to the current
  issue and records ownership for this run. Add `"parent_id": "<comment id>"`
  to reply under a comment on the current issue.
- The tool that writes the review brief, with `{"body": "..."}`: creates the ticket's one
  review brief comment the first time and edits that same comment after that, from any
  run of the ticket. It takes no comment id. Use it for the brief, never the comment tools.
- The tool that updates a comment, with `{"comment_id": "...", "body": "..."}`: only for
  comments created earlier by this run.
- The tool that deletes a comment, with `{"comment_id": "..."}`: only for comments
  created earlier by this run.
- The tool that attaches a URL, with `{"url": "https://...", "title": "..."}`: attaches a
  valid HTTP(S) URL to the current issue. Titles are capped.
- The tool that attaches a file, with `{"local_path": "path/in/workspace", "title": "...", "make_public": false}`:
  uploads and attaches a file only when the path resolves inside the workspace.
  Uploads are private by default. Set `make_public` to `true` only for artifacts
  intentionally safe to expose through a world-readable Linear CDN URL.
- The tool that creates a sub-issue, with `{"title": "...", "description": "...", "priority": 3, "blocked_by": ["TP-12"]}`:
  creates a child of the current issue in its team and project, assigned to its
  assignee. It lands in `Todo` whatever ticket files it.
  The current issue is marked blocked by it: the new ticket lands first, and the
  current issue waits for it. If Linear refuses that link, the tool returns
  `split_link_failed` after the new issue exists: mark the current issue blocked
  by it with the tool that adds blockers. `priority` is optional (0 none, 1 urgent, 2 high,
  3 medium, 4 low). `blocked_by` is optional: identifiers of the current issue's
  sub-issues (existing ones or ones this run created) that block the new one;
  any other identifier is refused before the issue is created. Title and
  description are secret-scanned. At most 10 per run. Use it to split a ticket
  into sub-tickets or to file out-of-scope work.
- The tool that adds blockers, with `{"blocked_by": ["TP-12"]}`: marks the current
  issue blocked by existing issues. Symphony holds an issue in `Todo` until every
  blocker is `Done` or `Canceled`, then runs it again. Unknown identifiers and the
  current issue itself are refused before anything is linked. Use it when a final
  verification files gaps.
- The tool that creates a project update, with `{"body": "...", "health": "onTrack"}`:
  posts an update to the current issue's project. `health` is optional
  (`onTrack`, `atRisk`, `offTrack`). The body is secret-scanned. At most one per
  run.
- The tool that creates a document, with `{"title": "...", "content": "..."}`: creates a
  document in the current issue's project titled `<identifier> · <title>` and
  attaches it to the issue, so later runs on the issue can read and edit it. Use
  it for long-lived artifacts (domain brief, journeys, Kano map, screens, ADR
  draft) instead of comments. Title and content are secret-scanned. At most 10
  per run; an issue outside a project is refused.
- The tool that updates a document, with `{"document_id": "...", "content": "...", "title": "..."}`:
  replaces the whole content, and the title when given (it keeps the identifier
  prefix), of a document this issue's runs created. `title` is optional. Content
  and title are secret-scanned. Any other document is refused.
- The tool that gets a document, with `{}`: lists the documents this issue's runs created
  (id, title, url). With `{"document_id": "..."}` it reads one in full, its
  content secret-redacted. Any other document is refused. It is read-only.
- The tool that requests a human action, with `{"title": "...", "why": "...", "if_unanswered": "...", "decision": {"question": "...", "recommendation_reason": "...", "options": [{"label": "...", "effect": "...", "recommended": true, "tradeoffs": [{"kind": "good", "text": "..."}, {"kind": "cost", "text": "..."}]}, {"label": "...", "effect": "..."}]}, "unblocks": "..."}`:
  asks a person for a decision only they can make (a product call, a missing
  secret or permission: add it or drop what needs it, an account setup). It posts
  a `## Decision needed:` request that Symphony lists for the operator. `title`
  (up to 120 characters) names the decision; `decision` holds one question and 2
  to 4 options, each with what it does, exactly one recommended. A request
  without options is refused. Never ask a person to run a check: a check an agent
  can't run (launching the app, a host crash check, a check on a device) belongs
  to CI or a QA playbook, and a manual check that `What gets an automated test, and
  how` gives a test becomes that test.
  Write it in the Director's words (`docs/standards/decision-writing.md`): the
  question stands alone and names each ticket by identifier and a short name; no
  file names or paths, code identifiers, branch names, commit hashes, template
  syntax or backticks; each `effect` says what happens to the work. The tool
  refuses code in any field and names the token; ticket identifiers (`TP-891`)
  and PR numbers (`#448`, `PR #448`) are fine. `if_unanswered` (what waits or
  repeats until someone answers), `decision.recommendation_reason` (one line),
  each option's `tradeoffs` (0 to 3 of `{"kind": "good" | "cost" | "risk", "text": "..."}`)
  and `unblocks` are optional. Every field is refused when it holds a secret. A
  request with the same title still open is not posted again. At most 5 per run.
- The tool that withdraws a human-action request, with `{"reason": "...", "title": "..."}`:
  withdraws a human-action request that is no longer needed. It replies with the
  reason under the request and removes the human-action label once no open
  request is left, so the next project update drops it. `title` is optional;
  without it every open request on the issue is withdrawn.

## Rules

- Do not use or request a raw Linear GraphQL tool; it is intentionally unavailable
  to prompts.
- Do not include `issue_id`, `issueId`, or `id` arguments. The server rejects
  prompt-supplied issue ids.
- Create issues only with the tool that creates a sub-issue; it takes no team, project,
  parent, assignee or state arguments.
- Do not delete issues, update issue titles/descriptions, move issues between
  teams/projects/parents/cycles, or write labels.
- If a task truly requires a Linear operation outside this surface, stop and
  record the missing capability as a follow-up instead of trying to bypass the
  tool boundary.
