defmodule SymphonyElixir.PhaseSteps.EndToEndTestsTest do
  # The End-to-end tests step: which products' suites a change selects from the manifest, and a run
  # of the step through the step runner, a desktop suite only as the host's desktop jobs (a fake
  # here), any other suite in the workspace through the step's shell.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{PathSafety, PhaseSteps, Questions, RepoManifest, StepList, TicketEvents}
  alias SymphonyElixir.PhaseSteps.EndToEndTests

  @repo_key "default"
  @issue_id "issue-e2e-tests"

  # Two products with a suite each: a web app whose suite runs in the workspace, and a macOS app
  # whose suite needs the desktop; and a backend with none.
  @manifest """
  version: 6
  status: mapped
  facts_hash: 0123456789abcdef
  toolchain: {host: linux}
  products:
    - name: Web
      kind: frontend
      platform: web
      path: web
      source: package.json
      e2e: {tool: playwright, run: sh e2e.sh}
    - name: App
      kind: frontend
      platform: macos
      path: macos
      source: Package.swift
      e2e:
        tool: xcuitest
        run: xcodebuild test -project UITests/W.xcodeproj -scheme W -only-testing:W/HomeDragTests
        needs: [desktop]
    - name: Server
      kind: backend
      path: server
      roles: [api]
      source: mix.exs
  """

  setup do
    :ok = RunStore.clear()
    File.mkdir_p!(System.tmp_dir!())
    {:ok, tmp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(tmp, "e2e-tests-test-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(Path.join(repo, "web"))
    File.write!(Path.join(repo, "web/e2e.sh"), "echo web suite fine\n")
    on_exit(fn -> File.rm_rf(root) end)
    %{repo: repo}
  end

  defp manifest do
    {:ok, manifest} = RepoManifest.parse(@manifest)
    manifest
  end

  defp web_suite!(repo, script), do: File.write!(Path.join(repo, "web/e2e.sh"), script)

  # The host's desktop jobs: each suite ends as `ends` says (`{status, printed}` by product, else
  # passed), and the run tells the test which suites it ran, from which workspace.
  defp jobs(ends \\ %{}) do
    test = self()

    fn context, products, deadline when is_integer(deadline) ->
      send(test, {:desktop_jobs, context[:workspace], Enum.map(products, & &1.name)})
      results = for product <- products, do: Tuple.insert_at(Map.get(ends, product.name, {0, "fine\n"}), 0, product)
      output = Enum.map_join(results, "", fn {product, status, printed} -> "\n== #{product.name}\n#{printed}(exit #{status})\n" end)
      {:ok, results, "End-to-end suites as desktop jobs of this host\n" <> output}
    end
  end

  defp context(ctx, changed, e2e_opts) do
    %{
      repo_key: @repo_key,
      issue_id: @issue_id,
      identifier: "TP-77",
      phase: "In Progress",
      run_id: "run-e2e-tests",
      sink: SymphonyElixir.PhaseSteps.LocalSink,
      workspace: ctx.repo,
      base_branch: "main",
      manifest: manifest(),
      changes: %{changed: changed, existing: changed, tests: []},
      e2e_tests_opts: e2e_opts
    }
  end

  defp walk(context) do
    steps = StepList.steps(:implementation, manifest())
    PhaseSteps.run_machine_steps(steps, Enum.find(steps, &(&1.id == "e2e_tests")), context)
  end

  defp completed, do: for(%{payload: %{step_id: "e2e_tests"} = payload} = event <- events("step.completed"), do: Map.put(payload, :artifacts, event.artifacts))
  defp events(type), do: @issue_id |> TicketEvents.query(types: [type], limit: 200) |> Enum.sort_by(& &1.seq)

  defp output(%{artifacts: [id | _]}) do
    {:ok, path} = SymphonyElixir.Artifacts.path(artifact_id(id))
    File.read!(path)
  end

  defp artifact_id(%{id: id}), do: id
  defp artifact_id(id) when is_binary(id), do: id

  defp names(products), do: Enum.map(products, & &1.name)

  describe "which suites a change selects" do
    test "a change under a product's path selects its suite; a change to the manifest selects every suite" do
      context = %{manifest: manifest(), changes: %{changed: []}}
      select = fn changed -> names(EndToEndTests.selected(put_in(context.changes.changed, changed))) end

      assert select.(["web/app/page.tsx"]) == ["Web"]
      assert select.(["macos/Sources/Home.swift", "web/e2e.sh"]) == ["Web", "App"]
      assert select.([".symphony/manifest.yml"]) == ["Web", "App"]
      assert select.(["webby/x.ts", "macos"]) == ["App"]
      assert EndToEndTests.skip_reason(put_in(context.changes.changed, ["web/x.ts"])) == nil
    end

    test "a change no suite's product holds skips the step with the reason; a run with no manifest has none" do
      context = %{manifest: manifest(), changes: %{changed: ["server/lib/a.ex", "README.md"]}}

      assert EndToEndTests.selected(context) == []
      assert EndToEndTests.skip_reason(context) == "the change touches no product with an end-to-end suite"
      assert EndToEndTests.selected(%{changes: %{changed: ["web/x.ts"]}}) == []

      assert EndToEndTests.skip_reason(%{changes: %{changed: ["web/x.ts"]}}) ==
               "the run has no repository manifest (.symphony/manifest.yml) to take the end-to-end suites from"
    end

    test "a product at the repository's root holds every file, and its suite runs from the root" do
      yaml = "version: 6\nstatus: empty\nproducts:\n  - {name: Site, kind: frontend, platform: web, path: ., source: package.json, e2e: {tool: cypress, run: npx cypress run}}\n"
      {:ok, root} = RepoManifest.parse(yaml)
      context = %{manifest: root, changes: %{changed: ["anything/at/all.md"]}}
      assert names(EndToEndTests.selected(context)) == ["Site"]

      test = self()
      shell = fn line, _timeout -> send(test, {:shell, line}) && {:ok, {"", 0}} end
      assert {:ok, {output, 0}} = EndToEndTests.run(context, 1_000, shell)
      assert_received {:shell, "npx cypress run"}
      assert output == "\n== Site (cypress): $ npx cypress run\n"
    end

    test "the step runner skips the step when the change touches no suite's product", ctx do
      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, ["server/lib/a.ex"], desktop_jobs: jobs()))
      assert [%{outcome: "skipped", reason: "the change touches no product with an end-to-end suite"}] = completed()
      refute_received {:desktop_jobs, _workspace, _products}
    end
  end

  describe "a run of the step" do
    test "runs a suite with no needs in the workspace from its product's path, and passes with its output", ctx do
      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, ["web/app/page.tsx"], []))

      refute_received {:desktop_jobs, _workspace, _products}
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "== Web (playwright): $ cd web && sh e2e.sh\nweb suite fine\n"
    end

    test "runs a desktop suite as the host's desktop jobs from the workspace, after the shell suites", ctx do
      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, [".symphony/manifest.yml"], desktop_jobs: jobs()))

      workspace = ctx.repo
      assert_received {:desktop_jobs, ^workspace, ["App"]}
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ ~r/== Web \(playwright\).*web suite fine\n.*End-to-end suites as desktop jobs of this host\n\n== App\nfine\n\(exit 0\)\n/s
    end

    test "a failing suite fails the step back to the code with what it printed, and nothing goes on to the hand off", ctx do
      web_suite!(ctx.repo, "echo built; echo it broke; exit 3\n")
      context = context(ctx, [".symphony/manifest.yml"], desktop_jobs: jobs(%{"App" => {2, ""}}))

      assert {:turn, %{id: "code"}, %{output: output}} = walk(context)

      # The code step's prompt carries what each failing suite printed.
      assert output =~
               "What each failing suite printed:\n" <>
                 "- the Web suite (playwright), exit status 3:\n    built\n    it broke\n" <>
                 "- the App suite (xcuitest), exit status 2:\n    (it printed nothing)\n"

      assert [%{outcome: "failed", returns_to: "code", reason: reason, failures: [web, app]}] = completed()
      assert reason == "Failed: the Web suite (playwright) exited 3: it broke; the App suite (xcuitest) exited 2"
      assert web == %{product: "Web", tool: "playwright", exit_status: 3, printed: "built\nit broke"}
      assert app == %{product: "App", tool: "xcuitest", exit_status: 2}
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "a run on no macOS host's desktop could not run its desktop suite: it stops on a question, with nothing pushed", ctx do
      assert {:paused, %{id: "e2e_tests"}, question_id} = walk(context(ctx, ["macos/Sources/Home.swift"], []))
      assert [%{outcome: "paused", question_id: ^question_id} = paused] = completed()

      assert output(paused) =~
               "(could not run: a suite that needs the desktop runs only as desktop jobs of a macOS host, as symphony-desktop, and this run is on none)"

      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: the end-to-end tests could not run"
      assert question.why =~ "a suite that needs the desktop runs only as desktop jobs of a macOS host"
      assert question.recommendation_reason =~ "Once what stopped it works again"
      assert [%{label: "Run it again", recommended?: true}, %{label: "Send it back to the code", recommended?: false}] = question.options
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 1, text: "Run it again"}}) == :again
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 2, text: "Send it back to the code"}}) == :words
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "a suite the host refuses could not run, naming why", ctx do
      refused = fn _context, _products, _deadline -> {:could_not_run, "the host does not run the App end-to-end suite as a desktop job: not allowed", "partial\n"} end

      assert {:paused, %{id: "e2e_tests"}, question_id} = walk(context(ctx, ["macos/a.swift"], desktop_jobs: refused))
      assert [paused] = completed()
      assert output(paused) =~ "partial\n\n(could not run: the host does not run the App end-to-end suite as a desktop job: not allowed)"
      assert %{why: why} = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert why =~ "the host does not run the App end-to-end suite as a desktop job: not allowed"
    end

    test "a suite that runs past the step's time gives no result, and the step runs again", ctx do
      slow = fn _context, _products, _deadline -> {:timeout, "\n== App\n(the App end-to-end suite gave no result before the step's timeout)\n"} end

      assert {:paused, %{id: "e2e_tests"}, _question} = walk(context(ctx, ["macos/a.swift"], desktop_jobs: slow))
      assert [%{outcome: "failed", returns_to: "e2e_tests"} = first, %{outcome: "paused"}] = completed()
      assert output(first) =~ "(the App end-to-end suite gave no result before the step's timeout)"
    end
  end

  describe "run/3 with a shell of its own" do
    test "a shell suite past the deadline, or one that could not start, answers as the step runner expects", ctx do
      context = context(ctx, ["web/a.ts"], [])

      assert {:timeout, output} = EndToEndTests.run(context, 1_000, fn _line, _timeout -> {:timeout, "half\n"} end)
      assert output =~ "half\n(Web's suite gave no result before the step's timeout)\n"

      assert {:ask, output, %{title: "TP-77: the end-to-end tests could not run"}} = EndToEndTests.run(context, 1_000, fn _line, _timeout -> {:error, :enoent} end)
      assert output =~ "(could not run: the Web end-to-end suite could not start: :enoent)"
    end

    test "a desktop suite that runs past the deadline gives no result; a run with no ticket name asks of this ticket", ctx do
      slow = fn _context, _products, _deadline -> {:timeout, "slow\n"} end
      context = context(ctx, ["macos/a.swift"], desktop_jobs: slow)

      assert {:timeout, "slow\n"} = EndToEndTests.run(context, 1_000, fn _line, _timeout -> flunk("no shell suite") end)
      assert %{title: "this ticket: the end-to-end tests could not run"} = EndToEndTests.question(%{}, "why")
    end

    test "a failing suite's long output keeps its last lines only" do
      printed = Enum.map_join(1..20, "\n", &"line #{&1}")
      failure = %{product: "Web", tool: "playwright", exit_status: 1, printed: printed}
      assert %{reason: reason, failures: [^failure]} = EndToEndTests.details([failure])
      assert reason =~ "the Web suite (playwright) exited 1: line 20"
    end
  end
end
