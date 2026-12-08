defmodule SymphonyElixir.RemoteRuns.ForwardedTools do
  @moduledoc """
  Runs a tool a remote run's runner forwards (`POST /api/v1/runs/:run_id/tools/:name`,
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
  (`SymphonyElixir.Codex.DynamicTool`). The session holds no workspace: a tool that reads a file,
  fetches or pushes is not forwarded (`SymphonyElixir.McpServer.forwarded_tool_names/0`), the
  pull request tool opens the run's branch into its repository's base once it passes the dependency
  gate on that branch (`SymphonyElixir.RemoteRuns.PullRequestGate`), and the ledger tool
  (`ticket_record`) records as the agent of the run with today's writer rules
  (`SymphonyElixir.AgentTools.TicketLedger`), with no artifact, since the files of a remote run reach
  Symphony with its reports.
  """

  require Logger

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{Config, McpServer}
  alias SymphonyElixir.RemoteRuns.{PullRequestGate, RepoClone, RunSpec}
  alias SymphonyElixir.Repo.Status

  # The arguments that would name another ticket, repository or branch than the run's.
  @target_arguments ~w(issue_id issueId issue issue_identifier identifier ticket ticket_id repo_key head branch base)
  @pull_request_tool "github_create_pull_request"
  @task_supervisor SymphonyElixir.TaskSupervisor
  # How long a forwarded call may take, the pull request's dependency audit included.
  @timeout_ms 300_000
  @failed_output "The tool failed inside Symphony. Symphony logged the error; try again, or ask the Director if it keeps failing."

  @typedoc "The result of an MCP `tools/call`: the tool's output as text, and whether it refused."
  @type result :: %{String.t() => term()}

  @type refusal :: :not_forwarded | :unknown_run | :invalid_arguments

  @doc """
  Runs tool `name` with `arguments` for run `run_id`. `opts` are passed to the tool as a session's
  clients are (`linear_client`, `gh_runner`), below what the run's spec sets; `timeout_ms` bounds
  the call (5 minutes by default). `:not_forwarded` for a tool that is not forwarded, `:unknown_run`
  for a run with no spec, `:invalid_arguments` for arguments that are not an object. A tool that
  crashes or runs out of time is an error result with a fixed text; the error itself is logged.
  """
  @spec call(String.t(), String.t(), term(), keyword()) :: {:ok, result()} | {:error, refusal()}
  def call(run_id, name, arguments, opts \\ []) when is_binary(run_id) and is_binary(name) do
    with :ok <- forwarded(name),
         {:ok, spec} <- RunSpec.stored(run_id),
         {:ok, arguments} <- arguments(arguments) do
      {timeout_ms, opts} = Keyword.pop(opts, :timeout_ms, @timeout_ms)
      task = Task.Supervisor.async_nolink(@task_supervisor, fn -> run(run_id, name, arguments, spec, opts) end)

      case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, response} -> {:ok, mcp_result(response)}
        failure -> {:ok, failed(run_id, name, spec, failure)}
      end
    end
  end

  defp forwarded(name), do: if(name in McpServer.forwarded_tool_names(), do: :ok, else: {:error, :not_forwarded})

  defp arguments(arguments) when is_map(arguments), do: {:ok, Map.drop(arguments, @target_arguments)}
  defp arguments(_arguments), do: {:error, :invalid_arguments}

  defp run(run_id, name, arguments, %{ticket: ticket} = spec, opts) do
    repository = repository(ticket.repo_key)
    session = session(run_id, spec, repository)

    case gate(name, session, repository, spec, opts) do
      {:ok, session} -> DynamicTool.execute(name, arguments, Keyword.merge(opts, session))
      {:blocked, failure} -> failure
    end
  end

  # A pull request passes the dependency gate on the branch the run pushed, and its handoff is bound
  # to the head the gate read there.
  defp gate(@pull_request_tool, session, repository, spec, opts) do
    with {:ok, head} <- PullRequestGate.check(session[:issue], repository && repository.path, get_in(spec, [:repo, :branch]), opts) do
      {:ok, Keyword.update!(session, :command_security, &Map.put(&1, :head, head))}
    end
  end

  defp gate(_name, session, _repository, _spec, _opts), do: {:ok, session}

  defp mcp_result(response), do: %{"content" => [%{"type" => "text", "text" => response["output"]}], "isError" => response["success"] != true}

  defp failed(run_id, name, %{ticket: ticket}, failure) do
    reason = if failure, do: Exception.format_exit(elem(failure, 1)), else: "timeout"

    Logger.error(
      "remote_runs.forwarded_tool_failed issue_id=#{ticket.issue_id} issue_identifier=#{Map.get(ticket, :identifier)} " <>
        "run_id=#{run_id} tool=#{name} reason=#{reason}"
    )

    %{"content" => [%{"type" => "text", "text" => @failed_output}], "isError" => true}
  end

  # The session a tool of this run would have on the Mac, from the spec alone. A remote run is of a
  # coding kind (`SymphonyElixir.RemoteRuns.RunSpec`), whose session has no tool scope. A pull request
  # is opened from the run's branch (`current_branch`) into its ticket's repository's base, with
  # `gh` run in Symphony's clone of that repository (`cwd`, `SymphonyElixir.RemoteRuns.RepoClone`).
  defp session(run_id, %{ticket: ticket} = spec, repository) do
    github = repository && Status.github_repo(repository)
    security = %{origin_repo: github, origin_gh_repo: github, current_branch: get_in(spec, [:repo, :branch])}

    [
      issue: %{id: ticket.issue_id, identifier: Map.get(ticket, :identifier), repo_key: ticket.repo_key},
      issue_id: ticket.issue_id,
      workspace: nil,
      agent_tmp_dir: nil,
      comment_registry: nil,
      command_security: Map.put(security, :base_branch, Config.base_branch(ticket.repo_key)),
      cwd: repository && clone(ticket.repo_key),
      tool_scope: nil,
      run_id: run_id,
      run_kind: spec |> Map.get(:kind, "implementation") |> to_string()
    ]
  end

  defp clone(repo_key) do
    case RepoClone.path(repo_key) do
      {:ok, clone} -> clone
      {:error, :no_clone} -> nil
    end
  end

  defp repository(repo_key) do
    case Config.repo(repo_key) do
      {:ok, repository} -> repository
      {:error, _not_configured} -> nil
    end
  end
end
