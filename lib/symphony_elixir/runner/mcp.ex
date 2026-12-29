defmodule SymphonyElixir.Runner.Mcp do
  # The largest artifact Symphony keeps by default (`ledger.artifact_max_bytes`); Symphony checks its own limit again.
  @artifact_max_bytes 52_428_800
  @artifact_max_mb div(@artifact_max_bytes, 1_048_576)

  @moduledoc """
  The tools a remote run's agent reaches over MCP (`SymphonyElixir.McpServer`), served by the runner.

  The agent sees one tool list, as on the Mac. The tools that act on the workspace
  (`SymphonyElixir.McpServer.local_tool_names/0`) answer in the sandbox, with the manifest the spec
  carried; the ones that need Symphony's state or credentials
  (`SymphonyElixir.McpServer.forwarded_tool_names/0`) go to the Run API
  (`POST /run-api/:run_id/tools/:name`, `SymphonyElixir.Runner.RunApiClient.call_tool/3`), which
  answers the MCP result the runner hands back. `session_options/3` puts this in a harness session's
  options; `forward_tool/3` is the forwarding.

  Some forwarded tools are handled on the way:

    * the question tool (`linear_request_human_action`) is asked as the run's question at the step
      the agent works on (`POST /questions`, `SymphonyElixir.RemoteRuns.RunQuestions`), so the
      Director's answer comes back down the control socket to the walk
      (`SymphonyElixir.Runner.Walk`). The agent gets the `question_id` to pause its step on. An
      option's `unlocks`, `waives`, `back_to_review` and `pause` go with it, so the Director's pick does what it
      does on the Mac: it grants those protected paths, hands the pull request back, or pauses the ticket.
    * the ledger tool's end of the `code` step `passed` is refused here, before it is forwarded,
      while the run's own last `run_tests` of a file failed or left a coverage gap, read from the
      run's reports (`SymphonyElixir.AgentTools.RunTests.handoff_refusal/2`): Symphony may not
      have them yet.
    * a proof by a test (`linear_record_walkthrough_proofs`, and the ledger tool's `check.proved` and
      `evidence`) is refused here, before it is forwarded, while the workspace does not hold a test it
      names, as the plan's checks step would refuse it later
      (`SymphonyElixir.AgentTools.TicketLedger.find_tests/3`): Symphony has no checkout to look in.
    * an event the ledger tool (`ticket_record`) recorded is kept in the report buffer
      (`SymphonyElixir.Runner.ReportBuffer.remember/2`), so the walk reads the agent's end of a step
      as it reads the ledger on the Mac.
    * the files the ledger tool attaches (`artifacts`) are in the sandbox, which Symphony cannot
      read: the runner checks each path here, where the workspace and the temp folder are (a regular
      file under the run's workspace, the sandbox's `$TMPDIR`, `System.tmp_dir/0`, or a QA pass's evidence folder, at most
      #{@artifact_max_mb} MB), reads it, and sends its name and bytes in place of the path (`artifact_files`,
      `SymphonyElixir.RemoteRuns.ForwardedTools`), the values of the run's secrets taken out
      as it is sent (`SymphonyElixir.Runner.RunApiClient`). A path it refuses (one outside the folders, or a
      file that is not text and holds such a value) is the tool's own `invalid_artifact` refusal,
      naming why, and nothing is sent.
  """

  alias SymphonyElixir.AgentTools.{RunTests, TicketLedger}
  alias SymphonyElixir.CheckProof
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.{PathSafety, PathUnlock, RepoManifest, Workspace, WorkspaceHead}
  alias SymphonyElixir.QaAgent.Verdict, as: QaVerdict
  alias SymphonyElixir.RemoteRuns.TransferLimits
  alias SymphonyElixir.Runner.{MissingRuntimes, Prepare, ReportBuffer, RunApiClient, RunServices, Runtimes}
  alias SymphonyElixir.Runner.{SecretRedaction, UiSessions}

  @question_tool "linear_request_human_action"
  @run_token_variable "SYMPHONY_RUN_TOKEN"
  @ledger_tool "ticket_record"
  @proofs_tool "linear_record_walkthrough_proofs"
  @verdict_tool "qa_verdict"

  @typedoc """
  The result `SymphonyElixir.McpServer` takes from a tool: its text `output`, whether it `success`ed, and
  the paths of the `pictures` the agent is shown with it (the `ui_*` tools').
  """
  @type tool_result :: %{String.t() => term()}

  @typedoc """
  Where forwarding reaches: the `step_id` the agent works on, the `run_api` client and the
  `report_buffer`, the folders a file may be attached from (the run's `workspace`, the
  sandbox's `tmp_dir` and a QA pass's `evidence_folder`), the `manifest` and the `host` that say which
  tests could run again here (`SymphonyElixir.AgentTools.RunTests.handoff_refusal/2`), and `on_question`, told the id of each question the agent asked and the
  answer it already has (nil for none): the step pauses on it.
  """
  @type forwarding :: %{
          required(:step_id) => String.t(),
          required(:run_api) => GenServer.server(),
          required(:report_buffer) => GenServer.server(),
          optional(:workspace) => Path.t() | nil,
          optional(:manifest) => RepoManifest.t() | nil,
          optional(:host) => MachinePlatform.t(),
          optional(:tmp_dir) => Path.t() | nil,
          optional(:evidence_folder) => Path.t() | nil,
          optional(:on_question) => (String.t(), map() | nil -> term()) | nil
        }

  @doc """
  The options a harness session (`SymphonyElixir.ClaudeCode.AppServer.start_session/2`) of the agent
  working on `step_id` takes in the runner: its tools forwarded (`forward_tool`), the sandbox the
  host provides (no Mac sandbox), the run's id, and what the workspace tools
  (`SymphonyElixir.AgentTools.CodeStep`) read: the `manifest`, the ticket's `repo_key`, the
  `base_branch`, the `report_buffer` they record to and `secrets`, which reads a secret the manifest
  names from the runner's environment (`secret_reader/1`). The harness launches with the runner's
  own `settings` (`harness_settings/1`), never Symphony's config, which the sandbox does not have,
  with the `model` and `effort` the spec's `agent` names (`run_profile`), and its CLI gets the credentials the spec names (`credential_variables`) from the runner's
  environment as it starts. `run_tests` and `run_checks` run their commands with the manifest's
  runtimes and the agent's environment, as the walk's machine steps do (`test_command_runner` and
  `checks_command_runner`, `SymphonyElixir.Runner.Prepare.command_runner/2`), and `run_tests` first starts the services its
  test runner needs (`start_test_services`, `SymphonyElixir.Runner.RunServices.start_for_tests/6`). In a QA run, and in a coding run that
  looks at its web app, the runner also answers the `ui_*` tools itself (`runner_tools`,
  `SymphonyElixir.Runner.UiTools`) through the run's `ui_sessions` (`SymphonyElixir.Runner.UiSessions`),
  which list `qa_verdict` for a QA run alone; a coding run keeps its scope, and its shell its test-command wrappers. Every run answers `runtime_add` (`SymphonyElixir.Runner.Runtimes`)
  through the `agent_socket`, in the `workspace`, and `services` and `start_service`
  (`SymphonyElixir.Runner.RunServices`, with the options `run_services`). Options: `run_api`,
  `report_buffer`, `ui_sessions`, `agent_socket`, `workspace`, `run_services`, `tmp_dir` (the
  sandbox's temp folder, `System.tmp_dir/0` by default), `evidence_folder` (a QA pass's, `SymphonyElixir.Runner.QaEvidence`), `on_question` (called with the id of each
  question the agent asked and the answer it already has, nil for none: its step pauses on it), `host` (the
  platform `run_tests` and `run_checks` run on, this machine's by default), `path_unlocks` (the
  ticket's grants of protected paths, `SymphonyElixir.PathUnlock`: the session's `unlocked_paths`)
  `desktop_jobs` (the host's desktop jobs the walk has on a macOS host,
  `SymphonyElixir.Runner.DesktopJobs`: `run_e2e_tests` runs its tests with them, and refuses
  without), `heavy_steps` (how `run_tests` and `run_e2e_tests` wait for their turn on the host,
  `SymphonyElixir.Runner.HeavySteps`), `take_guidance` (takes the Conductor's guidance waiting for the run, which goes to
  the agent with a tool's answer, `SymphonyElixir.McpServer`) and `run_command` (runs a shell command as
  `SymphonyElixir.Workspace.run_step_command/5`, its default; for tests).
  """
  @spec session_options(map(), String.t(), keyword()) :: keyword()
  def session_options(spec, step_id, options \\ []) do
    manifest = manifest(spec["manifest"])
    host = Keyword.get_lazy(options, :host, &MachinePlatform.current/0)

    forwarding = %{
      step_id: step_id,
      run_api: Keyword.get(options, :run_api, RunApiClient),
      report_buffer: Keyword.get(options, :report_buffer, ReportBuffer),
      workspace: Keyword.get(options, :workspace),
      manifest: manifest,
      host: host,
      tmp_dir: Keyword.get(options, :tmp_dir) || System.tmp_dir(),
      evidence_folder: Keyword.get(options, :evidence_folder),
      on_question: Keyword.get(options, :on_question)
    }

    [
      forward_tool: &forward_tool(&1, &2, forwarding),
      manifest: manifest,
      sandbox: :host_provided,
      run_id: spec["run_id"],
      run_kind: spec["kind"],
      tool_scope: tool_scope(spec["kind"]),
      issue_id: get_in(spec, ["ticket", "issue_id"]),
      repo_key: get_in(spec, ["ticket", "repo_key"]),
      base_branch: get_in(spec, ["repo", "base_branch"]) || "main",
      report_buffer: forwarding.report_buffer,
      secrets: secret_reader(spec),
      host: host,
      settings: harness_settings(spec),
      run_profile: run_profile(spec["agent"]),
      credential_variables: List.wrap(spec["credentials"]),
      # The protected paths a person's decision lets the ticket change: neither its settings nor its tools deny them.
      unlocked_paths: options |> Keyword.get(:path_unlocks, []) |> PathUnlock.paths(),
      extra_env: %{"CLAUDE_ENV_FILE" => Runtimes.env_file()}
    ] ++ workspace_command_runners(spec, options, forwarding) ++ runner_tools(options, spec, forwarding)
  end

  # A QA pass's agent has the QA tools it has on the Mac (`SymphonyElixir.Codex.DynamicTool.tool_specs/1`):
  # it is shown, and may call, those alone, as Symphony runs its forwarded calls in that scope too
  # (`SymphonyElixir.RemoteRuns.ForwardedTools`).
  defp tool_scope("qa"), do: :qa
  defp tool_scope(_kind), do: nil

  # `run_tests` and `run_checks` run their commands as the walk's machine steps do: with the
  # manifest's runtimes, the ones added during the run and the agent's environment
  # (`SymphonyElixir.Runner.Prepare.command_runner/3`). The runner's own PATH has no runtime: a
  # command run without them finds no `mix`. A program of the allow list the run lacks is installed
  # before the command answers (`SymphonyElixir.Runner.MissingRuntimes`), and the answer names the
  # runtimes the manifest does not declare and the ones not installed (`runtime_notes`).
  # `run_e2e_tests` runs its prepare
  # commands so too, and its tests as the End-to-end tests step does, as the host's desktop jobs.
  defp workspace_command_runners(spec, options, forwarding) do
    workspace = Keyword.get(options, :workspace)
    added = Keyword.get(options, :added_runtimes, &Runtimes.added/0)

    {runner, attempts} =
      MissingRuntimes.workspace_runner(Prepare.toolchain(spec["manifest"]),
        workspace: workspace,
        run_command: Keyword.get(options, :run_command, &Workspace.run_step_command/5),
        added_runtimes: added,
        install: Keyword.get(options, :install_runtime),
        agent_socket: Keyword.get(options, :agent_socket),
        report_buffer: forwarding.report_buffer
      )

    [
      test_command_runner: runner,
      start_test_services: &RunServices.start_for_tests(Keyword.get(options, :agent_socket), spec["run_id"], &1, &2, &3, build_service_options(spec, options, forwarding)),
      checks_command_runner: runner,
      runtime_notes: fn -> MissingRuntimes.notes(attempts, added.(), workspace) end,
      desktop_jobs: Keyword.get(options, :desktop_jobs),
      heavy_steps: Keyword.get(options, :heavy_steps),
      take_guidance: Keyword.get(options, :take_guidance)
    ]
  end

  # Every run answers `runtime_add` (`SymphonyElixir.Runner.Runtimes`), `services` and
  # `start_service` (`SymphonyElixir.Runner.RunServices`); a run with UI sessions (a QA run, a
  # coding run that looks at its web app) the `ui_*` tools too.
  defp runner_tools(options, spec, forwarding) do
    report_buffer = forwarding.report_buffer
    ui_sessions = Keyword.get(options, :ui_sessions)
    runtime_tool = Runtimes.tool_name()
    service_tools = RunServices.tool_names()
    ui_specs = if ui_sessions, do: UiSessions.tools(ui_sessions), else: []

    call = fn
      ^runtime_tool, arguments ->
        Runtimes.call(Keyword.get(options, :agent_socket), Keyword.get(options, :workspace), arguments, report_buffer: report_buffer)

      @verdict_tool, arguments ->
        with :ok <- qa_items_answered(forwarding), do: UiSessions.call_tool(ui_sessions, @verdict_tool, arguments)

      name, arguments ->
        if name in service_tools,
          do: RunServices.call(name, Keyword.get(options, :agent_socket), spec["run_id"], arguments, build_service_options(spec, options, forwarding)),
          else: UiSessions.call_tool(ui_sessions, name, arguments)
    end

    [runner_tools: %{specs: [Runtimes.tool_spec() | RunServices.tool_specs()] ++ ui_specs, call: call}]
  end

  defp build_service_options(spec, options, forwarding) do
    own = [report_buffer: forwarding.report_buffer, manifest: manifest(spec["manifest"]), workspace: Keyword.get(options, :workspace)]
    Keyword.merge(own, Keyword.get(options, :run_services, []))
  end

  # A QA run's verdict waits on its items (`SymphonyElixir.TicketItems`), as on the Mac: read from
  # Symphony's record through the Run API (`ticket_items`) at the call. One that cannot be read
  # holds the verdict too, and the agent calls again.
  defp qa_items_answered(forwarding) do
    case forward("ticket_items", %{}, forwarding) do
      %{"success" => true, "output" => output} -> open_items(Jason.decode(output))
      %{"output" => output} -> verdict_refusal("Symphony could not say whether this run's items are answered (#{output}). Call {{tool:qa_verdict}} again.")
    end
  end

  defp open_items({:ok, %{"open" => []}}), do: :ok
  defp open_items({:ok, %{"open" => [_ | _] = open}}), do: verdict_refusal(QaVerdict.describe_error({:open_items, open}))
  defp open_items(_unread), do: verdict_refusal("Symphony could not say whether this run's items are answered. Call {{tool:qa_verdict}} again.")

  defp verdict_refusal(detail),
    do: %{"output" => Jason.encode!(%{"error" => %{"code" => "invalid_verdict", "detail" => "The verdict was not recorded: " <> detail}}), "success" => false}

  # The harness launches with `--model` and `--effort` for what the spec names; none for what it leaves out.
  defp run_profile(%{} = agent), do: %{model: agent["model"], effort: agent["effort"]} |> Map.reject(fn {_key, value} -> is_nil(value) end)
  defp run_profile(_none), do: %{}

  @doc """
  The settings a harness session launches with in the runner: Claude Code (`claude` on the
  sandbox's PATH), asking no permission, as a run on the Mac does, with the defaults for everything
  else. The sandbox the host provides is the agent's sandbox, so no workspace root or Mac sandbox
  setting applies. The endpoint the spec's `agent` names (`base_url`, Symphony's
  `execution.providers.anthropic.base_url`) is Anthropic's here too, so Claude Code starts with it
  as `ANTHROPIC_BASE_URL`.
  """
  @spec harness_settings(map()) :: Schema.t()
  def harness_settings(spec) do
    execution = %{"harnesses" => %{"claude" => %{"command" => "claude --dangerously-skip-permissions --verbose"}}}

    execution =
      case get_in(spec, ["agent", "base_url"]) do
        url when is_binary(url) and url != "" -> Map.put(execution, "providers", %{"anthropic" => %{"base_url" => url}})
        _none -> execution
      end

    {:ok, settings} = Schema.parse(%{"execution" => execution})
    settings
  end

  @doc """
  The harness of the run's agent, by its id (`SymphonyElixir.Harnesses`), which spells Symphony's
  tools to it (`SymphonyElixir.ToolNames`): the one the spec names, else Claude Code, the one the
  runner starts.
  """
  @spec agent_harness(map()) :: String.t()
  def agent_harness(spec), do: get_in(spec, ["agent", "harness"]) || runner_harness()

  @doc "The harness the runner starts for a spec that names none: Claude Code."
  @spec runner_harness() :: String.t()
  def runner_harness, do: "claude"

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

  @doc "The texts nothing that leaves the run may carry: the values of the secrets the spec's manifest names (`SymphonyElixir.Runner.SecretRedaction`)."
  @spec secret_values(map()) :: [String.t()]
  def secret_values(spec), do: SecretRedaction.values(RepoManifest.secret_names(spec["manifest"]), secret_reader(spec))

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
        # The step pauses on it either way; an answer it already has resumes the step at once.
        on_question = Map.get(forwarding, :on_question)
        if is_function(on_question, 2), do: on_question.(question_id, asked["answer"])
        success(%{requested: true, question_id: question_id, answer: asked["answer"]})

      other ->
        failure(other)
    end
  end

  def forward_tool(@ledger_tool, arguments, forwarding) do
    with :ok <- code_step_handoff(arguments, forwarding),
         :ok <- proofs_hold(recorded_proofs(arguments), forwarding) do
      forward_ledger(arguments, forwarding)
    else
      {:refused, message} -> ledger_refusal(%{"reason" => "tests_not_passed", "message" => message})
      {:error, {:ticket_ledger, error}} -> ledger_refusal(error)
    end
  end

  def forward_tool(@proofs_tool, arguments, forwarding) do
    case arguments |> Map.get("proofs") |> named_proofs() |> proofs_hold(forwarding) do
      :ok -> forward(@proofs_tool, arguments, forwarding)
      {:error, {:ticket_ledger, error}} -> ledger_refusal(error)
    end
  end

  def forward_tool(name, arguments, forwarding), do: forward(name, arguments, forwarding)

  # The `code` step ends `passed` (or `skipped`, which the walk takes as passed) only once the run's
  # own last run_tests of each file passed, read from the run's reports here, where they are
  # recorded first (`RunTests.handoff_refusal/2`).
  defp code_step_handoff(%{"type" => "step.completed", "payload" => %{"step_id" => "code", "outcome" => outcome}}, forwarding)
       when outcome in ["passed", "skipped"],
       do: RunTests.handoff_refusal(Map.take(forwarding, [:report_buffer, :workspace, :manifest, :host]), nil)

  defp code_step_handoff(_arguments, _forwarding), do: :ok

  defp ledger_refusal(error), do: %{"output" => Jason.encode!(%{"error" => error}), "success" => false}

  # The proofs a call names, by the type of the event they are recorded as. One that names no test, or
  # is out of shape, is Symphony's to refuse.
  defp recorded_proofs(%{"type" => "check.proved", "payload" => %{"by" => "test"} = proof}), do: [{"check.proved", nil, proof}]
  defp recorded_proofs(%{"type" => "evidence", "payload" => %{"proof" => %{} = proof}}), do: [{"evidence", nil, proof}]
  defp recorded_proofs(_arguments), do: []

  # A check's proof names it by its id, a walkthrough step's by its number.
  defp named_proofs(proofs) do
    for %{} = proof <- List.wrap(proofs), step = proof["check"] || proof["step"], is_integer(step) or is_binary(step) do
      if is_integer(step), do: {"evidence", "step #{step}", proof}, else: {"check.proved", "check #{step}", proof}
    end
  end

  defp proofs_hold(proofs, forwarding) do
    context = Map.take(forwarding, [:workspace, :manifest])

    proofs
    |> Enum.reject(fn {_type, _name, proof} -> CheckProof.tests(proof) == [] end)
    |> Enum.group_by(&elem(&1, 0), fn {_type, name, proof} -> {name, proof} end)
    |> Enum.find_value(:ok, fn {type, named} -> with :ok <- TicketLedger.find_tests(context, type, named), do: nil end)
  end

  defp forward_ledger(%{"artifacts" => paths} = arguments, forwarding) when not is_nil(paths) do
    with {:ok, files} <- artifact_files(paths, forwarding),
         :ok <- one_request(files, paths) do
      forward(@ledger_tool, arguments |> Map.delete("artifacts") |> Map.put("artifact_files", files) |> on_workspace_head(forwarding), forwarding)
    else
      {:error, path, why} -> artifact_refusal(path, why)
    end
  end

  defp forward_ledger(arguments, forwarding), do: forward(@ledger_tool, on_workspace_head(arguments, forwarding), forwarding)

  # The event is recorded on the workspace's head, which only this side can read.
  defp on_workspace_head(arguments, %{workspace: workspace}) when is_binary(workspace) do
    case WorkspaceHead.read(workspace, nil) do
      nil -> arguments
      head -> Map.put(arguments, "workspace_head", head)
    end
  end

  defp on_workspace_head(arguments, _forwarding), do: arguments

  defp forward(name, arguments, forwarding) do
    case RunApiClient.call_tool(name, arguments, forwarding.run_api) do
      {:ok, %{"content" => content, "isError" => error?}} ->
        output = Enum.map_join(content, "\n", &Map.get(&1, "text", ""))
        if name == @ledger_tool and not error?, do: remember(output, forwarding)
        %{"output" => output, "success" => not error?}

      other ->
        failure(other)
    end
  end

  # Each attached file's name and bytes, every path checked before any is sent.
  defp artifact_files(paths, forwarding) when is_list(paths) do
    workspace = Map.get(forwarding, :workspace)
    roots = roots([workspace, Map.get(forwarding, :tmp_dir), Map.get(forwarding, :evidence_folder)])

    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, files} ->
      case artifact_file(path, workspace, roots) do
        {:ok, file} -> {:cont, {:ok, files ++ [file]}}
        {:error, why} -> {:halt, {:error, path, why}}
      end
    end)
  end

  defp artifact_files(paths, _forwarding), do: {:error, paths, "artifacts must be a list of file paths"}

  # The files go in one request, which stays under Cloudflare's 100 MB (`TransferLimits`).
  defp one_request(files, paths) do
    encoded = files |> Enum.map(&byte_size(&1["bytes"])) |> Enum.sum()
    most = TransferLimits.body_max_bytes() - TransferLimits.envelope_bytes()

    if encoded <= most,
      do: :ok,
      else: {:error, paths, "together they are #{div(encoded, 1_000_000)} MB as sent, more than the #{div(most, 1_000_000)} MB one call carries; attach them over several calls"}
  end

  defp artifact_file(path, workspace, roots) when is_binary(path) and path != "" do
    expanded = if is_binary(workspace), do: Path.expand(path, workspace), else: Path.expand(path)

    with {:ok, canonical} <- PathSafety.canonicalize(expanded),
         true <- Enum.any?(roots, &under?(canonical, &1)) || {:error, "it is outside the workspace and $TMPDIR (#{Enum.join(roots, ", ")})"},
         {:ok, %File.Stat{type: :regular, size: size}} when size <= @artifact_max_bytes <- File.lstat(expanded),
         {:ok, bytes} <- File.read(expanded),
         :ok <- SecretRedaction.check_file(bytes) do
      {:ok, %{"name" => Path.basename(expanded), "bytes" => Base.encode64(bytes)}}
    else
      {:ok, %File.Stat{type: :regular}} -> {:error, "it is larger than #{@artifact_max_mb} MB"}
      {:ok, %File.Stat{}} -> {:error, "it is not a regular file"}
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, _reason} -> {:error, "it cannot be read"}
    end
  end

  defp artifact_file(_path, _workspace, _roots), do: {:error, "it is not a path"}

  defp roots(folders) do
    for folder <- folders, is_binary(folder) and folder != "", {:ok, canonical} <- [PathSafety.canonicalize(Path.expand(folder))], do: canonical
  end

  defp under?(path, root), do: String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  # The ledger tool's own refusal of a file (`SymphonyElixir.AgentTools.TicketLedger`).
  defp artifact_refusal(path, why) do
    error = %{"reason" => "invalid_artifact", "message" => "The artifact #{inspect(path)} is refused: #{why}.", "path" => path}
    %{"output" => Jason.encode!(%{"error" => error}), "success" => false}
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
      options: Enum.map(List.wrap(decision["options"]), &Map.take(&1, ~w(label effect recommended tradeoffs unlocks waives back_to_review pause)))
    }
  end

  defp remember(output, forwarding) do
    case Jason.decode(output) do
      {:ok, %{"event" => %{} = event}} -> ReportBuffer.remember(event, forwarding.report_buffer)
      _other -> :ok
    end
  end

  defp success(body), do: %{"output" => Jason.encode!(body), "success" => true}

  # A body past the Run API's limit: the files of one `ticket_record` call together.
  defp failure({:error, {:status, 413, _body}}) do
    error = %{"reason" => "invalid_artifact", "message" => "The files are larger together than Symphony takes in one call: record them on separate events, or attach smaller files."}
    %{"output" => Jason.encode!(%{"error" => error}), "success" => false}
  end

  defp failure({:error, {:status, _status, %{"error" => error}}}), do: %{"output" => Jason.encode!(%{error: error}), "success" => false}
  defp failure(other), do: %{"output" => Jason.encode!(%{error: %{code: "run_api_unreachable", message: "The call to Symphony failed: #{FailureCause.describe(other)}."}}), "success" => false}
end
