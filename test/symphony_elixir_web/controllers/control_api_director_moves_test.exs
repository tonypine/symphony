defmodule SymphonyElixirWeb.ControlApiDirectorMovesTest do
  use SymphonyElixir.TestSupport

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.{DecisionMove, DirectorMoves, Questions, RunStore, SubIssueWait, TicketState}
  alias SymphonyElixir.Routing.Resolver
  alias SymphonyElixirWeb.ControlApiController

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    SubIssueWait.reset_for_test("Waiting on sub-tickets")
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    put_issues([
      %Issue{id: "plan", identifier: "MOT-30", title: "Plan an MVP", state: "Plan Review", labels: ["plan"]},
      %Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: "In Progress", labels: []}
    ])

    server = :"director_moves_api_#{System.unique_integer([:positive])}"
    start_supervised!({DirectorMoves, name: server})
    %{moves: [server: server]}
  end

  test "each move answers with the states it moved between", %{moves: moves} do
    for {action, params, identifier, to_state} <- [
          {:decisions, %{"picks" => [%{"question" => "Where?", "answer" => "B"}]}, "MOT-30", "Rework"},
          {:changes, %{"reason" => "Ask it in plain words"}, "MOT-30", "Rework"},
          {:rework, %{"reason" => "Split it differently"}, "MOT-30", "Rework"},
          {:backlog, %{"note" => "Later"}, "MOT-40", "Backlog"},
          {:cancel, %{"note" => "Superseded"}, "MOT-40", "Canceled"}
        ] do
      # Each move starts from the tickets as set up: a move writes the ticket's record first.
      put_issues([
        %Issue{id: "plan", identifier: "MOT-30", title: "Plan an MVP", state: "Plan Review", labels: ["plan"]},
        %Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: "In Progress", labels: []}
      ])

      conn = post(action, Map.put(params, "issue_identifier", identifier), moves)

      assert conn.status == 200
      assert %{"move" => move, "issue_identifier" => ^identifier, "to_state" => ^to_state} = Jason.decode!(conn.resp_body)
      assert move == Atom.to_string(action)
    end

    put_issues([
      %Issue{id: "plan", identifier: "MOT-30", title: "Plan an MVP", state: "Plan Review", labels: ["plan"]}
    ])

    conn = post(:approve_plan, %{"issue_identifier" => "MOT-30"}, moves)
    assert conn.status == 200
    assert %{"move" => "approve_plan", "to_state" => "Waiting on sub-tickets"} = Jason.decode!(conn.resp_body)
  end

  test "move puts any ticket Symphony tracks in the phase named, answers a move to where it is, and finds no ticket it has no record of", %{moves: moves} do
    owned = %Issue{id: "owned", identifier: "MOT-70", title: "Parked work", state: "Backlog", repo_key: "repo-api"}
    RunStore.delete_ticket_state("owned")
    :ok = SymphonyElixir.TicketSignals.record_phase("repo-api", "owned", "Backlog")
    put_issues([owned])

    conn = post(:move, %{"issue_identifier" => "MOT-70", "to" => "In Progress", "note" => "Its work is committed"}, moves)

    assert conn.status == 200
    assert %{"move" => "move", "from_state" => "Backlog", "to_state" => "In Progress", "moved" => true} = Jason.decode!(conn.resp_body)
    assert_received {:memory_tracker_state_update, "owned", "In Progress"}

    put_issues([%{owned | state: "In Progress"}])
    assert %{"moved" => false} = Jason.decode!(post(:move, %{"issue_identifier" => "MOT-70", "to" => "In Progress"}, moves).resp_body)
    assert {409, "move_not_allowed", "Shipping is not a phase of MOT-70's workflow" <> _rest} = error(post(:move, %{"issue_identifier" => "MOT-70", "to" => "Shipping"}, moves))

    :ok = RunStore.update_ticket_state("owned", %{phase_owner: :external})
    assert %{"to_state" => "Backlog", "moved" => true} = Jason.decode!(post(:move, %{"issue_identifier" => "MOT-70", "to" => "Backlog"}, moves).resp_body)
    assert %{phase: "Backlog", phase_owner: :symphony} = RunStore.get_ticket_state("owned")

    # The ticket is read from its record, under the record's repo (TP-1566); one Symphony has no
    # record of is not found.
    assert %{"to_state" => "Todo", "moved" => true} = Jason.decode!(post(:move, %{"issue_identifier" => "MOT-70", "to" => "Todo"}, moves).resp_body)
    RunStore.delete_ticket_state("owned")

    assert {404, "issue_not_found", _message} = error(post(:move, %{"issue_identifier" => "MOT-70", "to" => "Todo"}, moves))
  end

  test "decisions answers each of a plan's questions under the request its pick names", %{moves: moves} do
    picks = [%{"question" => "Where?", "answer" => "In the checkout", "request_comment_id" => "q1"}, %{"question" => "Who?", "answer" => "The buyer"}]

    conn = post(:decisions, %{"issue_identifier" => "MOT-30", "picks" => picks}, moves)

    assert conn.status == 200
    assert_received {:memory_tracker_reply, "plan", "q1", "Decision from the Director:\n\n1. Where?\n   **Decision:** In the checkout"}
    assert_received {:memory_tracker_comment, "plan", "Decisions on the plan, from the Director:\n\n1. Who?\n   **Pick:** The buyer"}
  end

  test "unblock releases a pause in place, and refuses a ticket with nothing to release", %{moves: moves} do
    held = %Issue{id: "held", identifier: "MOT-60", title: "Blocked work", state: "In Progress", repo_key: "repo-api"}
    put_issues([held])
    :ok = SymphonyElixir.Pauses.stop({:ticket, "repo-api", "held"}, DateTime.utc_now())

    conn = post(:unblock, %{"issue_identifier" => "MOT-60"}, moves)

    assert conn.status == 200
    assert %{"move" => "unblock", "moved" => false, "from_state" => "In Progress", "to_state" => "In Progress"} = Jason.decode!(conn.resp_body)
    refute SymphonyElixir.Pauses.paused?({:ticket, "repo-api", "held"})

    assert error(post(:unblock, %{"issue_identifier" => "MOT-60"}, moves)) ==
             {409, "move_not_allowed", "MOT-60 has nothing a person can unblock"}
  end

  test "TP-1566: unblock on a ticket read with no repo key releases the pause under its record's repository", %{moves: moves} do
    held = %Issue{id: "held", identifier: "MOT-60", title: "Blocked work", state: "In Progress"}
    put_issues([held])
    :ok = RunStore.put_ticket_state(%{repo_key: "repo-api", issue_id: "held", issue_identifier: "MOT-60", phase: "In Progress"})
    :ok = SymphonyElixir.Pauses.stop({:ticket, "repo-api", "held"}, DateTime.utc_now())

    conn = post(:unblock, %{"issue_identifier" => "MOT-60"}, moves)

    assert conn.status == 200
    assert %{"move" => "unblock", "to_state" => "In Progress"} = Jason.decode!(conn.resp_body)
    refute SymphonyElixir.Pauses.paused?({:ticket, "repo-api", "held"})
  end

  test "decide answers a held ticket in place, and a redirecting answer moves it through the guard", %{moves: moves} do
    held = %Issue{id: "held", identifier: "MOT-60", title: "Needs a call", state: "In Progress", repo_key: "repo-api"}
    put_issues([held])
    ask("Add it", "Add it?")

    params = %{
      "issue_identifier" => "MOT-60",
      "request_comment_id" => "comment-1",
      "picks" => [%{"question" => "Add it?", "answer" => "Add it"}]
    }

    conn = post(:decide, params, moves)

    assert conn.status == 200
    assert %{"move" => "decide", "moved" => false, "from_state" => "In Progress", "to_state" => "In Progress"} = Jason.decode!(conn.resp_body)
    assert_received {:memory_tracker_reply, "held", "comment-1", body}
    assert body =~ "Decision from the Director:"
    refute deciding()
    refute_received {:memory_tracker_state_update, _issue_id, _state}

    # The same answer as a redirect directs the move, which goes through the guard.
    ask("Add it again", "Add it?")

    conn = post(:decide, Map.merge(params, %{"request_comment_id" => "comment-2", "move" => "rework", "picks" => [%{"question" => "Add it?", "answer" => "Send it back"}]}), moves)

    assert conn.status == 200
    assert %{"move" => "decide", "moved" => true, "to_state" => "Rework"} = Jason.decode!(conn.resp_body)
    assert_received {:memory_tracker_state_update, "held", "Rework"}

    assert error(post(:decide, params, moves)) == {409, "move_not_allowed", "MOT-60 is not waiting on a decision"}
  end

  test "decide and decisions take the Question an Inbox row names, the request comment found from it", %{moves: moves} do
    request = %{
      title: "Add it",
      question: "Add it to MOT-60?",
      why: "It is asked.",
      if_unanswered: "MOT-60 waits.",
      recommendation_reason: "It is small.",
      options: [%{label: "Add it", effect: "It is added.", recommended: true}, %{label: "Leave it", effect: "Nothing changes."}]
    }

    put_issues([
      %Issue{id: "plan", identifier: "MOT-30", title: "Plan an MVP", state: "Plan Review", labels: ["plan"], repo_key: "default"},
      %Issue{id: "held", identifier: "MOT-60", title: "Needs a call", state: "In Progress", repo_key: "default"}
    ])

    :ok = SymphonyElixir.DecisionRequest.ask(%{id: "held", state: "In Progress", repo_key: "default"}, request, [])
    [%{id: id}] = SymphonyElixir.Questions.open({:ticket, "default", "held"})
    project_comment("held", id, "comment-5")

    conn = post(:decide, %{"issue_identifier" => "MOT-60", "question_id" => id, "picks" => [%{"question" => "Add it?", "answer" => "Leave it"}]}, moves)

    assert conn.status == 200
    assert_received {:memory_tracker_reply, "held", "comment-5", _body}
    assert %{state: :answered, answer: %{option: 2}} = SymphonyElixir.Questions.find({:ticket, "default", "held"}, id)

    # A plan's pick naming its Question goes under the request the plan's record names for it.
    project_comment("plan", "q-plan", "comment-8")
    picks = [%{"question" => "Where?", "answer" => "In the checkout", "question_id" => "q-plan"}]

    assert post(:decisions, %{"issue_identifier" => "MOT-30", "picks" => picks}, moves).status == 200
    assert_received {:memory_tracker_reply, "plan", "comment-8", _reply}
  end

  test "decide answers in the person's own words when a pick carries text, refuses the own-words option without it, and leaves a plain option as it was (TP-1387)",
       %{moves: moves} do
    request = %{
      title: "Choose the layout",
      question: "Which layout should MOT-60 use?",
      why: "It is asked.",
      if_unanswered: "MOT-60 waits.",
      recommendation_reason: "It is small.",
      options: [%{label: "One column", effect: "One column.", recommended: true}, %{label: "Two columns", effect: "Two columns."}]
    }

    put_issues([
      %Issue{id: "plan", identifier: "MOT-30", title: "Plan an MVP", state: "Plan Review", labels: ["plan"], repo_key: "default"},
      %Issue{id: "held", identifier: "MOT-60", title: "Needs a call", state: "In Progress", repo_key: "default"}
    ])

    :ok = SymphonyElixir.DecisionRequest.ask(%{id: "held", state: "In Progress", repo_key: "default"}, request, [])
    [%{id: id}] = Questions.open({:ticket, "default", "held"})
    project_comment("held", id, "comment-5")
    params = %{"issue_identifier" => "MOT-60", "question_id" => id}

    # The own-words option without its words is refused and answers nothing, on both moves.
    for answer <- ["In my own words", "Answer in my own words…"], text <- [nil, "   "] do
      pick = %{"question" => request.question, "answer" => answer} |> then(&if(text, do: Map.put(&1, "text", text), else: &1))

      assert error(post(:decide, Map.put(params, "picks", [pick]), moves)) ==
               {422, "invalid_request", "text is required: an answer in your own words carries the words in the pick's text"}
    end

    assert {422, "invalid_request", _message} =
             error(post(:decisions, %{"issue_identifier" => "MOT-30", "picks" => [%{"question" => "Where?", "answer" => "In my own words"}]}, moves))

    assert {422, "invalid_request", _message} = error(post(:decide, %{"question_id" => id, "picks" => [%{"question" => "Where?", "answer" => "In my own words"}]}, moves))
    assert %{state: :open} = Questions.find({:ticket, "default", "held"}, id)
    refute_received {:memory_tracker_reply, _issue_id, _parent, _body}

    # With its words, the pick answers in them: the Question records them and the decision shows them.
    words = "Take the second layout, but keep the run panel on the right."
    pick = %{"question" => request.question, "answer" => "In my own words", "text" => words}
    conn = post(:decide, Map.put(params, "picks", [pick]), moves)

    assert conn.status == 200
    assert %{state: :answered, answer: %{text: ^words, option: nil}} = Questions.find({:ticket, "default", "held"}, id)
    assert_received {:memory_tracker_reply, "held", "comment-5", body}
    assert body =~ words

    # A plain option, with no text, is the option's answer as before.
    :ok = SymphonyElixir.DecisionRequest.ask(%{id: "held", state: "In Progress", repo_key: "default"}, %{request | title: "Choose again"}, [])
    [%{id: again}] = Questions.open({:ticket, "default", "held"})
    project_comment("held", again, "comment-6")
    conn = post(:decide, %{params | "question_id" => again} |> Map.put("picks", [%{"question" => request.question, "answer" => "Two columns"}]), moves)

    assert conn.status == 200
    assert %{state: :answered, answer: %{option: 2}} = Questions.find({:ticket, "default", "held"}, again)
    assert_received {:memory_tracker_reply, "held", "comment-6", plain}
    assert plain =~ "Two columns"
  end

  test "decide \"Run it again\" with words on a loop-guard question runs the ticket again, and a replay answers already_decided (TP-1417)",
       %{moves: moves} do
    put_issues([
      %Issue{id: "looped", identifier: "MOT-80", title: "Looping work", state: "In Progress", repo_key: "default"}
    ])

    ticket = {:ticket, "default", "looped"}
    stop = %{kind: "implementation", count: 4, window_ms: 600_000, runs: []}
    {:ok, question} = Questions.ask(ticket, SymphonyElixir.DispatchLoop.question_attrs(stop, "MOT-80"))
    assert SymphonyElixir.Pauses.paused?(ticket)

    pick = %{"question" => question.question, "answer" => "Run it again", "text" => "Go on, it was the network."}
    params = %{"issue_identifier" => "MOT-80", "question_id" => question.id, "picks" => [pick]}

    conn = post(:decide, params, moves)
    assert conn.status == 200
    assert %{"move" => "unblock"} = Jason.decode!(conn.resp_body)
    assert %{state: :answered, answer: %{option: 1, text: "Go on, it was the network."}} = Questions.find(ticket, question.id)
    refute SymphonyElixir.Pauses.paused?(ticket)

    # The same decide again changes nothing and says what was decided.
    conn = post(:decide, params, moves)
    assert conn.status == 200

    assert %{"move" => "decide", "already_decided" => true, "option" => "Run it again", "answer" => "Go on, it was the network.", "moved" => false} =
             Jason.decode!(conn.resp_body)

    refute SymphonyElixir.Pauses.paused?(ticket)
  end

  test "Continue to QA on a Code Review escalation moves the ticket into QA; an unconfigured target is a 422 that keeps the question open", %{moves: moves} do
    held = %Issue{id: "held", identifier: "MOT-60", title: "Escalated", state: "Code Review", repo_key: "repo-api"}
    put_issues([held])

    params = %{
      "issue_identifier" => "MOT-60",
      "request_comment_id" => "comment-1",
      "picks" => [%{"question" => "How should MOT-60 continue?", "answer" => "1"}]
    }

    unconfigured = escalation(%{to: " "})

    assert error(post(:decide, params, moves)) ==
             {422, "invalid_request", "MOT-60's decision moves it to a state not configured for repo repo-api; the question stays open"}

    assert %{id: ^unconfigured} = deciding()
    refute_received {:memory_tracker_reply, _issue_id, _parent, _body}

    {:ok, _withdrawn} = Questions.withdraw({:ticket, "repo-api", "held"}, unconfigured, "Asked again with the state configured.")
    escalation(nil)
    conn = post(:decide, params, moves)

    assert conn.status == 200
    assert %{"move" => "decide", "moved" => true, "from_state" => "Code Review", "to_state" => "QA"} = Jason.decode!(conn.resp_body)
    assert_received {:memory_tracker_state_update, "held", "QA"}
    refute deciding()
  end

  defp deciding, do: Questions.deciding({:ticket, "repo-api", "held"})

  # A decision request on MOT-60, asked as `SymphonyElixir.DecisionRequest.ask/4` asks it.
  defp ask(title, question, options \\ nil, opts \\ []) do
    request = %{
      title: title,
      question: question,
      why: "Only you can decide.",
      if_unanswered: "MOT-60 waits.",
      recommendation_reason: "It is the safe pick.",
      options: options || [%{label: "Add it", effect: "It is added.", recommended: true}, %{label: "Leave it", effect: "Nothing changes."}]
    }

    {:ok, %{id: id}} = Questions.ask({:ticket, "repo-api", "held"}, request, [request: true] ++ opts)
    id
  end

  # Code Review's escalation: its first option continues into QA, or, with `move`, into the state
  # that move names.
  defp escalation(move) do
    continue = %{label: "Continue to QA", effect: "the ticket moves to QA and its QA run starts", recommended: true}
    continue = if move, do: DecisionMove.option(continue, move), else: continue
    options = [continue, %{label: "Send to Rework", effect: "the ticket moves to Rework with these reasons"}]
    ask("Code Review escalated MOT-60", "How should MOT-60 continue?", options, if(move, do: [], else: [confirm: "QA"]))
  end

  test "a pause the store refuses to lift is a 502", %{moves: moves} do
    held = %Issue{id: "held", identifier: "MOT-60", title: "Blocked work", state: "In Progress", repo_key: "repo-api"}
    put_issues([held])
    :ok = SymphonyElixir.Pauses.stop({:ticket, "repo-api", "held"}, DateTime.utc_now())
    release = fn _ticket, _held -> {:error, :boom} end

    assert error(post(:unblock, %{"issue_identifier" => "MOT-60"}, [release: release] ++ moves)) ==
             {502, "store_error", "couldn't lift the pause on MOT-60: :boom"}
  end

  test "undo takes the last move back", %{moves: moves} do
    assert post(:backlog, %{"issue_identifier" => "MOT-40"}, moves).status == 200
    parked = %Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: "Backlog"}
    put_issues([parked])

    conn = post(:undo, %{"issue_identifier" => "MOT-40"}, moves)

    assert conn.status == 200
    assert %{"move" => "undo", "undone" => "backlog", "to_state" => "In Progress"} = Jason.decode!(conn.resp_body)
    assert error(post(:undo, %{"issue_identifier" => "MOT-40"}, moves)) == {409, "move_not_allowed", "there is no move on MOT-40 to undo"}
  end

  test "a move the ticket's state doesn't allow is a 409", %{moves: moves} do
    assert error(post(:approve_plan, %{"issue_identifier" => "MOT-40"}, moves)) ==
             {409, "move_not_allowed", "MOT-40 is not a plan; approve_plan is for a plan"}
  end

  test "restart resets the ticket and moves it to In Progress", %{moves: moves} do
    pr_url = "https://github.com/example/repo/pull/40"

    put_issues([
      %Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: "Rework", repo_key: "default"}
    ])

    :ok = SymphonyElixir.TicketPullRequest.record_created("default", "pr", pr_url, "auto/MOT-40")

    conn =
      post(
        :restart,
        %{"issue_identifier" => "MOT-40", "reason" => "The approach is wrong"},
        [github: __MODULE__.OpenGitHub, workspace: __MODULE__.FakeWorkspace] ++ moves
      )

    assert conn.status == 200
    assert %{"move" => "restart", "from_state" => "Rework", "to_state" => "In Progress"} = Jason.decode!(conn.resp_body)
    assert_received {:memory_tracker_state_update, "pr", "In Progress"}
  end

  test "a reset GitHub refuses is a 502 restart_incomplete", %{moves: moves} do
    pr_url = "https://github.com/example/repo/pull/40"

    put_issues([
      %Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: "Rework", repo_key: "default"}
    ])

    :ok = SymphonyElixir.TicketPullRequest.record_created("default", "pr", pr_url, "auto/MOT-40")

    assert error(
             post(
               :restart,
               %{"issue_identifier" => "MOT-40", "reason" => "No"},
               [github: __MODULE__.RefusingCloseGitHub, workspace: __MODULE__.FakeWorkspace] ++ moves
             )
           ) ==
             {502, "restart_incomplete", "MOT-40 was not restarted: GitHub refused to close #{pr_url} (:forbidden)"}
  end

  defmodule OpenGitHub do
    def fetch_activity(_pr_url, _opts), do: {:ok, %{state: "OPEN"}}
    def close(_pr_url, _opts), do: :ok
  end

  defmodule RefusingCloseGitHub do
    def fetch_activity(_pr_url, _opts), do: {:ok, %{state: "OPEN"}}
    def close(_pr_url, _opts), do: {:error, :forbidden}
  end

  defmodule FakeWorkspace do
    def remove_issue_workspaces_checked(_issue), do: :ok
  end

  test "a missing identifier, reason, picks or request comment is a 422", %{moves: moves} do
    actions = [
      :approve_plan,
      :rework,
      :restart,
      :decisions,
      :changes,
      :backlog,
      :cancel,
      :move,
      :unblock,
      :decide,
      :undo
    ]

    for action <- actions do
      assert error(post(action, %{"issue_identifier" => " "}, moves)) == {422, "invalid_request", "issue_identifier is required"}
    end

    assert error(post(:rework, %{"issue_identifier" => "MOT-40"}, moves)) == {422, "invalid_request", "reason is required"}
    assert error(post(:restart, %{"issue_identifier" => "MOT-40"}, moves)) == {422, "invalid_request", "reason is required"}
    assert error(post(:changes, %{"issue_identifier" => "MOT-30"}, moves)) == {422, "invalid_request", "reason is required"}
    assert error(post(:move, %{"issue_identifier" => "MOT-40"}, moves)) == {422, "invalid_request", "to is required"}

    for picks <- [nil, "B", [%{"question" => "Where?"}], ["B"]] do
      assert {422, "invalid_request", _message} = error(post(:decisions, %{"issue_identifier" => "MOT-30", "picks" => picks}, moves))
    end

    # A decision names the request it answers; only picks and the request are required.
    assert {422, "invalid_request", _message} = error(post(:decide, %{"issue_identifier" => "MOT-60"}, moves))

    assert error(post(:decide, %{"issue_identifier" => "MOT-60", "picks" => [%{"question" => "Where?", "answer" => "B"}]}, moves)) ==
             {422, "invalid_request", "question_id or request_comment_id is required"}
  end

  test "an unknown ticket is a 404 and a Linear failure a 502", %{moves: moves} do
    assert error(post(:backlog, %{"issue_identifier" => "MOT-404"}, moves)) == {404, "issue_not_found", "MOT-404 has no record in Symphony"}

    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, {:error, :boom})
    assert error(post(:backlog, %{"issue_identifier" => "MOT-40"}, moves)) == {502, "linear_error", "Linear request failed: :boom"}
    # The record keeps the move Linear refused; the next one starts from In Progress again.
    put_issues([%Issue{id: "pr", identifier: "MOT-40", title: "Add checkout", state: "In Progress", labels: []}])

    retry_ms = DateTime.to_unix(~U[2026-10-04 06:05:00.123Z], :millisecond)

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_update_issue_state_result,
      {:error, {:linear_rate_limited, retry_ms}}
    )

    assert error(post(:backlog, %{"issue_identifier" => "MOT-40"}, moves)) ==
             {502, "linear_error", "Linear is rate-limiting Symphony until 2026-10-04T06:05:00Z; try again then"}
  end

  test "a move Linear took only half of is a 502 that says what was done", %{moves: moves} do
    Application.put_env(:symphony_elixir, :memory_tracker_update_issue_state_result, [{:error, :boom}])

    assert error(post(:rework, %{"issue_identifier" => "MOT-30", "reason" => "Split it"}, moves)) ==
             {502, "move_incomplete", "posted the comment on MOT-30 and moved it to Rework in Symphony, but Linear refused the move (:boom); Symphony moves it in Linear again on its own"}
  end

  # Told of a release build's answer, as `SymphonyElixir.ReleaseBuild.delivered/2` is.
  defmodule ToldReleaseBuild do
    def delivered(sha, opts) do
      send(Keyword.fetch!(opts, :test), {:told, sha})
      :started
    end
  end

  test "decide with no ticket answers a question on Symphony itself by its id, and has whoever asked act on it (TP-1341)", %{moves: moves} do
    :ok = RunStore.clear()

    request = %{
      title: "The Symphony release build failed",
      question: "The build failed. Should Symphony rerun it, or wait for a fix?",
      why: "The build itself failed.",
      if_unanswered: "The app stays on its current version.",
      recommendation_reason: "A rerun costs nothing.",
      options: [%{label: "Rerun the build", effect: "Symphony reruns it.", recommended: true}, %{label: "Wait for a fix", effect: "Nothing is rerun."}]
    }

    {:ok, %{id: id}} = Questions.ask(:symphony, request, step: "release_build:abc")
    {:ok, %{id: repository_id}} = Questions.ask({:repository, "repo-api"}, request)
    moves = moves ++ [release_build: ToldReleaseBuild, release_build_opts: [test: self()]]
    picks = [%{"question" => request.title, "answer" => "Rerun the build"}]

    assert error(post(:decide, %{"question_id" => id}, moves)) == {422, "invalid_request", "picks must list each decision's question and answer"}
    assert error(post(:decide, %{"question_id" => "q-nope", "picks" => picks}, moves)) == {404, "question_not_found", "No open question q-nope on Symphony or a repository"}

    conn = post(:decide, %{"question_id" => id, "picks" => picks}, moves)
    assert conn.status == 200
    assert %{"move" => "decide", "subject" => "symphony", "repo_key" => nil, "question_id" => ^id, "option" => 1, "answered" => true} = Jason.decode!(conn.resp_body)
    assert_received {:told, "abc"}
    assert [%{state: :answered, answer: %{option: 1}}] = Questions.answered(:symphony)

    # A question that asked nothing of anyone else is answered, and nothing more happens.
    conn = post(:decide, %{"question_id" => repository_id, "picks" => [%{"question" => request.title, "answer" => "Wait for a fix"}]}, moves)
    assert %{"subject" => "repository", "repo_key" => "repo-api", "option" => 2} = Jason.decode!(conn.resp_body)
    refute_received {:told, _sha}

    # No ticket and no question id is a ticket's Decide, which needs a ticket.
    assert {422, "invalid_request", _message} = error(post(:decide, %{"picks" => picks}, moves))
  end

  # The Question service once someone else answered the question first.
  defmodule AnsweredFirst do
    def answer(_subject, _id, _answer, _opts), do: {:error, {:question_not_open, :answered}}
  end

  test "decide_subject needs a question id, and a question answered first by someone else is a conflict" do
    :ok = RunStore.clear()
    picks = [%{question: "Q", answer: "A"}]
    assert DirectorMoves.decide_subject(%{picks: picks, request_comment_id: "c-1"}) == {:error, {:invalid, "question_id is required"}}

    options = [%{label: "A", effect: "E.", recommended: true}, %{label: "B", effect: "F."}]
    request = %{title: "T", question: "Q?", why: "W.", if_unanswered: "U.", recommendation_reason: "R.", options: options}
    {:ok, %{id: id}} = Questions.ask(:symphony, request)

    assert DirectorMoves.decide_subject(%{picks: picks, question_id: id}, questions: AnsweredFirst) ==
             {:error, {:conflict, "Could not answer the question #{id}: {:question_not_open, :answered}"}}
  end

  defp post(action, params, moves) do
    conn(:post, "/api/v1/control/#{action}", Jason.encode!(params))
    |> put_req_header("content-type", "application/json")
    |> Phoenix.Controller.put_view(SymphonyElixirWeb.ErrorJSON)
    |> assign(:director_moves, moves)
    |> assign(:orchestrator, :no_orchestrator_in_this_test)
    |> Map.put(:params, params)
    |> Map.put(:body_params, params)
    |> then(&apply(ControlApiController, action, [&1, params]))
  end

  defp error(conn) do
    %{"error" => %{"code" => code, "message" => message}} = Jason.decode!(conn.resp_body)
    {conn.status, code, message}
  end

  # The request comment the pause projector wrote for the Question, as the ticket's record keeps it.
  defp project_comment(issue_id, question_id, comment_id) do
    record = RunStore.get_ticket_state(issue_id) || TicketState.new("default", issue_id)
    comments = %{question_id => %{comment: comment_id, reply: nil}}
    :ok = RunStore.put_ticket_state(%{record | projected: %{labels: [], section: nil, comments: comments}})
  end

  # The tickets as Linear holds them (the memory tracker the moves write to) and as Symphony's record
  # holds them, which the moves read: a ticket that routes to a repository gets its record, or the
  # record it has takes the ticket's state and fields.
  defp put_issues(issues) do
    Application.put_env(:symphony_elixir, :memory_tracker_issues, issues)

    Enum.each(issues, &put_record/1)
  end

  defp put_record(%Issue{} = issue) do
    case Resolver.with_repo_key(issue, Config.system!().repos) do
      %Issue{repo_key: repo_key} when is_binary(repo_key) -> put_record(issue, repo_key)
      # A ticket no route names, and no test placed in a repository, is the primary repository's.
      _unrouted when is_nil(issue.repo_key) -> put_record(issue, Config.repo_key!())
      _unrouted -> :ok
    end
  end

  defp put_record(%Issue{} = issue, repo_key) do
    fields = %{
      issue_identifier: issue.identifier,
      title: issue.title,
      phase: issue.state,
      labels: issue.labels,
      sub_issues: issue.sub_issues
    }

    put_or_update_record(issue.id, repo_key, fields)
  end

  defp put_or_update_record(issue_id, repo_key, fields) do
    case RunStore.get_ticket_state(issue_id) do
      nil -> :ok = RunStore.put_ticket_state(Map.merge(%{repo_key: repo_key, issue_id: issue_id}, fields))
      _record -> :ok = RunStore.update_ticket_state(issue_id, fields)
    end
  end
end
