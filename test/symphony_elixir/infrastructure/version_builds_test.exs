defmodule SymphonyElixir.Infrastructure.VersionBuildsTest do
  # What GitHub says of the builds of each version, from its deliveries and from what Symphony asks.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.GitHub.Webhook
  alias SymphonyElixir.Infrastructure.{Deploys, PublishedImages, RepositoryVersion, Store}
  alias SymphonyElixir.Infrastructure.{VersionBuilds, Versions, WorkflowRun}
  alias SymphonyElixir.PrWatch.Ingest
  alias SymphonyElixir.RemoteRuns.{BasePush, RepoClone}
  alias SymphonyElixirWeb.ObservabilityPubSub

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  setup world do
    DeployWorld.on_github!(world)
    for server <- [PublishedImages, VersionBuilds], do: forget(server)
    on_exit(fn -> for server <- [PublishedImages, VersionBuilds], do: forget(server) end)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    commit = DeployWorld.commit!(world.upstream, "Reviews")
    DeployWorld.change(world, &%{&1 | images: %{{"shop-site", commit} => 404, {"shop-api", commit} => 404}})
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    %{commit: commit}
  end

  defp forget(server) do
    :sys.replace_state(server, fn state -> Map.merge(state, Map.take(%{left_until: nil, problem: nil, refused: %{}}, Map.keys(state))) end)
  end

  defp versions(world, opts \\ []), do: Versions.list("shop", Store.read(fn -> Deploys.of_environment(world.environment_id) end), nil, opts)
  defp newest(world), do: hd(versions(world).list)

  # Looks until the newest version has `status`: what is asked for is answered in the background.
  defp newest(world, status) do
    assert Enum.any?(1..300, fn _try -> newest(world).status == status or Process.sleep(10) == :never end), "it is #{inspect(newest(world))}"
    newest(world)
  end

  defp runs(world, runs), do: DeployWorld.change(world, &%{&1 | runs: %{world.commit => runs}})

  defp deliver(world, action, changes \\ %{}, repo \\ "acme/shop") do
    run = DeployWorld.workflow_run(Map.merge(%{"head_sha" => world.commit, "conclusion" => nil}, changes))
    repository = %{"full_name" => repo, "html_url" => "https://github.com/#{repo}"}
    payload = %{"action" => action, "workflow_run" => run, "repository" => repository}
    Ingest.deliver(Webhook.parse("workflow_run", payload, ["workflow_run"]), repository["html_url"], watchers: [], repos: {:ok, []})
  end

  defp failed(changes \\ %{}), do: DeployWorld.workflow_run(Map.merge(%{"conclusion" => "failure"}, changes))

  test "the first look asks GitHub once for a version without images, and says it is being read until then", world do
    runs(world, [failed()])
    jobs = [DeployWorld.failed_job("gate", "2026-12-25T19:01:00Z", "2026-12-25T19:02:00Z"), DeployWorld.failed_job("checks", "2026-12-25T18:41:00Z", "2026-12-25T19:00:00Z")]
    DeployWorld.change(world, &%{&1 | jobs: %{"1" => jobs}})
    assert %{status: "reading", build: nil, action: nil} = newest(world)
    # The job that waited for the other names no cause.
    assert %{rerun: true, build: %{checks: ["checks"], url: "https://github.com/acme/shop/actions/runs/1/job/checks", finished_at: "2026-12-25T19:02:00Z"}} = newest(world, "build_failed")
    asked = length(DeployWorld.outside(world).github_calls)
    newest(world)
    assert length(DeployWorld.outside(world).github_calls) == asked
    # The version that is live is what can be deployed.
    live = Enum.find(versions(world).list, &(&1.state == "live"))
    assert %{deployable_commit: deployable, latest_commit: latest} = Versions.standing("shop", live, versions(world).list)
    assert {deployable, latest} == {live.commit, world.commit}
  end

  test "GitHub's deliveries move a version from building to published, and one that comes late changes nothing", world do
    assert deliver(world, "requested", %{"status" => "queued"}) == :ok
    assert deliver(world, "in_progress") == :ok
    assert %{build: %{workflow: "ci", started_at: "2026-12-25T18:41:00Z"}, rerun: false} = newest(world, "building")
    DeployWorld.change(world, &%{&1 | images: %{}})
    assert deliver(world, "completed", %{"conclusion" => "success"}) == :ok
    assert %{action: "deploy", build: nil} = newest(world, "published")
    deliver(world, "in_progress")
    assert [%{state: "completed", run_attempt: 1}] = VersionBuilds.by_commit("shop")[world.commit]
    assert WorkflowRun.prefix() == "wfr"
  end

  test "a build that failed says which job, once GitHub was asked, and one that passed without an image that there is none", world do
    DeployWorld.change(world, &%{&1 | jobs: %{"1" => [DeployWorld.failed_job("checks", nil, nil)]}})
    deliver(world, "completed", %{"conclusion" => "failure"})
    assert Enum.any?(1..300, fn _try -> match?(%{build: %{checks: ["checks"]}}, newest(world)) or Process.sleep(10) == :never end)
    deliver(world, "completed", %{"conclusion" => "success", "run_attempt" => 2})
    assert %{build: %{workflow: "ci", checks: []}, rerun: false} = newest(world, "not_published")
  end

  test "a run of a pull request, of a schedule, of another branch or of another repository is none of a version", world do
    for changes <- [%{"event" => "pull_request"}, %{"event" => "schedule"}, %{"head_branch" => "fix/x"}], do: assert(deliver(world, "in_progress", changes) == :unavailable)
    assert deliver(world, "in_progress", %{}, "acme/other") == :unavailable
    assert VersionBuilds.by_commit("shop") == %{}
    Store.write(fn -> {:ok, Store.erase(Infrastructure.Environment, fn _all -> true end), []} end)
    assert deliver(world, "in_progress") == :unavailable
  end

  test "no run is no build; a day later it is asked again", world do
    assert %{build: nil, rerun: false} = newest(world, "never_built")
    calls = length(DeployWorld.outside(world).github_calls)
    old = [%{commit: world.commit, committed_at: "2026-01-01T00:00:00Z"}]
    assert VersionBuilds.ask("shop", old) == nil
    assert length(DeployWorld.outside(world).github_calls) == calls
  end

  test "a GitHub that gives no answer is said, and left alone for a while", world do
    DeployWorld.change(world, &%{&1 | github_down: {"{}\ngh: Bad credentials (HTTP 401)", 1}})
    assert %{status: "unknown"} = newest(world, "unknown")
    assert versions(world).problem == "The builds could not be read: GitHub answered: Bad credentials (HTTP 401)."
    calls = length(DeployWorld.outside(world).github_calls)
    newest(world)
    assert length(DeployWorld.outside(world).github_calls) == calls

    for {answer, why} <- [{{"[]", 0}, "GitHub's answer could not be read."}, {{:error, {:gh_unavailable, "x"}}, "The GitHub CLI (gh) isn't installed."}] do
      DeployWorld.change(world, &%{&1 | github_down: answer})
      assert VersionBuilds.read("shop", world.commit) == {:error, why}
    end

    assert VersionBuilds.read("other", world.commit) == {:error, "other is not on GitHub."}
    # A defect in the asking is said too.
    DeployWorld.change(world, &%{&1 | github_down: :exit})
    forget(VersionBuilds)

    log =
      capture_log(fn ->
        assert Enum.any?(1..300, fn _try -> versions(world).problem == "The builds could not be read: GitHub could not be asked." or Process.sleep(10) == :never end),
               inspect({versions(world), :sys.get_state(VersionBuilds)})
      end)

    assert log =~ "GitHub could not be asked about a version's builds repository=shop"
  end

  test "a failed run whose jobs GitHub does not give is a failed one, of its workflow", world do
    deliver(world, "in_progress")
    [run] = VersionBuilds.by_commit("shop")[world.commit]
    runs(world, [failed(%{"id" => 1})])
    Application.put_env(:symphony_elixir, :version_builds, Keyword.update!(Application.get_env(:symphony_elixir, :version_builds), :gh_runner, &without_jobs/1))
    log = capture_log(fn -> assert VersionBuilds.read("shop", world.commit) == :ok end)
    assert log =~ "The jobs of a failed workflow run could not be read run_id=#{run.run_id}"
    assert %{build: %{checks: [], url: "https://github.com/acme/shop/actions/runs/1"}} = newest(world, "build_failed")
  end

  test "what is read of a failed run is left out when the run began again meanwhile", world do
    deliver(world, "in_progress")
    runs(world, [failed(%{"id" => 1})])
    DeployWorld.change(world, &%{&1 | jobs: %{"1" => [DeployWorld.failed_job("checks", nil, nil)]}})

    began_again = fn gh_runner ->
      fn args, opts ->
        if Enum.any?(args, &(&1 =~ "/jobs")), do: deliver(world, "in_progress", %{"run_attempt" => 2})
        gh_runner.(args, opts)
      end
    end

    Application.put_env(:symphony_elixir, :version_builds, Keyword.update!(Application.get_env(:symphony_elixir, :version_builds), :gh_runner, began_again))
    assert VersionBuilds.read("shop", world.commit) == :ok
    assert [%{run_attempt: 2, state: "running", failed_checks: nil}] = VersionBuilds.by_commit("shop")[world.commit]
  end

  defp without_jobs(gh_runner), do: fn args, opts -> if Enum.any?(args, &(&1 =~ "/jobs")), do: {"gh: Not Found (HTTP 404)", 1}, else: gh_runner.(args, opts) end

  test "a merge into the base branch has its versions read before anyone looks", world do
    merged = DeployWorld.commit!(world.upstream, "Merged")
    ObservabilityPubSub.subscribe_ticket_events()
    {:ok, [shop]} = SymphonyElixir.Config.repos()
    repos = {:ok, [put_in(shop, [Access.key(:workspace), Access.key(:github)], "acme/shop")]}
    push = %{repo_url: "https://github.com/acme/shop", ref: "main", head_sha: merged}
    assert BasePush.delivered(push, repos: repos, refresh: fn _key -> :ok end) == ["shop"]
    assert_receive {:ticket_event, %{type: "infrastructure.versions_changed"}}, 10_000
    assert Store.read(fn -> RepositoryVersion |> Store.all() |> Enum.any?(&(&1.commit == merged)) end)
  end

  test "GitHub connecting its hook again has every version without images asked about anew, and tells the page", world do
    assert %{} = newest(world, "never_built")
    runs(world, [DeployWorld.workflow_run(%{"status" => "in_progress", "conclusion" => nil})])
    ObservabilityPubSub.subscribe_ticket_events()
    assert Ingest.deliver(:ping, nil, watchers: []) == :unavailable
    assert_receive {:ticket_event, %{type: "infrastructure.versions_changed", issue_id: "infrastructure"}}, 5_000
    newest(world, "building")
  end

  describe "run again" do
    test "what failed runs again: the version is being built, and the ledger says who asked", world do
      runs(world, [failed(), DeployWorld.workflow_run(%{"id" => 2, "name" => "lint"})])
      newest(world, "build_failed")
      assert VersionBuilds.rerun("shop", world.commit, "tony") == :ok
      assert "runs/1/rerun-failed-jobs" in DeployWorld.outside(world).github_calls
      refute "runs/2/rerun-failed-jobs" in DeployWorld.outside(world).github_calls
      assert %{status: "building", build: %{checks: [], refusal: nil}} = newest(world)
      assert %{payload: %{workflow: "ci", by: "tony", repository_id: "shop"}} = Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.version_rerun"))
      # Asked twice, it runs once.
      assert VersionBuilds.rerun("shop", world.commit, "tony") == :ok
      assert Enum.count(DeployWorld.outside(world).github_calls, &(&1 == "runs/1/rerun-failed-jobs")) == 1
      # What GitHub still said of the attempt before is late.
      :ok = VersionBuilds.read("shop", world.commit)
      assert %{status: "building"} = newest(world)
    end

    test "only the workflow the manifest names to build the images is shown and run again", world do
      images = ".github/workflows/images.yml"
      commit = DeployWorld.commit!(world.upstream, DeployWorld.manifest() <> "  workflow: #{images}\n", "Names its workflow")
      DeployWorld.change(world, &%{&1 | images: %{{"shop-site", commit} => 404, {"shop-api", commit} => 404}})
      :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
      world = %{world | commit: commit}
      runs(world, [failed(%{"path" => ".github/workflows/lint.yml"}), failed(%{"id" => 2, "name" => "images", "path" => images <> "@main"})])
      assert %{build: %{workflow: "images"}} = newest(world, "build_failed")
      assert VersionBuilds.rerun("shop", commit, "tony") == :ok
      calls = DeployWorld.outside(world).github_calls
      assert "runs/2/rerun-failed-jobs" in calls and "runs/1/rerun-failed-jobs" not in calls
    end

    test "one GitHub runs again already is being built", world do
      runs(world, [failed()])
      DeployWorld.change(world, &%{&1 | rerun: {"gh: The workflow run is already running (HTTP 403)", 1}})
      assert VersionBuilds.rerun("shop", world.commit, nil) == :ok
      assert %{status: "building"} = newest(world, "building")
    end

    test "a refusal is kept on the version in GitHub's words until it runs again", world do
      runs(world, [failed()])
      newest(world, "build_failed")

      for {said, sentence} <- [
            {"{}\ngh: Must have admin rights to Repository. (HTTP 403)", "GitHub refused: Must have admin rights to Repository. (HTTP 403)."},
            {"gh: Server Error (HTTP 502)", "GitHub did not answer: Server Error (HTTP 502)."}
          ] do
        DeployWorld.change(world, &%{&1 | rerun: {said, 1}})
        assert VersionBuilds.rerun("shop", world.commit, "tony") == {:error, {:rerun_refused, sentence}}
        assert %{status: "build_failed", rerun: true, build: %{refusal: ^sentence}} = newest(world)
      end

      assert %{payload: %{refusal: "GitHub refused:" <> _}} = Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.version_rerun"))
      DeployWorld.change(world, &%{&1 | rerun: {"", 0}})
      assert VersionBuilds.rerun("shop", world.commit, "tony") == :ok
      assert %{status: "building", build: %{refusal: nil}} = newest(world)
    end

    test "with nothing that failed there is nothing to run again, and a repository off GitHub runs nothing", world do
      assert {:error, {:nothing_to_rerun, "No workflow run of " <> _}} = VersionBuilds.rerun("shop", world.commit, "tony")
      deliver(world, "completed", %{"conclusion" => "cancelled"})
      Application.put_env(:symphony_elixir, :version_builds, repositories: fn -> [] end)
      assert VersionBuilds.rerun("shop", world.commit, "tony") == {:error, {:rerun_refused, "shop is not on GitHub."}}
    end
  end

  describe "a deploy" do
    test "with no version named is of the newest whose images are there", world do
      assert {:ok, %{"title" => "First version", "kind" => "deploy"}} = Infrastructure.plan_deploy(world.environment_id)
      DeployWorld.change(world, &%{&1 | images: %{}})
      # The answer from the look before is less than a minute old; GitHub says the build ended.
      PublishedImages.ci_finished(world.commit)
      assert Enum.any?(1..300, fn _try -> newest(world).images == "published" or Process.sleep(10) == :never end)
      assert {:ok, %{"title" => "Reviews"}} = Infrastructure.plan_deploy(world.environment_id)
    end

    test "of a version without images says whether it is being built, failed or never was", world do
      short = String.slice(world.commit, 0, 7)
      refused = fn -> with({:error, {:cannot_deploy, problems}} <- Infrastructure.plan_deploy(world.environment_id, world.commit), do: Enum.map(problems, & &1.message)) end
      assert refused.() == ["#{short} was not built: GitHub lists no workflow run on it."]
      runs(world, [DeployWorld.workflow_run(%{"status" => "in_progress", "conclusion" => nil})])
      assert [building] = refused.()
      assert building =~ "#{short} is still being built: ci started at 18:41 UTC"
      runs(world, [failed()])
      DeployWorld.change(world, &%{&1 | jobs: %{"1" => [DeployWorld.failed_job("checks", nil, nil)]}})
      assert [failed] = refused.()
      assert failed =~ "#{short} was not built: checks failed at 19:02 UTC"
    end
  end
end
