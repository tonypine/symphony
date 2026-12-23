defmodule SymphonyElixir.Linear.AuditCallersTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.TicketLedger
  alias SymphonyElixir.{AuditLog, McpServer, PhaseSteps, TicketEvents, TicketObservation, TicketState}
  alias SymphonyElixir.AuditLog.Writer
  alias SymphonyElixir.Config.Runs.Run
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Harnesses.ToolSession
  alias SymphonyElixir.Linear.{RateLimit, Usage}
  alias SymphonyElixir.Pauses.Projector
  alias SymphonyElixir.Setup.TeamCache

  @token "lin_api_audit_callers_token_123"

  # A tracker whose label writes go through the Linear client, as the real one's do.
  defmodule LabelTracker do
    alias SymphonyElixir.Linear.Client

    def set_machine_label(issue_id, label), do: write(issue_id, label)
    def clear_machine_label(issue_id, label), do: write(issue_id, label)

    defp write(issue_id, _label) do
      query = "mutation SymphonyRemoveIssueLabel($id: String!) { issueRemoveLabel(id: $id) { success } }"
      answer = fn _payload, _headers -> {:ok, %{status: 200, headers: %{}, body: %{"data" => %{}}}} end

      with {:ok, _body} <- Client.graphql(query, %{id: issue_id}, request_fun: answer), do: :ok
    end
  end

  # A tracker whose team reads go through the Linear client, as the real one's do.
  defmodule TeamTracker do
    alias SymphonyElixir.Linear.Client

    def team_workflow_states(team) do
      query = "query SymphonyTeamWorkflowStates($team: String!) { workflowStates { nodes { id } } }"
      answer = fn _payload, _headers -> {:ok, %{status: 200, headers: %{}, body: %{"data" => %{"workflowStates" => %{"nodes" => []}}}}} end

      with {:ok, _body} <- Client.graphql(query, %{team: team}, request_fun: answer), do: {:ok, []}
    end

    def team_labels(_team), do: {:ok, []}
    def projects_and_teams, do: {:ok, %{projects: [], teams: []}}
  end

  # A store that takes the projector's bookkeeping and holds nothing.
  defmodule NoStore do
    def get_ticket_state(_issue_id), do: nil
    def update_ticket_state(_issue_id, _attrs), do: :ok
  end

  setup do
    ensure_symphony_started!()
    RateLimit.reset()
    on_exit(&RateLimit.reset/0)
    tracker = [tracker_kind: "linear", tracker_api_token: @token, tracker_endpoint: "http://127.0.0.1:9/graphql"]
    write_workflow_file!(Workflow.workflow_file_path(), tracker)
    n = System.unique_integer([:positive])
    %{n: n, issue_id: "issue-callers-#{n}", run_id: "run-callers-#{n}"}
  end

  describe "an agent tool's Linear call through the tool server a run's harness calls" do
    test "is audited with the tool, the ticket, the repo, the run id and the run kind", ctx do
      repo_key = Config.repo_key!()
      server = :"audit-callers-mcp-#{ctx.n}"
      start_supervised!({McpServer, name: server})
      issue = %Issue{id: ctx.issue_id, identifier: "ACME-#{ctx.n}", title: "A ticket", repo_key: repo_key}

      linear_client = fn query, variables, opts ->
        answer = fn _payload, _headers -> {:ok, %{status: 200, headers: %{}, body: %{"data" => %{"attachmentLinkURL" => %{"success" => true}}}}} end
        Client.graphql(query, variables, Keyword.put(opts, :request_fun, answer))
      end

      # The session as the agent runner opens it for a run: the issue, the run and its profile.
      profile = %Run{kind: :rework, harness: "claude", command: "claude", provider: "anthropic", model: "m"}

      {:ok, session} =
        ToolSession.start(System.tmp_dir!(), nil, "claude",
          issue: issue,
          issue_id: issue.id,
          run_id: ctx.run_id,
          run_profile: profile,
          linear_client: linear_client,
          mcp_server: server,
          mcp_shim_path: "/tmp/shim"
        )

      socket = connect!(session)

      try do
        response =
          request!(socket, %{
            "name" => "linear_attach_url",
            "arguments" => %{"url" => "https://github.com/acme/app/pull/9", "title" => "The pull request"}
          })

        refute response["result"]["isError"]
      after
        :socket.close(socket)
        McpServer.stop_session(session, server: server)
      end

      assert [entry] = entries(run_id: ctx.run_id)

      assert %{
               "tool" => "linear_attach_url",
               "issue_id" => issue_id,
               "issue_identifier" => identifier,
               "repo_key" => ^repo_key,
               "run_id" => run_id,
               "run_kind" => "rework",
               "caller" => caller
             } = entry

      assert {issue_id, identifier, run_id} == {ctx.issue_id, issue.identifier, ctx.run_id}
      assert caller == "agent:" <> issue.identifier
    end
  end

  describe "a stepped run's step events" do
    test "make no Linear request: no comment is read and none is written", ctx do
      repo_key = Config.repo_key!()
      record = %{repo_key: repo_key, issue_id: ctx.issue_id, issue_identifier: "ACME-#{ctx.n}", phase: "In Progress"}
      :ok = RunStore.put_ticket_state(Map.put(record, :observed_at, DateTime.utc_now()))

      [build] =
        %Phases.Phase{}
        |> Phases.Phase.changeset(%{"steps" => [%{"id" => "build", "title" => "Build", "mode" => "machine", "command" => "make build", "timeout_ms" => 5_000}]})
        |> Ecto.Changeset.apply_action!(:validate)
        |> Map.fetch!(:steps)

      context = %{
        repo_key: repo_key,
        issue_id: ctx.issue_id,
        identifier: "ACME-#{ctx.n}",
        phase: "In Progress",
        run_id: ctx.run_id,
        workspace: System.tmp_dir!(),
        changes: %{changed: ["lib/a.ex"], existing: ["lib/a.ex"], tests: []},
        steps: [build],
        sink: SymphonyElixir.PhaseSteps.LocalSink,
        command_runner: fn _command, _env, _timeout_ms -> {:ok, {"built", 0}} end,
        on_step: fn _notice -> :ok end
      }

      # The machine step Symphony runs, then the delegated step the agent records.
      assert PhaseSteps.run_machine_step(build, context) == :passed
      session = %{issue: %Issue{id: ctx.issue_id, repo_key: repo_key}, run_id: ctx.run_id, run_kind: "implementation"}
      code = %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => "passed"}
      assert {:ok, _event} = TicketLedger.record(session, %{"type" => "step.completed", "payload" => code}, settings: Config.settings!())

      assert [_started, _built, _coded] = TicketEvents.query(ctx.issue_id, types: ["step.started", "step.completed"], limit: 10)
      Process.sleep(100)
      assert entries(issue: ctx.issue_id) == []
    end
  end

  describe "code that names itself only when no caller is set" do
    test "keeps the caller of the run that asked for it" do
      inner = fn -> Usage.with_default_caller(:pause_projector, &Usage.current_caller/0) end
      assert Usage.with_caller({:agent, "ACME-1"}, inner) == {:agent, "ACME-1"}
      assert Usage.with_default_caller(:pause_projector, &Usage.current_caller/0) == :pause_projector
    end
  end

  describe "Linear requests from code that knows who it is" do
    test "the pause projector's label writes are audited as its ticket's, under the pause projector", ctx do
      record = TicketState.new("default", ctx.issue_id, %{issue_identifier: "ACME-#{ctx.n}"})
      assert :ok = Projector.apply(record, tracker: LabelTracker, store: NoStore, labels: Projector.labels())

      assert [_one | _rest] = written = entries(issue: ctx.issue_id)
      assert Enum.all?(written, &match?(%{"caller" => "pause_projector", "repo_key" => "default"}, &1))
    end

    test "the setup checks' team reads are audited under setup", ctx do
      since = DateTime.utc_now()
      cache = TeamCache.new(ttl_ms: 60_000, tracker: TeamTracker)

      try do
        assert {:ok, []} = TeamCache.states(cache, "TEAM#{ctx.n}")
      after
        TeamCache.delete(cache)
      end

      assert [%{"caller" => "setup", "operation" => "SymphonyTeamWorkflowStates"}] = entries(operation: "SymphonyTeamWorkflowStates", since: since)
    end

    test "a webhook delivery's observation runs under the Linear webhook's caller" do
      test = self()
      observe = fn _parsed, _opts -> send(test, {:caller, Usage.current_caller()}) && :unchanged end
      delivery = {:issue, "create", %Issue{id: "issue-delivered"}, nil}

      assert TicketObservation.observe_delivery(delivery, observe_fun: observe) == :unchanged
      assert_received {:caller, :linear_webhook}
    end
  end

  defp entries(filters) do
    :ok = Writer.flush()
    {:ok, stream} = AuditLog.query(Keyword.merge([type: "linear_request", from: Date.add(Date.utc_today(), -1), to: Date.utc_today()], filters))
    Enum.to_list(stream)
  end

  defp connect!(%{transport: :tcp, tcp_port: port, token: token}), do: open!(:inet, %{family: :inet, addr: {127, 0, 0, 1}, port: port}, token)
  defp connect!(%{socket_path: path, token: token}), do: open!(:local, %{family: :local, path: path}, token)

  defp open!(family, address, token) do
    {:ok, socket} = :socket.open(family, :stream)
    :ok = :socket.connect(socket, address)
    :ok = :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
    socket
  end

  defp request!(socket, params) do
    :ok = :socket.send(socket, Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}) <> "\n")
    read!(socket, "")
  end

  defp read!(socket, buffer) do
    case String.split(buffer, "\n", parts: 2) do
      [line, _rest] when line != "" ->
        Jason.decode!(line)

      _more ->
        {:ok, data} = :socket.recv(socket)
        read!(socket, buffer <> data)
    end
  end
end
