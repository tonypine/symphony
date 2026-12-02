defmodule SymphonyElixir.Setup.Checks.PrefixesTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Setup
  alias SymphonyElixir.Setup.Checks.Prefixes

  setup do
    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_projects_list)
    end)

    :ok
  end

  defp repos!(prefix) do
    path = Workflow.workflow_file_path()

    write_workflow_file!(path,
      repos: [
        %{key: "symphony", workflow: path, projects: ["Symphony"], prefix: prefix},
        %{key: "app", workflow: path, team: "ENG", labels: ["app"]}
      ]
    )

    project = %{id: "p1", name: "Symphony", slug_id: "a1", team_keys: ["TP"]}
    Application.put_env(:symphony_elixir, :memory_tracker_projects_list, [project])
  end

  defp check, do: Setup.check(checks: [Prefixes])

  test "names itself and reads Linear" do
    assert Prefixes.id() == "prefixes"
    assert Prefixes.title() == "Each repo's identifier prefix"
    assert Prefixes.needs_linear?()
    assert Prefixes.run(%{system: nil}) == []
  end

  test "a prefix equal to the team of the repo's routed projects is an error whose fix removes it" do
    repos!("TP")

    assert %{problems: [problem], not_checked: []} = check()
    assert problem.id == "prefixes:symphony"
    assert problem.severity == "error"
    assert problem.title == "symphony's prefix TP is a Linear team key"
    assert problem.consequence =~ "`repositories[symphony].prefix` TP is the key of its Linear team TP"
    assert %{label: "Teams", value: "TP"} in problem.details
    assert problem.fix == %{kind: "config_edit", path: "repositories[symphony].prefix", action: "remove", value: nil}
  end

  test "a prefix that is no team key, and a repo with none, are no problem" do
    repos!("SY")
    assert %{problems: [], not_checked: []} = check()

    repos!(nil)
    assert %{problems: [], not_checked: []} = check()
  end

  test "a projects lookup that fails leaves the check not run" do
    repos!("SY")
    Application.put_env(:symphony_elixir, :memory_tracker_projects_list, {:error, :timeout})

    assert %{problems: [], not_checked: [%{id: "prefixes"}]} = check()
  end
end
