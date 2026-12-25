defmodule SymphonyElixir.Infrastructure.AgentUpdateTest do
  # Symphony keeps every host's agent on the build it serves: it compares each report's digest with
  # the served binary's and sends agent.update to an idle host (SymphonyElixir.Infrastructure.AgentUpdate).
  # Changes the app's `:host_agent` environment: not async.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Infrastructure, Questions}

  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{AgentUpdate, CommandStream, Host, Store}
  alias SymphonyElixir.RemoteRuns.Control

  @moduletag :tmp_dir

  @old String.duplicate("a", 64)

  setup %{tmp_dir: tmp_dir} do
    :ok = RunStore.clear()
    previous = Application.get_env(:symphony_elixir, :host_agent)

    on_exit(fn ->
      Application.put_env(:symphony_elixir, :host_agent, previous)
      RunStore.clear()
    end)

    Application.put_env(:symphony_elixir, :host_agent, binary_dir: tmp_dir, url: "http://symphony.test:4100")
    File.write!(Path.join(tmp_dir, "symphony-agent-linux-amd64"), "the served build")
    File.write!(Path.join(tmp_dir, "symphony-agent-windows-amd64.exe"), "MZ the served build")
    File.write!(Path.join(tmp_dir, "symphony-agent-darwin-arm64"), "Mach-O the served build")
    %{served: digest("the served build"), tmp_dir: tmp_dir}
  end

  test "a host with a GitHub job on it is updated once the job's runner is gone", %{served: served} do
    host = host!()
    :ok = Runners.start(host.id, %{key: "web", github: "acme/web"}, ["symphony-linux"], DateTime.utc_now())
    [%{id: runner}] = Runners.list_unended()
    assert_receive {CommandStream, :command, %{type: "github_runner.start"}}
    report!(host, %{"github_runners" => [%{"id" => runner, "state" => "running"}]})
    refute_received {CommandStream, :command, %{type: "agent.update"}}

    report!(host, %{"github_runners" => [%{"id" => runner, "state" => "ended"}]})
    assert_receive {CommandStream, :command, %{type: "agent.update", sha256: ^served}}
  end

  test "a host whose GitHub runners can't be read waits: one may have a job on it", %{served: served} do
    host = host!()
    log = capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_runners, fn -> report!(host) end) end)
    assert log =~ "The GitHub runners could not be read reason="
    refute_received {CommandStream, :command, %{type: "agent.update"}}

    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update", sha256: ^served}}
  end

  defp digest(content), do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp host!(kind \\ "host") do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "lab-#{System.unique_integer([:positive])}", agent_version: "0.3.0", kind: kind})
    {:ok, []} = CommandStream.connect(host.id, nil)
    host
  end

  defp report!(host, fields \\ %{}) do
    report = Map.merge(%{"status" => "live", "services" => %{}, "machine" => %{}, "agent_digest" => @old, "agent_arch" => "amd64"}, fields)
    {:ok, host} = Infrastructure.report_host(host.id, report)
    host
  end

  defp get(host), do: Store.read(fn -> Store.get(Host, host.id) end)

  defp updates, do: for(%{type: "infrastructure.agent_update", payload: payload} <- Infrastructure.events(), do: payload)

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds)

  test "an idle host on another build is sent the served one, once, and drains while it updates", %{served: served} do
    host = host!()
    host_id = host.id
    report!(host)

    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id, arch: "amd64", sha256: ^served}}
    assert %{agent_digest: @old, agent_arch: "amd64", agent_update: update} = get(host)
    assert %{"to" => ^served, "from" => @old, "attempts" => 1, "sent_at" => _at} = update
    assert [%{host_id: ^host_id, from: @old, to: ^served, outcome: "sent"}] = updates()
    assert Infrastructure.host_draining?(get(host))

    # In flight: the reports that follow from the same agent send nothing more, nor does one whose
    # start does not read as a time.
    report!(host)
    report!(host, %{"agent_started_at" => "yesterday"})
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    assert length(updates()) == 1

    # The agent comes back on the new build: the update ends.
    report!(host, %{"agent_digest" => served, "agent_started_at" => DateTime.to_iso8601(later(5))})
    assert %{agent_update: nil, agent_digest: ^served} = get(host)
    assert [_sent, %{outcome: "updated", from: @old, to: ^served}] = updates()
    refute Infrastructure.host_draining?(get(host))
  end

  # scripts/ci/host-agent-build-test.sh proves that the same source builds the same bytes under every build number.
  test "a release whose agent is the same program asks no host to update and holds none; one whose agent differs does", %{served: served, tmp_dir: tmp_dir} do
    host = host!()
    report!(host, %{"agent_digest" => served, "agent_version" => "0.0.1-1001"})
    serve_release!(tmp_dir, "0.0.1-1002", "the served build")
    report!(host, %{"agent_digest" => served, "agent_version" => "0.0.1-1001"})

    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    refute AgentUpdate.updating?(get(host))
    refute Infrastructure.host_draining?(get(host))
    assert updates() == []

    serve_release!(tmp_dir, "0.0.1-1003", "another agent")
    another = digest("another agent")
    assert Infrastructure.host_draining?(get(host))
    report!(host, %{"agent_digest" => served})
    assert_receive {CommandStream, :command, %{type: "agent.update", sha256: ^another}}
  end

  defp serve_release!(tmp_dir, release, agent) do
    folder = Path.join(tmp_dir, release)
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "symphony-agent-linux-amd64"), agent)
    Application.put_env(:symphony_elixir, :host_agent, binary_dir: folder, url: "http://symphony.test:4100")
  end

  test "an agent on the served build, or one that says nothing of its build, is left alone", %{served: served} do
    host = host!()
    report!(host, %{"agent_digest" => served})
    report!(host, %{"agent_digest" => nil, "agent_arch" => nil})
    report!(host, %{"agent_digest" => "not a digest"})
    # A macOS host's agent is not restarted by a supervisor Symphony installs.
    report!(host, %{"agent_arch" => "darwin-arm64"})
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    assert updates() == []
    assert get(host).agent_update == nil
  end

  # launchd keeps alive the agents Symphony wrote a job for on a Mac: the Mac's own machine, which
  # Symphony enrolled, and a machine's host VM. A paired Mac or a hand-installed macOS host is not.
  test "a Mac's agent is updated where launchd runs it under Symphony's job" do
    mac_served = digest("Mach-O the served build")
    {:ok, %{host: this_mac}} = Infrastructure.enrol_machine("pac_owned", %{name: "this-mac", created_by: "symphony"})
    {:ok, []} = CommandStream.connect(this_mac.id, nil)
    {:ok, %{host: host_vm}} = Infrastructure.enrol_host_vm(this_mac.id, platform: "macos")
    {:ok, []} = CommandStream.connect(host_vm.id, nil)
    {:ok, %{host: paired}} = Infrastructure.enrol_machine("pac_owned", %{name: "paired-mac"})
    {:ok, []} = CommandStream.connect(paired.id, nil)

    for host <- [this_mac, host_vm, paired], do: report!(host, %{"agent_arch" => "darwin-arm64"})

    this_mac_id = this_mac.id
    host_vm_id = host_vm.id
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^this_mac_id, arch: "darwin-arm64", sha256: ^mac_served}}
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_vm_id, arch: "darwin-arm64", sha256: ^mac_served}}
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    assert get(paired).agent_update == nil
    assert {this_mac.created_by, paired.created_by} == {"symphony", "person"}
    refute AgentUpdate.updated?(%{agent_arch: "plan9"})
  end

  test "an architecture Symphony has no build for is left alone", %{tmp_dir: tmp_dir} do
    File.rm!(Path.join(tmp_dir, "symphony-agent-linux-amd64"))
    host = host!()
    report!(host)
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    assert updates() == []
  end

  test "a host with a run going waits; the update goes once the run ends", %{served: served} do
    host = host!()
    host_id = host.id
    :ok = RunStore.put_run_spec("run-busy", %{run_id: "run-busy", host_id: host.id})
    report!(host)
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50

    :ok = RunStore.delete_run_spec("run-busy")
    # A run the host still reports alive, or starting, keeps it waiting too.
    report!(host, %{"runs" => [%{"run_id" => "run-busy", "starting" => false, "runner_gone" => false}]})
    report!(host, %{"runs" => [%{"run_id" => "run-next", "starting" => true}]})
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    assert updates() == []

    report!(host, %{"runs" => [%{"run_id" => "run-busy", "runner_gone" => true}]})
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id, sha256: ^served}}
  end

  test "a run that waits on a person's answer is paused, not going: the update goes, naming it", %{served: served} do
    host = host!()
    host_id = host.id
    ticket = %{repo_key: "symphony", issue_id: "issue-waiting"}
    :ok = RunStore.put_run_spec("run-waiting", %{run_id: "run-waiting", host_id: host.id, ticket: ticket})

    report!(host, %{"runs" => [%{"run_id" => "run-waiting", "starting" => false, "runner_gone" => false}]})
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50

    request = %{
      title: "Pick one",
      question: "Which?",
      why: "It asked.",
      if_unanswered: "It waits.",
      recommendation_reason: "A is fine.",
      options: [%{label: "A", effect: "A.", recommended: true}, %{label: "B", effect: "B."}]
    }

    {:ok, _question} = Questions.ask({:ticket, "symphony", "issue-waiting"}, request, request: true, asked_by: %{kind: :run, name: "Run", run_id: "run-waiting"})

    report!(host, %{"runs" => [%{"run_id" => "run-waiting", "starting" => false, "runner_gone" => false}]})
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id, sha256: ^served, waiting_runs: ["run-waiting"]}}
  end

  test "the end of a host's last run sends the update at once" do
    host = host!()
    host_id = host.id
    :ok = RunStore.put_run_spec("run-last", %{run_id: "run-last", host_id: host.id})
    report!(host)
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50

    :ok = RunStore.delete_run_spec("run-last")
    :ok = Infrastructure.after_run_finished(host.id)
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id}}
  end

  test "a machine is updated while its host VM has a run and a GitHub runner, whose own agent waits", %{served: served} do
    machine = host!("machine")
    machine_id = machine.id
    {:ok, %{host: host_vm}} = Infrastructure.enrol_host_vm(machine.id)
    :ok = RunStore.put_run_spec("run-vm", %{run_id: "run-vm", host_id: host_vm.id})
    windows = digest("MZ the served build")
    {:ok, []} = CommandStream.connect(host_vm.id, nil)
    report!(host_vm, %{"runs" => [%{"run_id" => "run-vm", "starting" => false, "runner_gone" => false}]})
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50

    report!(machine, %{"agent_arch" => "windows-amd64"})
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^machine_id, arch: "windows-amd64", sha256: ^windows}}
    assert get(host_vm).agent_update == nil
    refute windows == served
  end

  test "an agent that started again on its old build failed: Symphony backs off, then tries again", %{served: served} do
    host = host!()
    host_id = host.id
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update", id: id}}
    # The agent acks it before it exits.
    {:ok, _command} = Control.acknowledge(host.id, id)

    report!(host, %{"agent_started_at" => DateTime.to_iso8601(later(5))})
    assert %{"error" => "The agent started again on its old build.", "retry_at" => retry_at, "attempts" => 1} = get(host).agent_update
    refute Map.has_key?(get(host).agent_update, "sent_at")
    assert [_sent, %{outcome: "failed", error: "The agent started again on its old build."}] = updates()
    refute Infrastructure.host_draining?(get(host))

    # Backing off for a minute: a report now sends nothing.
    report!(host)
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50
    {:ok, retry_at, 0} = DateTime.from_iso8601(retry_at)
    assert DateTime.diff(retry_at, DateTime.utc_now()) in 55..60

    # Past it, the update goes again, the second attempt.
    :ok = AgentUpdate.after_report(host.id, later(61))
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id, sha256: ^served}}
    assert %{"attempts" => 2} = get(host).agent_update

    # Never back past the deadline: failed again, and the backoff doubled.
    :ok = AgentUpdate.after_report(host.id, later(61 + 599))
    assert %{"sent_at" => _still} = get(host).agent_update
    :ok = AgentUpdate.after_report(host.id, later(61 + 601))
    assert %{"error" => "The agent did not come back on the new build in 10 minutes.", "retry_at" => second_retry} = get(host).agent_update
    {:ok, second_retry, 0} = DateTime.from_iso8601(second_retry)
    assert DateTime.diff(second_retry, later(61 + 601)) in 115..120
  end

  test "a newer build served while backing off is sent at once, its own first attempt", %{tmp_dir: tmp_dir} do
    host = host!()
    host_id = host.id
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update"}}
    report!(host, %{"agent_started_at" => DateTime.to_iso8601(later(5))})

    File.write!(Path.join(tmp_dir, "symphony-agent-linux-amd64"), "a newer build")
    newer = digest("a newer build")
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id, sha256: ^newer}}
    assert %{"to" => ^newer, "attempts" => 1} = get(host).agent_update
  end

  test "an agent updated by other means ends a backoff for that build", %{served: served} do
    host = host!()
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update"}}
    report!(host, %{"agent_started_at" => DateTime.to_iso8601(later(5))})
    assert %{"retry_at" => _at} = get(host).agent_update

    report!(host, %{"agent_digest" => served})
    assert get(host).agent_update == nil
    assert length(updates()) == 2
  end

  test "an agent that declines the update is sent it again after the backoff" do
    host = host!()
    host_id = host.id
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update", id: id}}

    assert {:ok, %{type: "agent.update"}} = Control.decline(host.id, id, "a runner is running in sandbox sy-1")
    assert %{"error" => "a runner is running in sandbox sy-1", "retry_at" => _at} = get(host).agent_update
    assert [_sent, %{outcome: "refused", error: "a runner is running in sandbox sy-1"}] = updates()

    # A decline with nothing in flight changes nothing.
    :ok = AgentUpdate.declined(host.id, "again")
    :ok = AgentUpdate.declined("hst_unknown", "again")
    assert length(updates()) == 2

    :ok = AgentUpdate.after_report(host.id, later(61))
    assert_receive {CommandStream, :command, %{type: "agent.update", host_id: ^host_id}}
  end

  test "a host behind the served build is held from the moment it is behind, before any update is sent", %{served: served} do
    host = host!()
    :ok = RunStore.put_run_spec("run-busy", %{run_id: "run-busy", host_id: host.id})
    report!(host)
    refute_receive {CommandStream, :command, %{type: "agent.update"}}, 50

    assert get(host).agent_update == nil
    assert AgentUpdate.behind?(get(host))
    assert AgentUpdate.updating?(get(host))
    assert Infrastructure.host_draining?(get(host))
    assert AgentUpdate.on_old_build(get(host)) == nil
    assert AgentUpdate.status(get(host)) == nil

    # On the served build, or saying nothing of its build, it is neither.
    report!(host, %{"agent_digest" => served})
    refute AgentUpdate.behind?(get(host))
    refute AgentUpdate.updating?(get(host))
    report!(host, %{"agent_digest" => nil})
    refute AgentUpdate.behind?(get(host))
    refute AgentUpdate.updating?(get(host))
  end

  test "a host Symphony does not update, or one served no binary, is never behind", %{tmp_dir: tmp_dir} do
    mac = host!()
    report!(mac, %{"agent_arch" => "darwin-arm64"})
    refute AgentUpdate.behind?(get(mac))
    refute AgentUpdate.updating?(get(mac))

    File.rm!(Path.join(tmp_dir, "symphony-agent-linux-amd64"))
    host = host!()
    report!(host)
    refute AgentUpdate.behind?(get(host))
    refute AgentUpdate.updating?(get(host))
  end

  test "a refused update leaves the host to runs on its old build until the backoff ends, then holds it again" do
    host = host!()
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update", id: id}}
    assert AgentUpdate.updating?(get(host))

    {:ok, _command} = Control.decline(host.id, id, "a runner is running in sandbox sy-1")
    refute AgentUpdate.updating?(get(host))
    assert %{error: "a runner is running in sandbox sy-1", retry_at: retry_at} = AgentUpdate.on_old_build(get(host))
    assert AgentUpdate.status(get(host)) =~ ~r/^Agent update failed: a runner is running in sandbox sy-1\. Takes runs on its old build until the next try at \d\d:\d\d\.$/
    assert Infrastructure.host_status(get(host)) == AgentUpdate.status(get(host))

    {:ok, retry_at, 0} = DateTime.from_iso8601(retry_at)
    after_it = DateTime.add(retry_at, 1)
    assert AgentUpdate.updating?(get(host), after_it)
    assert AgentUpdate.on_old_build(get(host), after_it) == nil
    assert AgentUpdate.status(get(host), after_it) == nil
  end

  test "a failure that says nothing of why still says the update failed" do
    host = host!()
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update"}}

    {:ok, _host, []} =
      Store.write(fn ->
        with {:ok, held} <- Store.update(Host, host.id, %{agent_update: %{get(host).agent_update | "sent_at" => nil} |> Map.merge(%{"retry_at" => DateTime.to_iso8601(later(60))})}, DateTime.utc_now()),
             do: {:ok, held, []}
      end)

    assert AgentUpdate.status(get(host)) =~ ~r/^Agent update failed: no reason given\. Takes runs on its old build/
  end

  test "an unknown host decides nothing" do
    host = host!()
    report!(host)
    assert_receive {CommandStream, :command, %{type: "agent.update"}}
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Host, host.id), []} end)
    assert :ok = AgentUpdate.after_report(host.id)
    assert AgentUpdate.updated_arches() == ~w(amd64 arm64 windows-amd64)
  end
end
