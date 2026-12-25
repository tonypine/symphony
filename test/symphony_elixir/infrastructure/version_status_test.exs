defmodule SymphonyElixir.Infrastructure.VersionStatusTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.VersionStatus

  @commit "abb05cf0000000000000000000000000000000aa"

  defp run(changes \\ %{}) do
    Map.merge(
      %{
        run_id: "1",
        workflow: "ci",
        workflow_path: ".github/workflows/ci.yml",
        url: "run",
        state: "completed",
        conclusion: "success",
        failed_checks: nil,
        failed_check_url: nil,
        started_at: "2026-01-05T18:41:00Z",
        finished_at: "2026-01-05T19:02:00Z",
        end_heard_at: "2026-01-05T19:02:01Z",
        rerun_refusal: nil
      },
      changes
    )
  end

  defp running(changes \\ %{}), do: run(Map.merge(%{state: "running", conclusion: nil, finished_at: nil, end_heard_at: nil}, changes))
  defp failed(changes \\ %{}), do: run(Map.merge(%{conclusion: "failure", failed_checks: ["checks"], failed_check_url: "job"}, changes))

  defp decide(changes) do
    VersionStatus.decide(Map.merge(%{deploys?: true, images: "none", images_checked_at: "2026-01-05T20:00:00Z", runs: [], runs_read?: true, workflow: nil, unanswered?: false}, changes))
  end

  test "published images decide, whatever else failed" do
    assert decide(%{images: "published", runs: [failed()]}) == {"published", nil}
    assert decide(%{deploys?: false, runs: [failed()]}) == {"nothing_to_deploy", nil}
  end

  test "what nobody answered yet is being read, and unknown when one can't be asked" do
    before_it_ended = %{runs: [run()], images_checked_at: "2026-01-05T19:00:00Z"}

    for facts <- [%{images: "unknown"}, %{runs_read?: false}, before_it_ended, %{before_it_ended | images_checked_at: nil}] do
      assert decide(facts) == {"reading", nil}
      assert decide(Map.put(facts, :unanswered?, true)) == {"unknown", nil}
    end
  end

  test "without images, a run that goes on comes before one that failed, that before a cancelled one, and that before one that passed" do
    cancelled = run(%{conclusion: "cancelled"})
    assert {"building", %{workflow: "images", started_at: "2026-01-05T18:41:00Z"}} = decide(%{runs: [failed(), running(%{workflow: "images"}), cancelled]})
    assert {"build_failed", %{checks: ["checks"], url: "job", finished_at: "2026-01-05T19:02:00Z", refusal: nil}} = decide(%{runs: [run(), cancelled, failed()]})
    assert {"build_cancelled", %{checks: [], url: "run"}} = decide(%{runs: [run(), cancelled]})
    assert {"not_published", %{workflow: "ci"}} = decide(%{runs: [run()]})
    assert decide(%{}) == {"never_built", nil}
    # The one that ended last is the one named, and an ending GitHub adds later is no pass.
    assert {"build_failed", %{workflow: "late"}} = decide(%{runs: [failed(), failed(%{workflow: "late", conclusion: "startup_failure", finished_at: "2026-01-05T21:00:00Z"})]})
  end

  test "with a workflow named to build the images, no other one is why there are none" do
    images = ".github/workflows/images.yml"
    lint = failed(%{workflow: "lint", workflow_path: ".github/workflows/lint.yml"})
    built = run(%{workflow: "images", workflow_path: images})
    assert {"build_failed", %{workflow: "lint"}} = decide(%{runs: [lint, built]})
    assert {"not_published", %{workflow: "images"}} = decide(%{runs: [lint, built], workflow: images})
    assert decide(%{runs: [lint], workflow: images}) == {"never_built", nil}
    assert VersionStatus.builders([lint, built], nil) == [lint, built]
    assert VersionStatus.builders([lint, built], images) == [built]
  end

  test "what failed is run again, or what was cancelled when nothing failed, and nothing while a run goes on" do
    cancelled = run(%{conclusion: "cancelled"})
    assert VersionStatus.runs_to_rerun([run(), failed(), cancelled]) == [failed()]
    assert VersionStatus.runs_to_rerun([run(), cancelled]) == [cancelled]
    assert VersionStatus.runs_to_rerun([run()]) == []
    assert VersionStatus.runs_to_rerun([failed(), running()]) == []
  end

  test "a refusal says which case it is" do
    said = fn facts, unanswered ->
      asked = %{unanswered: unanswered, workflow: facts[:workflow]}
      facts |> decide() |> VersionStatus.refusal(@commit, ["api", "site"], asked)
    end

    assert said.(%{runs: [running()]}, nil) == "abb05cf is still being built: ci started at 18:41 UTC on Jan 5."
    assert said.(%{runs: [failed()]}, nil) == "abb05cf was not built: checks failed at 19:02 UTC on Jan 5."
    assert said.(%{runs: [failed(%{failed_checks: ["checks", "e2e"]})]}, nil) =~ "checks and e2e failed"
    assert said.(%{runs: [failed(%{failed_checks: nil, workflow: nil, finished_at: nil})]}, nil) == "abb05cf was not built: its workflow failed."
    assert said.(%{runs: [run(%{conclusion: "cancelled"})]}, nil) == "abb05cf was not built: ci was cancelled at 19:02 UTC on Jan 5."
    assert said.(%{}, nil) == "abb05cf was not built: GitHub lists no workflow run on it."
    assert said.(%{workflow: ".github/workflows/images.yml"}, nil) == "abb05cf was not built: GitHub lists no run of .github/workflows/images.yml on it."
    assert said.(%{runs: [run()]}, nil) == "The image of api and site for abb05cf is not published, though ci passed at 19:02 UTC on Jan 5."
    assert said.(%{runs_read?: false}, "GitHub answered: no.") == "The image of api and site for abb05cf is not published, and whether it is being built is not known: GitHub answered: no."
    assert said.(%{runs_read?: false}, nil) == "The image of api and site for abb05cf is not published."
    assert VersionStatus.clock(DateTime.to_iso8601(DateTime.utc_now())) =~ ~r/^\d\d:\d\d UTC$/
  end
end
