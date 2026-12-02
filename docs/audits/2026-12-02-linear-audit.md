# Linear audit, 2026-12-02

What Symphony still reads and writes in Linear, measured from the running Symphony's own Linear
audit log (`SymphonyElixir.Linear.Audit`, SPEC §13.8), for the epic TP-1699 (after a ticket is
filed, Symphony never reads Linear for anything its record holds). Written by TP-1724. It removes
nothing and judges nothing beyond whether Symphony's record holds what a read reads.

## Period, instance and tickets

- **Period:** 2026-12-01T22:46:00Z to 2026-12-02T00:17:32Z (UTC). The first Linear audit entry of
  the running Symphony is at 2026-12-01T22:46:43Z; the end is the moment the audit was read. Before
  22:46:43Z the instance wrote no Linear audit entries.
- **Instance:** the Symphony running on this host, read over its local HTTP API
  (`http://127.0.0.1:4000`). It runs the code of TP-1722 (PR #1143, merged 22:35:36Z), since it
  writes `linear_request` and `linear_webhook_delivery` entries. Its API names no version.
- **Ticket that ran end to end in the period:** TP-1725 (A ticket holds external references;
  Linear is one), PR #1145. First run (its Conductor run 1) 2026-12-01T22:54:30Z, first
  implementation run 22:55:43Z, In Progress 22:55:46Z, Code Review three times and Rework twice,
  QA pass 00:08:27Z, merged and Done 2026-12-02T00:08:55Z. It is the only ticket merged in the
  period (`/api/v1/shipped`).
- **Other tickets touched in the period, not end to end:** TP-1724 (this ticket: filed 22:47:28Z,
  six implementation runs, the first five waiting on a ticket to run end to end); TP-1726, TP-1727,
  TP-1728, TP-1729 (filed 22:53:50Z to 22:53:55Z under TP-1723, not run); TP-1723 and TP-1699 (the
  parent epics).

## Requests made

Every number below comes from these three requests to the running Symphony, read once at
2026-12-02T00:17:32Z. The audit log is append-only, so the same requests give the same numbers.

```text
GET /api/v1/audit/linear/summary?from=2026-12-01&to=2026-12-02&since=2026-12-01T22:46:00Z&until=2026-12-02T00:17:32Z
GET /api/v1/audit?type=linear_request&from=2026-12-01&to=2026-12-02&since=2026-12-01T22:46:00Z&until=2026-12-02T00:17:32Z&limit=5000
GET /api/v1/audit?type=linear_webhook_delivery&from=2026-12-01&to=2026-12-02&since=2026-12-01T22:46:00Z&until=2026-12-02T00:17:32Z&limit=5000
```

`from` and `to` are needed: without them the summary covers today's date (UTC) alone, even with
`since`. The crossings of caller with operation and run kind below are counted from the entries of
the second request (631 entries, the same total as the summary). The tickets' times come from
`GET /api/v1/shipped` and `GET /api/v1/repos/symphony/tickets/TP-1725/events`.

## Totals

| | Requests | Reads | Writes |
|---|---:|---:|---:|
| All | 631 | 351 | 280 |
| Touches of a filed ticket | 437 | 177 | 260 |
| Ingest (no ticket, or a ticket not yet on the record) | 194 | 174 | 20 |

All 631 were sent and answered `ok`; none was refused by the local rate-limit gate. 594 went over
GraphQL and 37 were file uploads to Linear's storage.

Webhook deliveries: 178 (below).

## By caller

| Caller | Total | Reads | Writes | Filed reads | Filed writes | Ingest reads | Ingest writes |
|---|---:|---:|---:|---:|---:|---:|---:|
| agent:TP-1725 | 334 | 115 | 219 | 115 | 219 | 0 | 0 |
| orchestrator | 148 | 136 | 12 | 9 | 7 | 127 | 5 |
| other | 94 | 66 | 28 | 23 | 16 | 43 | 12 |
| agent:TP-1724 | 37 | 26 | 11 | 26 | 11 | 0 | 0 |
| conductor | 13 | 6 | 7 | 4 | 7 | 2 | 0 |
| human_actions | 5 | 2 | 3 | 0 | 0 | 2 | 3 |

`agent:<ticket>` is every request made in an agent run's process or a task it started: Symphony's
own code during the run (the workpad, the summary block, the holds) as well as the agent's tools.
`other` is a request made outside any tagged process (the step runner's tasks, the pause
projector, the setup checks, the read-back of newly filed tickets).

**The agent tool is named on no entry.** The audit entry has a `tool` field, set when an agent
tool call goes through `SymphonyElixir.Codex.DynamicTool.execute/3`, but none of the 631 entries
carries it. Which tool made a read is therefore taken below from the operation name and the code
that sends it, not from the audit.

## By operation

Reads:

| Operation | Total | Filed | Ingest |
|---|---:|---:|---:|
| SymphonyAgentIssueComments | 133 | 121 | 12 |
| SymphonyLinearPoll | 103 | 0 | 103 |
| SymphonyResolveIssueLabel | 25 | 25 | 0 |
| SymphonyResolveStateId | 16 | 15 | 1 |
| SymphonyAgentViewer | 10 | 10 | 0 |
| SymphonyLinearIssuesById | 10 | 3 | 7 |
| SymphonyTeamLabels | 10 | 0 | 10 |
| SymphonyTeamWorkflowStates | 10 | 0 | 10 |
| SymphonyDesignAttachments | 7 | 1 | 6 |
| SymphonyCreateIssueScope | 6 | 1 | 5 |
| SymphonyTeams | 6 | 1 | 5 |
| SymphonyProjectsAndTeams | 5 | 0 | 5 |
| SymphonyAllLabels | 2 | 0 | 2 |
| SymphonyAllWorkflowStates | 2 | 0 | 2 |
| SymphonyHumanActionsLastUpdate | 2 | 0 | 2 |
| SymphonyLinearViewer | 2 | 0 | 2 |
| SymphonyWorkflowStatesByName | 2 | 0 | 2 |
| **Reads** | **351** | **177** | **174** |

Writes:

| Operation | Total | Filed | Ingest |
|---|---:|---:|---:|
| SymphonyAgentUpdateComment | 88 | 76 | 12 |
| SymphonyAgentAttachFile | 37 | 37 | 0 |
| SymphonyAgentFileUpload | 37 | 37 | 0 |
| fileUpload (storage upload) | 37 | 37 | 0 |
| SymphonyUpdateIssueDescription | 18 | 18 | 0 |
| SymphonyUpdateIssueState | 16 | 16 | 0 |
| SymphonyAddIssueLabel | 9 | 9 | 0 |
| SymphonyRemoveIssueLabel | 9 | 9 | 0 |
| SymphonyAgentAddComment | 8 | 8 | 0 |
| SymphonyCreateIssue | 6 | 1 | 5 |
| SymphonyAgentUpdateIssueDescription | 5 | 5 | 0 |
| SymphonyCreateComment | 3 | 3 | 0 |
| SymphonyHumanActionsPostUpdate | 3 | 0 | 3 |
| SymphonyAgentAttachURL | 1 | 1 | 0 |
| SymphonyAgentDeleteComment | 1 | 1 | 0 |
| SymphonyCreateCommentWithId | 1 | 1 | 0 |
| SymphonyCreateReply | 1 | 1 | 0 |
| **Writes** | **280** | **260** | **20** |

## Filed tickets apart from ingest

| Ticket | Total | Filed reads | Filed writes | Ingest reads | Ingest writes |
|---|---:|---:|---:|---:|---:|
| TP-1725 | 369 | 135 | 232 | 2 | 0 |
| (no ticket) | 180 | 0 | 0 | 160 | 20 |
| TP-1724 | 55 | 32 | 20 | 3 | 0 |
| TP-1699 | 6 | 4 | 2 | 0 | 0 |
| TP-1729 | 6 | 3 | 1 | 2 | 0 |
| TP-1723 | 5 | 3 | 2 | 0 | 0 |
| TP-1726 | 5 | 2 | 1 | 2 | 0 |
| TP-1727 | 5 | 2 | 1 | 2 | 0 |
| TP-1728 | 5 | 2 | 1 | 2 | 0 |
| one id not on the record | 1 | 0 | 0 | 1 | 0 |

A request about several tickets is counted under each, so this table adds up to more than 631.

The ingest of new tickets is the 103 polls for new tickets (SymphonyLinearPoll, orchestrator), the
Linear workspace lookups (teams, labels, workflow states, projects: 43), most of them Symphony's
setup checks (team routing), at start and every 15 minutes after, the filing of TP-1725 to TP-1729 in Linear (5 SymphonyCreateIssue, 5 SymphonyCreateIssueScope,
5 SymphonyTeams, 6 SymphonyDesignAttachments and 7 SymphonyLinearIssuesById, including TP-1724's)
and the decisions project update (2 reads, 3 writes).

**Twelve touches of a filed ticket are counted as ingest.** 12 SymphonyAgentIssueComments reads
and 12 SymphonyAgentUpdateComment writes, caller `other`, name no ticket, so the audit counts them
as ingest. They come in pairs, one second apart, at 22:49:55Z, 23:09:31Z, 23:11:14Z, 23:13:11Z,
23:13:44Z, 23:20:20Z, 23:26:38Z, 23:34:40Z, 23:36:31Z, 23:41:16Z, 23:47:10Z and 23:52:03Z, while
TP-1724 and TP-1725 ran. By their pairing and timing they are the workpad rewrite that projects a
machine step's outcome, which the step runner starts in a task of its own (`PhaseSteps`) with no
ticket in its request context. They are listed with the comment reads below.

## Webhook deliveries

| What Symphony did | Type and action | Filed ticket | Count |
|---|---|---|---:|
| acted on (ticket updated) | Issue create | no | 6 |
| dropped | Comment update | yes | 88 |
| dropped (unchanged) | Issue update | yes | 57 |
| dropped | Comment create | yes | 13 |
| dropped | IssueLabel update | no | 9 |
| dropped | Project update | no | 3 |
| dropped (unchanged) | Issue create | no | 1 |
| dropped | Comment remove | yes | 1 |
| **Total** | | | **178** |

172 dropped, 6 acted on, none `unchanged` as an outcome of its own, none rejected. The 6 acted-on
deliveries are the creation of new tickets in Linear (ingest). Every delivery about a filed ticket
(159) was dropped: Symphony did nothing with Linear's report of its own comment or issue writes.

## Every read of a filed ticket

177 reads by the audit's count, plus the 12 comment reads counted as ingest above: 189.

| Operation | Caller (and the tool or code that sends it) | Count | Does Symphony's record hold what it reads? |
|---|---|---:|---|
| SymphonyAgentIssueComments | agent:TP-1725 103 (implementation 36, rework 45, QA 21, code review 1); agent:TP-1724 18; other 12 (no ticket named). No agent tool named; the code is the workpad's: `Workpad.bootstrap` at a run's start, `Workpad.rewrite` each time Symphony projects a step's outcome into the workpad (`Workpad.Projection`), the comment-registry seed at a run's start (`AgentTools.Linear.list_own_comment_ids`), and the QA report comment (`QaAgent.Report`) | 133 | No. It reads the ticket's last 100 comments to find the workpad comment and its body. The workpad's agent-written sections live only in that Linear comment; the record holds the steps Symphony projects into it. Owned by TP-1702. |
| SymphonyResolveIssueLabel | other 21, orchestrator 2, conductor 1, agent:TP-1724 1 | 25 | No: it reads Linear's label id, to add or remove a hold label (Needs Decision, Blocked) on the Linear issue. The record holds the hold itself. It exists only for the label write below. |
| SymphonyResolveStateId | agent:TP-1725 8, orchestrator 5, agent:TP-1724 1, other 1 | 15 | No: it reads Linear's workflow state id, to move the Linear issue. The record holds the phase. It exists only for the state write below. |
| SymphonyAgentViewer | agent:TP-1725 4, agent:TP-1724 6 | 10 | No: it reads Symphony's own Linear user id, to tell its own comments apart in the comment-registry seed at a run's start. It goes with the comment reads (TP-1702). |
| SymphonyLinearIssuesById | conductor 1 (TP-1724 and TP-1699, 22:47:30Z), orchestrator 1 (TP-1725 to TP-1729 and their parent, 22:53:56Z), other 1 (TP-1729, 22:53:56Z) | 3 | **Yes.** Each reads tickets back from Linear (title, description, state, labels) one or two seconds after Symphony filed them, as the Conductor's tree observes new sub-tickets (`Conductor.Tree` through `Tracker.fetch_issue_states_by_ids`). The record holds what they read. |
| SymphonyDesignAttachments | orchestrator 1 (TP-1723, 22:51:19Z) | 1 | No, not before this read: it copies the ticket's design files from its Linear attachments into the record once, as Grooming records the first ask (`DesignAttachments.store/3`). The record holds them afterwards. |
| SymphonyCreateIssueScope | conductor 1 (TP-1699, 22:47:27Z) | 1 | No: it reads the parent's Linear team and project ids, to create TP-1724 in Linear under it. |
| SymphonyTeams | conductor 1 (TP-1699, 22:47:27Z) | 1 | No: Linear's teams, for the same filing. |

**Reads of a filed ticket for something the record holds: SymphonyLinearIssuesById, 3 (conductor 1,
orchestrator 1, other 1),** each a read-back of tickets filed a second or two earlier.

**Documents:** the one read expected to remain, the documents a ticket's own runs created in
Linear, does not appear: no document operation was sent in the period.

**SymphonyAgentIssueComments is still there.** 133 in the period, 121 of them counted against a
filed ticket. Per run of TP-1725: implementation 20 and 16, rework 26 and 19, QA 21, code review 1.
The most in any 8 minutes of one run is 21 (a rework run), against 33 in 8 minutes for one coding
run on the old counter on 2026-12-01. Each run of TP-1724 made 2 to 4.

## Every write that remains

| Operation | Caller | Count | Reason, or the ticket that owns it |
|---|---|---:|---|
| SymphonyAgentUpdateComment | agent:TP-1725 73, other 12, agent:TP-1724 3 | 88 | The workpad comment, rewritten each time a step's outcome is projected into it. TP-1702. |
| SymphonyAgentAddComment | agent:TP-1725 5, agent:TP-1724 3 | 8 | The add-comment path agents and Symphony share: a workpad posted when none is found (TP-1702), the review brief and the QA report comment (no owning ticket). |
| SymphonyAgentDeleteComment | agent:TP-1725 1 | 1 | The agent's comment-delete tool (a rework run). No owning ticket. |
| SymphonyAgentFileUpload, fileUpload, SymphonyAgentAttachFile | agent:TP-1725 (implementation 11, rework 13, QA 13) | 37 each, 111 | Attachments: each file attached to the Linear issue is three requests (ask for an upload URL, upload, attach). Attachments still write to Linear today; no owning ticket. |
| SymphonyAgentAttachURL | agent:TP-1725 1 | 1 | The pull request's link attached to the Linear issue. No owning ticket. |
| SymphonyUpdateIssueDescription | agent:TP-1725 15, conductor 3 | 18 | The Linear description's projection of the record: the ask, plan and checks the Conductor writes on each ticket it grooms, and the summary block and holds the pause projector keeps current (`Pauses.Projector`). The summary block still writes to Linear today; no owning ticket. |
| SymphonyAgentUpdateIssueDescription | agent:TP-1725 3, agent:TP-1724 2 | 5 | The summary block, through the agent's summary tool. Still writes today; no owning ticket. |
| SymphonyUpdateIssueState | agent:TP-1725 8, orchestrator 5, agent:TP-1724 1, conductor 1, other 1 | 16 | Linear's state follows the record's phase. No owning ticket. |
| SymphonyAddIssueLabel, SymphonyRemoveIssueLabel | other 7 + 7, orchestrator 1 + 1, conductor 0 + 1, agent:TP-1724 1 + 0 | 9 + 9 | Hold labels (Needs Decision, Blocked) on the Linear issue follow the record's holds. No owning ticket. |
| SymphonyCreateIssue | orchestrator 5, conductor 1 | 6 | Filing a new ticket creates its Linear issue, the ticket's external reference (epic TP-1723). Ingest, apart from TP-1724, filed under TP-1699. |
| SymphonyCreateComment | agent:TP-1725 2 (code review), conductor 1 (TP-1724) | 3 | The code review's verdict comment and the decision request comment. No owning ticket. |
| SymphonyCreateCommentWithId | agent:TP-1724 1 | 1 | A comment whose id Symphony keeps (the pause projector's request comment). No owning ticket. |
| SymphonyCreateReply | other 1 (TP-1724) | 1 | The reply recording the answer under a decision request. No owning ticket. |
| SymphonyHumanActionsPostUpdate | human_actions 3 | 3 | The Linear project update listing the open decisions. No owning ticket. |

**Writes with neither a reason nor an owning ticket:** none. Every write above has a reason in the
code that sends it. **Writes with a reason and no owning ticket:** all but the workpad
(SymphonyAgentUpdateComment, the workpad's SymphonyAgentAddComment: TP-1702) and SymphonyCreateIssue
(TP-1723): the summary block and the description projection, the attachments and the attached link,
the state, the hold labels, the review brief, the decision comments and reply, the comment delete
and the decisions project update.
