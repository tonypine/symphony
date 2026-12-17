defmodule SymphonyElixir.AgentTools.InfrastructureTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.Infrastructure, as: InfrastructureTools
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{Infrastructure, SavedEnvironments}

  @tools ~w(infrastructure_list_hosts infrastructure_get_environment infrastructure_save_environment infrastructure_status)

  # Two repositories, `default` and `other`, each with a production environment on a host of its own.
  # A ticket belongs to one of them only through its record: no tool takes a repository.
  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    path = Workflow.workflow_file_path()
    other = Path.join(System.tmp_dir!(), "symphony-infrastructure-tools-#{System.unique_integer([:positive])}")
    File.mkdir_p!(other)
    {_output, 0} = System.cmd("git", ["init", "-q", other])
    File.cp!(path, Path.join(other, "WORKFLOW.md"))
    on_exit(fn -> File.rm_rf(other) end)

    write_workflow_file!(path,
      repos: [
        %{"name" => "default", "path" => Path.dirname(path), "workflow" => Path.basename(path), "team" => "Test"},
        %{"name" => "other", "path" => other, "workflow" => "WORKFLOW.md", "team" => "Other", "workflow_source" => "local"}
      ]
    )

    ours = host!("ours-vm")
    theirs = host!("theirs-vm")
    SavedEnvironments.save!("default", "production", %{host_id: ours.id, services: ["site"], status: "live"})
    SavedEnvironments.save!("other", "production", %{host_id: theirs.id, services: ["api"]})

    issue_id = "issue-infrastructure-#{System.unique_integer([:positive])}"
    :ok = put_ticket_record(issue_id, "default")
    %{issue: %Issue{id: issue_id, identifier: "DE-7", title: "Infrastructure", state: "In Progress"}, ours: ours, theirs: theirs}
  end

  defp host!(name) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name})
    host
  end

  defp call(tool, args, opts), do: tool |> DynamicTool.execute(args, opts) |> decoded()
  defp decoded(%{"success" => success, "output" => output}), do: {success, Jason.decode!(output)}

  test "a coding run is offered the four tools; the reviewer, the Conductor and QA are not, and are refused them", ctx do
    names = Enum.map(DynamicTool.tool_specs(), & &1["name"])
    assert Enum.map(InfrastructureTools.tool_specs(), & &1["name"]) == @tools
    assert InfrastructureTools.tool_arguments() |> Map.keys() |> Enum.sort() == Enum.sort(@tools)
    assert Enum.all?(@tools, &(&1 in names))
    assert Enum.all?(@tools, &(&1 in Enum.map(DynamicTool.tool_specs(nil), fn spec -> spec["name"] end)))

    for scope <- [:read_only, :conductor, :qa] do
      refute Enum.any?(DynamicTool.tool_specs(scope), &(&1["name"] in @tools)), inspect(scope)
      assert {false, %{"error" => %{"code" => "tool_scope_rejected"}}} = call("infrastructure_status", %{}, issue: ctx.issue, tool_scope: scope)
    end
  end

  test "infrastructure_list_hosts lists the hosts of the ticket's repository's environments, and no other", ctx do
    assert {true, %{"repository" => "default", "hosts" => [host]}} = call("infrastructure_list_hosts", %{}, issue: ctx.issue)
    assert host["id"] == ctx.ours.id and host["name"] == "ours-vm"
    refute Map.has_key?(host, "repositories") or Map.has_key?(host, "agent_credential_hash")
  end

  test "infrastructure_get_environment reads the ticket's repository's environment by name, and takes no repository", ctx do
    assert {true, %{"repository" => "default", "environment" => environment, "host" => %{"name" => "ours-vm"}}} =
             call("infrastructure_get_environment", %{"name" => "production"}, issue: ctx.issue)

    assert %{"repository_id" => "default", "current_revision" => %{"number" => 1, "services" => %{"site" => %{"memory_mb" => 512}}}} = environment

    assert {false, %{"error" => %{"code" => "unexpected_arguments"}}} =
             call("infrastructure_get_environment", %{"name" => "production", "repository_id" => "other"}, issue: ctx.issue)

    assert {false, %{"error" => %{"reason" => "not_found"}}} = call("infrastructure_get_environment", %{"name" => "staging"}, issue: ctx.issue)
    assert {false, %{"error" => %{"reason" => "invalid_argument"}}} = call("infrastructure_get_environment", %{}, issue: ctx.issue)
  end

  test "infrastructure_save_environment takes no repository, and refuses one that has no deploy block to set up from", ctx do
    args = %{"name" => "production", "host_id" => ctx.ours.id, "services" => %{"site" => %{"memory_mb" => 1024}}}

    assert {false, %{"error" => %{"code" => "unexpected_arguments"}}} =
             call("infrastructure_save_environment", Map.put(args, "repository_id", "other"), issue: ctx.issue)

    assert {false, %{"error" => %{"reason" => "cannot_save", "message" => message}}} = call("infrastructure_save_environment", args, issue: ctx.issue)
    assert message == "The infrastructure module refused the call: Symphony has no clone of default."
    assert [%{revision: %{number: 1}}] = Infrastructure.environments("other")
  end

  test "infrastructure_status answers where each of the ticket's repository's environments stands", ctx do
    assert {true, %{"repository" => "default", "environments" => [status]}} = call("infrastructure_status", %{}, issue: ctx.issue)

    assert status == %{
             "name" => "production",
             "status" => "live",
             "current_revision" => 1,
             "applied" => false,
             "host" => %{"id" => ctx.ours.id, "name" => "ours-vm", "last_reported_at" => nil, "last_report" => nil}
           }
  end

  test "a session whose ticket has no repository is refused" do
    log =
      capture_log(fn ->
        assert {false, %{"error" => %{"reason" => "no_repo"}}} = call("infrastructure_status", %{}, issue: %Issue{id: "issue-infrastructure-unrecorded"})
      end)

    assert log =~ "ticket_has_no_repo"
  end
