defmodule SymphonyElixir.Dispatch.HostRunHoldTest do
  # The one dispatch gate a ticket's run on a host closes (SymphonyElixir.Dispatch.HostRunHold).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Dispatch.HostRunHold
  alias SymphonyElixir.{RunStore, TicketEvents}

  @issue_id "issue-host-run-hold"

  setup do
    on_exit(fn ->
      RunStore.delete_run_spec("run-live")
      RunStore.delete_ticket_state(@issue_id)
    end)

    :ok
  end

  test "a ticket whose run lives on a host waits on it" do
    :ok = RunStore.put_run_spec("run-live", %{run_id: "run-live", host_id: "hst_1", ticket: %{repo_key: "default", issue_id: @issue_id}})

    assert HostRunHold.reason(@issue_id) == {"its run works on host hst_1", :host_run}
    assert HostRunHold.reason("issue-other") == nil

    :ok = RunStore.put_run_spec("run-live", %{run_id: "run-live", ticket: %{repo_key: "default", issue_id: @issue_id}})
    assert HostRunHold.reason(@issue_id) == {"its run works on host unknown", :host_run}
  end

  test "the host a run lives on is named as a person reads it" do
    {:ok, %{token: token}} = SymphonyElixir.Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = SymphonyElixir.Infrastructure.enrol_host(token, %{name: "linux-vm", agent_version: "0.1.4"})
    :ok = RunStore.put_run_spec("run-live", %{run_id: "run-live", host_id: host.id, ticket: %{repo_key: "default", issue_id: @issue_id}})

    assert HostRunHold.reason(@issue_id) == {"its run works on host linux-vm", :host_run}
  end

  test "a ticket whose run's end waits on GitHub waits on it until a decision closes the wait" do
    record(@issue_id, "run.dispatched", %{run_id: "run-1", host_id: "hst_1", kind: "implementation"})
    record(@issue_id, "run.finished", %{run_id: "run-1", outcome: "passed"})
    record(@issue_id, "run.awaiting", %{run_id: "run-1", handed_off: true, reason: "CI runs on the run's head", head: "sha-1"})

    assert HostRunHold.reason(@issue_id) == {"its run's end waits on GitHub: CI runs on the run's head", :host_run_awaiting}

    record(@issue_id, "run.decided", %{run_id: "run-1", result: "decided"})
    assert HostRunHold.reason(@issue_id) == nil

    # A wait recorded with no reason says what it waits on all the same.
    record(@issue_id, "run.finished", %{run_id: "run-2", outcome: "passed"})
    record(@issue_id, "run.awaiting", %{run_id: "run-2", handed_off: false})
    assert HostRunHold.reason(@issue_id) == {"its run's end waits on GitHub: it waits on its pull request", :host_run_awaiting}
  end

  test "a wait an outside event ends holds the ticket; a wait only its next run ends does not" do
    record(@issue_id, "run.dispatched", %{run_id: "run-1", host_id: "hst_1", kind: "implementation"})
    record(@issue_id, "run.finished", %{run_id: "run-1", outcome: "passed"})

    record(@issue_id, "run.awaiting", %{run_id: "run-1", handed_off: false, reason: "Linear did not answer", ends_on: "linear"})
    assert {"its run's end waits on GitHub: Linear did not answer", :host_run_awaiting} = HostRunHold.reason(@issue_id)

    record(@issue_id, "run.awaiting", %{run_id: "run-1", handed_off: false, reason: "No CI check has reported on the run's head yet", ends_on: "github"})
    assert {_reason, :host_run_awaiting} = HostRunHold.reason(@issue_id)

    record(@issue_id, "run.awaiting", %{run_id: "run-1", handed_off: false, reason: "CI failed on the run's head", ends_on: "next_run"})
    assert HostRunHold.reason(@issue_id) == nil
  end

  test "a store that can't be read holds nothing, and neither does a ticket with no id" do
    :ok = RunStore.put_run_spec("run-live", %{run_id: "run-live", host_id: "hst_1", ticket: %{repo_key: "default", issue_id: @issue_id}})

    assert run_specs_unreadable(fn -> HostRunHold.reason(@issue_id) end) == nil
    assert HostRunHold.reason(nil) == nil
  end

  defp record(issue_id, type, payload), do: {:ok, _event} = TicketEvents.record("default", issue_id, type, payload, run_id: payload.run_id)
end
