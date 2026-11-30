defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{GitHub, Linear, QaPictures, TicketLedger}
  alias SymphonyElixir.Linear.Usage, as: LinearUsage
  alias SymphonyElixir.QaAgent.Verdict, as: QaVerdict
  alias SymphonyElixir.QaAndroid.Driver, as: QaAndroidDriver
  alias SymphonyElixir.QaDriver
  alias SymphonyElixir.ReviewAgent.Verdict

  # The decision writing standard (`docs/standards/decision-writing.md`), as the tool states it.
  @decision_writing_standard "Write every field in the Director's words: they decide from the Inbox and do not read code. " <>
                               "The question stands alone: name each ticket by identifier and a short name the first time, and explain any term a director wouldn't know in the same sentence. " <>
                               "No file names or paths, code identifiers, branch names, commit hashes, template syntax or backticks, and no internal jargon (partials, head, verdict, hold): say what a thing does, not where it lives. A pull request is PR #448. " <>
                               "`why` is at most two short paragraphs, one fact per sentence, subject first. Each option's `effect` says what will happen to the work. " <>
                               "Every request says `if_unanswered` (what waits or repeats until someone answers) and `decision.recommendation_reason` (one line), and may add up to three `tradeoffs` per option (good, cost, risk). " <>
                               "The tool refuses a request missing either, or holding backticks, template syntax, a path or file name, a commit hash, an auto/ or origin/ branch or an internal word (head, verdict, hold, feed), and names each token. " <>
                               "One path is allowed: a review of files in the workspace (an HTML catalog or prototype to open in a browser) gives the file's absolute path in the workspace, or a file:// link to it, in `why`, `decision.question` or an option's `effect`; the Inbox shows it as a link that opens it, and a path outside the workspace root is refused. " <>
                               ~s|Before: "How should TP-892 handle the legacy partials that Code Review keeps flagging?", why "Code Review sent PR #448 back again (head 2f5af5ab). Its only finding is that the legacy partials (parent_tickets.liquid, …) still describe [a retired review step]." | <>
                               ~s|After: "TP-892 (Retire two old review steps) keeps failing Code Review because the older set of agent instructions still describes one of those steps. Should TP-892 leave that text to TP-891 (Remove the retired review states), which deletes it anyway?", why "Code Review sent PR #448 back a second time. Its only finding is the old step's text. You decided earlier today that TP-891 removes it.", if_unanswered "TP-892 stays in Rework, and each hand-back to Code Review is sent back for the same reason."|

  @tool_schemas [
    %{
      "name" => "linear_get_current_issue",
      "description" => "Read the current Linear issue: its identifier, state, team, project, branch, url, assignee and priority. Its ask and plan are Symphony's record: read them with ticket_plan.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "linear_get_subissues",
      "description" => "Read direct child issues of the current Linear issue: identifier, state and url of each.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "linear_get_parent_issue",
      "description" => "Read the parent issue of the current Linear issue, if any: its identifier, state and url.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "linear_get_comments",
      "description" => "Read comments on the current Linear issue, newest first. A reply carries its thread's first comment id in `parent.id`.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 100}
        }
      }
    },
    %{
      "name" => "linear_get_related_issues",
      "description" =>
        "Without arguments, list the current Linear issue's family as summaries: the issues it blocks and is blocked by, its parent, its siblings (the parent's other sub-issues) and its sub-issues. Each summary gives the identifier, the relation and the state. Pass `identifier` to read one of them in full, with its state, labels, relations and comments (newest first), such as a sibling's QA report or the parent's workpad. Any other issue is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "identifier" => %{
            "type" => "string",
            "description" => "Identifier (e.g. TP-12) of the parent, a sibling, a sub-issue or a blocker (either direction) to read in full."
          },
          "comment_limit" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => 100,
            "description" => "How many of its latest comments to read with `identifier` (default 50)."
          }
        }
      }
    },
    %{
      "name" => "linear_update_state",
      "description" =>
        "Move the current Linear issue to a state in its team's workflow. Moving it to Merging is refused: only a human can approve a merge. A retired state (Auto Review, In Review, Human Review) is refused, and so are Code Review, QA and Epic Review, which only the machine enters. Plan Review is a plan parent's handoff. Asking for Backlog while the issue is In Progress or Rework sets a Blocked hold instead of moving it.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["state_name_or_id"],
        "properties" => %{
          "state_name_or_id" => %{"type" => "string"}
        }
      }
    },
    %{
      "name" => "linear_add_comment",
      "description" =>
        "Add a comment to the current Linear issue. Pass `parent_id` to reply under one of its comments. A body opening with `Decision:` or `Ruling:` is refused: that opener marks a person's ruling.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["body"],
        "properties" => %{
          "body" => %{"type" => "string"},
          "parent_id" => %{
            "type" => "string",
            "description" => "Id of a comment on the current issue to reply under (for a reply, its thread's first comment)."
          }
        }
      }
    },
    %{
      "name" => "linear_update_comment",
      "description" => "Update a comment created earlier by this run.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["comment_id", "body"],
        "properties" => %{
          "comment_id" => %{"type" => "string"},
          "body" => %{"type" => "string"}
        }
      }
    },
    %{
      "name" => "linear_delete_comment",
      "description" => "Delete a comment created earlier by this run.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["comment_id"],
        "properties" => %{
          "comment_id" => %{"type" => "string"}
        }
      }
    },
    %{
      "name" => "linear_attach_url",
      "description" => "Attach a URL to the current Linear issue.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["url"],
        "properties" => %{
          "url" => %{"type" => "string"},
          "title" => %{"type" => ["string", "null"], "maxLength" => 120}
        }
      }
    },
    %{
      "name" => "linear_attach_file",
      "description" =>
        "Upload and attach a workspace-local file to the current Linear issue. Uploads are private by default; make_public true creates a world-readable Linear CDN URL and is restricted to configured image/PDF extensions by default.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["local_path"],
        "properties" => %{
          "local_path" => %{"type" => "string"},
          "title" => %{"type" => ["string", "null"], "maxLength" => 120},
          "make_public" => %{
            "type" => "boolean",
            "default" => false,
            "description" =>
              "Set true only when the artifact is intentionally shareable; public uploads create world-readable Linear CDN URLs and are restricted to configured image/PDF extensions by default."
          }
        }
      }
    },
    %{
      "name" => "linear_create_subissue",
      "description" =>
        "Create a child issue of the current Linear issue, in its team and project and assigned to its assignee. On a plan ticket the new issue lands in Backlog, where the plan's approval promotes it; on any other ticket it lands in Todo and the current issue is marked blocked by it, so the new issue lands first and the current one continues once it is done. Without `priority` it inherits the current issue's. Pass `blocked_by` with the identifiers of earlier sibling sub-issues it depends on: Symphony stores each as a dependency, and holds the new issue until they are done. A title this run already filed under the current issue is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["title", "description"],
        "properties" => %{
          "title" => %{"type" => "string"},
          "description" => %{"type" => "string"},
          "priority" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 4,
            "description" => "Linear priority: 0 none, 1 urgent, 2 high, 3 medium, 4 low."
          },
          "blocked_by" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Identifiers (e.g. TP-12) of sub-issues that block this one. Only the current issue's existing sub-issues and ones created earlier in this run are accepted."
          }
        }
      }
    },
    %{
      "name" => "linear_update_subissue",
      "description" =>
        "Change a Backlog sub-issue of the current Linear issue to bring a plan in line with review comments: set `blocked_by` to the complete list of sibling sub-issues that block it, or cancel it with `cancel_reason` (posted on it first). A sub-issue outside Backlog (promoted by the plan's approval, or filed in Todo by a run of a ticket that is not a plan) is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["identifier"],
        "properties" => %{
          "identifier" => %{"type" => "string", "description" => "Identifier (e.g. TP-12) of a sub-issue of the current issue."},
          "blocked_by" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Every sibling sub-issue that blocks this one. Dependencies on siblings not listed are removed; those on other issues stay."
          },
          "cancel_reason" => %{
            "type" => "string",
            "description" => "Cancel the sub-issue, posting this on it as the reason. Cannot be combined with other changes."
          }
        }
      }
    },
    %{
      "name" => "linear_add_blocked_by",
      "description" =>
        "Mark the current issue blocked by existing tickets Symphony tracks, such as the tickets its work depends on. Symphony stores each as a dependency and holds the issue until every blocker is Done, then dispatches it again on its own.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["blocked_by"],
        "properties" => %{
          "blocked_by" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "minItems" => 1,
            "description" => "Identifiers (e.g. TP-12) of the issues that block the current one."
          }
        }
      }
    },
    %{
      "name" => "linear_create_project_update",
      "description" => "Post a project update to the current Linear issue's project. Use it once a parent ticket closes out, to summarize the work done. One per run.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["body"],
        "properties" => %{
          "body" => %{"type" => "string", "description" => "Markdown summary of the work."},
          "health" => %{"type" => "string", "enum" => ["onTrack", "atRisk", "offTrack"]}
        }
      }
    },
    %{
      "name" => "linear_create_document",
      "description" =>
        "Create a Linear document for a long-lived artifact of the current issue (a domain brief, journeys, a Kano map, screens, an ADR draft) rather than a comment. " <>
          "It lands in the issue's project titled `<identifier> · <title>` and is attached to the issue, so later runs on the issue can read and edit it. " <>
          "Edit an existing one with linear_update_document rather than creating a second. At most 10 per run; an issue outside a project is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["title", "content"],
        "properties" => %{
          "title" => %{"type" => "string", "maxLength" => 120, "description" => "Title without the issue identifier, which Symphony adds: `Domain brief`."},
          "content" => %{"type" => "string", "description" => "Markdown content."}
        }
      }
    },
    %{
      "name" => "linear_update_document",
      "description" =>
        "Replace the content, and the title when given, of a document this issue's runs created with linear_create_document. " <>
          "Send the whole new content: it replaces the old. Any other document is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["document_id", "content"],
        "properties" => %{
          "document_id" => %{"type" => "string", "description" => "Id of the document, as linear_create_document or linear_get_document returned it."},
          "content" => %{"type" => "string", "description" => "The document's whole new markdown content."},
          "title" => %{"type" => "string", "maxLength" => 120, "description" => "New title without the issue identifier, which Symphony keeps."}
        }
      }
    },
    %{
      "name" => "linear_get_document",
      "description" =>
        "Without arguments, list the documents this issue's runs created with linear_create_document (id, title, url). " <>
          "Pass `document_id` to read one in full. Any other document is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "document_id" => %{"type" => "string", "description" => "Id of the document to read in full."}
        }
      }
    },
    %{
      "name" => "linear_update_issue_summary",
      "description" =>
        "Write the Symphony summary block at the end of the current issue's description, the only part of the description an agent may change: " <>
          "a one-line status, a link to the review brief, the artifacts and a changelog. Each call replaces the status and links and adds one dated changelog entry on top; " <>
          "older entries are trimmed. Everything else in the description is left as it is. Call it at each handoff, next to the review brief.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["status", "changelog_entry"],
        "properties" => %{
          "status" => %{
            "type" => "string",
            "maxLength" => 300,
            "description" => "One line: where the ticket stands and what waits on whom, e.g. `PR open, waiting on Code Review`."
          },
          "links" => %{
            "type" => "object",
            "additionalProperties" => false,
            "properties" => %{
              "review_brief" => %{"type" => "string", "description" => "URL of the current `## Review brief` comment."},
              "artifacts" => %{
                "type" => "array",
                "maxItems" => 20,
                "description" => "Documents, HTML screens, the PR, sub-tickets.",
                "items" => %{
                  "type" => "object",
                  "additionalProperties" => false,
                  "required" => ["label", "url"],
                  "properties" => %{"label" => %{"type" => "string"}, "url" => %{"type" => "string"}}
                }
              }
            }
          },
          "changelog_entry" => %{"type" => "string", "maxLength" => 300, "description" => "One line on what this run changed; Symphony dates it."}
        }
      }
    },
    %{
      "name" => "linear_record_walkthrough_proofs",
      "description" =>
        "Record which test of this PR proves each `## User walkthrough` step you covered with an automated test: each named step gets an `evidence` event " <>
          "on the ticket's history with `proof` (the step and the test; a later proof of a step replaces an earlier one), and the description is left as it is. " <>
          "Name the test as the code has it (its file path, or a test or scenario name as written), never a check: the proof is complete once recorded, and CI runs the test and gates the merge. " <>
          "Leave a step no test of this PR covers out, for QA; a step its author marked `Proved by: QA` is refused. " <>
          "On a ticket with a plan (the prompt has a `## Checks` section), name the check instead: `step` is the check's id, the proof is recorded as a " <>
          "`check.proved`, and a check the plan proves by QA is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["proofs"],
        "properties" => %{
          "proofs" => %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["step", "test"],
              "properties" => %{
                "step" => %{
                  "type" => ["integer", "string"],
                  "description" => "The walkthrough step's number. On a ticket with a plan, the id of the check the test proves (`c1`)."
                },
                "test" => %{
                  "type" => "string",
                  "description" =>
                    "The test as the code or `mix test` names it: a test file (`test/symphony_elixir/walkthrough_test.exs`), a test or scenario name " <>
                      "(`parses each step`), a describe plus a test name (`steps/2 parses each step`), or a file and a name " <>
                      "(`test/symphony_elixir/walkthrough_test.exs: parses each step`)."
                }
              }
            }
          }
        }
      }
    },
    %{
      "name" => "linear_request_human_action",
      "description" =>
        "Ask a person for a decision only they can make on the current issue: a product call, a missing secret or permission (add it, or drop what needs it), an account to set up. Every question a person is asked goes through this tool, including a plan's open choices and a rework that failed the same way twice. Give one question and 2 to 4 options, each with what it does, one of them recommended; a request without options is refused. Never ask a person to run a check: a check an agent can't run (launching the app, a host crash check, a check on a device) belongs to CI or a QA playbook, and a manual check that could be a test becomes a test. It leaves the issue in its phase on a Needs Decision hold, where the person finds it, and Symphony lists the decision in a Linear project update until the person answers it. It adds no label itself. Never put a secret value in any field. A request with the same title that is still open is not posted again, and one a person already answered (the Decisions section of the description) is not raised again: the result carries the recorded answer, which you apply. Before asking about slow or stuck CI, compute the job's age from the API's UTC timestamps against the current UTC time (`date -u`), never local time; under 30 minutes old, wait for the CI poller's re-run instead. To change an agent-protected file, ask with an option whose `unlocks` names it: the person's pick grants it, and they never type a path. Update the workpad first: the hold ends your run shortly after. A run may raise at most 5 requests, a plan run 12, so a plan run raises all its choices in the same turn. " <>
          @decision_writing_standard,
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["title", "why", "decision", "if_unanswered"],
        "properties" => %{
          "title" => %{"type" => "string", "maxLength" => 120, "description" => "The decision in a few words: `Close TP-612 as a duplicate of TP-668`."},
          "why" => %{
            "type" => "string",
            "description" => "What happened and why it needs a person: at most two short paragraphs, one fact per sentence, subject first."
          },
          "if_unanswered" => %{
            "type" => "string",
            "description" => "What waits or repeats until someone answers, e.g. `TP-892 stays in Rework and every hand-back to Code Review is sent back the same way`."
          },
          "decision" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["question", "options", "recommendation_reason"],
            "properties" => %{
              "question" => %{
                "type" => "string",
                "description" => "The one question the person answers. It stands alone: name each ticket by identifier and a short name the first time."
              },
              "recommendation_reason" => %{"type" => "string", "description" => "One line on why the recommended option is the one to pick."},
              "options" => %{
                "type" => "array",
                "minItems" => 2,
                "maxItems" => 4,
                "description" => "The choices, each with what happens once it is picked. Mark exactly one recommended.",
                "items" => %{
                  "type" => "object",
                  "additionalProperties" => false,
                  "required" => ["label", "effect"],
                  "properties" => %{
                    "label" => %{"type" => "string", "description" => "A short name for the option: `Close as duplicate`."},
                    "effect" => %{
                      "type" => "string",
                      "description" => "What will happen to the work once it is picked, in the Director's terms: `TP-612 moves to Done, linked to TP-668`."
                    },
                    "recommended" => %{"type" => "boolean", "description" => "True on the one option you recommend."},
                    "back_to_review" => %{
                      "type" => "boolean",
                      "description" =>
                        "True when picking this option sends the pull request back to Code Review as it is, with no change: the pick moves the ticket to Code Review itself and no rework run starts. Only on a ticket in Rework; elsewhere the request is refused."
                    },
                    "unlocks" => %{
                      "type" => "array",
                      "items" => %{"type" => "string"},
                      "description" =>
                        "Agent-protected paths this option lets the ticket change, e.g. `[\"WORKFLOW.md\"]`: picking it grants each one for this ticket only, so the next run may write it and the PR may merge with it. Only paths on the protected list. The Director never sees them: say in the label what the option allows (`Allow this ticket to change the workflow settings file`); Symphony names each file by its plain description in the Why."
                    },
                    "tradeoffs" => %{
                      "type" => "array",
                      "maxItems" => 3,
                      "description" => "Up to three things picking this option gains, costs or risks, one line each.",
                      "items" => %{
                        "type" => "object",
                        "additionalProperties" => false,
                        "required" => ["kind", "text"],
                        "properties" => %{
                          "kind" => %{"type" => "string", "enum" => ["good", "cost", "risk"]},
                          "text" => %{"type" => "string"}
                        }
                      }
                    }
                  }
                }
              }
            }
          },
          "unblocks" => %{"type" => "string", "description" => "What becomes possible once it is decided, e.g. `the Release workflow on main`."}
        }
      }
    },
    %{
      "name" => "linear_withdraw_human_action",
      "description" =>
        "Withdraw a human-action request on the current Linear issue that is no longer needed, such as one sent by mistake. Replies with the reason under the request, so the next project update no longer lists it, and once no open request is left clears the Needs Decision hold, so the issue continues in place. A comment saying the request is not needed does not take it off the list; this does.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["reason"],
        "properties" => %{
          "reason" => %{"type" => "string", "description" => "Why the request is no longer needed, posted under it."},
          "title" => %{"type" => "string", "description" => "Title of the request to withdraw. Omit it to withdraw every open request on the issue."}
        }
      }
    },
    %{
      "name" => "github_get_pull_request",
      "description" => "Read the pull request for the current workspace branch in the configured origin repo.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_fetch_origin",
      "description" => "Fetch the configured origin remote for the current workspace.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_sync_base",
      "description" =>
        "Fetch origin and merge the base branch (e.g. origin/main) into the current workspace branch, outside the sandbox, so the merge can update write-protected files such as `.agents/skills`. Fast-forwards to the branch's remote copy first when it is ahead. Merges with `--no-commit`: on `merge_staged` run `git commit --no-edit`; on `conflicts` resolve the listed files, `git add` them, then `git -c rerere.enabled=true commit --no-edit`. Refuses a branch that changes a protected path itself.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_create_pull_request",
      "description" =>
        "Create a pull request from the current workspace branch to the configured origin repo default branch. " <>
          "Link only the current issue: Linear links a PR to every issue its title names, or its body names after " <>
          "a word such as Closes or Part of, and moves that issue with the PR. Name other issues without such a word.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["title", "body"],
        "properties" => %{
          "title" => %{"type" => "string"},
          "body" => %{"type" => "string"},
          "draft" => %{"type" => "boolean"}
        }
      }
    },
    %{
      "name" => "github_update_pull_request_body",
      "description" =>
        "Update the body of the pull request for the current workspace branch. " <>
          "Name other issues without a Linear linking word such as Closes or Part of: only the current issue may be linked.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["body"],
        "properties" => %{
          "body" => %{"type" => "string"}
        }
      }
    },
    %{
      "name" => "github_add_pr_comment",
      "description" => "Add a comment to the pull request for the current workspace branch.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["body"],
        "properties" => %{
          "body" => %{"type" => "string"}
        }
      }
    },
    %{
      "name" => "github_reply_to_review_comment",
      "description" => "Reply under an existing inline review comment thread on the pull request for the current workspace branch.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["comment_id", "body"],
        "properties" => %{
          "comment_id" => %{"type" => ["integer", "string"]},
          "body" => %{"type" => "string"}
        }
      }
    },
    %{
      "name" => "github_push_branch",
      "description" => "Push the current workspace branch to origin.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_merge_pull_request",
      "description" =>
        "Squash-merge the pull request for the current workspace branch. Only allowed while the current Linear issue is in Merging, no check of its plan is open, and no checks are failing or pending.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_get_pr_checks",
      "description" => "Read status checks for the pull request for the current workspace branch.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_list_pr_comments",
      "description" => "Read top-level comments for the pull request for the current workspace branch.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_list_pr_review_comments",
      "description" => "Read inline review comments for the pull request for the current workspace branch.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_list_pr_reviews",
      "description" => "Read review summaries for the pull request for the current workspace branch.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_get_failed_run_log",
      "description" => "Read the length-clamped failed-step log excerpt for the latest failing GitHub Actions run on the current pull request.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "github_ci_log",
      "description" =>
        "Read the log of a failed GitHub Actions job in this run's repository, to name a red check's cause instead of guessing it from the job's name. " <>
          "Pass one of run_id (a workflow run: its failed jobs), job_id (one job) or pr_number (the failed checks of a pull request). " <>
          "Each job comes with its failed steps, its annotations and the last #{SymphonyElixir.GitHub.CiLog.default_line_limit()} lines of its failed steps' log " <>
          "(at most #{SymphonyElixir.GitHub.CiLog.job_limit()} jobs). failed_only (default true) refuses a job that did not fail; false reads every job and step. " <>
          "A run, job or pull request of another repository is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "run_id" => %{"type" => ["integer", "string"], "description" => "A workflow run id, as in .../actions/runs/<run_id>."},
          "job_id" => %{"type" => ["integer", "string"], "description" => "A job id, as in .../actions/runs/<run_id>/job/<job_id>."},
          "pr_number" => %{"type" => ["integer", "string"], "description" => "A pull request number in this repository."},
          "failed_only" => %{"type" => "boolean", "description" => "Only failed jobs and their failed steps (default true)."}
        }
      }
    }
  ]

  # The ticket's own history (`SymphonyElixir.AgentTools.TicketLedger`), offered in every scope.
  @ticket_tool_schemas TicketLedger.tool_specs()
  @ticket_tools MapSet.new(@ticket_tool_schemas, & &1["name"])
  @tool_schemas @tool_schemas ++ @ticket_tool_schemas

  # Host-side macOS app tools (`SymphonyElixir.QaDriver`), listed and allowed only in
  # the `:qa` scope.
  @pid_property %{"type" => "integer", "minimum" => 1, "description" => "A PID qa_launch_app returned."}
  @element_path_property %{"type" => "string", "description" => "An element path from qa_ax_tree, like `0.2.1`."}
  @screen_x_property %{"type" => "integer", "minimum" => -32_768, "maximum" => 32_768, "description" => "A point's x on screen, with y, instead of path."}
  @screen_y_property %{"type" => "integer", "minimum" => -32_768, "maximum" => 32_768, "description" => "A point's y on screen, with x, instead of path."}
  @drag_end_property %{
    "type" => "object",
    "additionalProperties" => false,
    "description" => "An element's centre (`path`) or a point on screen (`x` and `y`, in the points of qa_ax_tree's frames).",
    "properties" => %{"path" => @element_path_property, "x" => @screen_x_property, "y" => @screen_y_property}
  }
  @evidence_picture_property %{
    "type" => "string",
    "description" => "A picture a qa_* tool saved, by the path it returned, e.g. qa-evidence/home.png (or home.png)."
  }
  @picture_point_property %{
    "type" => "number",
    "minimum" => 0,
    "description" => "Points from the picture's top-left corner. For a window's screenshot: a point on screen minus the window frame's x (or y)."
  }
  @picture_size_property %{"type" => "number", "exclusiveMinimum" => 0, "description" => "Points."}
  @picture_scale_property %{
    "type" => "integer",
    "minimum" => 1,
    "maximum" => 4,
    "description" =>
      "The picture's pixels per point. Omit it to read it from the picture (144 dpi is 2), else 1; pass it when the picture's pixel width is a multiple of the window frame's width it shows."
  }
  @picture_rect_properties %{
    "x" => @picture_point_property,
    "y" => @picture_point_property,
    "width" => @picture_size_property,
    "height" => @picture_size_property
  }

  @qa_picture_recorded " Taking a picture records it: each one is on the ticket's record as an evidence event of this run (under the QA step running), its file kept as the event's artifact, and `recorded` names each picture's `path`, `event_id` and `artifact_id`. Never record it again with ticket_record; name its path in your step's answer. A picture the record refuses is not kept, and the call fails with qa_picture_not_recorded and the reason."

  @qa_tool_schemas [
    %{
      "name" => "qa_build",
      "description" =>
        "Take the app Symphony built on the QA VM for the QA worktree's HEAD, waiting while that build runs; returns its exit_status and output. Takes no arguments; fails when the worktree has edits outside qa-evidence/.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "qa_launch_app",
      "description" =>
        "Launch the configured app bundle the last qa_build produced, in QA mode (private settings and secrets). Returns its PID and its QA root's number (`root`): launches share root 1 and its settings unless you pass fresh_root (a new, empty root) or root (an earlier one). Pass api_fixtures when a walkthrough runs the app with SYMPHONY_BAR_QA_API_FIXTURES set. Optionally point the app at your stubs on QA_HOST_PORTS (a fake gh, Linear, a release feed), shorten its update-check interval, open its folder picker in a qa_put_checkout checkout, open it on a page of its window (page) or a ticket's page (ticket), and draw it light or dark (appearance) whatever the host's appearance.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "api_fixtures" => %{
            "type" => "string",
            "description" =>
              "A directory relative to the PR checkout, e.g. macos/Tests/Fixtures/director-app/running. Symphony copies it to the QA host and launches the app with SYMPHONY_BAR_QA_API_FIXTURES pointing at the copy. Regular files only, at most 5 MB; no symlinks."
          },
          "gh_stub_port" => %{
            "type" => "integer",
            "description" =>
              "A QA_HOST_PORTS port where the shared gh stub (python3 -B test/support/stubs/gh.py) listens. The app runs Symphony's fake gh (SYMPHONY_BAR_GH), which POSTs each call's arguments there (form fields argc, arg, arg…) and prints the answer: 200 → stdout, exit 0; other → stderr, exit 1."
          },
          "linear_stub_port" => %{
            "type" => "integer",
            "description" => "A QA_HOST_PORTS port where the shared Linear stub (python3 -B test/support/stubs/linear.py) listens; the app sends Linear queries to http://localhost:<port>/graphql."
          },
          "open_panel_dir" => %{"type" => "string", "description" => "A path qa_put_checkout returned; the app's folder picker opens in it."},
          "update_feed_port" => %{
            "type" => "integer",
            "description" =>
              "A QA_HOST_PORTS port where the shared update feed (python3 -B test/support/stubs/update_feed.py) listens; the app's update checks read http://localhost:<port>/releases/latest (SYMPHONY_BAR_UPDATE_URL) instead of GitHub's."
          },
          "update_check_interval_seconds" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "Seconds between the app's background update checks (SYMPHONY_BAR_UPDATE_CHECK_INTERVAL), e.g. 30."
          },
          "appearance" => %{
            "type" => "string",
            "enum" => ~w(light dark),
            "description" =>
              "Launch the app light or dark whatever the host's appearance, which QA never changes: any AppKit app, through a library Symphony injects that sets the app's appearance and prints `symphony-qa-appearance: <light|dark>` to its output, and Symphony's own app also through SYMPHONY_BAR_QA_APPEARANCE. Omit it for the playbook's QA target appearance (dark by default). Launch light only when the ticket is about light mode."
          },
          "environment" => %{
            "type" => "string",
            "enum" => ~w(live fixture),
            "description" =>
              "Which environment the app reads when the pass runs a live server (the QA prompt says so): `live` (the default then) gives the app the server's control URL and token, so its moves reach the real server; `fixture` launches it on its state fixtures only. Name the one each step used in its evidence. `live` fails with qa_live_server_missing on a pass without one."
          },
          "release_pair" => %{
            "type" => "boolean",
            "description" =>
              "Launch release N of the pair qa_build_release_pair built, from a fresh copy, instead of the qa_build app. Its update checks read the pair's own feed, which offers N+1, so N can install it; then call qa_relaunched_app. Not with update_feed_port."
          },
          "fresh_root" => %{
            "type" => "boolean",
            "description" =>
              "Launch in a new, empty QA root (no settings, no first-run record, no request log) instead of the pass's first root (1), which every other launch shares. Use it for a first-launch step, a step that resets the app, or a scenario that must not see earlier settings. The result's `root` is its number. Not with root."
          },
          "root" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "Launch in a QA root this pass already has, by the number a launch returned as `root`: 1 is the first, each fresh_root launch adds the next. Defaults to 1."
          },
          "page" => %{
            "type" => "string",
            "description" =>
              "Symphony.app: the page of its window the app opens on, by name or title (Home, Tickets, Initiatives, Quality, Audit, Settings…). A page the window lacks is refused, naming the pages it has. The result's `page` says which page it opened on."
          },
          "ticket" => %{
            "type" => "string",
            "description" => "Symphony.app: a ticket identifier, e.g. TP-12; the app opens on that ticket's page (over `page` when both are given)."
          }
        }
      }
    },
    %{
      "name" => "qa_build_release_pair",
      "description" =>
        "Build the signed release pair (make -C macos release-pair): release N of the app and its update N+1, signed with the QA host's test signing identity, where the app runs. Takes several minutes; returns the manifest (versions, builds, tag). Fails with qa_signing_identity_missing or qa_signing_identity_untrusted on a QA host without that identity, and with qa_host_missing_tool on one without a tool the build needs: answer blocked with its message.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    },
    %{
      "name" => "qa_relaunched_app",
      "description" =>
        "After release N of the pair installed an update (or an update was rolled back), wait for its update helper to ask for the app to start again, start that app in QA mode and return its PID, version and build. Use the new PID for every other qa_* tool.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "wait_seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 300, "default" => 60, "description" => "How long to wait for the request."}
        }
      }
    },
    %{
      "name" => "qa_update_feed",
      "description" =>
        "Read the release pair's update feed: its mode, its URL and the requests the app sent it (oldest first, at most 200). Pass mode to switch it first: publish offers N+1, none offers nothing newer, forbidden answers 403 (GitHub's rate limit).",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"mode" => %{"type" => "string", "enum" => ~w(publish none forbidden)}}
      }
    },
    %{
      "name" => "qa_gallery",
      "description" =>
        "Symphony.app only: the Component Gallery in the bundle the last qa_build produced, which draws the app's shared components and screens from made-up inputs. " <>
          "Without arguments it lists the entries (id, title, kind, variations, the files each shows) and the named widths. " <>
          "In a stepped QA pass the design check is handed the pictures the change changed, already drawn: it calls this for none of them. " <>
          "With entry it draws that entry without opening a window and saves the pictures in qa-evidence/ under the gallery's own file names, in the QA target's appearance and, for a screen, its window's width: " <>
          "use it for a step that judges how a component or a screen looks. A component call (entry alone) draws every variation of the component on one board, in one picture; a screen needs variation, one at a time. " <>
          "A picture this pass already drew comes back with its path and `existing: true` (the file is kept as it was drawn, and `recorded` names the record it got when it was drawn): judge that file. To press, hover or type in an entry, use qa_gallery_open." <>
          @qa_picture_recorded,
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "entry" => %{"type" => "string", "description" => "An entry's id from the list, e.g. button. Omit it to list the entries."},
          "variation" => %{
            "type" => "string",
            "description" => "One of the entry's variations, by name. Required for an entry whose kind is screen; a component draws all of its variations on one board when omitted."
          },
          "width" => %{
            "type" => "string",
            "description" =>
              "The window width a screen is drawn for: laptop (1440 points), desktop (2560) or a number of points, e.g. 1100. Omit it for the QA target window's width; name another only when the ticket is about that size."
          },
          "appearance" => %{
            "type" => "string",
            "enum" => ~w(light dark),
            "description" => "Draw it light or dark. Omit it for the QA target appearance (dark by default); name light only when the ticket is about light mode."
          }
        }
      }
    },
    %{
      "name" => "qa_gallery_open",
      "description" =>
        "Symphony.app only: launch the qa_build app as the Component Gallery's live window, open on one entry, and return its PID as qa_launch_app does. " <>
          "Use it when a step needs the real control, not a picture: pressing, hovering, typing, Tab order, scrolling. " <>
          "Drive the window with the qa_ax_*, qa_click, qa_key and qa_screenshot tools and quit it with qa_quit_app. It fills the screen. For pictures alone, qa_gallery is faster.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["entry"],
        "properties" => %{
          "entry" => %{"type" => "string", "description" => "An entry's id from qa_gallery's list."},
          "variation" => %{"type" => "string", "description" => "For a screen: the variation to open on. The first one when omitted."},
          "width" => %{
            "type" => "string",
            "description" => "For a screen: draw it as a window this wide draws it: laptop (1440 points), desktop (2560) or a number of points. As wide as the stage when omitted."
          },
          "appearance" => %{
            "type" => "string",
            "enum" => ~w(light dark),
            "description" => "Draw the gallery light or dark whatever the host's appearance. Omit it for the QA target appearance (dark by default)."
          }
        }
      }
    },
    %{
      "name" => "qa_quit_app",
      "description" => "Quit an app qa_launch_app launched and return its recent output.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{"pid" => @pid_property}
      }
    },
    %{
      "name" => "qa_screenshot",
      "description" =>
        "Capture the launched app's on-screen windows (or one window_id) to qa-evidence/<name>.png. Returns the files with each window's frame." <>
          @qa_picture_recorded,
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "name"],
        "properties" => %{
          "pid" => @pid_property,
          "name" => %{"type" => "string", "description" => "File name without extension: letters, digits, `.`, `_`, `-`."},
          "window_id" => %{"type" => "integer", "minimum" => 1}
        }
      }
    },
    %{
      "name" => "qa_crop",
      "description" =>
        "Cut a rectangle out of a picture a qa_* tool saved (a qa_screenshot, a qa_gallery picture), enlarge it `zoom` times (2 by default, each pixel drawn as a square) and save it as qa-evidence/<name>.png, for a close look at how a part looks (an icon, a gap, a border). " <>
          "Symphony crops it on its side, so you write no file and need no sips. Returns the new picture's path and its scale (pixels per point). Fails with qa_picture_missing, qa_picture_refused (outside qa-evidence/), qa_picture_unreadable or qa_picture_out_of_bounds." <>
          @qa_picture_recorded,
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["path", "name", "x", "y", "width", "height"],
        "properties" =>
          Map.merge(@picture_rect_properties, %{
            "path" => @evidence_picture_property,
            "name" => %{"type" => "string", "description" => "The crop's file name without extension: letters, digits, `.`, `_`, `-`. Each name can be used once."},
            "zoom" => %{"type" => "integer", "minimum" => 1, "maximum" => 8, "default" => 2, "description" => "How many times to enlarge the crop."},
            "scale" => @picture_scale_property
          })
      }
    },
    %{
      "name" => "qa_measure",
      "description" =>
        "Measure inside a picture a qa_* tool saved, in points: with `points`, the distance between two points (`dx`, `dy`, `distance`); with `edges`, where each region's edge is " <>
          "(its first or last pixel, from its `side`, unlike the region's corner on that side by more than `tolerance`) and, for two or more edges on one axis, `offset` (how far apart they are), `aligned` (offset within `within` points, 1 by default) and, for two, `distance`. " <>
          "Use it for a step that asks for an alignment or a gap in a picture (\"within 1 pt\"). When the app reports the value itself, prefer that: qa_measure_elements gives sizes, gaps and alignments of named elements exactly, from the app's own frames; a picture is for how a thing looks.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["path"],
        "properties" => %{
          "path" => @evidence_picture_property,
          "points" => %{
            "type" => "array",
            "minItems" => 2,
            "maxItems" => 2,
            "description" => "Two points to measure between. Not with edges.",
            "items" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["x", "y"],
              "properties" => %{"x" => @picture_point_property, "y" => @picture_point_property}
            }
          },
          "edges" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => 8,
            "description" => "Regions, each around one thing's edge with background at its corner on that side; all left/right (x) or all top/bottom (y). Not with points.",
            "items" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["x", "y", "width", "height", "side"],
              "properties" =>
                Map.put(@picture_rect_properties, "side", %{
                  "type" => "string",
                  "enum" => ~w(left right top bottom),
                  "description" => "Which edge of what the region holds: left finds its first column, right its last, top its first row, bottom its last."
                })
            }
          },
          "within" => %{"type" => "number", "minimum" => 0, "default" => 1, "description" => "Points the edges may differ by and still be aligned."},
          "tolerance" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 255,
            "default" => 24,
            "description" => "How far (0 to 255, per colour channel) a pixel may differ from the region's corner and still count as background."
          },
          "scale" => @picture_scale_property
        }
      }
    },
    %{
      "name" => "qa_ax_tree",
      "description" =>
        "Read the launched app's accessibility tree: role, title, value, help (its tooltip's text), identifier and frame (x, y, w, h) per element. With role or text, returns matching elements as a flat list. Size-capped.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "role" => %{"type" => "string", "maxLength" => 64, "description" => "Only elements with this AX role, e.g. AXTextField."},
          "text" => %{"type" => "string", "maxLength" => 200, "description" => "Only elements whose title, value, description, help or identifier contains this."},
          "max_depth" => %{"type" => "integer", "minimum" => 1, "maximum" => 40, "default" => 12},
          "max_nodes" => %{"type" => "integer", "minimum" => 1, "maximum" => 1000, "default" => 300}
        }
      }
    },
    %{
      "name" => "qa_ax_press",
      "description" => "Perform an accessibility action (AXPress by default, or AXRaise to focus a window) on an element of the launched app.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "path"],
        "properties" => %{
          "pid" => @pid_property,
          "path" => @element_path_property,
          "action" => %{
            "type" => "string",
            "enum" => ~w(AXPress AXRaise AXShowMenu AXConfirm AXCancel AXIncrement AXDecrement AXPick)
          }
        }
      }
    },
    %{
      "name" => "qa_ax_set_value",
      "description" =>
        "Set the value of a text field or other editable element of the launched app. A text field, secure ones included, gets the value typed in the way a person does (the app comes to the front, the field is focused, its text replaced, then Tab commits it), so the app saves what it shows. Single-line fields refuse tabs and line breaks. A secure field's value is never returned.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "path", "value"],
        "properties" => %{
          "pid" => @pid_property,
          "path" => @element_path_property,
          "value" => %{"type" => "string", "maxLength" => 10_000}
        }
      }
    },
    %{
      "name" => "qa_ax_select",
      "description" =>
        "Select a table or outline row (an AXRow, or a cell inside one) of the launched app, the accessible way: rows answer no AXPress. The app comes to the front and the table takes keyboard focus, so qa_key can act on the selection (Return, arrows).",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "path"],
        "properties" => %{"pid" => @pid_property, "path" => @element_path_property}
      }
    },
    %{
      "name" => "qa_click",
      "description" =>
        "Click the centre of an element's frame (`path`) or a point on screen (`x`, `y`, in the points of qa_ax_tree's frames, such as a point outside an open sheet or popover) in the launched app, as a person's mouse does. The app and the element's window come to the front first; fails with `covered` when another app would take the click there and `not_frontmost` when another app stays the active app, naming that app. The pointer moves there, then the click goes through the system's mouse route (`via: hid`). Returns `under_pointer` (the element the pointer is over) and `changed` (whether the tree or windows changed); when a single click on an element changed nothing and the element answers AXPress, it is pressed that way and `fallback` says AXPress, which is a finding against the QA harness.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "path" => @element_path_property,
          "x" => @screen_x_property,
          "y" => @screen_y_property,
          "clicks" => %{"type" => "integer", "minimum" => 1, "maximum" => 2, "default" => 1, "description" => "2 for a double click."}
        }
      }
    },
    %{
      "name" => "qa_hover",
      "description" =>
        "Move the pointer over an element's centre (`path`) or a point on screen (`x`, `y`, in the points of qa_ax_tree's frames) of the launched app and wait for the app to settle, so a hover state (a button that shows on hover, a highlight) can be judged with qa_ax_tree and qa_screenshot. The pointer stays there. The result's `cursor` is the cursor the app reports it set there, from its own record in its QA root (`pointing_hand`, `arrow`, `i_beam`, `open_hand`, `closed_hand`, `operation_not_allowed`, `resize_left_right`, `resize_up_down`, …), `cursor_element` the named element that set it, `cursor_source` who set it and `cursor_note` what that means: `recorded` (that element set it), `none` (no element set one: the arrow, the system's default) or `unrecorded` (the app holds a cursor none of its recording places set there: a finding, not a block). Judge a cursor step by `cursor` and `cursor_element`, never by hover tint, `under_pointer` or a screenshot, which does not draw the pointer. `cursor_source` `no_report` means the app wrote no cursor report (a release build, or one from before it). Fails like qa_click when the target is off screen or covered.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{"pid" => @pid_property, "path" => @element_path_property, "x" => @screen_x_property, "y" => @screen_y_property}
      }
    },
    %{
      "name" => "qa_context_menu",
      "description" =>
        "Right-click an element's centre (`path`) or a point on screen (`x`, `y`) of the launched app, as a person opens a context menu, and return the menu that opens: its items with their paths, titles, enabled state and shortcuts, and its window_id for qa_screenshot. Press an item with qa_ax_press; close the menu with qa_key and key escape. Use it for a row or control whose AXShowMenu is unsupported.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{"pid" => @pid_property, "path" => @element_path_property, "x" => @screen_x_property, "y" => @screen_y_property}
      }
    },
    %{
      "name" => "qa_drag",
      "description" =>
        "Drag with the mouse in the launched app, as a person does: the pointer goes to `from` (an element's centre or a point), the left button goes down and is held `hold_ms`, the pointer moves to `to` in `steps` moves with the button held, and the button goes up there, all through the system's mouse route (`via: hid`). " <>
          "Use it for drag and drop (moving a row, a card, a divider). The app and the start's window come to the front first; it fails like qa_click (`covered`, `not_on_screen`, `not_frontmost`) when either end is not the app's own window or another app is active. " <>
          "Returns `under_pointer` (the element under the end once the drop settled), `changed` (whether the tree or windows changed) and `settled`; then read qa_ax_tree, which reports positions and order exactly, and qa_screenshot for how it looks.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "from", "to"],
        "properties" => %{
          "pid" => @pid_property,
          "from" => Map.put(@drag_end_property, "description", "Where the drag starts. " <> @drag_end_property["description"]),
          "to" => Map.put(@drag_end_property, "description", "Where it drops. " <> @drag_end_property["description"]),
          "hold_ms" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 5_000,
            "default" => 150,
            "description" => "How long the button is held at the start before the pointer moves: raise it for a drag that starts on a long press."
          },
          "steps" => %{"type" => "integer", "minimum" => 2, "maximum" => 200, "default" => 30, "description" => "In how many moves the pointer goes from the start to the end."}
        }
      }
    },
    %{
      "name" => "qa_scroll",
      "description" =>
        "Scroll the list or scroll view at an element (`path`, such as a row or the AXScrollArea) or a point on screen (`x`, `y`) of the launched app, as a trackpad does: to an `edge` (`bottom` reaches the end and waits for rows a page load adds there) or by `dx`/`dy` (positive `dy` scrolls down toward later rows) in `unit` pixels or lines. Use it to reach rows below the fold or to trigger a list's pagination; arrow, End and Page Down keys do not scroll a SwiftUI list. Returns `visible` (the first and last row shown), `scroll_bars`, `moved` for a delta and `at_edge` for an edge. Fails like qa_click when the target is off screen or covered, and with `no_scroll_area` when nothing scrolls there.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "path" => @element_path_property,
          "x" => @screen_x_property,
          "y" => @screen_y_property,
          "edge" => %{"type" => "string", "enum" => ["top", "bottom", "left", "right"], "description" => "Scroll to this edge, instead of dx/dy."},
          "dx" => %{"type" => "integer", "description" => "Points (or lines) to scroll right; negative scrolls left."},
          "dy" => %{"type" => "integer", "description" => "Points (or lines) to scroll down; negative scrolls up."},
          "unit" => %{"type" => "string", "enum" => ["pixel", "line"], "default" => "pixel", "description" => "The unit of dx and dy."}
        }
      }
    },
    %{
      "name" => "qa_key",
      "description" =>
        "Press a key, with modifiers, in the launched app's focused window (the app comes to the front first; the key goes to the app alone, and a ⌘ shortcut goes as a keyboard sends it, so the app's menu runs it). Returns the focused window and element. For a keyboard shortcut such as ⌘[ pass key `[` and modifiers [\"command\"].",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "key"],
        "properties" => %{
          "pid" => @pid_property,
          "key" => %{
            "type" => "string",
            "description" =>
              "return, enter, tab, space, escape, delete, forward_delete, up, down, left, right, home, end, page_up, page_down, or one lowercase letter, digit or one of [ ] , . / ; ' - = ` \\"
          },
          "modifiers" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => ~w(command shift option control)},
            "uniqueItems" => true
          }
        }
      }
    },
    %{
      "name" => "qa_resize_window",
      "description" =>
        "Size the launched app's main window (or the AXWindow at `path`): move it to the top left of the screen and resize it to width x height points, or the screen's usable area when that is smaller. Without a size it sets the QA target window (the playbook's window_width x window_height, 2560 x 1440 by default), where the walkthrough, its screenshots and the design check run. Name a width and height only when the ticket is about another size. Returns the window frame it reached, the screen and its usable area, `target` (whether it was the target size) and, for the target, `limited` when the screen is under the target size.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "path" => %{"type" => "string", "description" => "The AXWindow's element path from qa_ax_tree, like `0`. Defaults to the app's main window."},
          "width" => %{
            "type" => "integer",
            "minimum" => 320,
            "maximum" => 8192,
            "description" => "Points. Defaults to the QA target's width."
          },
          "height" => %{
            "type" => "integer",
            "minimum" => 320,
            "maximum" => 8192,
            "description" => "Points. Defaults to the QA target's height."
          }
        }
      }
    },
    %{
      "name" => "qa_open_status_menu",
      "description" =>
        "Open the launched app's status-bar menu on screen, as a click on its menu bar item would, and return the menu's window_id and frame once it shows, for qa_screenshot. Close it with qa_key and key escape. Use it instead of qa_ax_press or qa_click on the status item, which block or are refused while the menu is open.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{"pid" => @pid_property}
      }
    },
    %{
      "name" => "qa_check_app",
      "description" =>
        "Check a launched app's health: still running, answers an accessibility request within 10 s (not hung), and no new crash report in ~/Library/Logs/DiagnosticReports since launch. Works after the app exited. `problems` names the page you pass and the window size qa_resize_window set. `app_state` is what the app itself reports it shows (`page`, `ticket`, the `selected` and `focused` named elements): read the page, the selection and the focus from it, not from a picture; it is null, with `app_state_note`, for an app that reports none. To wait first (a settle, a crash report still being written), call qa_wait_check instead of sleeping.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "page" => %{"type" => "string", "maxLength" => 200, "description" => "The page, view or panel on screen, named in the problems."}
        }
      }
    },
    %{
      "name" => "qa_wait_check",
      "description" =>
        "Wait `seconds` (1 to 120) inside Symphony, then check the app as qa_check_app does, in one call: use it wherever a step says to wait or let the app settle (a window that may collapse seconds after it opens, a crash report macOS writes a few seconds after a crash, a step that waits 30 seconds). " <>
          "Never sleep in your shell instead. Returns qa_check_app's answer with `waited_seconds`, and `app_state`: the page, ticket, selected and focused named elements as the app reports them after the wait.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "seconds"],
        "properties" => %{
          "pid" => @pid_property,
          "seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 120, "description" => "How long to wait before the check."},
          "page" => %{"type" => "string", "maxLength" => 200, "description" => "The page, view or panel on screen, named in the problems."}
        }
      }
    },
    %{
      "name" => "qa_elements",
      "description" =>
        "List the named elements of a launched app as the app itself reports them (its QA build writes the report): each element's stable `name` (also its accessibility identifier, such as queue-row-TP-12), its `frame` in screen points (as qa_ax_tree frames and qa_click points), `visible` (some of it shows), `fully_visible` (all of it shows) and `shown` (the part that shows), `selected`, `focused` and the frames of its named `parts` (a row's identifier, title). Two elements with one name are told apart from the top: the second is `name#2`. " <>
          "Also returns the app's `state` (the page shown, the ticket open, the selected and focused names), its `windows` and `names`: the naming scheme with each pattern's parts. Take element names from here, never from a search of the code. A row a lazy list has not drawn is not listed: bring it into view with qa_scroll_to. Fails with qa_elements_missing for an app that writes no report (a release build).",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "prefix" => %{"type" => "string", "maxLength" => 200, "description" => "Only the names starting with this, such as `queue-row-`."},
          "visible_only" => %{"type" => "boolean", "default" => false, "description" => "Only the elements that show."}
        }
      }
    },
    %{
      "name" => "qa_scroll_to",
      "description" =>
        "Bring a named element (a name from qa_elements, or one its `names` scheme gives, such as done-row-TP-12) into view: Symphony scrolls the list as qa_scroll does until the app reports the element wholly shown, and returns it with its frame, parts, `scrolls` and the app's `state`; an element taller than its list comes back with `partly_shown`. " <>
          "A row the list has not drawn yet is looked for `direction` (down, then up, when you name none). Pass `at`, a shown element of the list, when the window holds more than one scroll area. Fails with qa_element_not_found when it never shows.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "name"],
        "properties" => %{
          "pid" => @pid_property,
          "name" => %{"type" => "string", "maxLength" => 200, "description" => "The element's name."},
          "at" => %{"type" => "string", "maxLength" => 200, "description" => "A shown element in the list to scroll, whose middle the scroll is posted at. Defaults to the middle of the window."},
          "direction" => %{"type" => "string", "enum" => ["down", "up"], "description" => "Where to look for an element not drawn yet."},
          "max_scrolls" => %{"type" => "integer", "minimum" => 1, "maximum" => 50, "default" => 20}
        }
      }
    },
    %{
      "name" => "qa_measure_elements",
      "description" =>
        "Measure between two named elements, or their parts (`name:part`, such as queue-row-TP-12:title), from the frames the app reports, not from a picture: each edge's and centre's `offsets` from `a` to `b` (left, right, top, bottom, center_x, center_y), which of them are `aligned` within `within` points (0.5 by default), the `gap` between them on each axis (negative when they overlap), the difference in `size` and the `distance` between their centres. " <>
          "Use it for every size, gap and alignment a step asks for; qa_crop and qa_measure stay for how a thing looks in a picture.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid", "a", "b"],
        "properties" => %{
          "pid" => @pid_property,
          "a" => %{"type" => "string", "maxLength" => 200, "description" => "An element's name, or `name:part`."},
          "b" => %{"type" => "string", "maxLength" => 200, "description" => "An element's name, or `name:part`."},
          "within" => %{"type" => "number", "minimum" => 0, "maximum" => 100, "default" => 0.5, "description" => "Points within which an edge or centre counts as aligned."}
        }
      }
    },
    %{
      "name" => "qa_sample",
      "description" =>
        "Sample a launched app's threads on the QA VM with /usr/bin/sample for `seconds` (1 to 10, default 3) and return the main thread's heaviest stack from the report's call graph, outermost frame first, with the whole report saved to qa-evidence/<name>.txt. Use it when qa_ax_tree, qa_scroll or qa_key time out while qa_check_app says the app is healthy, or when qa_check_app says it is hung: the stack names what the main thread is busy with. Answers qa_no_app when the app is not running.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["pid"],
        "properties" => %{
          "pid" => @pid_property,
          "page" => %{"type" => "string", "maxLength" => 200, "description" => "The page, view or panel on screen while it was sampled."},
          "seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 10, "default" => 3},
          "name" => %{"type" => "string", "description" => "File name without extension: letters, digits, `.`, `_`, `-`. Defaults to sample-<pid>-<time>."}
        }
      }
    },
    %{
      "name" => "qa_put_file",
      "description" =>
        "Put a fixture file you wrote (a test config, a WORKFLOW.md) where the app can open it, and return the path to give the app. The app runs on the QA VM and cannot see your files, so always pass it this path. Only a regular file of at most 1 MB under the worktree or $TMPDIR; no symlinks.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["local_path"],
        "properties" => %{
          "local_path" => %{"type" => "string", "description" => "The file, absolute or relative to the worktree, e.g. qa-evidence/qa-config/symphony.yml."},
          "remote_name" => %{"type" => "string", "description" => "File name on the QA host: letters, digits, `.`, `_`, `-`. Defaults to the local file name."}
        }
      }
    },
    %{
      "name" => "qa_put_checkout",
      "description" =>
        "Put a git checkout where the app can open it: clones a bundle you made (`git bundle create <file> --all`, at most 1 MB, under the worktree or $TMPDIR) and sets its origin to remote_url. Returns its path; nothing is fetched from GitHub.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["local_path", "remote_url"],
        "properties" => %{
          "local_path" => %{"type" => "string", "description" => "The bundle file, absolute or relative to the worktree."},
          "remote_url" => %{"type" => "string", "description" => "The GitHub repo the checkout's origin names, e.g. https://github.com/acme/widgets."},
          "remote_name" => %{"type" => "string", "description" => "Folder name: letters, digits, `.`, `_`, `-`. Defaults to the repo name."}
        }
      }
    },
    %{
      "name" => "qa_api_requests",
      "description" =>
        "Return the requests the app logged in its QA root that no call returned yet, with api_fixtures or a live Symphony: each move (POST, DELETE) from api-requests.jsonl with its body and each read (GET) from api-reads.jsonl with its query and status, every one with its `at` time, `method` and `path`, oldest first. `method` and `path` narrow the list, and the requests they leave out stay for a later call. At most the last 500 that match (`dropped` counts the rest). Reads one root: `root`, or the last launch's.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "root" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "The QA root whose apps' requests to return, as qa_launch_app returned it. Defaults to the root of the last launch."
          },
          "method" => %{
            "type" => "string",
            "description" => "Only the requests with this method (GET, POST or DELETE, any case)."
          },
          "path" => %{
            "type" => "string",
            "description" => "Only the requests to this path, as the app sent it without its query (for example /api/v1/state)."
          }
        }
      }
    }
  ]

  # Host-side Android app tools (`SymphonyElixir.QaAndroid.Driver`), listed and
  # allowed only in the `:qa` scope.
  @application_id_property %{"type" => "string", "description" => "One of the android_app playbook's application_ids."}

  @qa_android_tool_schemas [
    %{
      "name" => "qa_android_install",
      "description" =>
        "Install the APKs at the android_app playbook's APK paths, which you build in your sandbox with the playbook's build command, on Symphony's emulator, with fresh app data. " <>
          "Every install first uninstalls every configured app, so install all of them at once when the walkthrough needs more than one. " <>
          "Reports the application IDs each APK installed; fails when tracked files in the worktree changed.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "apk" => %{"type" => "string", "description" => "Install only this one of the playbook's APK paths. Defaults to all of them."}
        }
      }
    },
    %{
      "name" => "qa_android_launch",
      "description" => "Launch an installed app's launcher activity on the emulator and wait until it is in the foreground. Reports recent logcat when the app exits.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["application_id"],
        "properties" => %{"application_id" => @application_id_property}
      }
    },
    %{
      "name" => "qa_android_stop",
      "description" => "Force-stop an app on the emulator.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["application_id"],
        "properties" => %{"application_id" => @application_id_property}
      }
    },
    %{
      "name" => "qa_android_screenshot",
      "description" => "Capture the emulator's screen to qa-evidence/<name>.png. Each name can be used once.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["name"],
        "properties" => %{
          "name" => %{"type" => "string", "description" => "File name without extension: letters, digits, `.`, `_`, `-`."}
        }
      }
    },
    %{
      "name" => "qa_android_ui_tree",
      "description" =>
        "Read what is on the emulator's screen (uiautomator dump) as a flat list of nodes: path (like `0.2.1`), class, text, content-desc, resource-id, bounds and the clickable, focused, enabled, checked and scrollable flags, plus the foreground package. Filters keep only matching nodes. Size-capped; says when nodes were left out.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "text" => %{"type" => "string", "maxLength" => 200, "description" => "Only nodes whose text or content-desc contains this, ignoring case."},
          "resource_id" => %{"type" => "string", "maxLength" => 200, "description" => "Only nodes with this resource-id, full (`com.example.app:id/login`) or after the `/` (`login`)."},
          "class" => %{"type" => "string", "maxLength" => 200, "description" => "Only nodes of this class, full (`android.widget.Button`) or simple (`Button`)."},
          "max_depth" => %{"type" => "integer", "minimum" => 1, "maximum" => 100, "default" => 30},
          "max_nodes" => %{"type" => "integer", "minimum" => 1, "maximum" => 1000, "default" => 300}
        }
      }
    },
    %{
      "name" => "qa_android_tap",
      "description" => "Tap the centre of a node from the last qa_android_ui_tree result, or a point on the display.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "path" => %{"type" => "string", "description" => "A node path from the last qa_android_ui_tree result, like `0.2.1`."},
          "x" => %{"type" => "integer", "minimum" => 0, "description" => "With y, instead of path: a point in display pixels."},
          "y" => %{"type" => "integer", "minimum" => 0}
        }
      }
    },
    %{
      "name" => "qa_android_type",
      "description" => "Type text into the focused field on the emulator. Printable ASCII only; a newline presses Enter.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["text"],
        "properties" => %{"text" => %{"type" => "string", "minLength" => 1, "maxLength" => 500}}
      }
    },
    %{
      "name" => "qa_android_key",
      "description" => "Press a key on the emulator. ime_action is the Enter a single-line field treats as its keyboard action.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["key"],
        "properties" => %{
          "key" => %{"type" => "string", "enum" => ~w(back enter ime_action tab del dpad_up dpad_down dpad_left dpad_right escape)}
        }
      }
    },
    %{
      "name" => "qa_android_rotate",
      "description" => "Turn off auto-rotate and rotate the emulator; fails with qa_android_rotate_failed when the display does not turn. Reset to portrait when the QA pass ends.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["orientation"],
        "properties" => %{"orientation" => %{"type" => "string", "enum" => ["portrait", "landscape"]}}
      }
    },
    %{
      "name" => "qa_android_dark_mode",
      "description" => "Turn the emulator's dark theme on or off. Turned off when the QA pass ends.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["mode"],
        "properties" => %{"mode" => %{"type" => "string", "enum" => ["on", "off"]}}
      }
    },
    %{
      "name" => "qa_android_font_scale",
      "description" => "Set the emulator's font size scale. Reset to 1.0 when the QA pass ends.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["scale"],
        "properties" => %{"scale" => %{"type" => "number", "enum" => [0.85, 1.0, 1.15, 1.3, 1.5, 1.8, 2.0]}}
      }
    },
    %{
      "name" => "qa_android_put_file",
      "description" =>
        "Put a fixture file you wrote (a CSV to import, a malformed file) into the emulator's shared Downloads, where the system file picker lists it, so an import step can pick it. " <>
          "Only a regular file of at most 1 MB under the worktree (such as qa-evidence/) or $TMPDIR, no symlinks, and only into Download/. " <>
          "qa_android_install wipes app data but not Downloads, so the file survives a reinstall; Symphony removes it when the QA pass ends.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["local_path"],
        "properties" => %{
          "local_path" => %{"type" => "string", "description" => "The file, absolute or relative to the worktree, e.g. qa-evidence/import/rows.csv."},
          "dest" => %{
            "type" => "string",
            "description" => "`Download/<name>`, a name of letters, digits, `.`, `_`, `-`. Defaults to Download/ and the local file name."
          }
        }
      }
    }
  ]

  @tool_names Enum.map(@tool_schemas, & &1["name"])
  @invalid_tool_names Enum.reject(@tool_names, fn name -> Regex.match?(~r/^[a-zA-Z0-9_-]+$/, name) end)

  if @invalid_tool_names != [] do
    raise ArgumentError, "dynamic tool names must match ^[a-zA-Z0-9_-]+$: #{inspect(@invalid_tool_names)}"
  end

  @allowed_arguments %{
    "linear_get_current_issue" => [],
    "linear_get_subissues" => [],
    "linear_get_parent_issue" => [],
    "linear_get_comments" => ["limit"],
    "linear_get_related_issues" => ["identifier", "comment_limit"],
    "linear_update_state" => ["state_name_or_id"],
    "linear_add_comment" => ["body", "parent_id"],
    "linear_update_comment" => ["comment_id", "body"],
    "linear_delete_comment" => ["comment_id"],
    "linear_attach_url" => ["url", "title"],
    "linear_attach_file" => ["local_path", "title", "make_public"],
    "linear_create_subissue" => ["title", "description", "priority", "blocked_by"],
    "linear_update_subissue" => ["identifier", "blocked_by", "cancel_reason"],
    "linear_add_blocked_by" => ["blocked_by"],
    "linear_create_project_update" => ["body", "health"],
    "linear_create_document" => ["title", "content"],
    "linear_update_document" => ["document_id", "content", "title"],
    "linear_get_document" => ["document_id"],
    "linear_update_issue_summary" => ["status", "links", "changelog_entry"],
    "linear_record_walkthrough_proofs" => ["proofs"],
    # `est_minutes` left the schema; an older caller that still sends it is not refused, and it is ignored.
    "linear_request_human_action" => ["title", "why", "decision", "unblocks", "if_unanswered", "est_minutes"],
    "linear_withdraw_human_action" => ["reason", "title"],
    "github_get_pull_request" => [],
    "github_fetch_origin" => [],
    "github_sync_base" => [],
    "github_create_pull_request" => ["title", "body", "draft"],
    "github_update_pull_request_body" => ["body"],
    "github_add_pr_comment" => ["body"],
    "github_reply_to_review_comment" => ["comment_id", "body"],
    "github_push_branch" => [],
    "github_merge_pull_request" => [],
    "github_get_pr_checks" => [],
    "github_list_pr_comments" => [],
    "github_list_pr_review_comments" => [],
    "github_list_pr_reviews" => [],
    "github_get_failed_run_log" => [],
    "github_ci_log" => ["run_id", "job_id", "pr_number", "failed_only"],
    "qa_build" => [],
    "qa_launch_app" => [
      "api_fixtures",
      "gh_stub_port",
      "linear_stub_port",
      "open_panel_dir",
      "update_feed_port",
      "update_check_interval_seconds",
      "appearance",
      "environment",
      "release_pair",
      "fresh_root",
      "root",
      "page",
      "ticket"
    ],
    "qa_build_release_pair" => [],
    "qa_relaunched_app" => ["wait_seconds"],
    "qa_update_feed" => ["mode"],
    "qa_gallery" => ["entry", "variation", "width", "appearance"],
    "qa_gallery_open" => ["entry", "variation", "width", "appearance"],
    "qa_quit_app" => ["pid"],
    "qa_screenshot" => ["pid", "name", "window_id"],
    "qa_ax_tree" => ["pid", "role", "text", "max_depth", "max_nodes"],
    "qa_ax_press" => ["pid", "path", "action"],
    "qa_ax_set_value" => ["pid", "path", "value"],
    "qa_ax_select" => ["pid", "path"],
    "qa_click" => ["pid", "path", "x", "y", "clicks"],
    "qa_hover" => ["pid", "path", "x", "y"],
    "qa_context_menu" => ["pid", "path", "x", "y"],
    "qa_scroll" => ["pid", "path", "x", "y", "edge", "dx", "dy", "unit"],
    "qa_key" => ["pid", "key", "modifiers"],
    "qa_resize_window" => ["pid", "path", "width", "height"],
    "qa_check_app" => ["pid", "page"],
    "qa_wait_check" => ["pid", "seconds", "page"],
    "qa_elements" => ["pid", "prefix", "visible_only"],
    "qa_scroll_to" => ["pid", "name", "at", "direction", "max_scrolls"],
    "qa_measure_elements" => ["pid", "a", "b", "within"],
    "qa_drag" => ["pid", "from", "to", "hold_ms", "steps"],
    "qa_crop" => ["path", "name", "x", "y", "width", "height", "zoom", "scale"],
    "qa_measure" => ["path", "points", "edges", "within", "tolerance", "scale"],
    "qa_sample" => ["pid", "page", "seconds", "name"],
    "qa_open_status_menu" => ["pid"],
    "qa_put_file" => ["local_path", "remote_name"],
    "qa_put_checkout" => ["local_path", "remote_url", "remote_name"],
    "qa_api_requests" => ["root", "method", "path"],
    "qa_android_install" => ["apk"],
    "qa_android_launch" => ["application_id"],
    "qa_android_stop" => ["application_id"],
    "qa_android_screenshot" => ["name"],
    "qa_android_ui_tree" => ["text", "resource_id", "class", "max_depth", "max_nodes"],
    "qa_android_tap" => ["path", "x", "y"],
    "qa_android_type" => ["text"],
    "qa_android_key" => ["key"],
    "qa_android_rotate" => ["orientation"],
    "qa_android_dark_mode" => ["mode"],
    "qa_android_font_scale" => ["scale"],
    "qa_android_put_file" => ["local_path", "dest"],
    "review_verdict" => Verdict.tool_arguments(),
    "qa_verdict" => QaVerdict.tool_arguments()
  }
  @allowed_arguments Map.merge(@allowed_arguments, TicketLedger.tool_arguments())
  @legacy_tool_aliases %{
    "linear.get_current_issue" => "linear_get_current_issue",
    "linear.get_subissues" => "linear_get_subissues",
    "linear.get_parent_issue" => "linear_get_parent_issue",
    "linear.get_comments" => "linear_get_comments",
    "linear.get_related_issues" => "linear_get_related_issues",
    "linear.update_state" => "linear_update_state",
    "linear.add_comment" => "linear_add_comment",
    "linear.update_comment" => "linear_update_comment",
    "linear.delete_comment" => "linear_delete_comment",
    "linear.attach_url" => "linear_attach_url",
    "linear.attach_file" => "linear_attach_file",
    "linear.create_subissue" => "linear_create_subissue",
    "linear.add_blocked_by" => "linear_add_blocked_by",
    "linear.create_project_update" => "linear_create_project_update",
    "github.get_pull_request" => "github_get_pull_request",
    "github.fetch_origin" => "github_fetch_origin",
    "github.sync_base" => "github_sync_base",
    "github.create_pull_request" => "github_create_pull_request",
    "github.update_pull_request_body" => "github_update_pull_request_body",
    "github.add_pr_comment" => "github_add_pr_comment",
    "github.reply_to_review_comment" => "github_reply_to_review_comment",
    "github.push_branch" => "github_push_branch",
    "github.get_pr_checks" => "github_get_pr_checks",
    "github.list_pr_comments" => "github_list_pr_comments",
    "github.list_pr_review_comments" => "github_list_pr_review_comments",
    "github.list_pr_reviews" => "github_list_pr_reviews",
    "github.get_failed_run_log" => "github_get_failed_run_log"
  }
  @read_only_tools MapSet.new([
                     "linear_get_current_issue",
                     "linear_get_subissues",
                     "linear_get_parent_issue",
                     "linear_get_comments",
                     "linear_get_related_issues",
                     "linear_get_document",
                     "github_get_pull_request",
                     "github_get_pr_checks",
                     "github_list_pr_comments",
                     "github_list_pr_review_comments",
                     "github_list_pr_reviews",
                     "github_get_failed_run_log",
                     "github_ci_log"
                   ])

  # The QA agent reads like the reviewer and may attach evidence files; it never
  # moves the issue, comments, or writes to GitHub.
  @qa_tools MapSet.put(@read_only_tools, "linear_attach_file")
  @qa_picture_tools QaPictures.tools()

  @qa_get_document_description "Without arguments, list the documents this issue's runs created (`documents`) and the ones its parent's runs created " <>
                                 "(`parentDocuments`, such as the plan's Screens document), with id, title and url. " <>
                                 "Pass `document_id` to read one of them in full. Any other document is refused."

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    context = tool_context(opts)
    tool = normalize_tool_name(tool)

    case Map.fetch(@allowed_arguments, tool) do
      {:ok, allowed_arguments} ->
        with_issue_caller(context.issue, fn ->
          with_arguments(tool, arguments, allowed_arguments, &execute_authorized_tool(tool, context, &1, opts))
        end)

      :error ->
        tool_not_found_response(tool)
    end
  end

  # Linear requests from an agent's tool calls count against its issue.
  defp with_issue_caller(%{identifier: identifier}, fun) when is_binary(identifier), do: LinearUsage.with_caller({:agent, identifier}, fun)
  defp with_issue_caller(_issue, fun), do: fun.()

  @spec tool_specs() :: [map()]
  def tool_specs, do: @tool_schemas

  @spec tool_specs(:default | :read_only | :qa | nil) :: [map()]
  # The reviewer (`SymphonyElixir.ReviewAgent`) reads, and records its verdict with `review_verdict`.
  def tool_specs(:read_only), do: Enum.filter(@tool_schemas, &(Map.get(&1, "name") in @read_only_tools)) ++ @ticket_tool_schemas ++ [Verdict.tool_spec()]

  def tool_specs(:qa) do
    @tool_schemas
    |> Enum.filter(&(Map.get(&1, "name") in @qa_tools))
    |> Enum.map(&qa_tool_spec/1)
    |> Kernel.++(@ticket_tool_schemas ++ @qa_tool_schemas ++ @qa_android_tool_schemas)
    |> Kernel.++([QaVerdict.tool_spec()])
  end

  def tool_specs(_scope), do: tool_specs()

  defp qa_tool_spec(%{"name" => "linear_get_document"} = spec), do: Map.put(spec, "description", @qa_get_document_description)
  defp qa_tool_spec(spec), do: spec

  defp tool_context(opts) do
    issue = Keyword.get(opts, :issue)

    %{
      issue: issue,
      issue_id: Keyword.get(opts, :issue_id),
      run_id: Keyword.get(opts, :run_id),
      run_kind: run_kind(opts),
      agent_tmp_dir: Keyword.get(opts, :agent_tmp_dir),
      workspace: Keyword.get(opts, :workspace),
      comment_registry: Keyword.get(opts, :comment_registry),
      command_security: Keyword.get(opts, :command_security) || %{}
    }
  end

  # The run kind the session's ticket tools record as: the one its runner names, else its run
  # profile's, else its scope's (the reviewer's and the QA pass's), else an implementation run.
  defp run_kind(opts) do
    case Keyword.get(opts, :run_kind) || profile_run_kind(Keyword.get(opts, :run_profile)) do
      nil -> scope_run_kind(Keyword.get(opts, :tool_scope))
      kind -> to_string(kind)
    end
  end

  # The run profile is a `Config.Runs.Run` struct, which has no Access: `get_in/2` on it raises.
  defp profile_run_kind(%{kind: kind}), do: kind
  defp profile_run_kind(_profile), do: nil

  defp scope_run_kind(:read_only), do: "code_review"
  defp scope_run_kind(:qa), do: "qa"
  defp scope_run_kind(_scope), do: "implementation"

  defp with_arguments(tool, arguments, allowed_keys, fun) when is_function(fun, 1) do
    with {:ok, args} <- normalize_arguments(arguments),
         :ok <- reject_scope_arguments(tool, args),
         :ok <- validate_argument_keys(args, allowed_keys),
         {:ok, result} <- fun.(args) do
      success_response(result)
    else
      {:error, reason} -> failure_response(tool_error_payload(reason))
    end
  end

  defp execute_tool("linear_" <> _rest = tool, context, args, opts), do: execute_linear_tool(tool, context, args, opts)
  defp execute_tool("github_" <> _rest = tool, context, args, opts), do: execute_github_tool(tool, context, args, opts)

  # The QA agent (`SymphonyElixir.QaAgent`) records its verdict with `qa_verdict`.
  defp execute_tool("qa_verdict", _context, args, opts), do: QaVerdict.record(args, Keyword.get(opts, :qa_verdict_sink))

  defp execute_tool("qa_android_" <> _rest = tool, _context, args, opts),
    do: QaAndroidDriver.call_tool(Keyword.get(opts, :qa_android_driver), tool, args)

  # A picture a qa_* tool takes is recorded on the ticket as it is taken (`AgentTools.QaPictures`).
  defp execute_tool(tool, context, args, opts) when tool in @qa_picture_tools,
    do: QaPictures.call(context, tool, args, fn -> QaDriver.call_tool(Keyword.get(opts, :qa_driver), tool, args) end, opts)

  defp execute_tool("qa_" <> _rest = tool, _context, args, opts), do: QaDriver.call_tool(Keyword.get(opts, :qa_driver), tool, args)
  defp execute_tool("ticket_events", context, args, _opts), do: TicketLedger.events(context, args)
  defp execute_tool("ticket_record", context, args, opts), do: TicketLedger.record(context, args, opts)
  defp execute_tool("ticket_plan", context, _args, _opts), do: TicketLedger.plan(context)
  defp execute_tool("ticket_repo", context, _args, _opts), do: TicketLedger.repo(context)
  defp execute_tool("review_verdict", _context, args, opts), do: Verdict.record(args, Keyword.get(opts, :review_verdict_sink))

  defp execute_authorized_tool(tool, context, args, opts) do
    case authorize_tool_scope(tool, opts) do
      :ok -> execute_tool(tool, context, args, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize_tool_scope("qa_" <> _rest = tool, opts) do
    case Keyword.get(opts, :tool_scope) do
      :qa -> :ok
      scope -> {:error, {:tool_scope_rejected, scope, tool}}
    end
  end

  defp authorize_tool_scope("review_verdict" = tool, opts) do
    case Keyword.get(opts, :tool_scope) do
      :read_only -> :ok
      scope -> {:error, {:tool_scope_rejected, scope, tool}}
    end
  end

  defp authorize_tool_scope(tool, opts) do
    case Keyword.get(opts, :tool_scope) do
      :read_only ->
        if MapSet.member?(@read_only_tools, tool) or MapSet.member?(@ticket_tools, tool), do: :ok, else: {:error, {:tool_scope_rejected, :read_only, tool}}

      :qa ->
        if MapSet.member?(@qa_tools, tool) or MapSet.member?(@ticket_tools, tool), do: :ok, else: {:error, {:tool_scope_rejected, :qa, tool}}

      _scope ->
        :ok
    end
  end

  defp execute_linear_tool("linear_get_current_issue", context, _args, opts), do: Linear.get_current_issue(context, opts)
  defp execute_linear_tool("linear_get_subissues", context, _args, opts), do: Linear.get_subissues(context, opts)
  defp execute_linear_tool("linear_get_parent_issue", context, _args, opts), do: Linear.get_parent_issue(context, opts)
  defp execute_linear_tool("linear_get_related_issues", context, args, opts) when map_size(args) == 0, do: Linear.get_related_issues(context, opts)

  defp execute_linear_tool("linear_get_related_issues", context, args, opts) do
    Linear.get_related_issue(context, Map.get(args, "identifier"), Map.get(args, "comment_limit"), opts)
  end

  defp execute_linear_tool("linear_get_comments", context, args, opts) do
    Linear.get_comments(context, Map.get(args, "limit"), opts)
  end

  defp execute_linear_tool("linear_update_state", context, args, opts) do
    Linear.update_state(context, Map.get(args, "state_name_or_id"), opts)
  end

  defp execute_linear_tool("linear_add_comment", context, args, opts) do
    opts = if Map.has_key?(args, "parent_id"), do: Keyword.put(opts, :parent_id, args["parent_id"]), else: opts

    with {:ok, response} <- Linear.add_comment(context, Map.get(args, "body"), opts) do
      {:ok, compact_comment_mutation_response(response, "commentCreate", opts)}
    end
  end

  defp execute_linear_tool("linear_update_comment", context, args, opts) do
    write = &Linear.update_comment(context, Map.get(args, "comment_id"), &1, opts)

    with {:ok, response} <- TicketLedger.write_comment(context, Map.get(args, "body"), write, opts) do
      {:ok, compact_comment_mutation_response(response, "commentUpdate", opts)}
    end
  end

  defp execute_linear_tool("linear_delete_comment", context, args, opts) do
    Linear.delete_comment(context, Map.get(args, "comment_id"), opts)
  end

  defp execute_linear_tool("linear_attach_url", context, args, opts) do
    Linear.attach_url(context, Map.get(args, "url"), Map.get(args, "title"), opts)
  end

  defp execute_linear_tool("linear_attach_file", context, args, opts) do
    opts = Keyword.put(opts, :make_public, Map.get(args, "make_public", false) == true)
    Linear.attach_file(context, Map.get(args, "local_path"), Map.get(args, "title"), opts)
  end

  defp execute_linear_tool("linear_create_subissue", context, args, opts) do
    Linear.create_subissue(context, args, opts)
  end

  defp execute_linear_tool("linear_update_subissue", context, args, opts) do
    Linear.update_subissue(context, args, opts)
  end

  defp execute_linear_tool("linear_add_blocked_by", context, args, opts) do
    Linear.add_blocked_by(context, args, opts)
  end

  defp execute_linear_tool("linear_create_project_update", context, args, opts) do
    Linear.create_project_update(context, args, opts)
  end

  defp execute_linear_tool("linear_create_document", context, args, opts) do
    Linear.create_document(context, args, opts)
  end

  defp execute_linear_tool("linear_update_document", context, args, opts) do
    Linear.update_document(context, args, opts)
  end

  # A QA pass (and an epic review) judges the work against the design, which usually sits in the
  # parent's documents; every other run reads only its own issue's.
  defp execute_linear_tool("linear_get_document", context, args, opts) do
    opts = Keyword.put(opts, :parent_documents, Keyword.get(opts, :tool_scope) == :qa)
    Linear.get_document(context, Map.get(args, "document_id"), opts)
  end

  defp execute_linear_tool("linear_update_issue_summary", context, args, opts) do
    Linear.update_issue_summary(context, args, opts)
  end

  defp execute_linear_tool("linear_record_walkthrough_proofs", context, args, opts) do
    Linear.record_walkthrough_proofs(context, args, opts)
  end

  defp execute_linear_tool("linear_request_human_action", context, args, opts) do
    Linear.request_human_action(context, args, opts)
  end

  defp execute_linear_tool("linear_withdraw_human_action", context, args, opts) do
    Linear.withdraw_human_action(context, args, opts)
  end

  defp execute_github_tool("github_get_pull_request", context, _args, opts), do: GitHub.get_pull_request(context, opts)
  defp execute_github_tool("github_fetch_origin", context, _args, opts), do: GitHub.fetch_origin(context, opts)
  defp execute_github_tool("github_sync_base", context, _args, opts), do: GitHub.sync_base(context, opts)

  defp execute_github_tool("github_create_pull_request", context, args, opts) do
    GitHub.create_pull_request(context, Map.get(args, "title"), Map.get(args, "body"), Map.get(args, "draft"), opts)
  end

  defp execute_github_tool("github_update_pull_request_body", context, args, opts) do
    GitHub.update_pull_request_body(context, Map.get(args, "body"), opts)
  end

  defp execute_github_tool("github_add_pr_comment", context, args, opts) do
    GitHub.add_pr_comment(context, Map.get(args, "body"), opts)
  end

  defp execute_github_tool("github_reply_to_review_comment", context, args, opts) do
    GitHub.reply_to_review_comment(context, Map.get(args, "comment_id"), Map.get(args, "body"), opts)
  end

  defp execute_github_tool("github_push_branch", context, _args, opts), do: GitHub.push_branch(context, opts)
  defp execute_github_tool("github_merge_pull_request", context, _args, opts), do: GitHub.merge_pull_request(context, opts)
  defp execute_github_tool("github_get_pr_checks", context, _args, opts), do: GitHub.get_pr_checks(context, opts)
  defp execute_github_tool("github_list_pr_comments", context, _args, opts), do: GitHub.list_pr_comments(context, opts)

  defp execute_github_tool("github_list_pr_review_comments", context, _args, opts) do
    GitHub.list_pr_review_comments(context, opts)
  end

  defp execute_github_tool("github_list_pr_reviews", context, _args, opts), do: GitHub.list_pr_reviews(context, opts)
  defp execute_github_tool("github_get_failed_run_log", context, _args, opts), do: GitHub.get_failed_run_log(context, opts)
  defp execute_github_tool("github_ci_log", context, args, opts), do: GitHub.ci_log(context, args, opts)

  defp normalize_tool_name(tool) when is_binary(tool), do: Map.get(@legacy_tool_aliases, tool, tool)
  defp normalize_tool_name(tool), do: tool

  defp normalize_arguments(nil), do: {:ok, %{}}
  defp normalize_arguments(arguments) when is_map(arguments), do: {:ok, stringify_keys(arguments)}
  defp normalize_arguments(_arguments), do: {:error, :invalid_arguments}

  defp stringify_keys(arguments) do
    Map.new(arguments, fn {key, value} -> {to_string(key), value} end)
  end

  # A sub-issue's team, project, parent, assignee and state all come from the current issue.
  defp reject_scope_arguments("linear_create_subissue" = tool, args) do
    scope_keys = [
      "team",
      "teamId",
      "team_id",
      "project",
      "projectId",
      "project_id",
      "parent",
      "parentId",
      "parent_id",
      "assignee",
      "assigneeId",
      "assignee_id",
      "state",
      "stateId",
      "state_id"
    ]

    with :ok <- reject_scope_arguments("linear_", args) do
      if Enum.any?(Map.keys(args), &(&1 in scope_keys)) do
        {:error, {:scope_argument_rejected, tool}}
      else
        :ok
      end
    end
  end

  defp reject_scope_arguments("linear_" <> _rest, args) do
    if Enum.any?(Map.keys(args), &(&1 in ["issue_id", "issueId", "id"])) do
      {:error, :scope_argument_rejected}
    else
      :ok
    end
  end

  defp reject_scope_arguments("github_" <> _rest, args) do
    scope_keys = [
      "repo",
      "repository",
      "remote",
      "head",
      "base",
      "branch",
      "current_branch",
      "currentBranch",
      "ref",
      "refspec"
    ]

    if Enum.any?(Map.keys(args), &(&1 in scope_keys)) do
      {:error, {:scope_argument_rejected, :github}}
    else
      :ok
    end
  end

  defp reject_scope_arguments(_tool, _args), do: :ok

  defp validate_argument_keys(args, allowed_keys) do
    allowed = MapSet.new(allowed_keys)

    args
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(allowed, &1))
    |> case do
      [] -> :ok
      keys -> {:error, {:unexpected_arguments, keys}}
    end
  end

  defp success_response(payload) do
    # Read tools must wrap any untrusted external text before returning it here;
    # this boundary stays schema-neutral and only encodes the prepared payload.
    dynamic_tool_response(true, encode_payload(payload))
  end

  defp failure_response(payload) do
    dynamic_tool_response(false, encode_payload(payload))
  end

  defp tool_not_found_response(tool) do
    failure_response(%{
      "error" => %{
        "code" => "tool_not_found",
        "message" => "Unsupported dynamic tool: #{inspect(tool)}.",
        "supportedTools" => @tool_names
      }
    })
  end

  defp dynamic_tool_response(success, output) when is_boolean(success) and is_binary(output) do
    %{
      "success" => success,
      "output" => output,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => output
        }
      ]
    }
  end

  # Strip the echoed comment body from Linear mutation responses before returning to Codex. The
  # body the agent just sent us would otherwise round-trip through the app-server stdout stream as
  # part of the tool result, which can exceed Codex's stdio write limits on long comments and
  # wedge the turn. Keep id/url plus bodyLength so the model can still confirm the write
  # succeeded. If the response shape drifts (Linear API change, partial-failure envelope, etc.)
  # we surface that with a warning so the silent regression is observable rather than just
  # leaking the full body back into the stream.
  defp compact_comment_mutation_response(response, field, opts) when is_map(response) and is_binary(field) do
    case get_in(response, ["data", field, "comment"]) do
      %{} = comment ->
        put_in(response, ["data", field, "comment"], compact_comment_payload(comment))

      _comment ->
        # `data` can be `nil` (Linear sometimes returns `{:ok, %{"data" => nil}}` because
        # check_mutation_success treats a missing `success` key as success). `Map.get/3`'s default
        # is only used when the key is absent, so we must guard against the nil value separately
        # before calling `Map.keys/1`.
        data_keys =
          case Map.get(response, "data") do
            data when is_map(data) -> Map.keys(data)
            _ -> []
          end

        Logger.warning(
          "Linear #{field} response missing expected comment shape; comment-body compaction skipped " <>
            "issue_identifier=#{inspect(issue_identifier(opts))} data_keys=#{inspect(data_keys)}"
        )

        response
    end
  end

  defp issue_identifier(opts) do
    case Keyword.get(opts, :issue) do
      %{identifier: identifier} when is_binary(identifier) -> identifier
      _ -> nil
    end
  end

  defp compact_comment_payload(comment) when is_map(comment) do
    comment
    |> Map.take(["id", "url"])
    |> maybe_put_body_length(comment)
  end

  defp maybe_put_body_length(compact, %{"body" => body}) when is_binary(body),
    do: Map.put(compact, "bodyLength", String.length(body))

  defp maybe_put_body_length(compact, _comment), do: compact

  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    Jason.encode!(payload, pretty: true)
  end

  defp encode_payload(payload), do: inspect(payload)

  defp tool_error_payload({:ticket_ledger, error}), do: %{"error" => error}

  defp tool_error_payload(:invalid_arguments) do
    %{
      "error" => %{
        "code" => "invalid_arguments",
        "message" => "Dynamic tools expect an object argument payload."
      }
    }
  end

  defp tool_error_payload(:scope_argument_rejected) do
    %{
      "error" => %{
        "code" => "scope_argument_rejected",
        "message" => "Dynamic Linear tools are scoped to the current issue; issue id arguments are not accepted."
      }
    }
  end

  defp tool_error_payload({:scope_argument_rejected, :github}) do
    %{
      "error" => %{
        "code" => "scope_argument_rejected",
        "message" => "Dynamic GitHub tools are scoped to the current workspace branch and configured origin; repo, remote, head, branch, and refspec arguments are not accepted."
      }
    }
  end

  defp tool_error_payload({:scope_argument_rejected, "linear_create_subissue"}) do
    %{
      "error" => %{
        "code" => "scope_argument_rejected",
        "message" =>
          "linear_create_subissue always creates a child of the current issue in its team and project, assigned to its assignee, in Backlog for a plan ticket and in Todo otherwise; team, project, parent, assignee, and state arguments are not accepted."
      }
    }
  end

  defp tool_error_payload({:unexpected_arguments, keys}) do
    %{
      "error" => %{
        "code" => "unexpected_arguments",
        "message" => "Unexpected argument(s): #{Enum.join(keys, ", ")}.",
        "arguments" => keys
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "review_verdict"}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "review_verdict records the reviewer's verdict; only a reviewer session may call it.",
        "tool" => "review_verdict"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "qa_verdict"}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "qa_verdict records the QA agent's verdict; only a QA session may call it.",
        "tool" => "qa_verdict"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, :read_only, tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "The reviewer tool scope is read-only; #{tool} is not available in this phase.",
        "tool" => tool,
        "scope" => "read_only"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, :qa, tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "The QA tool scope reads the issue and PR and attaches evidence files; #{tool} is not available. Report findings in your qa_verdict call instead.",
        "tool" => tool,
        "scope" => "qa"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "qa_android_" <> _rest = tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "#{tool} drives an Android app on Symphony's emulator for QA and is only available to the QA agent.",
        "tool" => tool
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "qa_" <> _rest = tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "#{tool} drives a macOS app for QA and is only available to the QA agent.",
        "tool" => tool
      }
    }
  end

  defp tool_error_payload({:invalid_review_verdict, reason}) do
    %{
      "error" => %{
        "code" => "invalid_review_verdict",
        "message" => "Symphony could not read the verdict, and recorded none of it: #{Verdict.describe_error(reason)} Fix it and call review_verdict again.",
        "valid_shape" => Verdict.tool_spec()["inputSchema"]
      }
    }
  end

  defp tool_error_payload(:review_verdict_unavailable) do
    %{
      "error" => %{
        "code" => "review_verdict_unavailable",
        "message" => "This session records no review verdict; end your turn with the verdict as your final message instead."
      }
    }
  end

  defp tool_error_payload({:invalid_qa_verdict, reason}) do
    %{
      "error" => %{
        "code" => "invalid_qa_verdict",
        "message" => "Symphony could not read the verdict, and recorded none of it: #{QaVerdict.describe_error(reason)} Fix it and call qa_verdict again.",
        "valid_shape" => QaVerdict.tool_spec()["inputSchema"]
      }
    }
  end

  defp tool_error_payload(:qa_verdict_unavailable) do
    %{
      "error" => %{
        "code" => "qa_verdict_unavailable",
        "message" => "This session records no QA verdict; end your turn with the verdict as your final message instead."
      }
    }
  end

  defp tool_error_payload({:qa_tool, code, message}) do
    %{"error" => %{"code" => code, "message" => message}}
  end

  defp tool_error_payload(:missing_linear_api_token) do
    %{
      "error" => %{
        "code" => "missing_linear_api_token",
        "message" => "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
      }
    }
  end

  defp tool_error_payload({:linear_api_status, status, body}) do
    %{
      "error" => %{
        "body" => body,
        "code" => "linear_api_status",
        "message" => "Linear GraphQL request failed with HTTP #{status}.",
        "status" => status
      }
    }
  end

  defp tool_error_payload({:linear_rate_limited, retry_ms}) do
    retry_at = retry_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    %{
      "error" => %{
        "code" => "linear_rate_limited",
        "message" => "Linear is rate-limiting Symphony; Linear calls are paused until #{retry_at}. Retry after that.",
        "retry_at" => retry_at
      }
    }
  end

  defp tool_error_payload({:linear_api_request, reason}) do
    %{
      "error" => %{
        "code" => "linear_api_request",
        "message" => "Linear GraphQL request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload({:state_not_found, available_states}) do
    %{
      "error" => %{
        "code" => "state_not_found",
        "message" => "Linear workflow state not found. Available states: #{Enum.join(available_states, ", ")}.",
        "available_states" => available_states
      }
    }
  end

  defp tool_error_payload({:duplicate_subissue, identifier}) do
    %{
      "error" => %{
        "code" => "duplicate_subissue",
        "message" => "This run already filed #{identifier} with this title under the current issue, so nothing was created.",
        "identifier" => identifier
      }
    }
  end

  defp tool_error_payload(:subissue_registry_unavailable) do
    %{
      "error" => %{
        "code" => "subissue_registry_unavailable",
        "message" => "Symphony has no per-run tool state for this session, so it cannot check for a duplicate sub-issue and refused to create the issue."
      }
    }
  end

  defp tool_error_payload({:child_state_not_found, state_name, available_states}) do
    %{
      "error" => %{
        "code" => "child_state_not_found",
        "message" => "The current issue's team has no #{state_name} state, so no sub-issue was created. Available states: #{Enum.join(available_states, ", ")}.",
        "available_states" => available_states
      }
    }
  end

  defp tool_error_payload({:split_link_failed, identifier, current, reason}) do
    %{
      "error" => %{
        "code" => "split_link_failed",
        "message" =>
          "Created #{identifier} in Todo, but could not store that #{current} depends on it, so #{current} would not wait for it. Call linear_add_blocked_by with #{identifier} to store it.",
        "identifier" => identifier,
        "blocked" => current,
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload({:backlog_state_not_found, available_states}) do
    %{
      "error" => %{
        "code" => "backlog_state_not_found",
        "message" => "The current issue's team has no Backlog state, so no sub-issue was created. Available states: #{Enum.join(available_states, ", ")}.",
        "available_states" => available_states
      }
    }
  end

  defp tool_error_payload({:project_update_cap_reached, cap}) do
    %{
      "error" => %{
        "code" => "project_update_cap_reached",
        "message" => "This run already posted #{cap} project update, the per-run limit. Edit the existing update in Linear instead.",
        "cap" => cap
      }
    }
  end

  defp tool_error_payload(:project_update_registry_unavailable) do
    %{
      "error" => %{
        "code" => "project_update_registry_unavailable",
        "message" => "Symphony has no per-run tool state for this session, so it cannot enforce the project update cap and refused to post."
      }
    }
  end

  defp tool_error_payload({:invalid_human_action, message}) do
    %{"error" => %{"code" => "invalid_human_action", "message" => "linear_request_human_action: " <> message}}
  end

  defp tool_error_payload({:invalid_human_action_withdrawal, message}) do
    %{"error" => %{"code" => "invalid_human_action_withdrawal", "message" => "linear_withdraw_human_action: " <> message}}
  end

  defp tool_error_payload({:human_action_cap_reached, cap}) do
    %{
      "error" => %{
        "code" => "human_action_cap_reached",
        "message" =>
          "This run already requested #{cap} human actions, the per-run limit, so this one was not asked. Symphony recorded it on the ticket's history, and a plan's Inbox shows it as not asked. Say in the review brief or the blocker comment which ones were not asked and why.",
        "cap" => cap
      }
    }
  end

  defp tool_error_payload(:human_actions_disabled) do
    %{
      "error" => %{
        "code" => "human_actions_disabled",
        "message" => "Human-action requests are turned off for this repository. Describe what the human must do in the blocker comment instead."
      }
    }
  end

  defp tool_error_payload(:issue_has_no_project) do
    %{"error" => %{"code" => "issue_has_no_project", "message" => "The current issue is not in a Linear project, so there is no project to post an update to."}}
  end

  defp tool_error_payload(:invalid_project_update_body) do
    %{"error" => %{"code" => "invalid_project_update_body", "message" => "linear_create_project_update requires a non-blank string `body`."}}
  end

  defp tool_error_payload(:invalid_project_update_health) do
    %{"error" => %{"code" => "invalid_project_update_health", "message" => "linear_create_project_update `health` must be onTrack, atRisk, or offTrack."}}
  end

  defp tool_error_payload(:invalid_document_title) do
    %{"error" => %{"code" => "invalid_document_title", "message" => "The document `title` must be a non-blank string of at most 120 characters."}}
  end

  defp tool_error_payload(:invalid_document_content) do
    %{"error" => %{"code" => "invalid_document_content", "message" => "The document `content` must be a non-blank string."}}
  end

  defp tool_error_payload(:invalid_document_id) do
    %{
      "error" => %{
        "code" => "invalid_document_id",
        "message" => "`document_id` must be the non-blank id of a document. Call linear_get_document without arguments to list the issue's documents."
      }
    }
  end

  defp tool_error_payload(:truncated_document_content) do
    %{
      "error" => %{
        "code" => "truncated_document_content",
        "message" =>
          "The content contains Symphony's `[... truncated by Symphony: ... exceeded N characters ...]` marker, so it was copied from a cut read and would delete the text past the cut. Nothing was changed."
      }
    }
  end

  defp tool_error_payload({:document_cap_reached, cap}) do
    %{
      "error" => %{
        "code" => "document_cap_reached",
        "message" => "This run already created #{cap} documents, the per-run limit. Edit an existing one with linear_update_document instead.",
        "cap" => cap
      }
    }
  end

  defp tool_error_payload(:document_registry_unavailable) do
    %{
      "error" => %{
        "code" => "document_registry_unavailable",
        "message" => "Symphony has no per-run tool state for this session, so it cannot enforce the document cap and refused to create the document."
      }
    }
  end

  defp tool_error_payload(:document_issue_has_no_project) do
    %{
      "error" => %{
        "code" => "issue_has_no_project",
        "message" =>
          "The current issue is not in a Linear project, and a Linear document lives in a project, so no document was created. " <>
            "Keep the artifact in a comment, or ask a person to add the issue to a project."
      }
    }
  end

  defp tool_error_payload({:document_not_owned_by_issue, document_id}) do
    %{
      "error" => %{
        "code" => "document_not_owned_by_issue",
        "message" =>
          "#{document_id} is not a document this issue's runs created, so it is not read or changed. " <>
            "Call linear_get_document without arguments to list the ones that are.",
        "document_id" => document_id
      }
    }
  end

  defp tool_error_payload({:document_attach_failed, document, reason}) do
    %{
      "error" => %{
        "code" => "document_attach_failed",
        "message" =>
          "Created the document, but could not attach it to the issue, so later runs cannot find or edit it. " <>
            "This run can still edit it; record its id and URL in the workpad, where later runs find it.",
        "document" => document,
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(:document_not_returned) do
    %{"error" => %{"code" => "document_not_returned", "message" => "Linear did not return the created document."}}
  end

  defp tool_error_payload({:invalid_walkthrough_proof, message}) do
    %{"error" => %{"code" => "invalid_walkthrough_proof", "message" => "linear_record_walkthrough_proofs: #{message}."}}
  end

  defp tool_error_payload(:invalid_summary_status) do
    %{"error" => %{"code" => "invalid_summary_status", "message" => "linear_update_issue_summary requires a non-blank one-line `status` of at most 300 characters."}}
  end

  defp tool_error_payload(:invalid_summary_changelog_entry) do
    %{
      "error" => %{
        "code" => "invalid_summary_changelog_entry",
        "message" => "linear_update_issue_summary requires a non-blank one-line `changelog_entry` of at most 300 characters."
      }
    }
  end

  defp tool_error_payload(:invalid_summary_links) do
    %{"error" => %{"code" => "invalid_summary_links", "message" => "`links` must be an object with an optional `review_brief` URL and an optional `artifacts` list."}}
  end

  defp tool_error_payload(:invalid_summary_artifacts) do
    %{
      "error" => %{
        "code" => "invalid_summary_artifacts",
        "message" => "`links.artifacts` must be a list of at most 20 objects, each with a non-blank `label` and a `url`."
      }
    }
  end

  defp tool_error_payload({:invalid_summary_url, url}) do
    %{"error" => %{"code" => "invalid_summary_url", "message" => "Every summary link must be an http(s) URL without spaces or parentheses.", "url" => url}}
  end

  defp tool_error_payload(:summary_block_unterminated) do
    %{
      "error" => %{
        "code" => "summary_block_unterminated",
        "message" =>
          "The description has the summary's start marker but not its end marker, so Symphony can't tell its block from a person's text and changed nothing. " <>
            "Note it in the workpad for a person to fix the description."
      }
    }
  end

  defp tool_error_payload(:document_not_found) do
    %{"error" => %{"code" => "document_not_found", "message" => "Linear has no such document; it may have been deleted."}}
  end

  defp tool_error_payload(:invalid_subissue_title) do
    %{"error" => %{"code" => "invalid_subissue_title", "message" => "linear_create_subissue requires a non-blank string `title`."}}
  end

  defp tool_error_payload(:invalid_subissue_description) do
    %{"error" => %{"code" => "invalid_subissue_description", "message" => "linear_create_subissue requires a string `description`."}}
  end

  defp tool_error_payload(:invalid_subissue_priority) do
    %{"error" => %{"code" => "invalid_subissue_priority", "message" => "linear_create_subissue `priority` must be an integer from 0 to 4."}}
  end

  defp tool_error_payload(:invalid_subissue_blocked_by) do
    %{"error" => %{"code" => "invalid_subissue_blocked_by", "message" => "linear_create_subissue `blocked_by` must be a list of issue identifiers."}}
  end

  defp tool_error_payload({:blocked_by_not_sibling, unknown, siblings}) do
    %{
      "error" => %{
        "code" => "blocked_by_not_sibling",
        "message" => "linear_create_subissue `blocked_by` only accepts sub-issues of the current issue. Not a sub-issue: #{Enum.join(unknown, ", ")}. Nothing was created.",
        "unknown" => unknown,
        "sub_issues" => siblings
      }
    }
  end

  defp tool_error_payload({:blocked_by_relation_failed, identifier, blocker, reason}) do
    %{
      "error" => %{
        "code" => "blocked_by_relation_failed",
        "message" =>
          "Created #{identifier}, but could not store that it depends on #{blocker}, so it and any later `blocked_by` dependencies are missing. Retry them with linear_update_subissue while it is in Backlog, or record them in the workpad: a person adds a blocker from the ticket page in the Director.",
        "identifier" => identifier,
        "blocker" => blocker,
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(:invalid_comment_parent) do
    %{"error" => %{"code" => "invalid_comment_parent", "message" => "linear_add_comment `parent_id` must be the non-blank id of a comment on the current issue."}}
  end

  defp tool_error_payload(:invalid_subissue_identifier) do
    %{"error" => %{"code" => "invalid_subissue_identifier", "message" => "linear_update_subissue requires `identifier`, a sub-issue identifier such as TP-12."}}
  end

  defp tool_error_payload(:invalid_subissue_cancel_reason) do
    %{"error" => %{"code" => "invalid_subissue_cancel_reason", "message" => "linear_update_subissue `cancel_reason` must be a non-blank string."}}
  end

  defp tool_error_payload(:invalid_subissue_update) do
    %{
      "error" => %{
        "code" => "invalid_subissue_update",
        "message" => "linear_update_subissue needs `blocked_by` to change, or `cancel_reason` alone to cancel. Nothing was changed."
      }
    }
  end

  defp tool_error_payload({:not_a_subissue, identifier, sub_issues}) do
    %{
      "error" => %{
        "code" => "not_a_subissue",
        "message" => "#{identifier} is not a sub-issue of the current issue. Nothing was changed.",
        "sub_issues" => sub_issues
      }
    }
  end

  defp tool_error_payload({:subissue_not_in_backlog, identifier, state}) do
    %{
      "error" => %{
        "code" => "subissue_not_in_backlog",
        "message" => "#{identifier} is in #{state || "an unknown state"}, not Backlog: the plan's approval or a person's Move to… promoted it, so it is left as it is. Nothing was changed.",
        "state" => state
      }
    }
  end

  defp tool_error_payload({:canceled_state_not_found, states}) do
    %{
      "error" => %{
        "code" => "canceled_state_not_found",
        "message" => "The team has no Canceled state to move the sub-issue to. Nothing was changed.",
        "states" => states
      }
    }
  end

  defp tool_error_payload({:subissue_blocked_by_not_sibling, unknown, siblings}) do
    %{
      "error" => %{
        "code" => "blocked_by_not_sibling",
        "message" => "linear_update_subissue `blocked_by` only accepts other sub-issues of the current issue. Not one: #{Enum.join(unknown, ", ")}. Nothing was changed.",
        "unknown" => unknown,
        "sub_issues" => siblings
      }
    }
  end

  defp tool_error_payload({:subissue_blocked_by_failed, identifier, blocker, reason}) do
    %{
      "error" => %{
        "code" => "blocked_by_relation_failed",
        "message" => "Could not store that #{identifier} depends on #{blocker}; it and any later `blocked_by` changes are missing. Retry, or record them in the workpad for a human to make.",
        "identifier" => identifier,
        "blocker" => blocker,
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(:invalid_add_blocked_by) do
    %{"error" => %{"code" => "invalid_add_blocked_by", "message" => "linear_add_blocked_by requires `blocked_by`, a non-empty list of issue identifiers."}}
  end

  defp tool_error_payload({:blocked_by_not_found, unknown}) do
    %{
      "error" => %{
        "code" => "blocked_by_not_found",
        "message" => "linear_add_blocked_by could not find #{Enum.join(unknown, ", ")} among the tickets Symphony tracks. Nothing was stored.",
        "unknown" => unknown
      }
    }
  end

  defp tool_error_payload({:blocked_by_self, identifier}) do
    %{"error" => %{"code" => "blocked_by_self", "message" => "linear_add_blocked_by cannot mark #{identifier}, the current issue, as its own blocker. Nothing was stored."}}
  end

  defp tool_error_payload({:add_blocked_by_failed, blocker, reason}) do
    %{
      "error" => %{
        "code" => "add_blocked_by_failed",
        "message" =>
          "Could not store that the current issue depends on #{blocker}; it and any later `blocked_by` dependencies are missing. Retry, or record them in the workpad: a person adds a blocker from the ticket page in the Director.",
        "blocker" => blocker,
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(:invalid_related_issue_identifier) do
    %{
      "error" => %{
        "code" => "invalid_related_issue_identifier",
        "message" => "linear_get_related_issues `identifier` must be an issue identifier such as TP-12. Call it without arguments to list the issues it can read."
      }
    }
  end

  defp tool_error_payload(:invalid_limit) do
    %{"error" => %{"code" => "invalid_limit", "message" => "The comment limit must be a positive integer."}}
  end

  defp tool_error_payload({:issue_outside_family, identifier, related_issues}) do
    %{
      "error" => %{
        "code" => "issue_outside_family",
        "message" =>
          "#{identifier} is not the parent, a sibling, a sub-issue or a blocker of the current issue, so linear_get_related_issues does not read it. It reads only the issues listed in `related_issues`.",
        "related_issues" => related_issues
      }
    }
  end

  defp tool_error_payload(:subissue_not_returned) do
    %{"error" => %{"code" => "subissue_not_returned", "message" => "Linear did not return the created sub-issue."}}
  end

  defp tool_error_payload({:linear_mutation_failed, field, body}) do
    %{
      "error" => %{
        "code" => "linear_mutation_failed",
        "message" => "Linear `#{field}` mutation reported success=false.",
        "field" => field,
        "body" => body
      }
    }
  end

  defp tool_error_payload({:public_upload_denied_sensitive_filename, basename}) do
    %{
      "error" => %{
        "code" => "public_upload_denied_sensitive_filename",
        "message" => "Refused public Linear upload for sensitive filename #{inspect(basename)}. Attach privately or choose a non-sensitive artifact.",
        "filename" => basename
      }
    }
  end

  defp tool_error_payload({:private_upload_denied_sensitive_filename, basename}) do
    %{
      "error" => %{
        "code" => "private_upload_denied_sensitive_filename",
        "message" => "Refused private Linear upload for sensitive filename #{inspect(basename)}. Choose a non-sensitive artifact.",
        "filename" => basename
      }
    }
  end

  defp tool_error_payload({:public_extension_not_allowed, extension}) do
    %{
      "error" => %{
        "code" => "public_extension_not_allowed",
        "message" => "Refused public Linear upload for extension #{inspect(extension)}. Public uploads are restricted to configured image/PDF extensions by default.",
        "extension" => extension
      }
    }
  end

  defp tool_error_payload({:file_upload_too_large, details}) do
    %{
      "error" => %{
        "code" => "file_upload_too_large",
        "message" => "Linear file upload is too large for the selected visibility. Actual bytes: #{details.actual_bytes}; limit: #{details.max_bytes}.",
        "actual_bytes" => details.actual_bytes,
        "max_bytes" => details.max_bytes,
        "make_public" => details.make_public
      }
    }
  end

  defp tool_error_payload(:missing_github_origin_repo) do
    %{
      "error" => %{
        "code" => "missing_github_origin_repo",
        "message" => "Symphony could not resolve the configured origin GitHub repo for this workspace."
      }
    }
  end

  defp tool_error_payload(:missing_workspace) do
    %{
      "error" => %{
        "code" => "missing_workspace",
        "message" => "Symphony could not resolve the current workspace for this dynamic tool call."
      }
    }
  end

  defp tool_error_payload(:workspace_not_found) do
    %{
      "error" => %{
        "code" => "workspace_not_found",
        "message" => "The current workspace path does not exist."
      }
    }
  end

  defp tool_error_payload(:missing_current_branch) do
    %{
      "error" => %{
        "code" => "missing_current_branch",
        "message" => "Symphony could not resolve the current git branch for this workspace."
      }
    }
  end

  defp tool_error_payload({:unsupported_for_ssh_worker, :github_push_branch}) do
    %{
      "error" => %{
        "code" => "unsupported_for_ssh_worker",
        "message" => "github_push_branch is not supported for SSH worker sessions. Symphony brokers GitHub PR API operations only; git push must use a separate secure push path."
      }
    }
  end

  defp tool_error_payload({:unsupported_for_ssh_worker, :github_fetch_origin}) do
    %{
      "error" => %{
        "code" => "unsupported_for_ssh_worker",
        "message" => "github_fetch_origin is not supported for SSH worker sessions. Symphony only brokers local workspace fetches through this tool."
      }
    }
  end

  defp tool_error_payload({:unsupported_for_ssh_worker, :github_sync_base}) do
    %{
      "error" => %{
        "code" => "unsupported_for_ssh_worker",
        "message" => "github_sync_base is not supported for SSH worker sessions. Symphony only merges in local workspaces through this tool."
      }
    }
  end

  defp tool_error_payload({:base_branch_not_found, base_ref}) do
    %{
      "error" => %{
        "code" => "base_branch_not_found",
        "message" => "The origin remote has no branch for #{base_ref}, the repository's base branch, so there is nothing to merge.",
        "base" => base_ref
      }
    }
  end

  defp tool_error_payload(:merge_in_progress) do
    %{
      "error" => %{
        "code" => "merge_in_progress",
        "message" => "A merge is already in progress in this workspace. Resolve and commit it (`git commit --no-edit`) before syncing again."
      }
    }
  end

  defp tool_error_payload({:protected_paths_changed, files}) do
    %{
      "error" => %{
        "code" => "protected_paths_changed",
        "message" =>
          "Refused: this branch changes write-protected files itself: #{Enum.join(files, ", ")}. An agent must not change its own " <>
            "instructions or workflow files. Drop those changes from the branch, and file a follow-up with linear_create_subissue for a person to make them.",
        "files" => files
      }
    }
  end

  defp tool_error_payload({:git_merge_failed, status, output}) do
    %{
      "error" => %{
        "code" => "git_merge_failed",
        "message" => "git merge failed and left no merge in progress. Read the output, fix the cause (for example commit or discard local changes it names), then try again.",
        "status" => status,
        "output" => output
      }
    }
  end

  defp tool_error_payload({:git_fetch_failed, status, output}) do
    %{
      "error" => %{
        "code" => "git_fetch_failed",
        "message" => "git fetch origin failed.",
        "status" => status,
        "output" => output
      }
    }
  end

  defp tool_error_payload({:push_check_required, reason, %{"command" => command, "result_file" => result_file, "head" => head} = details}) do
    found =
      case reason do
        :missing -> "There is no `#{result_file}`."
        :stale -> "`#{result_file}` holds the result for #{short_sha(details["recorded_head"])}, not for this commit."
        :invalid -> "`#{result_file}` is not a push check result."
      end

    %{
      "error" => %{
        "code" => "push_check_required",
        "message" =>
          "Push refused: this push changes files the repository's push check covers, and the check has not passed for " <>
            "#{short_sha(head)}. #{found} Commit your work, run `#{command}` in your shell (it runs the checks in your " <>
            "sandbox and records the result), fix anything it reports, then call github_push_branch again.",
        "command" => command,
        "result_file" => result_file,
        "head" => head
      }
    }
  end

  defp tool_error_payload({:push_check_failed, %{"command" => command, "result_file" => result_file, "head" => head, "output" => output}}) do
    %{
      "error" => %{
        "code" => "push_check_failed",
        "message" =>
          "Push refused: the repository's push check failed for #{short_sha(head)}:\n#{output}\n" <>
            "Run `#{command}` in your shell to see each check's output. Fix what it names, commit, run the " <>
            "command again, then call github_push_branch again.",
        "command" => command,
        "result_file" => result_file,
        "head" => head
      }
    }
  end

  defp tool_error_payload({:issue_not_in_merging_state, state_name}) do
    %{
      "error" => %{
        "code" => "issue_not_in_merging_state",
        "message" =>
          "github_merge_pull_request only merges once the issue is in `Merging`. The issue is in #{inspect(state_name)}; do not move it yourself to get past this. " <>
            "A person approves the merge in the Director: Decide on the merge Question (manual review), or Move to… Merging."
      }
    }
  end

  defp tool_error_payload({:merging_requires_human_approval, state_name}) do
    %{
      "error" => %{
        "code" => "merging_requires_human_approval",
        "message" =>
          "linear_update_state cannot move the issue to #{inspect(state_name)}. Moving an issue to `Merging` approves its merge, which only a person does, " <>
            "in the Director: Decide on the merge Question (manual review), or Move to… Merging."
      }
    }
  end

  defp tool_error_payload({:restart_requires_human_approval, state_name}) do
    %{
      "error" => %{
        "code" => "restart_requires_human_approval",
        "message" =>
          "linear_update_state cannot move the issue to #{inspect(state_name)}. On this repo that phase's work " <>
            "is on a pull request, so entering `In Progress` means the Director app's Restart — which closes the " <>
            "pull request, starts a fresh branch from main and supersedes the workpad. A human has to do it."
      }
    }
  end

  defp tool_error_payload({:retired_state, state_name}) do
    %{
      "error" => %{
        "code" => "retired_state",
        "message" =>
          "linear_update_state cannot move the issue to #{inspect(state_name)}: that state is retired. " <>
            "A PR hands off to Code Review when it is pushed; leave the state as it is."
      }
    }
  end

  defp tool_error_payload({:waiting_on_sub_issues_state_requires_human_approval, state_name}) do
    %{
      "error" => %{
        "code" => "waiting_on_sub_issues_state_requires_human_approval",
        "message" =>
          "linear_update_state cannot move the issue to #{inspect(state_name)}. Moving a plan parent there " <>
            "approves its plan and promotes its sub-tickets, so a human does it; hand the plan over to `Plan Review` instead."
      }
    }
  end

  defp tool_error_payload({:code_review_requires_handoff_signal, state_name}) do
    %{
      "error" => %{
        "code" => "code_review_requires_handoff_signal",
        "message" =>
          "linear_update_state cannot move the issue to #{inspect(state_name)}. Entering #{inspect(state_name)} is the " <>
            "handoff signal's job: push the branch or open the pull request, and Symphony moves the issue there; do not name the state."
      }
    }
  end

  defp tool_error_payload({:plan_review_requires_handoff_signal, state_name}) do
    %{
      "error" => %{
        "code" => "plan_review_requires_handoff_signal",
        "message" =>
          "linear_update_state cannot move the issue to #{inspect(state_name)}. Only a plan parent's " <>
            "handoff enters #{inspect(state_name)}: this issue is not a plan parent, so it hands its work over with " <>
            "its pushed PR instead."
      }
    }
  end

  defp tool_error_payload({:pull_request_not_open, state}) do
    %{
      "error" => %{
        "code" => "pull_request_not_open",
        "message" => "The pull request for the current workspace branch is #{inspect(state)}, so it cannot be merged."
      }
    }
  end

  defp tool_error_payload({:pull_request_not_recorded, pr_url, reason}) do
    %{
      "error" => %{
        "code" => "pull_request_not_recorded",
        "message" =>
          "The pull request #{pr_url} is open on GitHub, but Symphony could not record it on the ticket (#{inspect(reason)}), " <>
            "so the ticket is not handed off. Do not report a handoff: say in the workpad that it was not recorded, with this reason.",
        "url" => pr_url,
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload({:handoff_not_recorded, details, reason}) do
    %{
      "error" => %{
        "code" => "handoff_not_recorded",
        "message" =>
          "The push or pull request went to GitHub, but Symphony could not store the handoff (#{inspect(reason)}), " <>
            "so the ticket is not handed off. Do not report a handoff: say in the workpad that it was not stored, with this reason.",
        "details" => Map.new(details, fn {key, value} -> {to_string(key), value} end),
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload({:plan_checks_open, ids}) do
    %{
      "error" => %{
        "code" => "plan_checks_open",
        "message" =>
          "Checks of the ticket's plan are still open (#{Enum.join(ids, ", ")}), so the pull request does not merge yet. " <>
            "Prove each one (a check the pull request's own CI run proves: `ticket_record` `check.proved` with `by: ci`) and end the turn: Symphony merges it once they are proved."
      }
    }
  end

  defp tool_error_payload({:checks_not_passing, outcome}) do
    %{
      "error" => %{
        "code" => "checks_not_passing",
        "message" => "Pull request checks are not all passing yet. Wait for pending checks to finish or fix the failures, then merge.",
        "reason" => inspect(outcome)
      }
    }
  end

  defp tool_error_payload(:no_failed_github_actions_run) do
    %{
      "error" => %{
        "code" => "no_failed_github_actions_run",
        "message" => "No failed GitHub Actions run with a log was found for the current pull request."
      }
    }
  end

  defp tool_error_payload({kind, id, repo}) when kind in [:run_not_in_repo, :job_not_in_repo] do
    what = if kind == :run_not_in_repo, do: "Workflow run", else: "Job"
    %{"error" => %{"code" => Atom.to_string(kind), "message" => "#{what} #{id} is not in #{repo}, this run's repository; github_ci_log reads no other."}}
  end

  defp tool_error_payload({:job_not_failed, id, conclusion}) do
    %{"error" => %{"code" => "job_not_failed", "message" => "Job #{id} did not fail (#{conclusion || "no conclusion yet"}). Pass failed_only: false to read it anyway."}}
  end

  defp tool_error_payload({:no_failed_jobs, target}) do
    %{"error" => %{"code" => "no_failed_jobs", "message" => "No failed GitHub Actions job to read for #{inspect(target)}. Pass failed_only: false to read every job."}}
  end

  defp tool_error_payload(reason) when reason in [:missing_ci_log_target, :ambiguous_ci_log_target, :invalid_ci_log_target] do
    %{"error" => %{"code" => Atom.to_string(reason), "message" => "github_ci_log needs exactly one of run_id, job_id or pr_number, a positive number."}}
  end

  defp tool_error_payload(:invalid_failed_only) do
    %{"error" => %{"code" => "invalid_failed_only", "message" => "github_ci_log `failed_only` must be true or false."}}
  end

  defp tool_error_payload(:invalid_failed_run_log_max_bytes) do
    %{
      "error" => %{
        "code" => "invalid_failed_run_log_max_bytes",
        "message" => "github.failed_run_log_max_bytes must be a positive integer."
      }
    }
  end

  defp tool_error_payload(:ruling_comment_body) do
    %{
      "error" => %{
        "code" => "ruling_comment_body",
        "message" =>
          "A comment opening with `Decision:` or `Ruling:` is a person's ruling, which Symphony writes into the ticket's Decisions section, so an agent may not post one. Reword the opening, or ask the person with `linear_request_human_action`."
      }
    }
  end

  defp tool_error_payload(:path_unlock_grant_text) do
    %{
      "error" => %{
        "code" => "path_unlock_grant_text",
        "message" =>
          "The text says to unlock an agent-protected path for a ticket. Only a person grants that, in a decision Symphony records on the ticket, so an agent may not write it. Reword it, or ask the person with `linear_request_human_action`."
      }
    }
  end

  defp tool_error_payload(:path_unlock_answer) do
    %{
      "error" => %{
        "code" => "path_unlock_answer",
        "message" =>
          "That comment is a decision request whose options unlock agent-protected paths. Only a person answers it: a reply from you would read as their pick and grant the paths. Leave the answer to the person."
      }
    }
  end

  defp tool_error_payload(:truncated_comment_body) do
    %{
      "error" => %{
        "code" => "truncated_comment_body",
        "message" =>
          "The comment body contains Symphony's `[... truncated by Symphony: ... exceeded N characters ...]` marker, so it was copied from a cut read and would delete the text past the cut. Read the comment again with `linear_get_comments` and send its full text."
      }
    }
  end

  defp tool_error_payload(:invalid_comment_id) do
    %{
      "error" => %{
        "code" => "invalid_comment_id",
        "message" => "github_reply_to_review_comment requires a non-blank inline review comment id (integer or numeric string)."
      }
    }
  end

  defp tool_error_payload({:pr_links_other_issues, identifiers}) do
    %{
      "error" => %{
        "code" => "pr_links_other_issues",
        "message" =>
          "Linear links a pull request to every issue its title names, or its body names after a linking word " <>
            "(Closes, Fixes, Resolves, Completes, Part of, Related to, Contributes to, Ref, Towards), and moves that issue " <>
            "along with the PR. A PR may link only this run's issue. Take #{Enum.join(identifiers, ", ")} out of the title, " <>
            "and name it in the body without a linking word, for example `See #{hd(identifiers)}`.",
        "issues" => identifiers
      }
    }
  end

  defp tool_error_payload(:invalid_body) do
    %{
      "error" => %{
        "code" => "invalid_body",
        "message" => "Dynamic GitHub tools require a string `body` argument."
      }
    }
  end

  defp tool_error_payload(:invalid_reply_payload) do
    %{
      "error" => %{
        "code" => "invalid_reply_payload",
        "message" => "GitHub did not return a JSON object payload for the inline-comment reply."
      }
    }
  end

  defp tool_error_payload({:invalid_reply_payload, message}) do
    %{
      "error" => %{
        "code" => "invalid_reply_payload",
        "message" => "GitHub returned an invalid JSON payload for the inline-comment reply: #{message}."
      }
    }
  end

  defp tool_error_payload(reason) do
    %{
      "error" => %{
        "code" => inspect(reason),
        "message" => "Dynamic tool execution failed.",
        "reason" => inspect(reason)
      }
    }
  end

  defp short_sha(sha), do: String.slice(sha, 0, 12)
end
