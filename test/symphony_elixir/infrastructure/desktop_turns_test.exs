defmodule SymphonyElixir.Infrastructure.DesktopTurnsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.GitHubRunners.Jobs
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.DesktopTurns

  @qa %{"kind" => "qa", "sandbox" => "web-issue-1", "since" => "2026-12-17T10:00:00Z"}
  @test_run %{"kind" => "end_to_end_test", "sandbox" => "web-issue-2", "since" => "2026-12-17T10:01:00Z"}
  @job %{"kind" => "github_job", "runner_id" => "rnr_1", "since" => "2026-12-17T10:02:00Z"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  defp named(holder, waiting \\ []), do: DesktopTurns.get_named_turns(%{"desktop" => %{"holder" => holder, "waiting" => waiting}})

  test "a report's turns are read as they are, and what is no turn is dropped" do
    said = %{"holder" => @qa, "waiting" => [Map.put(@job, "more", 1), %{"kind" => "dance"}, "x"]}
    assert DesktopTurns.read(said) == %{"holder" => @qa, "waiting" => [@job]}
    assert DesktopTurns.read(%{holder: nil, waiting: [%{kind: "qa", sandbox: "", since: 4}]}) == %{"holder" => nil, "waiting" => [%{"kind" => "qa"}]}
    for nothing <- [nil, "x", %{}, %{"holder" => nil, "waiting" => []}], do: assert(DesktopTurns.read(nothing) == nil)
  end

  test "each turn is named by its ticket or its job" do
    ticket = %{repo_key: "web", issue_id: "issue-1", identifier: "SY-61"}
    :ok = RunStore.put_run_spec("run-old", %{run_id: "run-old", host_id: "hst_1"})
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: "hst_1", ticket: ticket})
    :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: "hst_1", ticket: %{ticket | issue_id: "issue-2", identifier: "SY-62"}})

    job = %{"id" => 1, "run_id" => 10, "labels" => ["symphony-macos"], "name" => "macos checks (app)", "status" => "in_progress", "runner_name" => "rnr_1"}
    assert :ok = job |> Jobs.read() |> Jobs.record("web")

    assert %{"holder" => holder, "waiting" => [test_run, job]} = named(@qa, [@test_run, @job])
    assert holder == %{"kind" => "qa", "name" => "SY-61 QA", "since" => "2026-12-17T10:00:00Z"}
    assert %{"name" => "SY-62 end-to-end test"} = test_run
    assert %{"name" => "macos checks (app)"} = job
    # A sandbox no spec names reads every spec, the one with no ticket too, and goes by its kind.
    assert %{"holder" => %{"name" => "QA"}} = named(Map.put(@qa, "sandbox", "web-issue-9"))
  end

  test "one Symphony does not know goes by its kind, also while the run store can't be read" do
    assert %{"holder" => nil, "waiting" => [%{"name" => "QA"}, %{"name" => "End-to-end test"}, %{"name" => "GitHub job"}]} = named(nil, [@qa, @test_run, @job])
    run_specs_unreadable(fn -> assert %{"holder" => %{"name" => "QA"}} = named(@qa) end)
    assert DesktopTurns.get_named_turns(nil) == nil
    assert DesktopTurns.get_named_turns(%{"status" => "live"}) == nil
  end

  test "a report whose turns changed is an event, and the same turns again are none" do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "mac", agent_version: "0.1.4"})
    turns = fn -> for(%{type: "infrastructure.host_desktop_changed", payload: payload} <- Infrastructure.events(), do: Map.get(payload, :turn)) end

    report = fn desktop ->
      {:ok, host} = Infrastructure.report_host(host.id, %{"status" => "live", "services" => %{}, "machine" => %{}, "desktop" => desktop})
      host.last_report["desktop"]
    end

    assert report.(nil) == nil
    assert report.(%{"holder" => @qa, "waiting" => []}) == %{"holder" => @qa, "waiting" => []}
    report.(%{"holder" => @qa, "waiting" => []})
    assert turns.() == ["QA"]
    report.(%{"holder" => @qa, "waiting" => [@job]})
    report.(%{"holder" => nil, "waiting" => []})
    assert turns.() == ["QA", "QA", nil]
  end
end
