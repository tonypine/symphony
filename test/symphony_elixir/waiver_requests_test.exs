defmodule SymphonyElixir.WaiverRequestsTest.WaivedMeanwhileSink do
  @moduledoc "The ticket's own record (`LocalSink`), whose open checks are read just before `meanwhile` of the context happens."

  alias SymphonyElixir.PhaseSteps.LocalSink

  for {name, arity} <- LocalSink.__info__(:functions), {name, arity} != {:unproved_checks, 1} do
    arguments = Macro.generate_arguments(arity, __MODULE__)
    defdelegate unquote(name)(unquote_splicing(arguments)), to: LocalSink
  end

  def unproved_checks(context) do
    checks = LocalSink.unproved_checks(context)
    context.meanwhile.()
    checks
  end
end

defmodule SymphonyElixir.WaiverRequestsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Conductor, Questions, TicketChecks, TicketEvents, TicketPlan, WaiverRequests}
  alias SymphonyElixir.Conductor.{Facts, Watch}
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PhaseSteps.{LocalSink, RemoteSink}
  alias SymphonyElixir.RemoteRuns.{RunToken, TicketContext, ToolCalls}
  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient}
  alias SymphonyElixir.WaiverRequestsTest.WaivedMeanwhileSink
  alias SymphonyElixirWeb.Endpoint

  @repo_key "default"
  @steps [
    %Step{id: "code", title: "Write the code", mode: "delegated"},
    %Step{id: "plan_checks", title: "The plan's checks are proved", mode: "machine", command: [%{run: "symphony:checks", when: "always"}], on_fail: "code", timeout_ms: 60_000},
    %Step{id: "handoff", title: "Hand off", mode: "delegated"}
  ]
  @plan %{
    shape: "single",
    layers: ["engine"],
    summary: "s",
    text: "t",
    size: %{tokens: 1, runs: 1},
    reason: "Grooming",
    by: "grooming",
    checks: [
      %{id: "c1", kind: "outcome", statement: "The export works.", proof: "test"},
      %{id: "c2", kind: "evidence", statement: "The gate builds the image.", proof: "test"},
      %{id: "c3", kind: "evidence", statement: "The notice is sent.", proof: "test"}
    ]
  }

  setup do
    n = System.unique_integer([:positive])
    issue_id = "waiver-#{n}"
    run_id = "run-waiver-#{n}"
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: issue_id, issue_identifier: "WAIVE-#{n}", phase: "In Progress"})
    {:ok, _plan} = TicketPlan.write(@repo_key, issue_id, @plan)
    {:ok, _started} = TicketEvents.record(@repo_key, issue_id, "run.started", %{run_id: run_id, run_kind: "implementation"}, run_id: run_id)
    %{issue_id: issue_id, run_id: run_id, identifier: "WAIVE-#{n}"}
  end

  defp ask!(ctx, check_id, reason \\ "Only a real build shows it.") do
    {:ok, event} = TicketEvents.record(@repo_key, ctx.issue_id, "check.waiver_requested", %{check_id: check_id, reason: reason}, actor: {:agent, ctx.run_id, "implementation"})
    event
  end

  defp waive!(ctx, check_id), do: {:ok, _waived} = TicketChecks.waive(@repo_key, ctx.issue_id, check_id, "Nothing can test it.", by: :person)

  defp list(ctx), do: ctx.issue_id |> Facts.events() |> WaiverRequests.list(ctx.run_id)
  defp states(ctx), do: Map.new(list(ctx), &{&1.check_id, &1.state})
  defp events(ctx, type), do: ctx.issue_id |> Facts.events() |> Enum.filter(&(&1.type == type))
  defp failed_turn(ctx), do: WaiverRequests.record_unanswered(ctx.issue_id, ctx.run_id, WaiverRequests.waiting(Facts.events(ctx.issue_id), ctx.run_id), "turn_failed")

  defp asked_person!(ctx, step) do
    payload = %{question_id: "q-#{System.unique_integer([:positive])}", title: "Open checks", question: "What now?", step: step}
    {:ok, _asked} = TicketEvents.record(@repo_key, ctx.issue_id, "question.asked", payload)
  end

  defp completed!(ctx, step, outcome) do
    payload = %{step_id: step, title: step, mode: "machine", outcome: outcome} |> Map.merge(if outcome == "failed", do: %{returns_to: "code"}, else: %{})
    {:ok, _completed} = TicketEvents.record(@repo_key, ctx.issue_id, "step.completed", payload, run_id: ctx.run_id)
  end

  defp watch_on! do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> "conductor:\n  enabled: true\n  watch:\n    enabled: true\n    max_turns_per_run: 1\n")
    Cache.clear()
  end

  describe "list/2" do
    test "gives the run's newest request for each open check, and none of another run's or of a run with no id", ctx do
      assert list(ctx) == []
      ask!(ctx, "c2", "An older reason.")
      %{id: newest} = ask!(ctx, "c2")
      ask!(ctx, "c3")
      ask!(%{ctx | run_id: "run-another"}, "c1")

      assert [%{id: ^newest, check_id: "c2", reason: "Only a real build shows it.", state: :waiting, failed_turns: 0}, %{check_id: "c3"}] = list(ctx)
      assert WaiverRequests.list(Facts.events(ctx.issue_id), nil) == []
    end

    test "a waived check, and one a plan version changed, hold nothing any more; one it kept still waits", ctx do
      for id <- ["c1", "c2", "c3"], do: ask!(ctx, id)
      waive!(ctx, "c1")
      assert states(ctx) == %{"c2" => :waiting, "c3" => :waiting}

      [first, second, third] = @plan.checks
      {:ok, _plan} = TicketPlan.write(@repo_key, ctx.issue_id, %{@plan | checks: [first, %{second | statement: "The gate names the image."}, third]} |> Map.put(:reason, "It was too wide."))
      assert states(ctx) == %{"c3" => :waiting}
    end

    test "a request made before the ticket had its plan holds nothing", ctx do
      asked = ask!(ctx, "c2")
      events = Facts.events(ctx.issue_id)
      assert WaiverRequests.list([asked | Enum.reject(events, &(&1.id == asked.id))], ctx.run_id) == []
    end

    test "a refusal settles its own request, not a later one", ctx do
      ask!(ctx, "c2")
      [request] = list(ctx)
      {:ok, _refused} = WaiverRequests.refuse(ctx.issue_id, request, "Test the build script.")
      assert [%{state: :refused, refusal: "Test the build script."}] = list(ctx)

      # It stands until the plan's checks step gave it to the run.
      for {step, outcome} <- [{"build", "failed"}, {"plan_checks", "passed"}], do: completed!(ctx, step, outcome)
      assert states(ctx) == %{"c2" => :refused}
      completed!(ctx, "plan_checks", "failed")
      assert states(ctx) == %{}

      ask!(ctx, "c2")
      assert states(ctx) == %{"c2" => :waiting}
    end

    test "two turns without an answer, or a watch that is off, leave it unanswered until the step asked the person", ctx do
      ask!(ctx, "c2")
      failed_turn(ctx)
      assert [%{state: :waiting, failed_turns: 1}] = list(ctx)
      failed_turn(ctx)
      assert [%{state: :unanswered, failed_turns: 2}] = list(ctx)
      # One given up is counted no further.
      failed_turn(ctx)
      assert length(events(ctx, "check.waiver_unanswered")) == 2

      asked_person!(ctx, "code")
      assert states(ctx) == %{"c2" => :unanswered}
      asked_person!(ctx, "plan_checks")
      assert list(ctx) == []
    end
  end

  describe "await_answers/3" do
    defp await(ctx, check_ids), do: Task.async(fn -> LocalSink.await_waiver_answers(%{repo_key: @repo_key, issue_id: ctx.issue_id, run_id: ctx.run_id}, check_ids) end)

    test "ends as the last answer is recorded, with the refusals' words", ctx do
      watch_on!()
      ask!(ctx, "c2")
      ask!(ctx, "c3")
      wait = await(ctx, ["c2", "c3"])
      waive!(ctx, "c3")
      refute Task.yield(wait, 50)
      # Another ticket's event ends nothing.
      {:ok, _note} = TicketEvents.record(@repo_key, "waiver-another-ticket", "note", %{text: "Elsewhere."})

      [request] = list(ctx)
      {:ok, _refused} = WaiverRequests.refuse(ctx.issue_id, request, "Test the script.")
      assert Task.await(wait) == {:ok, %{refused: [%{check_id: "c2", reason: "Test the script."}], unanswered: []}}
    end

    test "with the watch off, no answer comes, at once", ctx do
      ask!(ctx, "c2")
      assert Task.await(await(ctx, ["c2"])) == {:ok, %{refused: [], unanswered: ["c2"]}}
      assert [%{payload: %{check_id: "c2", cause: "watch_off"}}] = events(ctx, "check.waiver_unanswered")
    end

    test "ends when the run ended", ctx do
      watch_on!()
      ask!(ctx, "c2")
      wait = await(ctx, ["c2"])
      {:ok, _ended} = TicketEvents.record(@repo_key, ctx.issue_id, "run.ended", %{run_id: ctx.run_id, run_kind: "implementation", exit: "stopped"}, run_id: ctx.run_id)
      assert Task.await(wait) == {:error, :run_ended}
    end
  end

  # The step list's walker with the runner's sink, against the Run API's own controller: the run's
  # request goes through the forwarded ledger tool, the Conductor's watch looks at it, its model's
  # answer is the test's, and the wait for the answer ends the step.
  describe "a run on a host whose plan's checks step waits for the Conductor" do
    setup ctx do
      previous = Application.get_env(:symphony_elixir, Endpoint, [])
      Application.put_env(:symphony_elixir, Endpoint, Keyword.merge(previous, server: false, secret_key_base: String.duplicate("s", 64)))
      on_exit(fn -> Application.put_env(:symphony_elixir, Endpoint, previous) end)
      start_supervised!({Endpoint, []})

      # Each request is answered before the Conductor is, so the wait goes on over several.
      wait_ms = Application.get_env(:symphony_elixir, :run_api_response_wait_ms)
      Application.put_env(:symphony_elixir, :run_api_response_wait_ms, 20)
      on_exit(fn -> SymphonyElixir.TestSupport.restore_app_env(:run_api_response_wait_ms, wait_ms) end)

      for check_id <- ["c1", "c3"], do: waive!(ctx, check_id)
      ticket = %{repo_key: @repo_key, issue_id: ctx.issue_id, identifier: ctx.identifier}
      spec = %{run_id: ctx.run_id, kind: "implementation", steps: [], ticket: ticket}
      :ok = RunStore.put_run_spec(ctx.run_id, spec)
      on_exit(fn -> RunStore.delete_run_spec(ctx.run_id) end)
      {token, _digest} = RunToken.mint(ctx.run_id)

      directory = Path.join(System.tmp_dir!(), "waiver-walk-#{System.unique_integer([:positive])}")
      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf(directory) end)
      buffer = :"waiver_buffer_#{System.unique_integer([:positive])}"
      client = :"waiver_client_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: directory, name: buffer, on_append: fn -> RunApiClient.flush(client) end})
      api = [api_url: "https://symphony.test/run-api/#{ctx.run_id}", run_token: fn -> token end, req_options: [plug: Endpoint]]
      runner = [name: client, buffer: buffer, on_stop: fn _reason -> :ok end, backoff_ms: {1, 2}]
      start_supervised!({RunApiClient, runner ++ api})

      context = %{
        repo_key: @repo_key,
        issue_id: ctx.issue_id,
        identifier: ctx.identifier,
        run_id: ctx.run_id,
        harness_id: "claude",
        workspace: directory,
        changes: %{changed: [], existing: [], tests: []},
        sink: RemoteSink,
        report_buffer: buffer,
        run_api: client,
        ticket_context: TicketContext.empty()
      }

      %{context: context, client: client}
    end

    # The Conductor's watch over the run, each of its turns answered by `answer.(prompt)`.
    defp start_watch!(ctx, answer) do
      run = %{
        issue_id: ctx.issue_id,
        run_id: ctx.run_id,
        repo_key: @repo_key,
        identifier: ctx.identifier,
        started_at: DateTime.utc_now(),
        run_profile: %{kind: :implementation, model: "m", harness: "claude"}
      }

      name = :"waiver_watch_#{System.unique_integer([:positive])}"

      start_turn = fn run, trigger, watch ->
        Task.start(fn ->
          Conductor.watch(run, trigger, turn: fn _plan, _issue, _run_id, prompt -> {:ok, [Jason.encode!(Map.merge(%{"instructions" => nil}, answer.(prompt)))], 5} end)
          send(watch, {:watch_done, run.run_id})
        end)
      end

      pid = start_supervised!({Watch, name: name, tick_ms: 3_600_000, running: fn -> [run] end, start_turn: start_turn})
      send(pid, :tick)
      :sys.get_state(pid)
      pid
    end

    defp ask_through_tool(ctx) do
      arguments = %{"type" => "check.waiver_requested", "payload" => %{"check_id" => "c2", "reason" => "Only a real build shows it."}}
      {:ok, %{"content" => [%{"text" => text}], "isError" => refused?}} = RunApiClient.call_tool("ticket_record", arguments, ctx.client)
      {refused?, Jason.decode!(text)}
    end

    defp walk_checks(ctx), do: PhaseSteps.run_machine_steps(@steps, Enum.at(@steps, 1), ctx.context)
    defp walking(ctx), do: Task.async(fn -> walk_checks(ctx) end)

    # The model's answer once the test lets it go.
    defp held_answer(test, answer) do
      fn prompt ->
        send(test, {:turn, self(), prompt})
        receive do: (:answer -> answer)
      end
    end

    test "a waived check passes the step, which waited meanwhile and asked nobody", ctx do
      watch_on!()
      start_watch!(ctx, held_answer(self(), %{"waive" => [%{"check_id" => "c2", "reason" => "No test builds an image."}]}))

      assert {false, %{"note" => "The Conductor looks at it now." <> _}} = ask_through_tool(ctx)
      assert_receive {:turn, turn, prompt}
      assert prompt =~ ~s("waiver_requests": [)
      walk = walking(ctx)
      refute Task.yield(walk, 100)
      send(turn, :answer)

      assert {:turn, %Step{id: "handoff"}, nil} = Task.await(walk)
      assert [%{payload: %{check_id: "c2", reason: "No test builds an image."}}] = ctx |> events("check.waived") |> Enum.filter(&(&1.payload.check_id == "c2"))
      assert events(ctx, "question.asked") == []
      assert RunApiClient.await_delivered(ctx.client) == :ok
      assert [%{payload: %{step_id: "plan_checks", outcome: "passed"}}] = events(ctx, "step.completed")
      assert events(ctx, "note") == []
    end

    test "a check waived while the step reads what is open passes it", ctx do
      watch_on!()
      ask!(ctx, "c2")
      context = Map.merge(ctx.context, %{sink: WaivedMeanwhileSink, meanwhile: fn -> waive!(ctx, "c2") end})

      assert {:turn, %Step{id: "handoff"}, nil} = PhaseSteps.run_machine_steps(@steps, Enum.at(@steps, 1), context)
    end

    test "a refused one goes back to the code step with the Conductor's words", ctx do
      watch_on!()
      start_watch!(ctx, fn _prompt -> %{"refuse_waiver" => [%{"check_id" => "c2", "reason" => "Test the build script with a fake docker."}]} end)

      assert {false, _recorded} = ask_through_tool(ctx)
      assert {:turn, %Step{id: "code"}, %{output: output}} = walk_checks(ctx)
      assert output =~ "The Conductor did not waive 1 check(s) you asked it to waive."
      assert output =~ "- [c2] The gate builds the image.\n  The Conductor's answer: Test the build script with a fake docker."
      assert events(ctx, "question.asked") == []

      # The run goes on without doing it: the check is open with no request, so the step fails as it does.
      assert RunApiClient.await_delivered(ctx.client) == :ok
      assert {:turn, %Step{id: "code"}, %{output: again}} = walk_checks(ctx)
      assert again =~ "record `check.waiver_requested` with `mcp__symphony__ticket_record`"
    end

    test "a check nobody asked about fails the step, which gives the refusals the Conductor made meanwhile with it", ctx do
      {:ok, _plan} =
        TicketPlan.write(@repo_key, ctx.issue_id, %{@plan | checks: @plan.checks ++ [%{id: "c4", kind: "evidence", statement: "The queue drains.", proof: "test"}]} |> Map.put(:reason, "A new check."))

      ask!(ctx, "c2")
      [request] = list(ctx)
      {:ok, _refused} = WaiverRequests.refuse(ctx.issue_id, request, "Test the script.")

      assert {:turn, %Step{id: "code"}, %{output: output}} = walk_checks(ctx)
      assert output =~ "The plan has 1 open check(s)"
      assert output =~ "- [c4] The queue drains. (test)"
      assert output =~ "- [c2] The gate builds the image.\n  The Conductor's answer: Test the script."
    end

    test "after two turns without an answer the person is asked, once for the request", ctx do
      watch_on!()
      test = self()

      watch =
        start_watch!(ctx, fn _prompt ->
          send(test, :turn)
          %{"update" => "I am leaving the run to work."}
        end)

      capture_log(fn ->
        assert {false, _recorded} = ask_through_tool(ctx)
        assert {:paused, %Step{id: "plan_checks"}, question_id} = walk_checks(ctx)

        assert [%{id: ^question_id, question: question, why: why, options: [%{label: "Send it back for the checks"}, %{label: "Waive them and pass it on"}, _cancel]}] =
                 Questions.open({:ticket, @repo_key, ctx.issue_id})

        assert question =~ "says nothing can prove these checks of its plan the way the plan says: [c2] The gate builds the image. (test)"
        assert why =~ "asked the Conductor to waive these, and got no answer"
      end)

      # Each turn was given its answer back once before it counted as failed.
      for _model_call <- 1..4, do: assert_received(:turn)
      refute_received :turn
      assert length(events(ctx, "check.waiver_unanswered")) == 2

      # Sent back by the person, the check is open with no request.
      :sys.get_state(watch)
      assert {:turn, %Step{id: "code"}, %{output: output}} = walk_checks(ctx)
      assert output =~ "The plan has 1 open check(s)"
    end

    test "a wait Symphony lost over a restart is asked again, and the request is looked at after it", ctx do
      watch_on!()
      assert {false, _recorded} = ask_through_tool(ctx)
      walk = walking(ctx)
      calls = Process.whereis(ToolCalls)
      assert eventually(fn -> Enum.any?(:sys.get_state(calls).calls, fn {_id, call} -> call.run_id == ctx.run_id end) end)

      capture_log(fn ->
        monitor = Process.monitor(calls)
        Process.exit(calls, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^calls, :killed}

        # The watch starts with Symphony and looks at what waits.
        start_watch!(ctx, fn _prompt -> %{"waive" => [%{"check_id" => "c2", "reason" => "No test builds an image."}]} end)
        assert {:turn, %Step{id: "handoff"}, nil} = Task.await(walk)
      end)
    end

    test "a wait of a run that ended, of no run, or for nothing is refused", ctx do
      {:ok, _ended} = TicketEvents.record(@repo_key, ctx.issue_id, "run.ended", %{run_id: ctx.run_id, run_kind: "implementation", exit: "stopped"}, run_id: ctx.run_id)
      assert {:error, {:status, 409, %{"error" => %{"code" => "run_ended"}}}} = RunApiClient.await_waiver_answers(["c2"], ctx.client)
      assert {:error, {:status, 422, %{"error" => %{"code" => "invalid_check_ids"}}}} = RunApiClient.await_waiver_answers([], ctx.client)

      # The step then fails as it does for a check nobody asked about.
      capture_log(fn ->
        assert {false, _recorded} = ask_through_tool(ctx)
        assert {:turn, %Step{id: "code"}, %{output: "$ symphony:checks\nThe plan has 1 open check(s)" <> _}} = walk_checks(ctx)
      end)

      :ok = RunStore.delete_run_spec(ctx.run_id)
      assert {:error, {:status, 404, %{"error" => %{"code" => "not_found"}}}} = RunApiClient.await_waiver_answers(["c2"], ctx.client)
    end
  end
end
