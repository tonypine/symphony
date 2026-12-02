defmodule SymphonyElixir.TicketIssuerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketIssuer

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_projects_list) end)
    :ok
  end

  defp repos!(symphony_prefix, app_fields \\ %{}) do
    path = Workflow.workflow_file_path()

    write_workflow_file!(path,
      repos: [
        %{key: "symphony", workflow: path, projects: ["Symphony"], prefix: symphony_prefix},
        Map.merge(%{key: "app", workflow: path, team: "ENG", labels: ["app"]}, app_fields)
      ]
    )
  end

  # The symphony repo is routed by its project alone: its team TP is found only through Linear.
  defp routed_through_project! do
    project = %{id: "p1", name: "Symphony", slug_id: "a1", team_keys: ["TP"]}
    Application.put_env(:symphony_elixir, :memory_tracker_projects_list, [project])
  end

  test "issues a new internal id and the repo's prefix, a dash and the next number: SY-1, then SY-2" do
    repos!("SY")

    assert {:ok, first} = TicketIssuer.issue("symphony")
    assert {:ok, second} = TicketIssuer.issue("symphony")

    assert %{identifier: "SY-1", number: 1, repo_key: "symphony"} = first
    assert %{identifier: "SY-2", number: 2, repo_key: "symphony"} = second
    # Symphony's own id: a ULID made here, not a Linear id or identifier.
    assert first.ticket_id =~ ~r/\A[0-9A-HJKMNP-TV-Z]{26}\z/
    assert first.ticket_id != second.ticket_id
    refute first.ticket_id =~ "SY"
    assert %DateTime{} = first.issued_at
  end

  test "each repo has its own sequence, and a repo with no prefix issues under its default one" do
    repos!("SY")

    assert {:ok, %{identifier: "AP-1"}} = TicketIssuer.issue("app")
    assert {:ok, %{identifier: "SY-1"}} = TicketIssuer.issue("symphony")
    assert {:ok, %{identifier: "AP-2"}} = TicketIssuer.issue("app")
  end

  test "a default prefix avoids a team key found only through the repo's routed projects" do
    path = Workflow.workflow_file_path()
    routed_through_project!()

    write_workflow_file!(path,
      repos: [
        %{key: "tp-tools", workflow: path, projects: ["Symphony"]},
        %{key: "app", workflow: path, team: "ENG", labels: ["app"]}
      ]
    )

    assert {:ok, %{identifier: "TPT-1"}} = TicketIssuer.issue("tp-tools")
    assert {:ok, "TPT"} = Config.repo_prefix("tp-tools", %{"tp-tools" => ["TP"]})
  end

  test "a prefix equal to a team key found only through the routed projects is refused, and nothing is issued" do
    repos!("TP")
    routed_through_project!()

    assert {:error, {:prefix_refused, reason}} = TicketIssuer.issue("symphony")
    assert reason =~ "`repositories[symphony].prefix` TP is the key of its Linear team TP"
    assert RunStore.list_issued_identifiers("symphony") == []

    # With its teams given, as Setup's cache gives them.
    assert {:error, {:prefix_refused, _reason}} = TicketIssuer.issue("symphony", team_keys: fn repo -> if repo.name == "symphony", do: ["TP"], else: [] end)
  end

  test "team_keys reads each repo's routed teams by default" do
    repos!("SY")
    routed_through_project!()

    assert {:ok, %{"symphony" => symphony_keys, "app" => _app_keys}} = TicketIssuer.team_keys()
    assert "TP" in symphony_keys
  end

  test "an unknown repo is refused" do
    repos!("SY")
    assert {:error, {:unknown_repo_key, "nope"}} = TicketIssuer.issue("nope")
  end

  test "concurrent calls all get different numbers, with no gap" do
    repos!("SY")

    identifiers =
      1..40
      |> Task.async_stream(fn _ -> TicketIssuer.issue("symphony", team_keys: fn _repo -> [] end) end, max_concurrency: 40, ordered: false)
      |> Enum.map(fn {:ok, {:ok, issued}} -> issued end)

    assert identifiers |> Enum.map(& &1.number) |> Enum.sort() == Enum.to_list(1..40)
    assert identifiers |> Enum.map(& &1.ticket_id) |> Enum.uniq() |> length() == 40
    assert length(RunStore.list_issued_identifiers("symphony")) == 40
  end

  test "after the store restarts, the next number follows the last one issued" do
    repos!("SY")

    assert {:ok, %{identifier: "SY-1"}} = TicketIssuer.issue("symphony")
    assert {:ok, %{identifier: "SY-2"}} = TicketIssuer.issue("symphony")
    restart_run_store()
    assert {:ok, %{identifier: "SY-3"}} = TicketIssuer.issue("symphony")
  end

  test "after a prefix change the numbers continue under the new prefix, and earlier identifiers stay as issued" do
    repos!("SY")

    assert {:ok, %{identifier: "SY-1"} = first} = TicketIssuer.issue("symphony")
    assert {:ok, %{identifier: "SY-2"}} = TicketIssuer.issue("symphony")

    repos!("NEW")
    assert {:ok, %{identifier: "NEW-3"}} = TicketIssuer.issue("symphony")

    assert ["SY-1", "SY-2", "NEW-3"] = "symphony" |> RunStore.list_issued_identifiers() |> Enum.map(& &1.identifier)
    assert first in RunStore.list_issued_identifiers("symphony")
  end

  test "the store refuses a blank repo key" do
    assert {:error, :invalid_repo_key} = RunStore.issue_ticket_number(" ", "id", "SY")
    assert {:error, :invalid_repo_key} = RunStore.list_issued_identifiers(" ")
  end

  defp restart_run_store do
    case Supervisor.terminate_child(SymphonyElixir.Supervisor, RunStore) do
      :ok ->
        {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, RunStore)
        :ok

      {:error, :not_found} ->
        if pid = Process.whereis(RunStore), do: GenServer.stop(pid)
        {:ok, _pid} = GenServer.start(RunStore, [], name: RunStore)
        :ok
    end
  end
end
