defmodule SymphonyElixir.RemoteRuns.ForwardedTools do
  @moduledoc """
  Runs a tool a remote run's runner forwards (`POST /run-api/:run_id/tools/:name`,
  `SymphonyElixirWeb.RunApiController`): one of `SymphonyElixir.McpServer.forwarded_tool_names/0`,
  the tools that need Symphony's state or credentials (Linear, GitHub reads and comments, the
  ticket's ledger and repository, infrastructure, the Conductor's look at the code). The coding
  agent in the sandbox calls it over MCP as it would on the Mac; the runner sends its name and
  arguments here and hands the MCP result back.

  The sandbox runs untrusted code, so the tool's session is rebuilt from the run's spec
  (`SymphonyElixir.RunStore.get_run_spec/1`), never from the request: the run's ticket, its id and
  kind, the repository of its ticket and the run's branch. An argument that names a ticket, a
  repository or a branch (`issue_id`, `ticket`, `repo_key`, `head`, ...) is dropped, so every call
  acts on the run's own ticket and branch; the tools refuse any other argument they do not take
  (`SymphonyElixir.Codex.DynamicTool`). Each call is a session of its own, so what the run's tools
  remember from one call to the next (the comments, sub-issues and documents it created, what it
  asked a person, the heads it handed off) is the run's registry in the run store
  (`SymphonyElixir.AgentTools.Linear.CommentRegistry.for_run/1`), kept until the run's end is
  decided. The session holds no workspace: a tool that reads a file,
  fetches or pushes is not forwarded (`SymphonyElixir.McpServer.forwarded_tool_names/0`), the
  pull request tool opens the run's branch into its repository's base once it passes the dependency
  gate on that branch (`SymphonyElixir.RemoteRuns.PullRequestGate`), and the ledger tool
  (`ticket_record`) records as the agent of the run with today's writer rules
  (`SymphonyElixir.AgentTools.TicketLedger`).

  The run's workspace is in the sandbox too, so the runner sends its head with each call of that
  tool (`workspace_head`), and the event is recorded on it as on the Mac.

  The files that tool attaches are in the sandbox, so the runner sends each one's name and bytes
  (`artifact_files`: `[%{"name", "bytes"}]`, the bytes as base64, `SymphonyElixir.Runner.Mcp`) in
  place of its path. They are written to a folder of this call alone, which is the only folder the
  tool may ingest from (its session's `agent_tmp_dir`), kept in the artifact store with the event
  under the checks of any artifact (size, type), and the folder is removed. A path the sandbox
  names itself (`artifacts`) reads nothing here: the session has no folder but that one.

  A runner whose call got no answer, as Symphony's app restarted under it, sends it again with the
  same key (`call_key`), and the call never runs twice: the key is claimed in the run's registry
  before it runs. A ledger call's result is kept with the key and answered again. Any other call
  that ran before, or was cut off in its middle, answers `call_interrupted`, which says that what it
  did is not known. A call still running, or done minutes ago in this same Symphony, is found by its
  key before it comes here (`SymphonyElixir.RemoteRuns.ToolCalls`).
  """

  require Logger

  alias SymphonyElixir.AgentTools.{FailureAnswer, ToolCrash}
  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{Config, McpServer}
  alias SymphonyElixir.RemoteRuns.{PullRequestGate, RepoClone, RunSpec}
  alias SymphonyElixir.Repo.Status
  alias SymphonyElixir.ToolNames

  # The arguments that would name another ticket, repository or branch than the run's.
  @target_arguments ~w(issue_id issueId issue issue_identifier identifier ticket ticket_id repo_key head branch base)
  @pull_request_tool "github_create_pull_request"
  @ledger_tool "ticket_record"
  @task_supervisor SymphonyElixir.TaskSupervisor
  # How long a forwarded call may take, the pull request's dependency audit included.
  @timeout_ms 300_000
  @typedoc "The result of an MCP `tools/call`: the tool's output as text, and whether it refused."
  @type result :: %{String.t() => term()}

  @type refusal :: :not_forwarded | :unknown_run | :invalid_arguments | :unavailable

  @doc """
  Runs tool `name` with `arguments` for run `run_id`. `opts` are passed to the tool as a session's
  clients are (`linear_client`, `gh_runner`), below what the run's spec sets; `timeout_ms` bounds
  the call (5 minutes by default), `call_key` is the key its runner sent it with and `artifact_root`
  is where the folder of a call's attached files is made (the system's temp folder by default). `:not_forwarded` for a
  tool that is not forwarded, `:unknown_run` for a run with no spec, `:invalid_arguments` for arguments that are not an
  object, `:unavailable` when the key could not be claimed, so nothing ran. A tool that
  crashes or runs out of time is an error result that says so, with a reference; the error itself is
  logged under it.
  """
  @spec call(String.t(), String.t(), term(), keyword()) :: {:ok, result()} | {:error, refusal()}
  def call(run_id, name, arguments, opts \\ []) when is_binary(run_id) and is_binary(name) do
    with :ok <- forwarded(name),
         {:ok, spec} <- RunSpec.stored(run_id),
         {:ok, arguments} <- arguments(arguments) do
      {timeout_ms, opts} = Keyword.pop(opts, :timeout_ms, @timeout_ms)
      {key, opts} = Keyword.pop(opts, :call_key)
      call_once(run_id, name, key, fn -> run_in_time(run_id, name, arguments, spec, timeout_ms, opts) end)
    end
  end

  defp call_once(_run_id, _name, nil, run), do: {:ok, run.()}

  defp call_once(run_id, name, key, run) do
    registry = CommentRegistry.for_run(run_id)

    case CommentRegistry.claim_call(registry, key) do
      :new ->
        result = run.()
        if name == @ledger_tool, do: CommentRegistry.keep_call_result(registry, key, result)
        {:ok, result}

      {:made, %{} = result} ->
        {:ok, result}

      {:made, nil} ->
        {:ok, interrupted(name)}

      {:error, reason} ->
        Logger.warning("remote_runs.call_not_claimed run_id=#{run_id} tool=#{name} reason=#{inspect(reason)}")
        {:error, :unavailable}
    end
  end

  defp interrupted(name) do
    what_now = if name == @ledger_tool, do: "Record it again.", else: "Read it before you call it again."
    message = "Symphony restarted while it ran `#{ToolNames.marker_or_given(name)}`, so what the call did is not known. #{what_now}"
    mcp_result(%{"output" => Jason.encode!(%{"error" => %{"code" => "call_interrupted", "message" => message}}), "success" => false})
  end

  defp run_in_time(run_id, name, arguments, spec, timeout_ms, opts) do
    task = Task.Supervisor.async_nolink(@task_supervisor, fn -> run(run_id, name, arguments, spec, opts) end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, response} -> mcp_result(response)
      failure -> failed(run_id, name, spec, failure)
    end
  end

  defp forwarded(name), do: if(name in McpServer.forwarded_tool_names(), do: :ok, else: {:error, :not_forwarded})

  defp arguments(arguments) when is_map(arguments), do: {:ok, Map.drop(arguments, @target_arguments)}
  defp arguments(_arguments), do: {:error, :invalid_arguments}

  # The ledger tool with files from the sandbox: they are attached from a folder of this call.
  defp run(run_id, @ledger_tool, %{"artifact_files" => files} = arguments, spec, opts) do
    arguments = Map.drop(arguments, ["artifact_files", "artifacts"])
    root = Keyword.get_lazy(opts, :artifact_root, &System.tmp_dir!/0)
    folder = Path.join(root, "symphony-run-artifacts-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}")

    try do
      case received_files(files, folder) do
        {:ok, paths} -> run(run_id, @ledger_tool, Map.put(arguments, "artifacts", paths), spec, Keyword.put(opts, :artifact_folder, folder))
        :error -> invalid_artifact_files()
      end
    after
      File.rm_rf(folder)
    end
  end

  defp run(run_id, name, arguments, %{ticket: ticket} = spec, opts) do
    {artifact_folder, opts} = Keyword.pop(opts, :artifact_folder)
    {workspace_head, arguments} = Map.pop(arguments, "workspace_head")
    repository = repository(ticket.repo_key)
    session = run_id |> session(spec, repository) |> Keyword.merge(agent_tmp_dir: artifact_folder, workspace_head: commit(workspace_head))

    case gate(name, session, repository, spec, opts) do
      {:ok, session} -> DynamicTool.execute(name, arguments, Keyword.merge(opts, session))
      {:blocked, failure} -> failure
    end
  end

  # The head of the run's workspace, as its runner read it in the sandbox: a commit's name, or none.
  defp commit(head) when is_binary(head), do: if(head =~ ~r/\A[0-9a-f]{40,64}\z/, do: head)
  defp commit(_head), do: nil

  # Each file under its own folder, so two files of one name both keep it as their label.
  defp received_files(files, folder) when is_list(files) do
    files
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {file, index}, {:ok, paths} ->
      with %{"name" => name, "bytes" => encoded} when is_binary(name) and is_binary(encoded) <- file,
           true <- Path.basename(name) == name and name not in ["", ".", ".."],
           {:ok, bytes} <- Base.decode64(encoded) do
        path = Path.join([folder, Integer.to_string(index), name])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, bytes)
        {:cont, {:ok, paths ++ [path]}}
      else
        _malformed -> {:halt, :error}
      end
    end)
  end

  defp received_files(_files, _folder), do: :error

  defp invalid_artifact_files do
    error = %{"reason" => "invalid_artifact", "message" => "`artifact_files` must be a list of files, each a `name` with no folder and its `bytes` as base64."}
    %{"output" => Jason.encode!(%{"error" => error}), "success" => false}
  end

  # A pull request passes the dependency gate on the branch the run pushed, in the clone its push
  # landed in (`RepoClone`, as `GitEndpoint`), and its handoff is bound to the head the gate read there.
  defp gate(@pull_request_tool, session, repository, spec, opts) do
    with {:ok, head} <- PullRequestGate.check(session[:issue], repository && clone(spec.ticket.repo_key), get_in(spec, [:repo, :branch]), opts) do
      {:ok, Keyword.update!(session, :command_security, &Map.put(&1, :head, head))}
    end
  end

  defp gate(_name, session, _repository, _spec, _opts), do: {:ok, session}

  defp mcp_result(response), do: %{"content" => [%{"type" => "text", "text" => response["output"]}], "isError" => response["success"] != true}

  defp failed(run_id, name, %{ticket: ticket}, failure) do
    reason = if failure, do: Exception.format_exit(elem(failure, 1)), else: "timeout"
    %{"reference" => reference} = answer = FailureAnswer.crashed(ToolNames.marker_or_given(name))

    Logger.error(
      "remote_runs.forwarded_tool_failed issue_id=#{ticket.issue_id} issue_identifier=#{Map.get(ticket, :identifier)} " <>
        "run_id=#{run_id} tool=#{name} reference=#{reference} reason=#{reason}"
    )

    said = if failure, do: reason, else: "Symphony ran out of time for the call, and stopped it."
    ToolCrash.record(%{issue_id: ticket.issue_id, repo_key: ticket.repo_key, run_id: run_id}, name, reference, said)
    error = if failure, do: answer, else: timed_out(name, reference)
    mcp_result(%{"output" => Jason.encode!(%{"error" => error}), "success" => false})
  end

  defp timed_out(name, reference) do
    message =
      "Symphony ran out of time for `#{ToolNames.marker_or_given(name)}`, so what it did is not known: read it before you call it again. The ticket has it under the reference #{reference}."

    %{"code" => "tool_timeout", "message" => message, "reference" => reference}
  end

  # The session a tool of this run would have on the Mac, from the spec alone. A coding run's session
  # has no tool scope; a QA pass's (an epic review's pass too) has the QA scope it has on the Mac
  # (`SymphonyElixir.QaAgent.Steps`): the QA tools and the ticket's, and the parent's documents to
  # read (`linear_get_document`). It runs on a branch of its own (`qa/<ticket>`), so its reads of the pull
  # request name the one it judges (`pull_request_url`). A pull request
  # is opened from the run's branch (`current_branch`) into its ticket's repository's base, with
  # `gh` run in Symphony's clone of that repository (`cwd`, `SymphonyElixir.RemoteRuns.RepoClone`).
  defp session(run_id, %{ticket: ticket} = spec, repository) do
    github = repository && Status.github_repo(repository)

    security = %{
      origin_repo: github,
      origin_gh_repo: github,
      current_branch: get_in(spec, [:repo, :branch]),
      pull_request_url: get_in(spec, [:qa, :pr_url])
    }

    [
      issue: %{id: ticket.issue_id, identifier: Map.get(ticket, :identifier), repo_key: ticket.repo_key},
      issue_id: ticket.issue_id,
      workspace: nil,
      agent_tmp_dir: nil,
      comment_registry: CommentRegistry.for_run(run_id),
      command_security: Map.put(security, :base_branch, Config.base_branch(ticket.repo_key)),
      cwd: repository && clone(ticket.repo_key),
      tool_scope: tool_scope(spec),
      run_id: run_id,
      run_kind: spec |> Map.get(:kind, "implementation") |> to_string()
    ]
  end

  defp tool_scope(%{kind: kind}) when kind in [:qa, "qa"], do: :qa
  defp tool_scope(_spec), do: nil

  defp clone(repo_key) do
    case RepoClone.path(repo_key) do
      {:ok, clone} -> clone
      {:error, _missing} -> nil
    end
  end

  defp repository(repo_key) do
    case Config.repo(repo_key) do
      {:ok, repository} -> repository
      {:error, _not_configured} -> nil
    end
  end
end