end

defmodule SymphonyElixir.AgentTools.InfrastructureSaveTest do
  # The save a run makes, on a repository that can be deployed (`SymphonyElixir.DeployWorld`).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{DeployWorld, Infrastructure, SavedEnvironments}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  test "a run creates and edits its repository's environments by name, with the checks a person's draft goes through", world do
    issue_id = "issue-save-#{System.unique_integer([:positive])}"
    :ok = put_ticket_record(issue_id, "shop")

    save = fn args ->
      %{"success" => success, "output" => output} = DynamicTool.execute("infrastructure_save_environment", args, issue_id: issue_id)
      {success, Jason.decode!(output)}
    end

    args = %{
      "name" => "preview",
      "host_id" => world.host.id,
      "services" => %{"site" => %{"memory_mb" => 1024}},
      "addresses" => %{"site" => DeployWorld.address(world, "shop")}
    }

    assert {false, %{"error" => %{"reason" => "cannot_save", "message" => message}}} = save.(args)
    assert message =~ "shop.example.com: Used by production."

    args = %{args | "addresses" => %{"site" => DeployWorld.address(world, "preview")}}
    assert {true, %{"environment" => "preview", "revision" => %{"number" => 1, "saved_by" => by, "services" => services}}} = save.(args)
    assert by == "agent:" <> issue_id
    assert %{"site" => %{"memory_mb" => 1024}, "api" => %{"memory_mb" => 512}, "postgres" => %{"memory_mb" => 1024}, "redis" => %{"memory_mb" => 384}} = services
    assert {true, %{"revision" => %{"number" => 2}}} = save.(%{args | "services" => %{"site" => %{}}})
    assert {false, %{"error" => %{"reason" => "cannot_save"}}} = save.(%{args | "host_id" => "hst_nothing"})
    assert {false, %{"error" => %{"reason" => "invalid_services"}}} = save.(%{args | "services" => ["site"]})
    assert [%{revision: %{number: 1}}, %{revision: %{number: 2}}] = Infrastructure.environments("shop")
  end
end
