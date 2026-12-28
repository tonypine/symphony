defmodule SymphonyElixir.PrWatch.SnapshotTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.PrWatch.Snapshot

  @read %{pr_number: 42, pr_url: "https://github.com/acme/app/pull/42", pr_title: "A PR", pr: :open, head_sha: "abc123", base_ref: "main", mergeable: :behind}

  defp run_check(name, status, conclusion, opts \\ []) do
    %{
      "name" => name,
      "status" => status,
      "conclusion" => conclusion,
      "detailsUrl" => "https://github.com/acme/app/actions/runs/#{Keyword.get(opts, :run, 100)}/job/#{Keyword.get(opts, :job, 1)}",
      "workflowName" => Keyword.get(opts, :workflow, "ci"),
      "startedAt" => Keyword.get(opts, :started_at),
      "completedAt" => Keyword.get(opts, :completed_at)
    }
  end

  defp checks(rollup, required \\ nil), do: Snapshot.build(@read, %{}, PullRequest.normalize_checks(rollup), required).checks

  describe "build/4" do
    test "says the PR as the watcher read it" do
      pull = %{"reviewDecision" => "APPROVED", "changedFiles" => 9, "additions" => 486, "deletions" => 52}

      assert %{
               number: 42,
               url: "https://github.com/acme/app/pull/42",
               title: "A PR",
               state: "open",
               draft: false,
               head_sha: "abc123",
               base: "main",
               mergeable: "behind",
               review_decision: "APPROVED",
               files_changed: 9,
               additions: 486,
               deletions: 52,
               checks: []
             } == Snapshot.build(@read, pull, [], nil)
    end

    test "a draft is an open PR, and a merged or closed one says so" do
      assert %{state: "open", draft: true} = Snapshot.build(%{@read | pr: :draft}, %{}, [], nil)
      assert %{state: "merged", draft: false} = Snapshot.build(%{@read | pr: :merged}, %{}, [], nil)
      assert %{state: "closed", draft: false} = Snapshot.build(%{@read | pr: :closed}, %{}, [], nil)
    end

    test "each check says its state in the read's closed vocabulary" do
      states =
        [
          run_check("passed", "COMPLETED", "SUCCESS"),
          run_check("neutral", "COMPLETED", "NEUTRAL"),
          run_check("skipped", "COMPLETED", "SKIPPED"),
          run_check("failed", "COMPLETED", "FAILURE"),
          run_check("timed out", "COMPLETED", "TIMED_OUT"),
          run_check("no machine", "COMPLETED", "CANCELLED"),
          run_check("running", "IN_PROGRESS", nil),
          run_check("queued", "QUEUED", nil)
        ]
        |> checks()
        |> Map.new(&{&1.name, &1.state})

      assert states == %{
               "passed" => "passed",
               "neutral" => "passed",
               "skipped" => "skipped",
               "failed" => "failed",
               "timed out" => "failed",
               "no machine" => "cancelled_no_machine",
               "running" => "running",
               "queued" => "waiting"
             }
    end

    test "a check says when it started, and how long it took once it finished" do
      started_at = "2026-11-06T10:00:00Z"

      assert [
               %{name: "done", started_at: ~U[2026-11-06 10:00:00Z], duration_ms: 90_000, url: "https://github.com/acme/app/actions/runs/100/job/1"},
               %{name: "running", started_at: ~U[2026-11-06 10:00:00Z], duration_ms: nil},
               %{name: "queued", started_at: nil, duration_ms: nil}
             ] =
               checks([
                 run_check("done", "COMPLETED", "SUCCESS", started_at: started_at, completed_at: "2026-11-06T10:01:30Z"),
                 run_check("running", "IN_PROGRESS", nil, started_at: started_at),
                 # `gh pr view` writes the zero time for a check that hasn't started.
                 run_check("queued", "QUEUED", nil, started_at: "0001-01-01T00:00:00Z")
               ])
    end

    test "a status from outside GitHub Actions has no workflow, and started when it was created" do
      status = %{"context" => "deploy", "state" => "PENDING", "targetUrl" => "https://ci.example/1", "createdAt" => "2026-11-06T10:00:00Z"}

      assert [%{workflow: nil, name: "deploy", state: "waiting", started_at: ~U[2026-11-06 10:00:00Z], url: "https://ci.example/1"}] = checks([status])
    end

    test "says whether the base requires a check, and nothing when it isn't known" do
      rollup = [run_check("build", "COMPLETED", "SUCCESS"), run_check("lint", "COMPLETED", "SUCCESS")]

      assert [%{name: "build", required: true}, %{name: "lint", required: false}] = checks(rollup, ["build"])
      assert [%{required: nil}, %{required: nil}] = checks(rollup)
    end

    test "a check that two runs of its workflow kept is listed once, from the newest run, in GitHub's order" do
      # Every run of the workflow cancelled keeps its checks through the watcher's dedupe.
      rollup = [
        run_check("build", "COMPLETED", "CANCELLED", run: 100, job: 1),
        run_check("other", "COMPLETED", "SUCCESS", workflow: "other", run: 150, job: 5),
        run_check("build", "IN_PROGRESS", nil, run: 200, job: 2),
        run_check("build", "COMPLETED", "SUCCESS", workflow: "other", run: 150, job: 6)
      ]

      assert [
               %{workflow: "ci", name: "build", state: "running", url: "https://github.com/acme/app/actions/runs/200/job/2"},
               %{workflow: "other", name: "other"},
               %{workflow: "other", name: "build", state: "passed"}
             ] = checks(rollup)
    end
  end

  describe "a rerun" do
    # `gallery` failed, and `gate`, which needs it, with it; `skipped` never ran, and `lint` is another workflow's.
    @failed [
      {"lint", "COMPLETED", "FAILURE", [workflow: "lint", run: 90, job: 9]},
      {"build", "COMPLETED", "SUCCESS", [job: 1]},
      {"gallery", "COMPLETED", "FAILURE", [job: 2, started_at: "2026-11-06T10:00:00Z", completed_at: "2026-11-06T10:14:00Z"]},
      {"gate", "COMPLETED", "CANCELLED", [job: 3]},
      {"skipped", "COMPLETED", "SKIPPED", [job: 4]}
    ]

    defp snapshot(rows, attrs \\ %{}) do
      checks = rows |> Enum.map(fn {name, status, conclusion, opts} -> run_check(name, status, conclusion, opts) end) |> PullRequest.normalize_checks()
      @read |> Map.merge(attrs) |> Snapshot.build(%{}, checks, ["gallery"])
    end

    defp states(snapshot), do: Enum.map(snapshot.checks, &{&1.name, &1.state})

    test "has the failed and cancelled checks of its runs wait, and no other" do
      rerun = @failed |> snapshot() |> Snapshot.rerun(["100"])

      assert states(rerun) == [{"lint", "failed"}, {"build", "passed"}, {"gallery", "waiting"}, {"gate", "waiting"}, {"skipped", "skipped"}]
      assert %{started_at: nil, duration_ms: nil, url: nil, required: true} = Enum.find(rerun.checks, &(&1.name == "gallery"))
      assert Snapshot.rerun(snapshot(@failed), []) == snapshot(@failed)
    end

    test "keeps the checks GitHub hasn't created again listed as waiting, until their run is over or a newer one reports" do
      asked = @failed |> snapshot() |> Snapshot.rerun(["100"])
      created = fn rows -> Enum.take(@failed, 2) ++ rows end
      gallery = fn status, conclusion -> {"gallery", status, conclusion, [job: 12]} end

      # GitHub's list right after the rerun, before the first job of the new attempt.
      assert states(Snapshot.keep_unreported(snapshot(created.([])), asked)) ==
               [{"lint", "failed"}, {"build", "passed"}, {"gallery", "waiting"}, {"gate", "waiting"}]

      # A rerun a person asked for on GitHub: the record still has the first attempt's failure.
      assert states(Snapshot.keep_unreported(snapshot(created.([gallery.("IN_PROGRESS", nil)])), snapshot(@failed))) ==
               [{"lint", "failed"}, {"build", "passed"}, {"gallery", "running"}, {"gate", "waiting"}, {"skipped", "waiting"}]

      over = snapshot(created.([gallery.("COMPLETED", "SUCCESS")]))
      assert Snapshot.keep_unreported(over, snapshot(@failed)) == over

      newer = snapshot([{"build", "QUEUED", nil, [run: 200, job: 20]}])
      assert Snapshot.keep_unreported(newer, asked) == newer
    end

    test "keeps nothing of another head, of a finished pull request, or of a record without its runs" do
      asked = @failed |> snapshot() |> Snapshot.rerun(["100"])
      listed = snapshot(Enum.take(@failed, 2))

      assert Snapshot.keep_unreported(listed, nil) == listed
      assert Snapshot.keep_unreported(listed, %{asked | head_sha: "def456"}) == listed
      assert Snapshot.keep_unreported(%{listed | state: "merged"}, asked) == %{listed | state: "merged"}
      assert Snapshot.keep_unreported(listed, %{asked | checks: Enum.map(asked.checks, &Map.drop(&1, [:run_id, :job_id]))}) == listed
    end
  end

  describe "put_check/2" do
    defp said(name, status, conclusion \\ nil, opts \\ []) do
      [check] = PullRequest.normalize_checks([run_check(name, status, conclusion, opts)])
      check
    end

    test "takes a job's newer state on its row, and adds a check the list hasn't" do
      snapshot = snapshot([{"build", "QUEUED", nil, [job: 1]}, {"gallery", "COMPLETED", "FAILURE", [job: 2]}])

      after_messages =
        snapshot
        |> Snapshot.put_check(said("build", "IN_PROGRESS", nil, job: 1, started_at: "2026-11-06T10:00:00Z"))
        |> Snapshot.put_check(said("gallery", "QUEUED", nil, job: 12))
        |> Snapshot.put_check(said("gate", "QUEUED", nil, job: 13))

      assert [
               %{name: "build", state: "running", started_at: ~U[2026-11-06 10:00:00Z], required: false},
               %{name: "gallery", state: "waiting", required: true},
               %{name: "gate", state: "waiting", required: nil}
             ] = after_messages.checks

      assert Snapshot.lists?(after_messages, said("gate", "QUEUED"))
      refute Snapshot.lists?(after_messages, said("gate", "QUEUED", nil, workflow: "other"))
    end

    test "a message that comes late changes nothing" do
      snapshot = snapshot([{"build", "COMPLETED", "SUCCESS", [job: 11]}, {"gallery", "IN_PROGRESS", nil, [job: 12]}])

      for late <- [
            said("build", "IN_PROGRESS", nil, job: 11),
            said("build", "COMPLETED", "FAILURE", job: 1),
            said("gallery", "QUEUED", nil, job: 12),
            said("gallery", "COMPLETED", "FAILURE", run: 90, job: 99)
          ] do
        assert Snapshot.put_check(snapshot, late) == snapshot
      end
    end
  end
end
