defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{
    AddedSecrets,
    ArgumentShape,
    CodeLookup,
    FailureAnswer,
    GitHub,
    Linear,
    ListTests,
    ManifestCheck,
    ManifestWriteEntry,
    RunChecks,
    RunEndToEndTests,
    RunTests,
    Services,
    TicketLedger
  }

  alias SymphonyElixir.AgentTools.Infrastructure, as: InfrastructureTools
  alias SymphonyElixir.AuditLog
  alias SymphonyElixir.GitHub.{CiLog, CiRuns}
  alias SymphonyElixir.Linear.Usage, as: LinearUsage
  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.QaAgent.Verdict, as: QaVerdict
  alias SymphonyElixir.ReviewAgent.Verdict
  alias SymphonyElixir.TicketItems
  alias SymphonyElixir.ToolNames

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
      "name" => "linear_update_state",
      "description" =>
        "Move the current Linear issue to a state in its team's workflow. Moving it to Merging is refused: only a human can approve a merge. A retired state (Auto Review, In Review, Human Review, Plan Review) is refused, and so are Code Review, QA and Epic Review, which only the machine enters. Asking for Backlog while the issue is In Progress or Rework sets a Blocked hold instead of moving it.",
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
      "name" => "linear_write_review_brief",
      "description" =>
        "Write the ticket's review brief, the one comment that tells a person what to review. The first call creates the comment; every later call, from any run of the ticket, " <>
          "edits that same comment in place, so pass the whole brief each time. Symphony keeps which comment it is and points the review brief link of the issue's summary block at it. " <>
          "Returns the comment's `url` and `result`: `created` or `edited`, or `kept` when Linear could not be reached and Symphony writes the brief there later.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["body"],
        "properties" => %{
          "body" => %{"type" => "string", "description" => "The whole brief, in the format of the `Review brief` section of your instructions."}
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
        "Create a child ticket of the current issue. Symphony creates it in its own record at once, with a Symphony identifier, and creates its Linear issue afterwards, in the current issue's team and project and assigned to its assignee: the answer names the new identifier, and its URL stays empty until the Linear issue exists. It lands in Todo whatever ticket files it. The current issue is marked blocked by it, so the new ticket lands first and the current one continues once it is done. Without `priority` it inherits the current issue's. Pass `blocked_by` with the identifiers of earlier sibling sub-issues it depends on: Symphony stores each as a dependency with the new ticket, and holds it until they are done. A title this run already filed under the current issue is refused.",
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
          "Edit an existing one with {{tool:linear_update_document}} rather than creating a second. At most 10 per run; an issue outside a project is refused.",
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
        "Replace the content, and the title when given, of a document this issue's runs created with {{tool:linear_create_document}}. " <>
          "Send the whole new content: it replaces the old. Any other document is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["document_id", "content"],
        "properties" => %{
          "document_id" => %{"type" => "string", "description" => "Id of the document, as {{tool:linear_create_document}} or {{tool:linear_get_document}} returned it."},
          "content" => %{"type" => "string", "description" => "The document's whole new markdown content."},
          "title" => %{"type" => "string", "maxLength" => 120, "description" => "New title without the issue identifier, which Symphony keeps."}
        }
      }
    },
    %{
      "name" => "linear_get_document",
      "description" =>
        "Without arguments, list the documents this issue's runs created with {{tool:linear_create_document}} (id, title, url). " <>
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
          "a one-line status, the artifacts and a changelog; Symphony fills in the link to the review brief. Each call replaces the status and artifacts and adds one dated changelog entry on top; " <>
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
          "on the ticket's history with `proof` (the step and its tests; a later proof of a step replaces an earlier one), and the description is left as it is. " <>
          "A proof is the test, or the several tests, that prove the step or check together: give each in `tests`, by its `file` and its `name`, never a check's name. " <>
          "The proof is complete once recorded, and CI runs the tests and gates the merge. " <>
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
              "required" => ["step"],
              "properties" => %{
                "step" => %{
                  "type" => ["integer", "string"],
                  "description" => "The walkthrough step's number. On a ticket with a plan, the id of the check the test proves (`c1`)."
                },
                "tests" => %{
                  "type" => "array",
                  "minItems" => 1,
                  "maxItems" => 20,
                  "description" => "Every test that proves it. It counts while the checkout holds each of them.",
                  "items" => %{
                    "type" => "object",
                    "additionalProperties" => false,
                    "required" => ["file"],
                    "properties" => %{
                      "file" => %{"type" => "string", "description" => "The test's file, from the repository's root (`test/x_test.exs`)."},
                      "name" => %{
                        "type" => "string",
                        "description" => "The test's name as `{{tool:list_tests}}` gives it, whatever characters it holds. Leave it out when the whole file is the proof."
                      }
                    }
                  }
                },
                "test" => %{
                  "type" => "string",
                  "description" =>
                    "One test as a text, in place of `tests`; a check's needs its file. The test as the code or `mix test` names it: a test file (`test/symphony_elixir/walkthrough_test.exs`), a test or scenario name " <>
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
        "Ask a person for a decision only they can make on the current issue: a product call, a missing secret or permission (add it, or drop what needs it), an account to set up. Every question a person is asked goes through this tool, including a rework that failed the same way twice. Give one question and 2 to 4 options, each with what it does, one of them recommended; a request without options is refused. Never ask a person to run a check: a check an agent can't run (launching the app, a host crash check, a check on a device) belongs to CI or a QA playbook, and a manual check that could be a test becomes a test. It leaves the issue in its phase on a Needs Decision hold, where the person finds it, and Symphony lists the decision in a Linear project update until the person answers it. It adds no label itself. Never put a secret value in any field. A request with the same title that is still open is not posted again, and one a person already answered (a decision recorded on the ticket) is not raised again: the result carries the recorded answer, which you apply. Before asking about slow or stuck CI, compute the job's age from the API's UTC timestamps against the current UTC time (`date -u`), never local time; under 30 minutes old, wait for the CI poller's re-run instead. To change an agent-protected file, ask with an option whose `unlocks` names it: the person's pick grants it, and they never type a path. Record what a later run needs in a `note` with `{{tool:ticket_record}}` first: the hold ends your run shortly after. A run may raise at most 5 requests. " <>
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
                    "pause" => %{
                      "type" => "boolean",
                      "description" =>
                        "True when picking this option pauses the ticket: Symphony stops this run itself, as the Director's Stop does, keeping its workspace, and the ticket waits until the Director unblocks it. Use it for the option that stops work, labelled `Pause the ticket`. A run cannot close, cancel or end its ticket or itself: offer no such option."
                    },
                    "waives" => %{
                      "type" => "array",
                      "items" => %{"type" => "string"},
                      "description" =>
                        "The ids of the open checks of the ticket's plan this option waives, e.g. `[\"c2\"]`: the person's pick records each one as waived by them, an outcome included, and the handoff stops waiting on it."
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
      "description" =>
        "Read this run's pull request, the current workspace branch's: its title, description (`body`), state, URL and branches. A branch with no pull request yet answers `pull_request: null`.",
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
      "description" =>
        "Read status checks for the pull request for the current workspace branch. One with a `runner_failure` failed for Symphony's own runner, not for the code: there is nothing to fix, and it runs again without you.",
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
      "description" =>
        "The same read as {{tool:github_ci_log}}, for the latest failing GitHub Actions run among the checks of the current pull request, so you need not know its run_id. Its answer names the attempt read.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "attempt" => %{"type" => ["integer", "string"], "description" => "The run's attempt to read; without it, the newest that failed."}
        }
      }
    },
    %{
      "name" => "github_ci_log",
      "description" =>
        "Read the log of a failed GitHub Actions job in this run's repository, to name a red check's cause instead of guessing it from the job's name. " <>
          "Pass one of run_id (a workflow run: its failed jobs), job_id (one job) or pr_number (the failed checks of a pull request). " <>
          "A run that was run again has several attempts: attempt names the one to read. Without it you get the newest attempt that failed, and the answer names it and the others. A job_id is one attempt's job. " <>
          "Each job comes with its failed steps, its annotations and its failed steps' own log (at most #{CiLog.job_limit()} jobs). The log is whole when it is at most #{CiLog.default_line_limit()} lines and the answer at most #{CiLog.answer_chars()} characters; " <>
          "a longer one is cut to its end, and the job's `rest` says how to read the other lines, with job_id and from_line. When a failed step's lines cannot be separated from the job's log, the job's notice says so, names the step, and its log is the whole job's (log_of: job). " <>
          "A job that ran on one of Symphony's own runners says so in `runner`: what it shares with other jobs, how full its Docker disk got, and whether it failed for the runner. " <>
          "failed_only (default true) refuses a job that did not fail; false reads every job and step. Symphony asks GitHub, so you need no token. " <>
          "A run, job or pull request of another repository is refused.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "run_id" => %{"type" => ["integer", "string"], "description" => "A workflow run id, as in .../actions/runs/<run_id>."},
          "job_id" => %{"type" => ["integer", "string"], "description" => "A job id, as in .../actions/runs/<run_id>/job/<job_id>."},
          "pr_number" => %{"type" => ["integer", "string"], "description" => "A pull request number in this repository."},
          "attempt" => %{"type" => ["integer", "string"], "description" => "With run_id: the attempt to read, as in .../actions/runs/<run_id>/attempts/<attempt>."},
          "from_line" => %{"type" => ["integer", "string"], "description" => "With job_id: read the log from this line on, in place of its end. Lines count from 1."},
          "failed_only" => %{"type" => "boolean", "description" => "Only failed jobs and their failed steps (default true)."}
        }
      }
    },
    %{
      "name" => "github_ci_runs",
      "description" =>
        "Read the GitHub Actions workflow runs of this run's repository, on any branch, main included. It only reads. " <>
          "With no run_id or artifact_id it lists runs, newest first, each with its result, how many attempts it has and what the earlier ones came to; filter them by workflow, on_branch, commit and result. " <>
          "With run_id it returns that run's attempts (or the one `attempt` names), the jobs of each with their failed steps ({{tool:github_ci_log}} reads a job's log by its job_id) and its artifacts. " <>
          "With artifact_id it returns the artifact's text files, the last lines of each, and names the ones left out for size; pass `file` to read one alone.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "workflow" => %{"type" => ["integer", "string"], "description" => "A workflow's name, file (release.yml) or id."},
          "on_branch" => %{"type" => "string", "description" => "The branch the runs ran on, such as main."},
          "commit" => %{"type" => "string", "description" => "A commit id the runs ran on, whole or short."},
          "result" => %{"type" => "string", "enum" => CiRuns.results(), "description" => "Only runs with this result."},
          "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => CiRuns.max_runs(), "description" => "How many runs to list (default 10)."},
          "run_id" => %{"type" => ["integer", "string"], "description" => "One workflow run, as in .../actions/runs/<run_id>."},
          "attempt" => %{"type" => ["integer", "string"], "description" => "With run_id: only this attempt of the run."},
          "artifact_id" => %{"type" => ["integer", "string"], "description" => "One artifact, by the id its run lists."},
          "file" => %{"type" => "string", "description" => "With artifact_id: the one file of the artifact to read."}
        }
      }
    }
  ]

  # The ticket's own history (`SymphonyElixir.AgentTools.TicketLedger`), offered in every scope.
  @ticket_tool_schemas TicketLedger.tool_specs()
  @ticket_tools MapSet.new(@ticket_tool_schemas, & &1["name"])
  @tool_schemas @tool_schemas ++ @ticket_tool_schemas

  # Runs the repository's tests (`SymphonyElixir.AgentTools.RunTests`), lists those of its test files
  # (`SymphonyElixir.AgentTools.ListTests`) and formats and checks the
  # changed files (`SymphonyElixir.AgentTools.RunChecks`), and runs some tests of a product's
  # end-to-end suite on the host's desktop (`SymphonyElixir.AgentTools.RunEndToEndTests`): a coding
  # run's tools, never the reviewer's or QA's.
  @tool_schemas @tool_schemas ++
                  [RunTests.tool_spec(), ListTests.tool_spec(), RunChecks.tool_spec(), RunEndToEndTests.tool_spec()]

  # Reads the workspace's repository manifest as Symphony does, and the manifest's format
  # (`SymphonyElixir.AgentTools.ManifestCheck`): a read tool, so every run kind has it.
  @tool_schemas @tool_schemas ++ [ManifestCheck.tool_spec()]

  # Adds or replaces an entry of that manifest (`SymphonyElixir.AgentTools.ManifestWriteEntry`): a coding
  # run's tool, never the reviewer's, the Conductor's or QA's, since it writes in the workspace.
  @tool_schemas @tool_schemas ++ [ManifestWriteEntry.tool_spec()]

  # The infrastructure module's tools (`SymphonyElixir.AgentTools.Infrastructure`), scoped to the
  # repository of the run's ticket: a coding run's tools, never the reviewer's, the Conductor's or QA's,
  # since one of them saves.
  @tool_schemas @tool_schemas ++ InfrastructureTools.tool_specs()

  # The Conductor's look at the code (`SymphonyElixir.AgentTools.CodeLookup`), listed and allowed
  # only in the `:conductor` scope: every other run reads its workspace with its own tools.
  @code_lookup_schemas CodeLookup.tool_specs()
  @code_lookup_tools Enum.map(@code_lookup_schemas, & &1["name"])

  # The Conductor's read of its ticket's services (`SymphonyElixir.AgentTools.Services`), listed and
  # allowed only in the `:conductor` scope: a run on a host reads its own with the runner's tool.
  @services_schema Services.tool_spec()
  @services_tool @services_schema["name"]

  @tool_names Enum.map(@tool_schemas, & &1["name"])
  @invalid_tool_names Enum.reject(@tool_names, fn name -> Regex.match?(~r/^[a-zA-Z0-9_-]+$/, name) end)

  if @invalid_tool_names != [] do
    raise ArgumentError, "dynamic tool names must match ^[a-zA-Z0-9_-]+$: #{inspect(@invalid_tool_names)}"
  end

  @allowed_arguments %{
    "linear_update_state" => ["state_name_or_id"],
    "linear_add_comment" => ["body", "parent_id"],
    "linear_write_review_brief" => ["body"],
    "linear_update_comment" => ["comment_id", "body"],
    "linear_delete_comment" => ["comment_id"],
    "linear_attach_url" => ["url", "title"],
    "linear_attach_file" => ["local_path", "title", "make_public"],
    "linear_create_subissue" => ["title", "description", "priority", "blocked_by"],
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
    "github_get_failed_run_log" => ["attempt"],
    "github_ci_log" => ["run_id", "attempt", "job_id", "from_line", "pr_number", "failed_only"],
    "github_ci_runs" => CiRuns.arguments(),
    "run_tests" => ["files", "tests", "repeat", "runner"],
    "list_tests" => ["files"],
    "run_e2e_tests" => ["scenario", "tests"],
    "run_checks" => ["slow"],
    "manifest_check" => ["show", "sections"],
    "manifest_write_entry" => ["section", "name", "entry"],
    "review_verdict" => Verdict.tool_arguments(),
    "qa_verdict" => QaVerdict.tool_arguments()
  }
  @allowed_arguments Map.merge(@allowed_arguments, TicketLedger.tool_arguments())
  @allowed_arguments Map.merge(@allowed_arguments, CodeLookup.tool_arguments())
  @allowed_arguments Map.merge(@allowed_arguments, Services.tool_arguments())
  @allowed_arguments Map.merge(@allowed_arguments, InfrastructureTools.tool_arguments())
  @legacy_tool_aliases %{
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
                     "linear_get_document",
                     "github_get_pull_request",
                     "github_get_pr_checks",
                     "github_list_pr_comments",
                     "github_list_pr_review_comments",
                     "github_list_pr_reviews",
                     "github_get_failed_run_log",
                     "github_ci_log",
                     "github_ci_runs",
                     "manifest_check"
                   ])

  # What the reviewer is not given: the ticket's history and the pull request's comments hold what
  # earlier reviews found, and a review judges the change before it reads them
  # (`SymphonyElixir.ReviewAgent`).
  @kept_from_reviewer MapSet.new(["ticket_events", "github_list_pr_comments", "github_list_pr_review_comments", "github_list_pr_reviews"])
  @reviewer_tools @read_only_tools |> MapSet.union(@ticket_tools) |> MapSet.difference(@kept_from_reviewer)

  # The QA agent reads like the reviewer and may attach evidence files; it never
  # moves the issue, comments, or writes to GitHub.
  @qa_tools MapSet.put(@read_only_tools, "linear_attach_file")

  @qa_get_document_description "Without arguments, list the documents this issue's runs created (`documents`) and the ones its parent's runs created " <>
                                 "(`parentDocuments`, such as the plan's Screens document), with id, title and url. " <>
                                 "Pass `document_id` to read one of them in full. Any other document is refused."

  # What the reviewer of a plan's draft (`SymphonyElixir.Conductor.PlanTrace`) reads with: the
  # repository, its CI and its services. The ticket's record and the pull request's comments are
  # not among them, since they would tell it of the rounds before.
  @plan_trace_tools MapSet.new(["linear_get_document", "github_ci_log", "github_ci_runs", "manifest_check", "services" | @code_lookup_tools])

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    context = tool_context(opts)
    tool = normalize_tool_name(tool)

    case Map.fetch(@allowed_arguments, tool) do
      {:ok, allowed_arguments} ->
        with_issue_caller(context, tool, fn ->
          with_arguments(tool, arguments, allowed_arguments, &execute_authorized_tool(tool, context, &1, opts))
        end)

      :error ->
        tool_not_found_response(tool)
    end
  end

  # Linear requests from an agent's tool calls count against its issue, and are audited with the
  # tool, the run and the ticket (`SymphonyElixir.Linear.Audit`).
  defp with_issue_caller(context, tool, fun) do
    issue = context.issue || %{}

    audit_context = %{
      tool: tool,
      run_id: context.run_id,
      run_kind: context.run_kind,
      issue_id: Map.get(issue, :id) || context.issue_id,
      issue_identifier: Map.get(issue, :identifier),
      repo_key: Map.get(issue, :repo_key)
    }

    LinearUsage.with_context(audit_context, fn -> with_agent_caller(Map.get(issue, :identifier), fun) end)
  end

  defp with_agent_caller(identifier, fun) when is_binary(identifier), do: LinearUsage.with_caller({:agent, identifier}, fun)
  defp with_agent_caller(_identifier, fun), do: fun.()

  @spec tool_specs() :: [map()]
  def tool_specs, do: @tool_schemas

  @spec tool_specs(:default | :read_only | :conductor | :plan_trace | :qa | nil) :: [map()]
  # The reviewer (`SymphonyElixir.ReviewAgent`) reads, and records its verdict with `review_verdict`.
  def tool_specs(:read_only), do: Enum.filter(@tool_schemas, &(Map.get(&1, "name") in @reviewer_tools)) ++ [Verdict.tool_spec()]

  # A Conductor turn reads like the reviewer, records no verdict, and looks at the code through
  # Symphony (it has no file tool of its own).
  def tool_specs(:conductor), do: Enum.filter(@tool_schemas, &(Map.get(&1, "name") in @read_only_tools)) ++ @ticket_tool_schemas ++ @code_lookup_schemas ++ [@services_schema]

  def tool_specs(:plan_trace), do: Enum.filter(tool_specs(:conductor), &(&1["name"] in @plan_trace_tools))

  def tool_specs(:qa) do
    @tool_schemas
    |> Enum.filter(&(Map.get(&1, "name") in @qa_tools))
    |> Enum.map(&qa_tool_spec/1)
    |> Kernel.++(@ticket_tool_schemas)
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
      workspace_head: Keyword.get(opts, :workspace_head),
      manifest: Keyword.get(opts, :manifest),
      # A workspace tool runs its commands on this machine.
      host: Keyword.get_lazy(opts, :host, &MachinePlatform.current/0),
      comment_registry: Keyword.get(opts, :comment_registry),
      command_security: Keyword.get(opts, :command_security) || %{},
      report_buffer: Keyword.get(opts, :report_buffer),
      repo_key: Keyword.get(opts, :repo_key),
      base_branch: Keyword.get(opts, :base_branch),
      secrets: Keyword.get(opts, :secrets)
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
  defp scope_run_kind(scope) when scope in [:conductor, :plan_trace], do: "conductor"
  defp scope_run_kind(:qa), do: "qa"
  defp scope_run_kind(_scope), do: "implementation"

  defp with_arguments(tool, arguments, allowed_keys, fun) when is_function(fun, 1) do
    with {:ok, args} <- normalize_arguments(arguments),
         :ok <- reject_scope_arguments(tool, args),
         :ok <- validate_argument_keys(args, allowed_keys),
         :ok <- ArgumentShape.check_call(tool, input_schema(tool), args),
         {:ok, result} <- fun.(args) do
      success_response(result)
    else
      {:error, reason} -> failure_response(tool_error_payload(reason))
    end
  end

  # A tool only a scope lists has its schema there; one listed nowhere takes any shape.
  defp input_schema(tool) do
    [:default, :conductor, :qa, :read_only]
    |> Enum.find_value(%{}, fn scope -> Enum.find(tool_specs(scope), &(&1["name"] == tool)) end)
    |> Map.get("inputSchema", %{})
  end

  defp execute_tool("linear_" <> _rest = tool, context, args, opts), do: execute_linear_tool(tool, context, args, opts)
  defp execute_tool("github_" <> _rest = tool, context, args, opts), do: execute_github_tool(tool, context, args, opts)

  # The QA agent (`SymphonyElixir.QaAgent`) records its verdict with `qa_verdict`.
  # Refused while one of the QA run's items is open (`SymphonyElixir.TicketItems`).
  defp execute_tool("qa_verdict", context, args, opts),
    do: QaVerdict.record(args, Keyword.get(opts, :qa_verdict_sink), open_items: TicketItems.open_ids(context_issue_id(context), "qa"))

  defp execute_tool("ticket_events", context, args, _opts), do: TicketLedger.events(context, args)
  defp execute_tool("ticket_record", context, args, opts), do: TicketLedger.record(context, args, opts)
  defp execute_tool("ticket_plan", context, _args, _opts), do: TicketLedger.plan(context)
  defp execute_tool("ticket_repo", context, _args, _opts), do: TicketLedger.repo(context)
  defp execute_tool("ticket_items", context, _args, _opts), do: TicketLedger.items(context)
  defp execute_tool("run_tests", context, args, opts), do: RunTests.run(context, args, opts)
  defp execute_tool("list_tests", context, args, _opts), do: ListTests.run(context, args)
  defp execute_tool("run_e2e_tests", context, args, opts), do: RunEndToEndTests.run(context, args, opts)
  defp execute_tool("infrastructure_" <> _rest = tool, context, args, _opts), do: InfrastructureTools.call(tool, context, args)
  defp execute_tool("run_checks", context, args, opts), do: RunChecks.run(context, args, opts)
  defp execute_tool("manifest_check", context, args, _opts), do: ManifestCheck.run(context, args)
  defp execute_tool("manifest_write_entry", context, args, _opts), do: ManifestWriteEntry.run(context, args)
  defp execute_tool("code_search", context, args, _opts), do: CodeLookup.search(context, args)
  defp execute_tool("code_read", context, args, _opts), do: CodeLookup.read(context, args)
  defp execute_tool(@services_tool, context, args, opts), do: Services.read(context, args, opts)
  # The verdict answers for the checks of the session's ticket's plan: approve is refused while one is
  # not proved. Any verdict is refused while one of the review's items is open (`SymphonyElixir.TicketItems`).
  defp execute_tool("review_verdict", context, args, opts) do
    issue_id = context_issue_id(context)
    recorded = Verdict.record(args, Keyword.get(opts, :review_verdict_sink), plan_checks: Verdict.plan_checks(issue_id), open_items: TicketItems.open_ids(issue_id, "code_review"))

    with {:error, {:invalid_review_verdict, reason}} <- recorded do
      identifier = Map.get(Map.get(context, :issue) || %{}, :identifier)
      Logger.warning("Review verdict refused issue_id=#{issue_id} issue_identifier=#{identifier} reason=#{inspect(reason)} input=#{args |> Jason.encode!() |> AuditLog.redact_text()}")
      recorded
    end
  end

  defp context_issue_id(%{issue: %{id: id}}) when is_binary(id), do: id
  defp context_issue_id(context), do: context.issue_id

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

  defp authorize_tool_scope(tool, opts) when tool in @code_lookup_tools or tool == @services_tool do
    case Keyword.get(opts, :tool_scope) do
      scope when scope in [:conductor, :plan_trace] -> :ok
      scope -> {:error, {:tool_scope_rejected, scope, tool}}
    end
  end

  defp authorize_tool_scope(tool, opts), do: scope_allows(Keyword.get(opts, :tool_scope), tool)

  # A scoped session calls its scope's tools, nothing else; but for the reviewer, the ticket tools are
  # among them.
  defp scope_allows(:read_only, tool) do
    if MapSet.member?(@reviewer_tools, tool), do: :ok, else: {:error, {:tool_scope_rejected, :read_only, tool}}
  end

  defp scope_allows(:conductor, tool) do
    if MapSet.member?(@read_only_tools, tool) or MapSet.member?(@ticket_tools, tool), do: :ok, else: {:error, {:tool_scope_rejected, :conductor, tool}}
  end

  defp scope_allows(:qa, tool) do
    if MapSet.member?(@qa_tools, tool) or MapSet.member?(@ticket_tools, tool), do: :ok, else: {:error, {:tool_scope_rejected, :qa, tool}}
  end

  defp scope_allows(:plan_trace, tool) do
    if MapSet.member?(@plan_trace_tools, tool), do: :ok, else: {:error, {:tool_scope_rejected, :plan_trace, tool}}
  end

  defp scope_allows(_scope, _tool), do: :ok

  defp execute_linear_tool("linear_update_state", context, args, opts) do
    Linear.update_state(context, Map.get(args, "state_name_or_id"), opts)
  end

  defp execute_linear_tool("linear_add_comment", context, args, opts) do
    opts = if Map.has_key?(args, "parent_id"), do: Keyword.put(opts, :parent_id, args["parent_id"]), else: opts

    with {:ok, response} <- Linear.add_comment(context, Map.get(args, "body"), opts) do
      {:ok, compact_comment_mutation_response(response, "commentCreate", opts)}
    end
  end

  defp execute_linear_tool("linear_write_review_brief", context, args, opts) do
    Linear.write_review_brief(context, Map.get(args, "body"), opts)
  end

  defp execute_linear_tool("linear_update_comment", context, args, opts) do
    with {:ok, response} <- Linear.update_comment(context, Map.get(args, "comment_id"), Map.get(args, "body"), opts) do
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
  defp execute_github_tool("github_get_failed_run_log", context, args, opts), do: GitHub.get_failed_run_log(context, args, opts)
  defp execute_github_tool("github_ci_log", context, args, opts), do: GitHub.ci_log(context, args, opts)
  defp execute_github_tool("github_ci_runs", context, args, opts), do: GitHub.ci_runs(context, args, opts)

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

  defp takes_words([]), do: "no arguments"
  defp takes_words(takes), do: Enum.map_join(takes, ", ", &"`#{&1}`")

  defp validate_argument_keys(args, allowed_keys) do
    allowed = MapSet.new(allowed_keys)

    args
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(allowed, &1))
    |> case do
      [] -> :ok
      keys -> {:error, {:unexpected_arguments, keys, Enum.sort(allowed_keys)}}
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

  # A tool's answer can carry output that is not valid UTF-8 (a test's failure lines): its bad bytes read as U+FFFD
  # rather than failing the call.
  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    case Jason.encode(payload, pretty: true) do
      {:ok, json} -> json
      {:error, _invalid} -> payload |> valid_utf8() |> Jason.encode!(pretty: true)
    end
  end

  defp encode_payload(payload), do: inspect(payload)

  defp valid_utf8(text) when is_binary(text), do: String.replace_invalid(text)
  defp valid_utf8(list) when is_list(list), do: Enum.map(list, &valid_utf8/1)
  defp valid_utf8(map) when is_map(map) and not is_struct(map), do: Map.new(map, fn {key, value} -> {valid_utf8(key), valid_utf8(value)} end)
  defp valid_utf8(other), do: other

  defp tool_error_payload({:ticket_ledger, error}), do: %{"error" => error}
  defp tool_error_payload({:run_tests, error}), do: %{"error" => error}
  defp tool_error_payload({:list_tests, error}), do: %{"error" => error}
  defp tool_error_payload({:run_e2e_tests, error}), do: %{"error" => error}
  defp tool_error_payload({:run_checks, error}), do: %{"error" => error}
  defp tool_error_payload({:manifest_check, error}), do: %{"error" => error}
  defp tool_error_payload({:manifest_write_entry, error}), do: %{"error" => error}
  defp tool_error_payload({:code_lookup, error}), do: %{"error" => error}
  defp tool_error_payload({:services, error}), do: %{"error" => error}
  defp tool_error_payload({:ci_runs, error}), do: %{"error" => error}
  defp tool_error_payload({:ci_log, error}), do: %{"error" => error}
  defp tool_error_payload({:infrastructure, error}), do: %{"error" => error}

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
          "{{tool:linear_create_subissue}} always creates a child of the current issue in its team and project, assigned to its assignee, in Todo; team, project, parent, assignee, and state arguments are not accepted."
      }
    }
  end

  # What the tool does take goes with the refusal: an argument one level off (a field of `payload` given
  # beside it) is then put right in the next call.
  defp tool_error_payload({:unexpected_arguments, keys, takes}) do
    %{
      "error" => %{
        "code" => "unexpected_arguments",
        "message" => "Unexpected argument(s): #{Enum.join(keys, ", ")}. This tool takes #{takes_words(takes)}.",
        "arguments" => keys,
        "takes" => takes
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "review_verdict"}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "{{tool:review_verdict}} records the reviewer's verdict; only a reviewer session may call it.",
        "tool" => "review_verdict"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "qa_verdict"}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "{{tool:qa_verdict}} records the QA agent's verdict; only a QA session may call it.",
        "tool" => "qa_verdict"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, @services_tool = tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "#{ToolNames.marker_or_given(tool)} is the Conductor's read of a ticket's services; a run on a host reads its own with its sandbox's `{{tool:services}}` tool.",
        "tool" => tool
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, tool}) when tool in @code_lookup_tools do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "#{ToolNames.marker_or_given(tool)} is the Conductor's look at the code; a run reads its workspace with its own tools.",
        "tool" => tool
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, :read_only, tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "The reviewer tool scope is read-only; #{ToolNames.marker_or_given(tool)} is not available in this phase.",
        "tool" => tool,
        "scope" => "read_only"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, :qa, tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" =>
          "The QA tool scope reads the issue and PR and attaches evidence files; #{ToolNames.marker_or_given(tool)} is not available. Report findings in your {{tool:qa_verdict}} call instead.",
        "tool" => tool,
        "scope" => "qa"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, :conductor, tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "A Conductor turn reads the ticket, its pull request and the code; #{ToolNames.marker_or_given(tool)} is not available to it.",
        "tool" => tool,
        "scope" => "conductor"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, :plan_trace, tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "The trace of a plan reads the plan, the code and its CI; #{ToolNames.marker_or_given(tool)} is not available to it.",
        "tool" => tool,
        "scope" => "plan_trace"
      }
    }
  end

  defp tool_error_payload({:tool_scope_rejected, _scope, "qa_" <> _rest = tool}) do
    %{
      "error" => %{
        "code" => "tool_scope_rejected",
        "message" => "#{ToolNames.marker_or_given(tool)} drives a macOS app for QA and is only available to the QA agent.",
        "tool" => tool
      }
    }
  end

  defp tool_error_payload({:invalid_review_verdict, reason}) do
    %{
      "error" => %{
        "code" => "invalid_review_verdict",
        "message" => "Symphony could not read the verdict, and recorded none of it: #{Verdict.describe_error(reason)} Fix it and call {{tool:review_verdict}} again.",
        "example" => Verdict.example(),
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
        "message" => "Symphony could not read the verdict, and recorded none of it: #{QaVerdict.describe_error(reason)} Fix it and call {{tool:qa_verdict}} again.",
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
        "reason" => FailureAnswer.words(reason)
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

  defp tool_error_payload({:split_link_failed, identifier, current, reason}) do
    %{
      "error" => %{
        "code" => "split_link_failed",
        "message" =>
          "Created #{identifier} in Todo, but could not store that #{current} depends on it, so #{current} would not wait for it. Call {{tool:linear_add_blocked_by}} with #{identifier} to store it.",
        "identifier" => identifier,
        "blocked" => current,
        "reason" => FailureAnswer.words(reason)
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
    %{"error" => %{"code" => "invalid_human_action", "message" => "{{tool:linear_request_human_action}}: " <> message}}
  end

  defp tool_error_payload({:invalid_human_action_withdrawal, message}) do
    %{"error" => %{"code" => "invalid_human_action_withdrawal", "message" => "{{tool:linear_withdraw_human_action}}: " <> message}}
  end

  defp tool_error_payload({:human_action_cap_reached, cap}) do
    %{
      "error" => %{
        "code" => "human_action_cap_reached",
        "message" =>
          "This run already requested #{cap} human actions, the per-run limit, so this one was not asked. Symphony recorded it on the ticket's history. Say in the review brief or the blocker comment which ones were not asked and why.",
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
    %{"error" => %{"code" => "invalid_project_update_body", "message" => "{{tool:linear_create_project_update}} requires a non-blank string `body`."}}
  end

  defp tool_error_payload(:invalid_project_update_health) do
    %{"error" => %{"code" => "invalid_project_update_health", "message" => "{{tool:linear_create_project_update}} `health` must be onTrack, atRisk, or offTrack."}}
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
        "message" => "`document_id` must be the non-blank id of a document. Call {{tool:linear_get_document}} without arguments to list the issue's documents."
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
        "message" => "This run already created #{cap} documents, the per-run limit. Edit an existing one with {{tool:linear_update_document}} instead.",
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
            "Call {{tool:linear_get_document}} without arguments to list the ones that are.",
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
            "This run can still edit it; record its id and URL in a `note` with `{{tool:ticket_record}}`, where later runs find it.",
        "document" => document,
        "reason" => FailureAnswer.words(reason)
      }
    }
  end

  defp tool_error_payload(:document_not_returned) do
    %{"error" => %{"code" => "document_not_returned", "message" => "Linear did not return the created document."}}
  end

  defp tool_error_payload({:invalid_walkthrough_proof, message}) do
    %{"error" => %{"code" => "invalid_walkthrough_proof", "message" => "{{tool:linear_record_walkthrough_proofs}}: #{message}."}}
  end

  defp tool_error_payload(:invalid_review_brief_body) do
    %{"error" => %{"code" => "invalid_review_brief_body", "message" => "{{tool:linear_write_review_brief}} requires a non-blank `body`: the whole brief."}}
  end

  defp tool_error_payload(:review_brief_not_returned) do
    %{
      "error" => %{
        "code" => "review_brief_not_returned",
        "message" => "Linear did not return the review brief's comment. Call {{tool:linear_write_review_brief}} again: it never posts a second brief."
      }
    }
  end

  defp tool_error_payload({:review_brief_link_failed, url, reason}) do
    %{
      "error" => %{
        "code" => "review_brief_link_failed",
        "message" =>
          "The review brief is written, but the issue's summary block could not be pointed at it. " <>
            "Call {{tool:linear_write_review_brief}} again with the same `body`: it edits the same comment and writes the link.",
        "url" => url,
        "reason" => FailureAnswer.words(reason)
      }
    }
  end

  defp tool_error_payload(:invalid_summary_status) do
    %{"error" => %{"code" => "invalid_summary_status", "message" => "{{tool:linear_update_issue_summary}} requires a non-blank one-line `status` of at most 300 characters."}}
  end

  defp tool_error_payload(:invalid_summary_changelog_entry) do
    %{
      "error" => %{
        "code" => "invalid_summary_changelog_entry",
        "message" => "{{tool:linear_update_issue_summary}} requires a non-blank one-line `changelog_entry` of at most 300 characters."
      }
    }
  end

  defp tool_error_payload(:invalid_summary_links) do
    %{"error" => %{"code" => "invalid_summary_links", "message" => "`links` must be an object with an optional `artifacts` list."}}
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
            "Record it in a `note` with `{{tool:ticket_record}}` for a person to fix the description."
      }
    }
  end

  defp tool_error_payload(:document_not_found) do
    %{"error" => %{"code" => "document_not_found", "message" => "Linear has no such document; it may have been deleted."}}
  end

  defp tool_error_payload(:invalid_subissue_title) do
    %{"error" => %{"code" => "invalid_subissue_title", "message" => "{{tool:linear_create_subissue}} requires a non-blank string `title`."}}
  end

  defp tool_error_payload(:invalid_subissue_description) do
    %{"error" => %{"code" => "invalid_subissue_description", "message" => "{{tool:linear_create_subissue}} requires a string `description`."}}
  end

  defp tool_error_payload(:invalid_subissue_priority) do
    %{"error" => %{"code" => "invalid_subissue_priority", "message" => "{{tool:linear_create_subissue}} `priority` must be an integer from 0 to 4."}}
  end

  defp tool_error_payload(:invalid_subissue_blocked_by) do
    %{"error" => %{"code" => "invalid_subissue_blocked_by", "message" => "{{tool:linear_create_subissue}} `blocked_by` must be a list of issue identifiers."}}
  end

  defp tool_error_payload({:blocked_by_not_sibling, unknown, siblings}) do
    %{
      "error" => %{
        "code" => "blocked_by_not_sibling",
        "message" => "{{tool:linear_create_subissue}} `blocked_by` only accepts sub-issues of the current issue. Not a sub-issue: #{Enum.join(unknown, ", ")}. Nothing was created.",
        "unknown" => unknown,
        "sub_issues" => siblings
      }
    }
  end

  defp tool_error_payload(:invalid_comment_parent) do
    %{"error" => %{"code" => "invalid_comment_parent", "message" => "{{tool:linear_add_comment}} `parent_id` must be the non-blank id of a comment on the current issue."}}
  end

  defp tool_error_payload(:invalid_add_blocked_by) do
    %{"error" => %{"code" => "invalid_add_blocked_by", "message" => "{{tool:linear_add_blocked_by}} requires `blocked_by`, a non-empty list of issue identifiers."}}
  end

  defp tool_error_payload({:blocked_by_not_found, unknown}) do
    %{
      "error" => %{
        "code" => "blocked_by_not_found",
        "message" => "{{tool:linear_add_blocked_by}} could not find #{Enum.join(unknown, ", ")} among the tickets Symphony tracks. Nothing was stored.",
        "unknown" => unknown
      }
    }
  end

  defp tool_error_payload({:blocked_by_self, identifier}) do
    %{"error" => %{"code" => "blocked_by_self", "message" => "{{tool:linear_add_blocked_by}} cannot mark #{identifier}, the current issue, as its own blocker. Nothing was stored."}}
  end

  defp tool_error_payload({:add_blocked_by_failed, blocker, {:ancestor_dependency, _on} = reason}) do
    %{
      "error" => %{
        "code" => "add_blocked_by_failed",
        "message" =>
          "The current issue can't depend on #{blocker}: it is one of #{blocker}'s sub-tickets, and #{blocker} waits for them to end, so neither could ever end. Any later `blocked_by` dependencies are missing: call again without #{blocker}.",
        "blocker" => blocker,
        "reason" => FailureAnswer.words(reason)
      }
    }
  end

  defp tool_error_payload({:add_blocked_by_failed, blocker, reason}) do
    %{
      "error" => %{
        "code" => "add_blocked_by_failed",
        "message" =>
          "Could not store that the current issue depends on #{blocker}; it and any later `blocked_by` dependencies are missing. Retry, or record them in a `note` with `{{tool:ticket_record}}`: a person adds a blocker from the ticket page in the Director.",
        "blocker" => blocker,
        "reason" => FailureAnswer.words(reason)
      }
    }
  end

  defp tool_error_payload({:subissue_not_created, message}) do
    %{"error" => %{"code" => "subissue_not_created", "message" => "Symphony did not create the sub-issue: #{message}"}}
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
        "message" => "{{tool:github_push_branch}} is not supported for SSH worker sessions. Symphony brokers GitHub PR API operations only; git push must use a separate secure push path."
      }
    }
  end

  defp tool_error_payload({:unsupported_for_ssh_worker, :github_fetch_origin}) do
    %{
      "error" => %{
        "code" => "unsupported_for_ssh_worker",
        "message" => "{{tool:github_fetch_origin}} is not supported for SSH worker sessions. Symphony only brokers local workspace fetches through this tool."
      }
    }
  end

  defp tool_error_payload({:unsupported_for_ssh_worker, :github_sync_base}) do
    %{
      "error" => %{
        "code" => "unsupported_for_ssh_worker",
        "message" => "{{tool:github_sync_base}} is not supported for SSH worker sessions. Symphony only merges in local workspaces through this tool."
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
            "instructions or workflow files without a person's leave. Drop those changes from the branch, or, when the ticket needs them, ask the person with " <>
            "{{tool:linear_request_human_action}}, an option whose `unlocks` names them: their pick lets this branch change them.",
        "files" => files
      }
    }
  end

  defp tool_error_payload({:manifest_invalid, problems}) do
    %{
      "error" => %{
        "code" => "manifest_invalid",
        "message" =>
          "Push refused: this branch changes .symphony/manifest.yml into one Symphony does not take, and runs of the " <>
            "repository would be held or fail once it merged: #{Enum.join(problems, "; ")}. Fix each problem at its place, check the file with {{tool:manifest_check}}, " <>
            "commit, then call {{tool:github_push_branch}} again.",
        "problems" => problems
      }
    }
  end

  defp tool_error_payload({:secret_lines_added, secret_lines}) do
    %{
      "error" => %{
        "code" => "secret_pattern_detected",
        "message" =>
          "Push refused: #{AddedSecrets.refusal(secret_lines)}. Take it out of the branch with a new commit, then call " <>
            "{{tool:github_push_branch}} again.",
        "lines" => Enum.map(secret_lines, &%{"file" => &1.file, "line" => &1.line})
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
            "sandbox and records the result), fix anything it reports, then call {{tool:github_push_branch}} again.",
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
            "command again, then call {{tool:github_push_branch}} again.",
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
          "{{tool:github_merge_pull_request}} only merges once the issue is in `Merging`. The issue is in #{inspect(state_name)}; do not move it yourself to get past this. " <>
            "A person approves the merge in the Director: Decide on the merge Question (manual review), or Move to… Merging."
      }
    }
  end

  defp tool_error_payload({:merging_requires_human_approval, state_name}) do
    %{
      "error" => %{
        "code" => "merging_requires_human_approval",
        "message" =>
          "{{tool:linear_update_state}} cannot move the issue to #{inspect(state_name)}. Moving an issue to `Merging` approves its merge, which only a person does, " <>
            "in the Director: Decide on the merge Question (manual review), or Move to… Merging."
      }
    }
  end

  defp tool_error_payload({:restart_requires_human_approval, state_name}) do
    %{
      "error" => %{
        "code" => "restart_requires_human_approval",
        "message" =>
          "{{tool:linear_update_state}} cannot move the issue to #{inspect(state_name)}. On this repo that phase's work " <>
            "is on a pull request, so entering `In Progress` means the Director app's Restart — which closes the " <>
            "pull request and starts a fresh branch from main. A human has to do it."
      }
    }
  end

  defp tool_error_payload({:retired_state, state_name}) do
    %{
      "error" => %{
        "code" => "retired_state",
        "message" =>
          "{{tool:linear_update_state}} cannot move the issue to #{inspect(state_name)}: that state is retired. " <>
            "A PR hands off to Code Review when it is pushed; leave the state as it is."
      }
    }
  end

  defp tool_error_payload({:waiting_on_sub_issues_requires_machine_move, state_name}) do
    %{
      "error" => %{
        "code" => "waiting_on_sub_issues_requires_machine_move",
        "message" =>
          "{{tool:linear_update_state}} cannot move the issue to #{inspect(state_name)}. Symphony moves a ticket there itself " <>
            "when it waits on its sub-tickets; leave the state as it is."
      }
    }
  end

  defp tool_error_payload({:code_review_requires_handoff_signal, state_name}) do
    %{
      "error" => %{
        "code" => "code_review_requires_handoff_signal",
        "message" =>
          "{{tool:linear_update_state}} cannot move the issue to #{inspect(state_name)}. Entering #{inspect(state_name)} is the " <>
            "handoff signal's job: push the branch or open the pull request, and Symphony moves the issue there; do not name the state."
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
          "The pull request #{pr_url} is open on GitHub, but Symphony could not record it on the ticket, so the ticket is not handed off: " <>
            "#{FailureAnswer.words(reason)} Do not report a handoff: say in a `note` with `{{tool:ticket_record}}` that it was not recorded, with this reason.",
        "url" => pr_url,
        "reason" => FailureAnswer.words(reason)
      }
    }
  end

  defp tool_error_payload({:handoff_not_recorded, details, reason}) do
    %{
      "error" => %{
        "code" => "handoff_not_recorded",
        "message" =>
          "The push or pull request went to GitHub, but Symphony could not store the handoff, so the ticket is not handed off: " <>
            "#{FailureAnswer.words(reason)} Do not report a handoff: say in a `note` with `{{tool:ticket_record}}` that it was not stored, with this reason.",
        "details" => Map.new(details, fn {key, value} -> {to_string(key), value} end),
        "reason" => FailureAnswer.words(reason)
      }
    }
  end

  defp tool_error_payload({:plan_checks_open, ids}) do
    %{
      "error" => %{
        "code" => "plan_checks_open",
        "message" =>
          "Checks of the ticket's plan are still open (#{Enum.join(ids, ", ")}), so the pull request does not merge yet. " <>
            "Prove each one and end the turn: Symphony merges it once they are proved."
      }
    }
  end

  defp tool_error_payload({:checks_not_passing, outcome}) do
    %{
      "error" => %{
        "code" => "checks_not_passing",
        "message" => "Pull request checks are not all passing yet. Wait for pending checks to finish or fix the failures, then merge.",
        "reason" => checks_outcome(outcome)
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
    %{"error" => %{"code" => Atom.to_string(kind), "message" => "#{what} #{id} is not in #{repo}, this run's repository; {{tool:github_ci_log}} reads no other."}}
  end

  defp tool_error_payload({:job_not_failed, id, conclusion}) do
    %{"error" => %{"code" => "job_not_failed", "message" => "Job #{id} did not fail (#{conclusion || "no conclusion yet"}). Pass failed_only: false to read it anyway."}}
  end

  defp tool_error_payload({:no_failed_jobs, target}) do
    %{
      "error" => %{
        "code" => "no_failed_jobs",
        "message" => "No failed GitHub Actions job to read in #{target}. {{tool:github_ci_runs}} lists the attempts and jobs of a run. Pass failed_only: false to read every job."
      }
    }
  end

  defp tool_error_payload(reason) when reason in [:missing_ci_log_target, :ambiguous_ci_log_target, :invalid_ci_log_target] do
    %{"error" => %{"code" => Atom.to_string(reason), "message" => "{{tool:github_ci_log}} needs exactly one of run_id, job_id or pr_number, a positive number."}}
  end

  defp tool_error_payload(:invalid_failed_only) do
    %{"error" => %{"code" => "invalid_failed_only", "message" => "{{tool:github_ci_log}} `failed_only` must be true or false."}}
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
          "A comment opening with `Decision:` or `Ruling:` is a person's ruling, which Symphony records among the ticket's decisions, so an agent may not post one. Reword the opening, or ask the person with `{{tool:linear_request_human_action}}`."
      }
    }
  end

  defp tool_error_payload(:path_unlock_grant_text) do
    %{
      "error" => %{
        "code" => "path_unlock_grant_text",
        "message" =>
          "The text says to unlock an agent-protected path for a ticket. Only a person grants that, in a decision Symphony records on the ticket, so an agent may not write it. Reword it, or ask the person with `{{tool:linear_request_human_action}}`."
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
          "The comment body contains Symphony's `[... truncated by Symphony: ... exceeded N characters ...]` marker, so it was copied from a cut read and would delete the text past the cut. Send the comment's full text."
      }
    }
  end

  defp tool_error_payload(:invalid_comment_id) do
    %{
      "error" => %{
        "code" => "invalid_comment_id",
        "message" => "{{tool:github_reply_to_review_comment}} requires a non-blank inline review comment id (integer or numeric string)."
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

  # Every error with no answer above, a failed `gh` or git command among them.
  defp tool_error_payload(reason), do: %{"error" => FailureAnswer.answer(reason)}

  defp checks_outcome({:failure, checks}), do: "failed: " <> Enum.map_join(checks, ", ", &(Map.get(&1, :name) || "a check with no name"))
  defp checks_outcome(outcome), do: Atom.to_string(outcome)

  defp short_sha(sha), do: String.slice(sha, 0, 12)
end
