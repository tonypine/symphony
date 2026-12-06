defmodule SymphonyElixir.Runner.Mcp do
  @moduledoc """
  The tools a remote run's agent reaches over MCP (`SymphonyElixir.McpServer`), served by the runner.

  The agent sees one tool list, as on the Mac. The tools that act on the workspace
  (`SymphonyElixir.McpServer.local_tool_names/0`) answer in the sandbox, with the manifest the spec
  carried; the ones that need Symphony's state or credentials
  (`SymphonyElixir.McpServer.forwarded_tool_names/0`) go to the Run API
  (`POST /api/v1/runs/:run_id/tools/:name`, `SymphonyElixir.Runner.RunApiClient.call_tool/3`), which
  answers the MCP result the runner hands back. `session_options/3` puts this in a harness session's
  options; `forward_tool/3` is the forwarding.

  Two forwarded tools are handled on the way:

    * the question tool (`linear_request_human_action`) is asked as the run's question at the step
      the agent works on (`POST /questions`, `SymphonyElixir.RemoteRuns.RunQuestions`), so the
      Director's answer comes back down the control socket to the walk
      (`SymphonyElixir.Runner.Walk`). The agent gets the `question_id` to pause its step on. An
      option's `unlocks` is not sent: a remote run's question cannot unlock a protected path.
    * an event the ledger tool (`ticket_record`) recorded is kept in the report buffer
      (`SymphonyElixir.Runner.ReportBuffer.remember/2`), so the walk reads the agent's end of a step
      as it reads the ledger on the Mac.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient}

  @question_tool "linear_request_human_action"
  @ledger_tool "ticket_record"

  @typedoc "The result `SymphonyElixir.McpServer` takes from a tool: its text `output` and whether it `success`ed."
  @type tool_result :: %{String.t() => term()}

  @typedoc "Where forwarding reaches: the `step_id` the agent works on, the `run_api` client and the `report_buffer`."
  @type forwarding :: %{step_id: String.t(), run_api: GenServer.server(), report_buffer: GenServer.server()}

  @doc """
  The options a harness session (`SymphonyElixir.ClaudeCode.AppServer.start_session/2`) of the agent
  working on `step_id` takes in the runner: its tools forwarded (`forward_tool`), the `manifest` the
  workspace tools read, the sandbox the host provides (no Mac sandbox), and the run's id. Options:
  `run_api` and `report_buffer`.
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
      issue_id: get_in(spec, ["ticket", "issue_id"])
    ]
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
      options: Enum.map(List.wrap(decision["options"]), &Map.take(&1, ~w(label effect recommended tradeoffs)))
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
