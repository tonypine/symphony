defmodule SymphonyElixir.Runner.Mcp do
  @moduledoc """
  The tools a remote run's agent reaches over MCP (`SymphonyElixir.McpServer`), served by the runner.

  The agent sees one tool list, as on the Mac. The tools that act on the workspace
  (`SymphonyElixir.McpServer.local_tool_names/0`) answer in the sandbox, with the manifest the spec
  carried; the ones that need Symphony's state or credentials
  (`SymphonyElixir.McpServer.forwarded_tool_names/0`) go to the Run API
  (`POST /run-api/:run_id/tools/:name`, `SymphonyElixir.Runner.RunApiClient.call_tool/3`), which
  answers the MCP result the runner hands back. `session_options/3` puts this in a harness session's
  options; `forward_tool/3` is the forwarding.

  Two forwarded tools are handled on the way:

    * the question tool (`linear_request_human_action`) is asked as the run's question at the step
      the agent works on (`POST /questions`, `SymphonyElixir.RemoteRuns.RunQuestions`), so the
      Director's answer comes back down the control socket to the walk
      (`SymphonyElixir.Runner.Walk`). The agent gets the `question_id` to pause its step on. An
      option's `unlocks` goes with it, so the Director's pick grants those protected paths to the
      ticket as it does on the Mac.
    * an event the ledger tool (`ticket_record`) recorded is kept in the report buffer
      (`SymphonyElixir.Runner.ReportBuffer.remember/2`), so the walk reads the agent's end of a step
      as it reads the ledger on the Mac.
  """

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient, RunServices, Runtimes, UiSessions}

  @question_tool "linear_request_human_action"
  @run_token_variable "SYMPHONY_RUN_TOKEN"
  @ledger_tool "ticket_record"

  @typedoc "The result `SymphonyElixir.McpServer` takes from a tool: its text `output` and whether it `success`ed."
  @type tool_result :: %{String.t() => term()}

  @typedoc "Where forwarding reaches: the `step_id` the agent works on, the `run_api` client and the `report_buffer`."
  @type forwarding :: %{step_id: String.t(), run_api: GenServer.server(), report_buffer: GenServer.server()}

  @doc """
  The options a harness session (`SymphonyElixir.ClaudeCode.AppServer.start_session/2`) of the agent
  working on `step_id` takes in the runner: its tools forwarded (`forward_tool`), the sandbox the
  host provides (no Mac sandbox), the run's id, and what the workspace tools
  (`SymphonyElixir.AgentTools.CodeStep`) read: the `manifest`, the ticket's `repo_key`, the
  `base_branch`, the `report_buffer` they record to and `secrets`, which reads a secret the manifest
  names from the runner's environment (`secret_reader/1`). The harness launches with the runner's
  own `settings` (`harness_settings/0`), never Symphony's config, which the sandbox does not have,
  with the `model` and `effort` the spec's `agent` names (`run_profile`), and its CLI gets the credentials the spec names (`credential_variables`) from the runner's
  environment as it starts. In a QA run, the runner also answers the `ui_*` QA tools itself
  (`runner_tools`, `SymphonyElixir.Runner.UiTools`) through the pass's `ui_sessions`
  (`SymphonyElixir.Runner.UiSessions`). Every run answers `runtime_add` (`SymphonyElixir.Runner.Runtimes`)
  through the `agent_socket`, in the `workspace`, and `services` and `start_service`
  (`SymphonyElixir.Runner.RunServices`, with the options `run_services`). Options: `run_api`,
  `report_buffer`, `ui_sessions`, `agent_socket`, `workspace` and `run_services`.
  """
  @spec session_options(map(), String.t(), keyword()) :: keyword()
  def session_options(spec, step_id, options \\ []) do
    forwarding = %{
      step_id: step_id,
      run_api: Keyword.get(options, :run_api, RunApiClient),
      report_buffer: Keyword.get(options, :report_buffer, ReportBuffer)
    }

    [
      forward_tool: &forward_tool(&1, &2, forwarding),
      manifest: manifest(spec["manifest"]),
      sandbox: :host_provided,
      run_id: spec["run_id"],
      run_kind: spec["kind"],
      issue_id: get_in(spec, ["ticket", "issue_id"]),
      repo_key: get_in(spec, ["ticket", "repo_key"]),
      base_branch: get_in(spec, ["repo", "base_branch"]) || "main",
      report_buffer: forwarding.report_buffer,
      secrets: secret_reader(spec),
      settings: harness_settings(),
      run_profile: run_profile(spec["agent"]),
      credential_variables: List.wrap(spec["credentials"]),
      extra_env: %{"CLAUDE_ENV_FILE" => Runtimes.env_file()}
    ] ++ runner_tools(options, spec, forwarding.report_buffer)
  end

  # Every run answers `runtime_add` (`SymphonyElixir.Runner.Runtimes`), `services` and
  # `start_service` (`SymphonyElixir.Runner.RunServices`); a QA run the `ui_*` tools too.
  defp runner_tools(options, spec, report_buffer) do
    ui_sessions = Keyword.get(options, :ui_sessions)
    runtime_tool = Runtimes.tool_name()
    service_tools = RunServices.tool_names()
    service_options = Keyword.merge([report_buffer: report_buffer, manifest: manifest(spec["manifest"])], Keyword.get(options, :run_services, []))
    ui_specs = if ui_sessions, do: UiSessions.tools(ui_sessions), else: []

    call = fn
      ^runtime_tool, arguments ->
        Runtimes.call(Keyword.get(options, :agent_socket), Keyword.get(options, :workspace), arguments, report_buffer: report_buffer)

      name, arguments ->
        if name in service_tools,
          do: RunServices.call(name, Keyword.get(options, :agent_socket), spec["run_id"], arguments, service_options),
          else: UiSessions.call_tool(ui_sessions, name, arguments)
    end

    [runner_tools: %{specs: [Runtimes.tool_spec() | RunServices.tool_specs()] ++ ui_specs, call: call}]
  end

  # The harness launches with `--model` and `--effort` for what the spec names; none for what it leaves out.
  defp run_profile(%{} = agent), do: %{model: agent["model"], effort: agent["effort"]} |> Map.reject(fn {_key, value} -> is_nil(value) end)
  defp run_profile(_none), do: %{}

  @doc """
  The settings a harness session launches with in the runner: Claude Code (`claude` on the
  sandbox's PATH), asking no permission, as a run on the Mac does, with the defaults for everything
  else. The sandbox the host provides is the agent's sandbox, so no workspace root or Mac sandbox
  setting applies.
  """
  @spec harness_settings() :: Schema.t()
  def harness_settings do
    {:ok, settings} = Schema.parse(%{"execution" => %{"harnesses" => %{"claude" => %{"command" => "claude --dangerously-skip-permissions --verbose"}}}})
    settings
  end

  @doc """
  Reads a secret the spec's manifest names (`SymphonyElixir.RepoManifest.secret_names/1`) from the
  runner's environment, where the host agent put the values; any other name reads nothing. The run
  token and the credentials the spec names (the model's) are never a repository's secret: a
  manifest that names them gets no value.
  """
  @spec secret_reader(map()) :: (String.t() -> String.t() | nil)
  def secret_reader(spec) do
    allowed = RepoManifest.secret_names(spec["manifest"]) -- [@run_token_variable | List.wrap(spec["credentials"])]
    fn name -> if name in allowed, do: System.get_env(name) end
  end

  # The manifest the spec carries as a document, read as the workspace tools read it; nil when it is
  # none, so they refuse as for a repository with no manifest.
  defp manifest(document) when is_map(document) do
    case RepoManifest.from_document(document) do
      {:ok, manifest} -> manifest
      {:error, _reason} -> nil
    end
  end

  defp manifest(_none), do: nil

  @doc "Runs the forwarded tool `name` with `arguments` through the Run API (see the moduledoc)."
  @spec forward_tool(String.t(), map(), forwarding()) :: tool_result()
  def forward_tool(@question_tool, arguments, forwarding) do
    case RunApiClient.ask_question(question(arguments, forwarding.step_id), forwarding.run_api) do
      {:ok, %{"question_id" => question_id} = asked} ->
        success(%{requested: true, question_id: question_id, answer: asked["answer"]})

      other ->
        failure(other)
    end
  end

  def forward_tool(name, arguments, forwarding) do
    case RunApiClient.call_tool(name, arguments, forwarding.run_api) do
      {:ok, %{"content" => content, "isError" => error?}} ->
        output = Enum.map_join(content, "\n", &Map.get(&1, "text", ""))
        if name == @ledger_tool and not error?, do: remember(output, forwarding)
        %{"output" => output, "success" => not error?}

      other ->
        failure(other)
    end
  end

  defp question(arguments, step_id) do
    decision = Map.get(arguments, "decision") || %{}

    %{
      step_id: step_id,
      title: arguments["title"],
      why: arguments["why"],
      question: decision["question"],
      if_unanswered: arguments["if_unanswered"],
      recommendation_reason: decision["recommendation_reason"],
      options: Enum.map(List.wrap(decision["options"]), &Map.take(&1, ~w(label effect recommended tradeoffs unlocks)))
    }
  end

  defp remember(output, forwarding) do
    case Jason.decode(output) do
      {:ok, %{"event" => %{} = event}} -> ReportBuffer.remember(event, forwarding.report_buffer)
      _other -> :ok
    end
  end

  defp success(body), do: %{"output" => Jason.encode!(body), "success" => true}

  defp failure({:error, {:status, _status, %{"error" => error}}}), do: %{"output" => Jason.encode!(%{error: error}), "success" => false}
  defp failure(other), do: %{"output" => Jason.encode!(%{error: %{code: "run_api_unreachable", message: "Symphony did not answer the tool: #{inspect(other)}"}}), "success" => false}
end
