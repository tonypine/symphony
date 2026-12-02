defmodule SymphonyElixirWeb.RedWorkflowsStateTest do
  @moduledoc """
  `red_workflows` in the app's state lists each workflow red on `main` with its fix ticket, and the
  row leaves once the workflow is green.
  """

  use SymphonyElixir.TestSupport

  alias SymphonyElixirWeb.Presenter

  # Answers the snapshot it is given.
  defmodule SnapshotOrchestrator do
    use GenServer, restart: :temporary

    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)

    @impl true
    def init(snapshot), do: {:ok, snapshot}

    @impl true
    def handle_call(:snapshot, _from, snapshot), do: {:reply, snapshot, snapshot}
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    :ok = RunStore.clear()
    on_exit(fn -> :ok = RunStore.clear() end)
    {:ok, repo_key} = Config.repo_key()
    {:ok, repo_key: repo_key}
  end

  defp orchestrator do
    start_supervised!({SnapshotOrchestrator, %{running: [], retrying: [], rate_limits: nil}})
  end

  defp put_fixes(repo_key, backend_red) do
    fixes = %{
      "backend-ci" => %{identifier: "TP-1520", sha: "9f54098b", job: "coverage report", step: "Report coverage", red: backend_red},
      "release" => %{identifier: "TP-1521", sha: "6f280e7e", job: "release gate", step: nil, red: false}
    }

    :ok = RunStore.put_github_updates({:main_workflow_fixes, repo_key}, fixes)
  end

  test "the state payload lists each red workflow on main with its fix ticket, until it is green", %{repo_key: repo_key} do
    orchestrator = orchestrator()

    # Nothing failed: no row.
    assert Presenter.state_payload(orchestrator, 1_000).red_workflows == []

    # backend-ci is red, the release gate green: one row.
    put_fixes(repo_key, true)
    payload = Presenter.state_payload(orchestrator, 1_000)

    assert payload |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("red_workflows") == [
             %{
               "repo_key" => repo_key,
               "workflow" => "backend-ci",
               "sha" => "9f54098b",
               "job" => "coverage report",
               "step" => "Report coverage",
               "fix_ticket" => "TP-1520"
             }
           ]

    # Green, the fix ticket still recorded: the row is gone.
    put_fixes(repo_key, false)
    assert Presenter.state_payload(orchestrator, 1_000).red_workflows == []
  end
end
