defmodule SymphonyElixir.AgentTools.ServicesTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.Services
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{RepoManifest, TicketServices}

  @repo_key "default"
  @issue_id "issue-services-tool"
  @git_env [{"GIT_AUTHOR_NAME", "t"}, {"GIT_AUTHOR_EMAIL", "t@t"}, {"GIT_COMMITTER_NAME", "t"}, {"GIT_COMMITTER_EMAIL", "t@t"}]
  @manifest """
  version: 6
  status: empty
  products: []
  services:
    - name: redis
      version: "7"
      source: compose.yml
      required_by:
        - stage: qa
  """

  setup do
    :ok = RunStore.clear()
    :ok = put_ticket_record(@issue_id, @repo_key)
    :ok
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
    output
  end

  defp session(extra), do: Keyword.merge([issue_id: @issue_id, run_id: "conductor-1", run_kind: "conductor", tool_scope: :conductor, workspace: System.tmp_dir!()], extra)

  defp call(args, opts) do
    response = DynamicTool.execute("services", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  test "a Conductor turn has the tool, and no other scope does" do
    assert %{"name" => "services", "inputSchema" => %{"properties" => %{"service" => _one}}} = Services.tool_spec()
    assert Services.tool_arguments() == %{"services" => ["service"]}

    assert "services" in Enum.map(DynamicTool.tool_specs(:conductor), & &1["name"])
    for scope <- [nil, :read_only, :qa], do: refute("services" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"]), inspect(scope))

    assert {false, %{"error" => %{"code" => "tool_scope_rejected", "message" => message}}} = call(%{}, session(tool_scope: :read_only))
    assert message =~ "the Conductor's read of a ticket's services"
  end

  test "it reads the ticket's services, all of them or the one named, with the manifest's catalogue" do
    manifest = %RepoManifest{version: 6, products: [], raw: %{"services" => [%{"name" => "postgres", "version" => "16"}]}}
    opts = session(services_manifest: fn %{repo_key: @repo_key} -> manifest end)
    {:ok, _attached} = TicketServices.attach(@repo_key, @issue_id, ["redis"])

    assert {true, %{"services" => [postgres, redis]}} = call(%{}, opts)
    assert %{"service" => "postgres", "declared" => true, "attached" => false} = postgres
    assert %{"service" => "redis", "declared" => false, "attached" => true} = redis
    assert {true, %{"service" => "redis", "image" => "redis:7-alpine", "attached" => true, "running" => false, "env" => %{"REDIS_URL" => "redis://redis:6379"}}} = call(%{"service" => " redis "}, opts)
    assert {true, %{"services" => [_postgres, _redis]}} = call(%{"service" => " "}, opts)
    assert {false, %{"error" => %{"code" => "invalid_service", "message" => "sqlite is a file" <> _rest}}} = call(%{"service" => "sqlite"}, opts)

    stray = session(issue_id: "issue-of-no-repository", services_manifest: fn _ticket -> manifest end)
    assert {false, %{"error" => %{"code" => "no_repo"}}} = call(%{}, stray)
  end

  test "the catalogue is the manifest the ticket's runs go by, its own branch's where it has one, and empty without a clone" do
    # No clone to read: only what is attached.
    assert {true, %{"services" => []}} = call(%{}, session([]))

    root = Path.join(System.tmp_dir!(), "services-tool-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    origin = Path.join(root, "origin.git")
    source = Path.join(root, "source")
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["init", "-q", "-b", "main", source])
    git!(source, ["remote", "add", "origin", origin])
    File.mkdir_p!(Path.join(source, ".symphony"))
    File.write!(Path.join(source, ".symphony/manifest.yml"), @manifest)
    git!(source, ["add", "."])
    git!(source, ["commit", "-q", "-m", "base"])
    git!(source, ["push", "-q", "-u", "origin", "main"])
    write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: source, workspace_strategy: "worktree")

    assert {true, %{"services" => [%{"service" => "redis", "image" => "redis:7", "declared" => true}]}} = call(%{}, session([]))

    # The ticket's branch declares another: its runs start with that one, and the Conductor reads so.
    :ok = RunStore.put_ticket_state(%{RunStore.get_ticket_state(@issue_id) | issue_identifier: "SY-9"})
    git!(source, ["checkout", "-q", "-b", "auto/SY-9"])
    File.write!(Path.join(source, ".symphony/manifest.yml"), @manifest <> "  - name: postgres\n    version: \"17\"\n    source: compose.yml\n    required_by:\n      - stage: qa\n")
    git!(source, ["commit", "-q", "-a", "-m", "postgres"])
    git!(source, ["checkout", "-q", "main"])
    assert {true, %{"services" => [%{"service" => "redis"}, %{"service" => "postgres", "image" => "postgres:17", "declared" => true}]}} = call(%{}, session([]))
  end
end
