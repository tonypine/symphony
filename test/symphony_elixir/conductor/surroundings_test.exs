defmodule SymphonyElixir.Conductor.SurroundingsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Conductor.Surroundings
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Environment, Host, Store}
  alias SymphonyElixir.SavedEnvironments

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "symphony-surroundings-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    on_exit(fn ->
      RunStore.clear()
      File.rm_rf(root)
    end)

    %{root: root}
  end

  test "every repository is read at its fetched base, and says when it is behind or cannot be read", %{root: root} do
    remote = Path.join(root, "remote")
    git!(root, ["init", "-q", "-b", "main", remote])
    commit!(remote, "first")
    clone = Path.join(root, "clone")
    git!(root, ["clone", "-q", remote, clone])
    # Landed after the clone was made: what the base holds is what a plan is checked against.
    commit!(remote, "second")

    behind = Path.join(root, "behind")
    git!(root, ["init", "-q", "-b", "main", behind])
    git!(behind, ["remote", "add", "origin", Path.join(root, "gone")])

    write!(root, """
      - key: app
        route: {projects: [app]}
        workspace: {repo: #{clone}}
      - key: behind
        route: {projects: [behind]}
        workspace: {repo: #{behind}}
      - key: absent
        route: {projects: [absent]}
        workspace: {repo: #{Path.join(root, "absent")}}
      - key: none
        route: {projects: [none]}
    """)

    assert %{repositories: repositories} = Surroundings.facts()
    assert %{key: "app", clone: ^clone, base: base} = app = Enum.find(repositories, &(&1.key == "app"))
    refute Map.has_key?(app, :stale)
    assert git!(clone, ["show", base <> ":note"]) == "second"
    assert %{clone: ^behind, stale: "Symphony could not fetch it" <> _rest} = Enum.find(repositories, &(&1.key == "behind"))
    assert Enum.find(repositories, &(&1.key == "absent")) == %{key: "absent", unreadable: "it is not a git checkout"}
    assert Enum.find(repositories, &(&1.key == "none")) == %{key: "none", unreadable: "its settings name no clone"}
  end

  test "repositories whose remote never answers are all behind after one wait, and the rest are read", %{root: root} do
    {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(silent) end)
    {:ok, port} = :inet.port(silent)
    remote = Path.join(root, "remote")
    git!(root, ["init", "-q", "-b", "main", remote])
    commit!(remote, "first")

    for name <- ~w(hung-a hung-b hung-c read) do
      git!(root, ["clone", "-q", remote, name])
      if name != "read", do: git!(Path.join(root, name), ["remote", "set-url", "origin", "http://127.0.0.1:#{port}/gone.git"])
    end

    write!(root, Enum.map_join(~w(hung-a hung-b read hung-c), &"  - key: #{&1}\n    route: {projects: [#{&1}]}\n    workspace: {repo: #{Path.join(root, &1)}}\n"))

    {took, %{repositories: repositories}} = :timer.tc(fn -> Surroundings.facts(repository_timeout_ms: 2_000) end, :millisecond)
    assert took < 5_000
    assert Enum.map(repositories, & &1.key) == ~w(hung-a hung-b read hung-c)
    assert for(%{stale: "Symphony could not fetch it" <> _rest, base: "origin/main", key: key} <- repositories, do: key) == ~w(hung-a hung-b hung-c)
  end

  test "the hosts, the environments and the public address are what runs now, with no secret in them" do
    assert Surroundings.facts().live == %{hosts: [], environments: [], address: nil}

    busy = host!("mac", %{host_kind: "macos", slots_total: 3, slots_used: 1})
    _unreported = host!("bare", nil)
    silent = host!("silent", %{host_kind: "linux", slots_total: 1, slots_used: 0})
    long_ago = DateTime.utc_now() |> DateTime.add(-86_400, :second) |> DateTime.to_iso8601()
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, silent, %{last_reported_at: long_ago}, DateTime.utc_now()), do: {:ok, host, []}) end)
    SavedEnvironments.save!("web", "staging", %{host_id: busy})

    facts = Surroundings.facts()
    assert %{kind: "macos", reporting: true, free_slots: 2} = Enum.find(facts.live.hosts, &(&1.name == "mac"))
    assert %{kind: nil, reporting: false, free_slots: nil} = Enum.find(facts.live.hosts, &(&1.name == "bare"))
    assert %{reporting: false, free_slots: 1} = Enum.find(facts.live.hosts, &(&1.name == "silent"))
    assert [%{repository: "web", name: "staging", host: "mac", status: _status}] = facts.live.environments
    refute Jason.encode!(facts) =~ ~r/token|secret/i

    # The GitHub runners hold places too: while they can't be read, no host's free places are known.
    facts = run_store_table_unreadable(:symphony_infrastructure_runners, &Surroundings.facts/0)
    assert %{free_slots: "Symphony could not read its GitHub runners"} = Enum.find(facts.live.hosts, &(&1.name == "mac"))
  end

  test "what cannot be read says so, and the rest is there", %{root: root} do
    write!(root, "  - key: 3\n    nope: [\n")

    hosts = Host.table()
    environments = Environment.table()

    facts = unreadable(hosts, fn -> unreadable(environments, &Surroundings.facts/0) end)

    assert Map.put(facts.live, :repositories, facts.repositories) == %{
             repositories: "Symphony could not read its repositories",
             hosts: "Symphony could not read its hosts",
             environments: "Symphony could not read its environments",
             address: nil
           }
  end

  defp unreadable(table, fun) do
    {:atomic, :ok} = :mnesia.delete_table(table)

    try do
      fun.()
    after
      {:atomic, :ok} = :mnesia.create_table(table, attributes: [:id, :record], disc_copies: [node()])
    end
  end

  defp host!(name, capacity) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    if capacity, do: {:ok, _host} = Infrastructure.report_host(host.id, %{status: "live", services: %{}, machine: %{}, capacity: capacity})
    host.id
  end

  defp write!(root, repositories) do
    File.write!(Workflow.symphony_file_path(), """
    issues:
      provider: memory
    repositories:
    #{repositories}workspaces:
      root: #{Path.join(root, "workspaces")}
      clones_root: #{Path.join(root, "clones")}
    execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    Cache.clear()
  end

  defp commit!(dir, text) do
    File.write!(Path.join(dir, "note"), text)
    git!(dir, ["add", "note"])
    git!(dir, ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", text])
  end

  defp git!(dir, args) do
    assert {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    output
  end
end
