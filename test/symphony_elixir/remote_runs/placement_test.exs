defmodule SymphonyElixir.RemoteRuns.PlacementTest do
  # Where a ticket's next remote run goes (SymphonyElixir.RemoteRuns.Placement): back to its last
  # host, else the host of its kind with the most free slots, counting the runs Symphony keeps a
  # spec for.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Infrastructure, TicketEvents}
  alias SymphonyElixir.RemoteRuns.Placement

  @ticket %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  test "a ticket goes back to the host of its last run, even when another has more free slots" do
    small = host!("small", "linux", 2, 1)
    _big = host!("big", "linux", 8, 0)
    dispatched!(@ticket, "run-0", small)

    assert Placement.pick(@ticket, :linux) == {:ok, small}
  end

  test "a run with a sandbox of its own is placed afresh, never back on its ticket's last host" do
    small = host!("small", "linux", 2, 1)
    big = host!("big", "linux", 8, 0)
    dispatched!(@ticket, "run-0", small)

    assert Placement.pick(@ticket, :linux, own_sandbox: true) == {:ok, big}
  end

  test "any other ticket goes to the host of its kind with the most free slots" do
    _full = host!("full", "linux", 2, 2)
    roomy = host!("roomy", "linux", 4, 1)
    _mac = host!("mac", "macos", 8, 0)
    _quiet = host!("quiet", nil, 0, 0)

    assert Placement.pick(@ticket, :linux) == {:ok, roomy}
  end

  test "a ticket whose last host no longer takes its kind is placed afresh" do
    old = host!("old", "macos", 2, 0)
    other = host!("other", "linux", 2, 0)
    dispatched!(@ticket, "run-0", old)

    assert Placement.pick(@ticket, :linux) == {:ok, other}
  end

  test "a waiting ticket keeps its slot: a run Symphony keeps a spec for counts as used" do
    host = host!("one", "linux", 1, 0)
    :ok = RunStore.put_run_spec("run-waiting", %{run_id: "run-waiting", host_id: host, ticket: %{repo_key: "web", issue_id: "issue-2"}})
    :ok = RunStore.put_run_spec("run-elsewhere", %{run_id: "run-elsewhere", ticket: %{repo_key: "web", issue_id: "issue-3"}})

    assert Placement.pick(@ticket, :linux) == {:error, :no_free_slot}
    assert Placement.pick(%{@ticket | issue_id: "issue-2"}, :linux) == {:error, :no_free_slot}

    dispatched!(%{@ticket | issue_id: "issue-2"}, "run-waiting", host)
    assert Placement.pick(%{@ticket | issue_id: "issue-2"}, :linux) == {:ok, host}
  end

  test "a run store that cannot be read counts each host's reported slots only, and says so" do
    _full = host!("full", "linux", 2, 2)
    roomy = host!("roomy", "linux", 2, 1)

    log = capture_log(fn -> assert run_specs_unreadable(fn -> Placement.pick(@ticket, :linux) end) == {:ok, roomy} end)

    assert log =~ "Placement could not read the runs on hosts"
  end

  test "a ticket whose sandbox was removed is placed afresh, not back on its last host" do
    small = host!("small", "linux", 2, 1)
    big = host!("big", "linux", 8, 0)
    dispatched!(@ticket, "run-0", small)
    {:ok, _event} = TicketEvents.record("web", "issue-1", "run.removed", %{run_id: "run-0", host_id: small}, run_id: "run-0")

    assert Placement.sandbox("issue-1") == nil
    assert Placement.pick(@ticket, :linux) == {:ok, big}

    dispatched!(@ticket, "run-1", small)
    assert Placement.sandbox("issue-1") == %{run_id: "run-1", host_id: small}
    assert Placement.pick(@ticket, :linux) == {:ok, small}
  end

  test "a host silent for longer than three minutes takes no run, even the ticket's own" do
    host = host!("one", "linux", 2, 0)
    dispatched!(@ticket, "run-0", host)
    now = DateTime.utc_now()

    assert Placement.pick(@ticket, :linux, now: DateTime.add(now, 170, :second)) == {:ok, host}
    assert Placement.pick(@ticket, :linux, now: DateTime.add(now, 190, :second)) == {:error, :no_host}
  end

  test "no enrolled host of the kind is no host" do
    _linux = host!("linux", "linux", 2, 0)

    assert Placement.pick(@ticket, :macos) == {:error, :no_host}
  end

  defp host!(name, host_kind, slots_total, slots_used) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    capacity = if host_kind, do: %{host_kind: host_kind, slots_total: slots_total, slots_used: slots_used}
    {:ok, _host} = Infrastructure.report_host(host.id, %{status: "live", services: %{}, machine: %{}, capacity: capacity})
    host.id
  end

  defp dispatched!(ticket, run_id, host_id) do
    {:ok, _event} = TicketEvents.record(ticket.repo_key, ticket.issue_id, "run.dispatched", %{run_id: run_id, host_id: host_id, kind: "implementation"}, run_id: run_id)
  end
end
