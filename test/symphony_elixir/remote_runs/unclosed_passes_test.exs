defmodule SymphonyElixir.RemoteRuns.UnclosedPassesTest do
  # A QA pass its host ended by itself, through the host's report: told on its run's ticket and in the
  # host's status (SymphonyElixir.RemoteRuns.UnclosedPasses).
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Infrastructure, TicketEvents}
  alias SymphonyElixir.RemoteRuns.UnclosedPasses

  @ticket %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "mac-vm", agent_version: "0.1.4"})
    %{host_id: host.id}
  end

  defp report(host_id, passes) do
    {:ok, host} = Infrastructure.report_host(host_id, %{"status" => "live", "services" => %{}, "machine" => %{}, "unclosed_passes" => passes})
    host
  end

  defp left(pass_id, detail \\ "QA (pid 7) still running"),
    do: %{"pass_id" => pass_id, "state" => "still_running", "holds_desktop" => true, "programs" => ["/QA"], "detail" => detail}

  defp notes, do: for(%{payload: %{text: text}} = note <- TicketEvents.query("issue-1", types: ["note"], limit: :all), do: {note.run_id, text})
  defp desktop_changes, do: for(%{type: "infrastructure.host_desktop_changed", payload: payload} <- Infrastructure.events(), do: Map.get(payload, :held_by))

  test "a cancelled run's app that still runs is told once on its ticket and stands in its host's status until it is gone", %{host_id: host_id} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, kind: "qa", ticket: @ticket})
    before = length(desktop_changes())

    host = report(host_id, [left("run-1")])
    assert [{"run-1", text}] = notes()
    assert text == "An app of this ticket's QA pass still runs on host mac-vm: QA (pid 7) still running. The host's desktop is given to no one until it is gone."
    assert Infrastructure.host_status(host) == "Desktop held: QA (pid 7) still running"

    # It starts again under another pid: the status is what it is now, the ticket was told. The run ended since.
    :ok = RunStore.delete_run_spec("run-1")
    :ok = RunStore.put_run(%{run_id: "run-1", repo_key: "web", issue_id: "issue-1"})
    assert host_id |> report([left("run-1", "QA (pid 8) still running")]) |> Infrastructure.host_status() == "Desktop held: QA (pid 8) still running"
    assert length(notes()) == 1

    host = report(host_id, [%{"pass_id" => "run-1", "state" => "gone", "detail" => "the host looked again"}])
    assert Infrastructure.host_status(host) == nil
    assert {"run-1", "Nothing this ticket's QA pass had left on host mac-vm runs any more."} in notes()
    assert length(notes()) == 2
    # Held and free: the same app under another pid is no change.
    assert length(desktop_changes()) - before == 2
    report(host_id, nil)
    assert length(notes()) == 2
  end

  test "a held desktop whose pass the host no longer names is still held: its ticket is not told the app is gone", %{host_id: host_id} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, kind: "qa", ticket: @ticket})
    report(host_id, [left("run-1")])
    assert host_id |> report([left(nil)]) |> Infrastructure.host_status() == "Desktop held: QA (pid 7) still running"
    assert [{"run-1", _left}] = notes()
  end

  test "what holds no desktop is told on its ticket and leaves its host's status alone", %{host_id: host_id} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, kind: "qa", ticket: @ticket})
    host = report(host_id, [%{"pass_id" => "run-1", "state" => "still_running", "detail" => "com.example (pid 7)"}])
    assert notes() == [{"run-1", "An app of this ticket's QA pass still runs on host mac-vm: com.example (pid 7)."}]
    assert Infrastructure.host_status(host) == nil
  end

  test "a pass no one could check is told on its ticket, and is no fault of its host", %{host_id: host_id} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, kind: "qa", ticket: @ticket})
    host = report(host_id, [%{"pass_id" => "run-1.qa-base", "state" => "not_checked", "detail" => "a person's account"}])
    assert notes() == [{"run-1", "Whether the app of this ticket's QA pass is closed on host mac-vm was not checked: a person's account"}]
    assert Infrastructure.host_status(host) == nil
  end

  test "what no known run left stands on its host alone", %{host_id: host_id} do
    log = capture_log(fn -> assert host_id |> report([left("run-unknown"), left(nil)]) |> Infrastructure.host_status() == "Desktop held: QA (pid 7) still running" end)
    assert log =~ "QA pass of unknown run run-unknown"
    assert notes() == []
  end

  test "a note that cannot be recorded is logged with what it says", %{host_id: host_id} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, kind: "qa", ticket: %{@ticket | repo_key: ""}})
    assert capture_log(fn -> report(host_id, [left("run-1")]) end) =~ "could not be noted on its ticket"
  end

  test "only what is a pass is read" do
    assert UnclosedPasses.read(nil) == nil
    assert UnclosedPasses.read([]) == nil
    assert UnclosedPasses.read([7, %{"pass_id" => "run-1"}, %{"detail" => ""}, %{"detail" => "x", "state" => "asleep"}]) == nil

    assert UnclosedPasses.read([%{pass_id: "", state: "not_checked", programs: [7, "/QA"], detail: "x"}]) ==
             [%{"pass_id" => nil, "state" => "not_checked", "holds_desktop" => false, "programs" => ["/QA"], "detail" => "x"}]
  end

  test "a host whose report names no pass is held by nothing" do
    held = %{"unclosed_passes" => [%{"pass_id" => "run-1", "holds_desktop" => true, "detail" => "QA (pid 7)\nstill running"}]}
    assert UnclosedPasses.held_by(held) == "QA (pid 7); still running"
    assert UnclosedPasses.held_by(%{"status" => "live"}) == nil
    assert UnclosedPasses.held_by(nil) == nil
  end
end
