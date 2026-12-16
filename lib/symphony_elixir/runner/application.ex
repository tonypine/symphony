defmodule SymphonyElixir.Runner.Application do
  @moduledoc """
  The runner's supervision tree: what a remote run needs and nothing of Symphony's own (no
  orchestrator, no Linear, no web endpoint, no run store).

    * `SymphonyElixir.Runner.Answers`, where an answer meets the step waiting on it;
    * `SymphonyElixir.Runner.Steers`, the Conductor's guidance waiting for the next agent turn;
    * `SymphonyElixir.Runner.ReportBuffer`, the run's reports on disk, which calls the client
      after each append;
    * `SymphonyElixir.Runner.RunApiClient`, which delivers them;
    * `SymphonyElixir.Runner.ControlSocket`, the host agent's line to the run.

  The runner release only loads the `:symphony_elixir` application, so Symphony's own tree
  (`SymphonyElixir.Application`) never starts in it; `SymphonyElixir.Runner` starts this tree with
  `start/2`.
  """

  use Application

  alias SymphonyElixir.AgentProcesses
  alias SymphonyElixir.Runner.{Answers, ControlSocket, ReportBuffer, RunApiClient, Steers}

  @doc """
  Starts the tree. Options: `directory` (the run's buffer), `control_path` (the socket),
  `api_url`, `run_token` (a function returning it), `secret_values` (a function returning the texts no
  report may carry), `req_options`, `agent_processes` (the name of
  the agent process tracker, `SymphonyElixir.AgentProcesses` by default), and `on_end`, called with how
  the run ends: `:stopped`, `:cancelled` or `{:reports_refused, reason}`.
  """
  @impl true
  def start(_type, options) do
    on_end = Keyword.fetch!(options, :on_end)

    directory = Keyword.fetch!(options, :directory)

    # First, so it stops last: the agent's process groups never outlive the runner. A BEAM that
    # already tracks its agents (Symphony's own, in its tests) keeps its tracker.
    tracker_name = Keyword.get(options, :agent_processes, AgentProcesses)
    tracker = if Process.whereis(tracker_name), do: [], else: [{AgentProcesses, name: tracker_name, ledger_path: Path.join(directory, "agent_processes.json")}]

    children =
      tracker ++
        [
          Answers,
          Steers,
          {ReportBuffer, directory: directory, on_append: &RunApiClient.flush/0, secret_values: Keyword.get(options, :secret_values, fn -> [] end)},
          {RunApiClient,
           api_url: Keyword.fetch!(options, :api_url),
           run_token: Keyword.fetch!(options, :run_token),
           req_options: Keyword.get(options, :req_options, []),
           on_stop: fn reason -> on_end.({:reports_refused, reason}) end},
          {ControlSocket,
           path: Keyword.fetch!(options, :control_path), on_answer: &Answers.deliver/2, on_steer: &Steers.deliver/1, on_stop: fn -> on_end.(:stopped) end, on_cancel: fn -> on_end.(:cancelled) end}
        ]

    Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
  end
end
