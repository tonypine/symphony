defmodule SymphonyElixir.QaAgentTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentSandboxConfig
  alias SymphonyElixir.QaAgent
  alias SymphonyElixir.QaAgent.{Report, Selection, StepPrompts}
  alias SymphonyElixir.TestSupport.{ProofSteps, QaMap}
  alias SymphonyElixir.ToolNames

  @sha "0123456789abcdef0123456789abcdef01234567"
  defp issue(attrs \\ %{}) do
    struct!(
      %Issue{
        id: "issue-qa",
        identifier: "TP-900",
        title: "Add a check command",
        description: "Adds `symphony check`.",
        state: "Auto Review",
        labels: []
      },
      attrs
    )
  end

  defp playbooks, do: Selection.playbooks(%{playbooks: %{}})

  defp pass_json do
    Jason.encode!(%{
      verdict: "pass",
      summary: "The CLI behaves as described.",
      steps: [%{name: "symphony check", status: "pass", details: "$ bin/symphony check\nexit: 0", evidence: ["https://uploads.linear.test/t.md"]}]
    })
  end

  # A sub-ticket (`issue/1`'s) whose parent TP-243 Symphony's record holds with an ask, a plan and a check.
  defp parent_on_record! do
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-qa", issue_identifier: "TP-900", parent: %{identifier: "TP-243"}})
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-parent", issue_identifier: "TP-243", title: "Parent"})
    {:ok, _ask} = SymphonyElixir.TicketPlan.record_ask("default", "issue-parent", "Ship the check command.")

    {:ok, _plan} =
      SymphonyElixir.TicketPlan.write("default", "issue-parent", %{
        reason: "Grooming",
        by: "grooming",
        shape: "single",
        layers: ["logic"],
        summary: "One command.",
        text: "Add the command and its help.",
        checks: [%{id: "c1", kind: "outcome", statement: "The command prints the checks.", proof: "test"}],
        size: %{tokens: 100_000, runs: 1}
      })

    QaAgent.parent(issue())
  end

  defp job(attrs \\ %{}) do
    Map.merge(
      %{
        issue: issue(),
        sha: @sha,
        workspace_path: Path.join(System.tmp_dir!(), "qa-agent-test-workspace"),
        worker_host: nil,
        repo_key: "default",
        run_id: "qa-run-1",
        playbooks: playbooks(),
        token_limit: nil
      },
      attrs
    )
  end

  describe "Selection.decide/4" do
    # QA reads the change's reach on the repository's map (`QaMap`): a client of each kind.
    defp decide(issue, paths, config, opts \\ []), do: Selection.decide(issue, paths, config, [manifest: QaMap.manifest()] ++ opts)

    test "skips an internal lib refactor with no walkthrough or entry-point change" do
      assert {:skip, reason} =
               decide(issue(), ["lib/symphony_elixir/orchestrator.ex", "lib/symphony_elixir/run_store.ex"], %{playbooks: %{}})

      assert reason == "the change reaches server and no client, so no client gets a QA pass"
    end

    test "skips docs-only and test-only changes, including configured skip globs" do
      assert {:skip, reason} = decide(issue(), ["README.md", "docs/configuration.md", "test/foo_test.exs"], %{})
      assert reason == "the change reaches no part of the map (docs, tests or paths shared by none), so no client gets a QA pass"

      assert {:skip, "the PR only changes `auto_review.skip_globs` paths"} = decide(issue(), ["priv/static/app.css"], %{skip_globs: ["priv/static/**"]})
      assert {:skip, "the PR changes no files"} = decide(issue(), [], %{})
    end

    test "selects the cli playbook for entry points and for a user walkthrough" do
      for path <- ["bin/symphony", "lib/symphony_elixir/cli.ex", "lib/mix/tasks/symphony.init.ex"] do
        cli_pass = %{part: "cli", platform: nil, catalogs: []}
        assert {:run, [%{kind: "cli", prompt: prompt, passes: [^cli_pass]}]} = decide(issue(), [path], %{playbooks: %{}})
        assert prompt =~ "### Playbook: cli"
      end

      walkthrough = issue(%{description: "Intro\n\n## User walkthrough\n\n1. Run `symphony check`."})
      assert Selection.user_walkthrough?(walkthrough)
      refute Selection.user_walkthrough?(issue(%{description: nil}))
      assert {:run, [%{kind: "cli", passes: []}]} = decide(walkthrough, ["lib/symphony_elixir/orchestrator.ex"], %{})
    end

    test "labels skip QA or force a playbook" do
      assert {:skip, "the issue has the `qa:skip` label"} =
               decide(issue(%{labels: [" QA:Skip "]}), ["lib/symphony_elixir/cli.ex"], %{})

      assert {:run, [%{kind: "cli"}]} = decide(issue(%{labels: ["qa:cli"]}), ["README.md"], %{})
    end

    test "config disables playbooks and adds new kinds, selected by their paths; a built-in's paths are the map's" do
      config = %{
        playbooks: %{
          :cli => %{"paths" => ["scripts/**"]},
          "api" => %{paths: ["api/**"], prompt: "### Playbook: api"},
          "empty" => %{paths: ["x/**"], prompt: "  "},
          "odd" => "not a map"
        }
      }

      assert [%{kind: "cli", paths: []}, %{kind: "api", paths: ["api/**"]}] = Selection.playbooks(config)
      assert {:run, [%{kind: "api"} = api]} = decide(issue(), ["api/app.js"], config)
      refute Map.has_key?(api, :passes)
      assert {:run, [%{kind: "cli"}]} = decide(issue(), ["lib/symphony_elixir/cli.ex"], config)
      assert {:skip, _reason} = decide(issue(), ["scripts/x.sh"], %{playbooks: %{"cli" => %{"enabled" => false}}} |> Map.merge(%{skip_globs: ["scripts/**"]}))

      assert [] = Selection.playbooks(%{playbooks: %{"cli" => %{"enabled" => false, "paths" => "bin/**"}}})
    end

    test "the macos_app playbook runs when the manifest has a macOS app, or with none when its build command and app bundle are configured" do
      swift = ["macos/Sources/SymphonyBar/SettingsView.swift"]

      refute Enum.any?(Selection.playbooks(%{playbooks: %{}}), &(&1.kind == "macos_app"))
      assert {:run, [%{kind: "macos_app"} = from_manifest]} = decide(issue(), swift, %{playbooks: %{}})
      refute Map.has_key?(from_manifest, :build)
      assert {:skip, _reason} = decide(issue(), swift, %{playbooks: %{"macos_app" => %{"enabled" => false}}})
      assert [] = Selection.playbooks(%{playbooks: %{"cli" => %{"enabled" => false}, "macos_app" => %{"build" => "make app"}}})

      config = %{
        playbooks: %{
          "macos_app" => %{"build" => "make -C macos app", "app" => "macos/build/Symphony.app"}
        }
      }

      assert {:run, [%{kind: "macos_app", build: "make -C macos app", app: "macos/build/Symphony.app", prompt: prompt, passes: [%{part: "mac", platform: :macos}]}]} =
               decide(issue(), swift, config)

      assert prompt =~ "### Playbook: macos_app"
      assert prompt =~ ~r/call `{{tool:ui_wait_for}}` with\s+an\s+element\s+the\s+window\s+must\s+show\s+once\s+it\s+opens,\s+never\s+sleep/
      refute prompt =~ "wait about 10 seconds"
      assert prompt =~ "A tool that answers `environment_fault` names what the host lacks"
      assert prompt =~ "`{{tool:ui_scroll}}` it to its end and `{{tool:ui_look}}` again for the rows that appeared"
      refute prompt =~ ~r/\bqa_(?!verdict)[a-z_]+/

      assert {:run, [%{kind: "macos_app"}]} = decide(issue(%{labels: ["qa:macos_app"]}), ["README.md"], config)
      assert {:skip, _reason} = decide(issue(), ["macos/Tests/SymphonyBarCoreTests/QAModeTests.swift"], config)
    end

    test "a playbook that still names the old QA host's tools or build timeout carries neither" do
      config = %{playbooks: %{"macos_app" => %{"build" => "make app", "app" => "A.app", "requires" => ["go"], "build_timeout_ms" => 600_000}}}
      assert [_cli, macos_app] = Selection.playbooks(config)
      refute Map.has_key?(macos_app, :requires)
      refute Map.has_key?(macos_app, :build_timeout_ms)
    end

    test "a change to Symphony's own QA machinery selects no playbook" do
      config = %{playbooks: %{"macos_app" => %{"build" => "make -C macos app", "app" => "macos/build/Symphony.app"}}}

      # Symphony's QA machinery is the server's: a change to it reaches no client.
      for path <- [
            "lib/symphony_elixir/qa_driver.ex",
            "lib/symphony_elixir/qa_driver/pages.ex",
            "priv/qa_driver/symphony-qa-appearance.m",
            "priv/qa_playbooks/macos_app.md",
            "priv/qa_playbooks/cli.md"
          ] do
        assert {:skip, _reason} = decide(issue(), [path], config)
      end

      android = %{"build" => "./gradlew assembleDebug"}
      android_config = %{playbooks: %{"android_app" => android}}
      assert {:skip, _reason} = decide(issue(), ["priv/qa_playbooks/android_app.md"], android_config)

      assert {:skip, _reason} = decide(issue(), ["priv/qa_playbooks/web.md"], %{}, dev_server?: true)

      # Beside an app-surface file the machinery adds nothing: only the app's playbook runs.
      assert {:run, [%{kind: "macos_app"}]} =
               decide(issue(), ["macos/Sources/Home.swift", "lib/symphony_elixir/qa_driver/pages.ex"], config)

      # A kind from config has no instructions file: it triggers on its `paths` or its label only.
      assert [_cli, %{kind: "api", paths: []}] = Selection.playbooks(%{playbooks: %{"api" => %{"prompt" => "### Playbook: api"}}})
    end

    test "the android_app playbook runs when the manifest has an Android app, or with none when the repo names its build" do
      kotlin = ["app/src/main/java/com/example/app/LoginActivity.kt"]
      android = %{"build" => "./gradlew :app:assembleDebug"}
      config = %{playbooks: %{"android_app" => android}}

      assert {:run, [%{kind: "android_app", prompt: prompt} = playbook]} = decide(issue(), kotlin, config)
      assert %{build: "./gradlew :app:assembleDebug"} = playbook
      assert prompt =~ "### Playbook: android_app"
      assert prompt =~ "When a tool answers `environment_fault`, stop this playbook"
      refute prompt =~ ~r/\bqa_(?!verdict)[a-z_]+/
      # Import steps get their file from ui_upload.
      assert prompt =~ "put it in `Download/` with `{{tool:ui_upload}}`"

      for path <- ["app/src/main/AndroidManifest.xml", "app/src/main/res/layout/login.xml", "app/build.gradle.kts", "build.gradle", "lib/src/main/java/Util.java"] do
        assert {:run, [%{kind: "android_app"}]} = decide(issue(), [path], config)
      end

      assert {:run, [%{kind: "android_app"}]} = decide(issue(%{labels: ["qa:android_app"]}), ["README.md"], config)

      for path <- ["app/src/test/java/com/example/app/LoginTest.kt", "app/src/androidTest/java/com/example/app/LoginUiTest.kt"] do
        assert {:skip, reason} = decide(issue(), [path], config)
        assert reason =~ "reaches no part of the map"
      end

      assert {:run, [%{kind: "android_app"}]} = decide(issue(), kotlin, %{playbooks: %{}})
      assert {:skip, reason} = decide(issue(), kotlin, %{playbooks: %{"android_app" => %{"enabled" => false}}})
      assert reason == "the change reaches android on android, and no enabled QA playbook drives it"

      for missing <- [Map.delete(android, "build"), Map.put(android, "build", " ")] do
        assert [_cli] = Selection.playbooks(%{config | playbooks: %{"android_app" => missing}})
      end
    end

    test "the web playbook runs when the manifest has a web app, or with none when the verification dev server is configured" do
      dashboard = ["lib/symphony_elixir_web/live/dashboard_live.ex", "priv/static/dashboard.css"]

      refute Enum.any?(Selection.playbooks(%{playbooks: %{}}), &(&1.kind == "web"))
      assert Enum.any?(Selection.playbooks(%{playbooks: %{}}, dev_server?: true), &(&1.kind == "web"))

      assert {:run, [%{kind: "web", prompt: prompt}]} = decide(issue(), dashboard, %{playbooks: %{}})
      assert prompt =~ "### Playbook: web"
      assert prompt =~ "`{{tool:ui_start_app}}`"
      assert prompt =~ "`{{tool:ui_logs}}`"

      for path <- ["lib/my_app_web.ex", "assets/js/app.tsx", "src/components/Card.vue", "lib/symphony_elixir_web/router.ex"] do
        assert {:run, [%{kind: "web"}]} = decide(issue(), [path], %{}, dev_server?: true)
      end

      assert {:run, [%{kind: "web"}]} = decide(issue(%{labels: ["qa:web"]}), ["README.md"], %{}, dev_server?: true)

      assert [_cli] = Selection.playbooks(%{playbooks: %{"web" => %{"enabled" => false}}}, dev_server?: true)
    end

    test "only the web playbook runs the project's server on this host, and only when the server is configured to" do
      server = %{"paths" => ["server/**"], "prompt" => "### Playbook: server"}
      config = %{playbooks: %{"cli" => %{"enabled" => false}, "server" => server}}

      assert {:run, [%{kind: "server"}]} = decide(issue(), ["server/main.go"], config, dev_server?: true)
      assert {:run, [%{kind: "web"}]} = decide(issue(), ["assets/app.css"], config, dev_server?: true)

      # A start command with verification off starts no server on this host, so the web playbook stays off.
      command_only = [dev_server?: false, dev_server_command?: true]
      assert {"web", "needs `verification.enabled`"} in Selection.unavailable(config, command_only)
      assert {"web", "needs `verification.dev_server`"} in Selection.unavailable(config)
    end

    test "a macos_app playbook has a live server only when the repository's manifest gives its app one" do
      macos_app = %{"build" => "make app", "app" => "build/App.app"}
      config = %{playbooks: %{"cli" => %{"enabled" => false}, "macos_app" => macos_app}}

      assert [%{kind: "macos_app", live_server: true}] = Selection.playbooks(config, live_server?: true)
      assert [%{kind: "macos_app"} = none] = Selection.playbooks(config, dev_server_command?: true)
      refute Map.has_key?(none, :live_server)
      refute Enum.any?(Selection.unavailable(config, live_server?: true), &(elem(&1, 0) == "macos_app"))
    end

    test "unavailable/2 says why each playbook is off" do
      assert Selection.unavailable(%{playbooks: %{}}) == [
               {"macos_app", "needs `auto_review.playbooks.macos_app.build`, `auto_review.playbooks.macos_app.app`"},
               {"android_app", "needs `auto_review.playbooks.android_app.build`"},
               {"web", "needs `verification.dev_server`"}
             ]

      config = %{
        playbooks: %{
          "cli" => %{"enabled" => false},
          "macos_app" => %{"build" => "make app", "app" => "build/App.app"},
          "android_app" => %{"build" => "./gradlew assembleDebug"},
          "api" => %{"paths" => ["api/**"]}
        }
      }

      assert Selection.unavailable(config, dev_server?: true) == [{"cli", "`enabled: false`"}, {"api", "no `prompt`"}]
      assert config |> Selection.playbooks(dev_server?: true) |> Enum.map(& &1.kind) == ["macos_app", "android_app", "web"]
    end

    test "a server change reaches the clients connected to it; a catalog alone gets the machine checks; an unmapped file runs every playbook" do
      config = %{playbooks: %{"macos_app" => %{"build" => "make app", "app" => "A.app"}, "android_app" => %{"enabled" => false}}}
      connected = [manifest: QaMap.connected(), dev_server?: true]

      mac_pass = %{part: "mac", platform: :macos, catalogs: ["gallery"]}

      assert {:run, [%{kind: "macos_app", passes: [^mac_pass]} = placed, %{kind: "web", passes: [%{part: "web"}]}]} =
               Selection.decide(issue(), ["lib/symphony_elixir/orchestrator.ex"], config, connected)

      refute Map.has_key?(placed, :unplaced)

      assert {:skip, reason} = decide(issue(), ["macos/Gallery/RowStories.swift"], config)
      assert reason == "the change reaches only the catalog gallery: the machine checks prove it builds and its stories render, and no client gets a QA pass"

      # The map did not place these changes: every playbook runs marked so, and none says what it reaches.
      assert {:run, unplaced, why} = decide(issue(), ["Makefile"], config)
      assert [%{kind: "cli", unplaced: true}, %{kind: "macos_app", unplaced: true}, %{kind: "web", unplaced: true}] = unplaced
      assert why == "the manifest's map owns no part of Makefile, so Symphony cannot say what the change reaches and every enabled playbook runs"
      assert Selection.unplaced?(unplaced)

      # A longer list says how many more, and an older manifest that it has no place to name an owner.
      older = QaMap.manifest() |> Map.update!(:raw, &Map.put(&1, "upgraded_from", 6))
      assert {:run, _unplaced, why} = Selection.decide(issue(), for(n <- 1..7, do: "infra/#{n}.tf"), config, manifest: older)
      assert why =~ "owns no part of infra/1.tf, infra/2.tf, infra/3.tf, infra/4.tf, infra/5.tf and 2 more, so"
      assert String.ends_with?(why, "(the manifest is version 6, which cannot say who owns a file: written as version 7, it can)")

      assert {:run, [%{unplaced: true}, %{kind: "macos_app", unplaced: true}], why} = Selection.decide(issue(), ["lib/a.ex"], config)
      assert why == "the repository has no manifest whose map says what the change reaches, so every enabled playbook runs"

      # A label picks the playbook, and the map still could not place the change.
      labelled = %{issue() | labels: ["qa:macos_app"]}
      assert {:run, [%{kind: "macos_app", passes: [], unplaced: true}]} = Selection.decide(labelled, ["lib/a.ex"], config)
      assert {:run, [%{kind: "macos_app", unplaced: true}]} = decide(labelled, ["Makefile"], config)
      assert {:run, [%{kind: "macos_app", passes: [^mac_pass]} = labelled_placed]} = Selection.decide(labelled, ["lib/symphony_elixir/orchestrator.ex"], config, connected)
      refute Selection.unplaced?([labelled_placed])
      assert Selection.trace_reach(["lib/a.ex"], %{}, nil) == nil
      assert Selection.pass_name(%{part: "cli", platform: nil}) == "cli"
      assert Selection.pass_name(nil) == "the other playbooks"
    end

    test "glob matching keeps single stars inside one directory" do
      assert Selection.glob_match?("lib/mix/tasks/a/b.ex", "lib/mix/tasks/**")
      assert Selection.glob_match?("a.md", "**/*.md")
      assert Selection.glob_match?("docs/x/a.md", "**/*.md")
      refute Selection.glob_match?("lib/a/b.ex", "lib/*.ex")
      assert Selection.glob_match?("lib/a.ex", "lib/?.ex")
      refute Selection.glob_match?("lib/a+b.ex", "lib/a.b.ex")
    end
  end

  describe "usage_limit/1 and blocked_reason/1" do
    test "usage_limit/1 reads the hold info of a usage limit or an unreachable model API" do
      info = %{provider: "anthropic", scope: :all}

      assert QaAgent.usage_limit({:qa_agent_failed, {:usage_limited, info}}) == info
      assert QaAgent.usage_limit({:model_api_unreachable, info}) == info
      assert QaAgent.usage_limit({:qa_agent_failed, :timeout}) == nil
    end

    test "blocked_reason/1 says what blocked QA, one line per error" do
      reasons =
        Enum.map(
          [
            {:qa_token_limit, 9, 5},
            {:remote_worker_unsupported, "worker-1"},
            {:malformed_qa_response, :no_json},
            {:changed_files_unlisted, {:git_failed, 128, "fatal: bad object"}},
            {:git_failed, 128}
          ],
          &QaAgent.blocked_reason/1
        )

      assert [
               "the QA agent reached the per-issue token limit (9 of 5 tokens)",
               "QA does not run on remote workers yet (worker-1)",
               "Symphony could not read the QA agent's answer. Its log has the details.",
               "Symphony could not list the pull request's changed files. A git command failed.",
               "The QA agent could not finish. A git command failed."
             ] = reasons
    end
  end

  describe "parse_response/1" do
    test "reads pass, fail and blocked verdicts with steps" do
      assert {:ok, %{verdict: :pass, summary: "The CLI behaves as described.", steps: [step], findings: []}} =
               QaAgent.parse_response("Done.\n```json\n" <> pass_json() <> "\n```")

      assert step == %{name: "symphony check", status: "pass", details: "$ bin/symphony check\nexit: 0", evidence: ["https://uploads.linear.test/t.md"]}

      fail = ~s({"verdict":"fail","steps":[{"name":"bad config","status":"fail","details":"exit 0"}]})
      assert {:ok, %{verdict: :fail, summary: "", findings: []} = result} = QaAgent.parse_response(fail)
      assert QaAgent.failure_findings(result) == ["bad config: exit 0"]

      with_findings = ~s({"verdict":"fail","findings":["exit status is 0"],"steps":null})
      assert {:ok, %{findings: ["exit status is 0"], steps: []} = result} = QaAgent.parse_response(with_findings)
      assert QaAgent.failure_findings(result) == ["exit status is 0"]

      # A blank finding is refused, never dropped (TP-1682).
      assert {:error, {:malformed_qa_response, :invalid_finding}} =
               QaAgent.parse_response(~s({"verdict":"fail","findings":["exit status is 0", " "]}))

      assert {:ok, %{verdict: :blocked, reason: "mix is missing"} = blocked} = QaAgent.parse_response(~s({"verdict":"blocked","reason":" mix is missing "}))
      refute Map.has_key?(blocked, :needs_person)

      assert {:ok, %{verdict: :blocked, reason: "no API key", needs_person: true}} =
               QaAgent.parse_response(~s({"verdict":"blocked","reason":"no API key","needs_person":true}))

      assert {:ok, blocked} = QaAgent.parse_response(~s({"verdict":"blocked","reason":"no simulator","needs_person":"yes"}))
      refute Map.has_key?(blocked, :needs_person)

      assert {:ok, %{verdict: :blocked, needs_dev_server: true} = blocked} =
               QaAgent.parse_response(~s({"verdict":"blocked","reason":"no hub running","needs_dev_server":true}))

      refute Map.has_key?(blocked, :needs_person)

      assert {:ok, blocked} = QaAgent.parse_response(~s({"verdict":"blocked","reason":"no hub running","needs_dev_server":"yes"}))
      refute Map.has_key?(blocked, :needs_dev_server)
    end

    test "reads a pass with nothing on screen to judge, and refuses any other scope" do
      assert {:ok, %{verdict: :pass, scope: :none, reason: "the change touches no screen"}} =
               QaAgent.parse_response(~s({"verdict":"pass","scope":" None ","reason":"the change touches no screen"}))

      for scope <- [~s(""), "null"] do
        assert {:ok, pass} = QaAgent.parse_response(~s({"verdict":"pass","scope":#{scope}}))
        refute Map.has_key?(pass, :scope)
      end

      for scope <- [~s("journeys"), "true"] do
        assert {:error, {:malformed_qa_response, :invalid_scope}} = QaAgent.parse_response(~s({"verdict":"pass","scope":#{scope}}))
      end
    end

    test "keeps a covering ticket the blocked answer names, and refuses anything that is not an identifier" do
      assert {:ok, %{verdict: :blocked, covered_by: "TP-716"} = blocked} =
               QaAgent.parse_response(~s({"verdict":"blocked","reason":"no fake gh","covered_by":" tp-716 "}))

      refute Map.has_key?(blocked, :needs_person)

      for covered_by <- [~s(""), "null"] do
        assert {:ok, blocked} = QaAgent.parse_response(~s({"verdict":"blocked","reason":"no fake gh","covered_by":#{covered_by}}))
        refute Map.has_key?(blocked, :covered_by)
      end

      for covered_by <- [~s("TP-716 and TP-694"), "716"] do
        assert {:error, {:malformed_qa_response, :invalid_covered_by}} =
                 QaAgent.parse_response(~s({"verdict":"blocked","reason":"no fake gh","covered_by":#{covered_by}}))
      end
    end

    test "keeps the check of the epic's plan a step names" do
      text = ~s({"verdict":"pass","steps":[{"name":"UC1","status":"pass","check":" c1 "},{"name":"Quit","status":"pass"}]})

      assert {:ok, %{steps: [named, plain]}} = QaAgent.parse_response(text)
      assert named == %{name: "UC1", status: "pass", details: "", evidence: [], check: "c1"}
      refute Map.has_key?(plain, :check)

      assert {:error, {:malformed_qa_response, :invalid_steps}} =
               QaAgent.parse_response(~s({"verdict":"pass","steps":[{"name":"UC1","status":"pass","check":1}]}))

      # The older checklist flag is not a field the tool takes any more.
      assert {:error, {:malformed_qa_response, :invalid_step_field}} =
               QaAgent.parse_response(~s({"verdict":"pass","steps":[{"name":"UC1","status":"pass","checklist":true}]}))
    end

    test "keeps the gap label and the blockers a failing step names" do
      text =
        Jason.encode!(%{
          "verdict" => "fail",
          "steps" => [
            %{"name" => "Make the tool", "status" => "fail", "gap" => " G1 "},
            %{"name" => "Check with it", "status" => "fail", "gap" => "G2", "blocked_by" => [" G1 ", "TP-824", ""]},
            %{"name" => "One blocker", "status" => "fail", "blocked_by" => "TP-824"},
            %{"name" => "Nothing named", "status" => "fail", "gap" => " ", "blocked_by" => []}
          ]
        })

      assert {:ok, %{steps: [tool, check, single, plain]}} = QaAgent.parse_response(text)
      assert tool.gap == "G1"
      refute Map.has_key?(tool, :blocked_by)
      assert %{gap: "G2", blocked_by: ["G1", "TP-824"]} = check
      assert single.blocked_by == ["TP-824"]
      refute Map.has_key?(plain, :gap)
      refute Map.has_key?(plain, :blocked_by)

      assert {:error, {:malformed_qa_response, :invalid_evidence}} =
               QaAgent.parse_response(~s({"verdict":"fail","steps":[{"name":"x","status":"fail","blocked_by":["TP-824",7]}]}))
    end

    test "keeps the defect a failing step names" do
      text =
        Jason.encode!(%{
          "verdict" => "fail",
          "steps" => [
            %{"name" => "Design check: Companies table", "status" => "fail", "defect" => " People column empty "},
            %{"name" => "Plan level: pages", "status" => "fail", "defect" => "People column empty"},
            %{"name" => "Nothing named", "status" => "fail", "defect" => " "}
          ]
        })

      assert {:ok, %{steps: [design, plan, plain]}} = QaAgent.parse_response(text)
      assert design.defect == "People column empty"
      assert plan.defect == "People column empty"
      refute Map.has_key?(plain, :defect)
    end

    test "rejects answers that do not follow the contract" do
      for {text, reason} <- [
            {"no json here", :no_verdict_object},
            {~s({"other": 1}), :no_verdict_object},
            {~s({"verdict":"maybe"}), :invalid_verdict},
            {~s({"verdict":"pass","steps":"all good"}), :invalid_steps},
            {~s({"verdict":"pass","steps":[{"name":"x","status":"great"}]}), :invalid_steps},
            {~s({"verdict":"pass","steps":[{"name":" ","status":"pass"}]}), :invalid_steps},
            {~s({"verdict":"fail","findings":[]}), :missing_fail_findings},
            {~s({"verdict":"blocked","reason":""}), :missing_blocked_reason}
          ] do
        assert {:error, {:malformed_qa_response, ^reason}} = QaAgent.parse_response(text)
      end

      assert {:error, {:malformed_qa_response, :empty_response}} = QaAgent.parse_response(nil)
    end
  end

  describe "prompt/2 and settings" do
    # What keeps a QA prompt from naming a tool as no session can call it: every text Symphony gives
    # a QA session (the playbooks and step prompts as they are on disk, and the prompt built around
    # them for each kind of pass) names a tool by its marker, which the session's harness spells.
    test "every QA prompt names Symphony's tools by their markers: a Claude session reads each through Symphony's MCP server, a Codex one by its source name" do
      bare = Regex.compile!("`(" <> Enum.join(ToolNames.source_names(), "|") <> "|(ui|linear|github)_\\*)`")
      root = Path.expand("../../priv", __DIR__)
      files = Path.wildcard(Path.join(root, "qa_playbooks/*.md")) ++ Path.wildcard(Path.join(root, "qa_steps/*/*.md"))
      sources = for file <- files, do: {Path.relative_to(file, root), File.read!(file)}
      assert length(sources) == 10

      every = Selection.playbooks(%{playbooks: %{"macos_app" => %{"build" => "make app", "app" => "build/App.app"}, "android_app" => %{"build" => "./gradlew assembleDebug"}}})
      steps = for kind <- ["cli" | StepPrompts.app_kinds()], id <- ~w(plan walk design_check review), prompt = StepPrompts.prompt(kind, id), do: {"#{kind} #{id}", prompt}

      passes =
        for {name, attrs} <- [ticket: %{}, host: %{on_host: true}, epic: %{epic_review: true, base_ref: "origin/main"}] do
          {"the #{name} pass", QaAgent.prompt(job(Map.put(attrs, :playbooks, every)), nil)}
        end

      for {name, text} <- sources ++ steps ++ passes do
        claude = ToolNames.fill_markers!(text, "claude")
        assert Regex.scan(bare, claude) == [], "#{name} names a tool as a Claude session cannot call it"
        assert claude =~ "mcp__symphony__" or name in ["qa_steps/cli/plan.md", "cli plan"], name

        codex = ToolNames.fill_markers!(text, "codex")
        refute codex =~ "mcp__", name
        refute codex =~ ~r/\{\{tool(_family)?:/, name
      end
    end

    # TP-1502: a QA pass is a run like any other, so the person's messages open its prompt.
    test "the QA prompt opens with the messages no run read yet, oldest first, and marks them read by the pass" do
      issue = issue(%{id: "issue-qa-messages"})
      {:ok, first} = SymphonyElixir.Messages.send_message("default", issue.id, "Walk the empty state first.")
      {:ok, second} = SymphonyElixir.Messages.send_message("default", issue.id, "Then the export.")

      prompt = QaAgent.prompt(job(%{issue: issue, run_id: "qa-run-messages"}), nil)

      assert String.starts_with?(prompt, "## Messages from the person")
      assert prompt =~ ~r/Walk the empty state first\..*Then the export\..*Issue:/s

      reads = issue.id |> SymphonyElixir.TicketEvents.query(types: ["message.read"]) |> Enum.map(&{&1.payload.message_id, &1.payload.run_id})
      assert Enum.sort(reads) == Enum.sort([{first.id, "qa-run-messages"}, {second.id, "qa-run-messages"}])

      refute QaAgent.prompt(job(%{issue: issue, run_id: "qa-run-later"}), nil) =~ "Messages from the person"
    end

    test "a macos_app pass the QA policy scoped to nothing on screen is told build and launch are the whole check" do
      playbooks = Selection.playbooks(%{playbooks: %{"macos_app" => %{"build" => "make app", "app" => "build/App.app"}}})
      scoped = Enum.map(playbooks, &if(&1.kind == "macos_app", do: Map.put(&1, :scope, :none), else: &1))
      prompt = QaAgent.prompt(job(%{playbooks: scoped}), nil)

      assert prompt =~ "Symphony's QA policy found that this PR changes none of the paths of the playbooks below"
    end

    test "a pass with the macos_app playbook carries the QA-mode contract, and one without carries none" do
      macos = Selection.playbooks(%{playbooks: %{"macos_app" => %{"build" => "make app", "app" => "build/App.app"}}})
      prompt = QaAgent.prompt(job(%{playbooks: macos}), nil)

      assert prompt =~ "QA mode, what the runner gives the app:"
      assert prompt =~ "`{{tool:ui_requests}}` reads `api-requests.jsonl` from the QA root."
      refute QaAgent.prompt(job(), nil) =~ "QA mode, what the runner gives the app:"
    end

    test "a missing QA tool is never needs_person, and an open ticket covering it is named in covered_by" do
      prompt = QaAgent.prompt(job(), nil) |> String.replace(~r/\s+/, " ")

      assert prompt =~
               "A missing QA tool or QA host capability is never `needs_person`, even when a person could check the step by hand"

      assert prompt =~ "a missing secret or API key, an account, or a real device this QA host lacks"
      refute prompt =~ "check a step by hand or on a real device"
      assert prompt =~ "put that ticket's identifier in `covered_by`, so Symphony waits on that ticket instead of filing another"
    end

    test "a step waiting on a QA tool or host setup the PR itself adds is skipped, not blocked, outside the epic review" do
      prompt = QaAgent.prompt(job(), nil)
      flat = String.replace(prompt, ~r/\s+/, " ")

      assert flat =~
               "A step that needs a QA tool or tool option this PR itself adds, or a one-time QA host setup the ticket lists under `After release`, cannot be walked in this pass"

      assert flat =~ "Then mark the step `skipped`, and in `details` name the tool or setup it waits on"
      assert flat =~ "It never makes the verdict `blocked`: a fix ticket could only repeat this PR."
      assert flat =~ "A tool the PR does not add is missing as above."
      assert prompt =~ ~r/Leave `covered_by` out otherwise\.\n\nA step that needs.*\n\nWhen one playbook/s

      epic = QaAgent.prompt(job(%{epic_review: true, base_ref: "origin/main"}), nil)
      refute epic =~ "this PR itself adds"
      assert epic =~ "Leave `covered_by` out otherwise.\n\nWhen one playbook"
    end

    test "a step needing a playbook the diff did not select, or a server the repo rules out, is unprovable, and only then" do
      both = QaAgent.prompt(job(%{unprovable: %{unselected: ["macos_app"], dev_server_ruled_out: "this repo keeps it off"}}), nil)

      assert both =~ "When one playbook is blocked"
      assert both =~ "any step is blocked, with each failing step's defect in `details`.\n\nSome steps cannot be proved in this pass:\n"
      assert both =~ "- This repo also has the `macos_app` playbook(s), which this diff did not select"
      assert both =~ "A `qa:<kind>` label on the ticket selects one."
      assert both =~ "- The project's own server and its database: this repo keeps it off.\n"
      assert both =~ "Mark a step that needs one of them `unprovable`, never `blocked`"
      assert both =~ "Never mark `unprovable` a step one of this pass's playbooks (above) can run,\nor one that fails.\n"
      assert both =~ ~s("status": "pass" | "fail" | "blocked" | "skipped" | "unprovable",)

      # The playbooks the rule points at come before it.
      [before_rule, _rule] = String.split(both, "Some steps cannot be proved in this pass:", parts: 2)
      assert before_rule =~ "Playbooks to follow:"

      server_only = QaAgent.prompt(job(%{unprovable: %{unselected: [], dev_server_ruled_out: "this repo keeps it off"}}), nil)
      assert server_only =~ "Some steps cannot be proved in this pass:\n- The project's own server"
      refute server_only =~ "did not select"

      app_only = QaAgent.prompt(job(%{unprovable: %{unselected: ["macos_app"], dev_server_ruled_out: nil}}), nil)
      assert app_only =~ "did not select"
      refute app_only =~ "The project's own server and its database:"

      for prompt <- [
            QaAgent.prompt(job(%{unprovable: %{unselected: [], dev_server_ruled_out: nil}}), nil),
            QaAgent.prompt(job(), nil),
            QaAgent.prompt(job(%{epic_review: true, base_ref: "origin/main", unprovable: %{unselected: ["macos_app"], dev_server_ruled_out: nil}}), nil)
          ] do
        refute prompt =~ "unprovable"
      end
    end

    test "a step needing paid AI, real credentials or an outside service is judged through a stand-in, not blocked" do
      prompt = QaAgent.prompt(job(), nil) |> String.replace(~r/\s+/, " ")

      assert prompt =~
               "needs a paid AI service, real credentials or another outside service (a third-party API, GitHub, Linear) is never `blocked` for want of them, and never gets a real key"

      assert prompt =~ "run the app against a stand-in you serve where the playbook lets a server listen"
      assert prompt =~ "name what the stand-in replaced and the CI check that covers the real path"
      assert prompt =~ "Mark the step `blocked` only when the app cannot be pointed at a stand-in."
      refute prompt =~ "a stub of the project's API"
    end

    test "the system under test is never stubbed: a server that cannot start makes its steps blocked" do
      prompt = QaAgent.prompt(job(), nil) |> String.replace(~r/\s+/, " ")

      assert prompt =~
               "Never stand in for the system under test: the project's own server, API or CLI, and the database it stores in"

      assert prompt =~ "Servers the app talks to are parts of the repository's manifest it connects to (`connections`); `{{tool:ui_start_app}}` starts them in order."
      assert prompt =~ "mark each step that needs it `blocked` with the error in `details`: that is never a reason to write a stub of it"
      refute prompt =~ "needs_dev_server"
    end

    test "includes the ticket, the parent's ask, plan and checks from Symphony's record, and the playbooks" do
      prompt = QaAgent.prompt(job(), parent_on_record!())

      assert prompt =~ "TP-900"
      assert prompt =~ "Adds `symphony check`."
      assert prompt =~ "Parent issue (this is a sub-ticket; its plan and checks apply too), from Symphony's record:"
      assert prompt =~ "Identifier: TP-243"
      assert prompt =~ ~r/<linear_issue_title>\s*Parent\s*<\/linear_issue_title>/
      assert prompt =~ ~r/What the person asked for:\n<linear_ticket_plan>\s*Ship the check command\.\s*<\/linear_ticket_plan>/
      assert prompt =~ ~r/Plan:\n<linear_ticket_plan>\s*One command\.\n\nAdd the command and its help\.\s*<\/linear_ticket_plan>/
      assert prompt =~ "Checks:\n- [c1] outcome, test, open: The command prints the checks."
      assert prompt =~ "### Playbook: cli"
      assert prompt =~ @sha
      assert prompt =~ ~s("verdict": "pass" | "fail" | "blocked")
      assert prompt =~ ~s("needs_person": true | false)
      refute prompt =~ "needs_dev_server"
      assert prompt =~ "Set `needs_person` to true only when the block is something only a person can hand over"
      assert prompt =~ ~s("covered_by": )
      assert prompt =~ "Ending your turn ends the session"
      assert prompt =~ ~r/Do not leave\s+work running in the background/
      # The gap rule and its fields are the epic review's alone.
      refute prompt =~ "Each gap must be checkable"
      refute prompt =~ ~s("blocked_by")

      refute QaAgent.prompt(job(%{issue: issue(%{title: nil, description: nil})}), nil) =~ "Parent issue"
    end

    test "a ticket with no parent on Symphony's record has none, and a parent's empty record says so" do
      assert QaAgent.parent(issue(%{id: "issue-without-parent"})) == nil
      assert QaAgent.parent(issue(%{id: nil})) == nil

      prompt = QaAgent.prompt(job(), %{identifier: "TP-243", title: nil, asks: [], plan: nil, checks: []})
      assert prompt =~ "What the person asked for:\n(none recorded)\nPlan:\n(none)\nChecks:\n(none)"
    end

    test "names the files attached to the ticket and the design documents its repository declares, or says there are none" do
      parent = %{identifier: "TP-243", title: "Parent", asks: [], plan: nil, checks: []}
      ticket = issue(%{id: "issue-qa-files-#{System.unique_integer([:positive])}"})
      files = [%{path: "index.html", artifact: "a1", bytes: 3}]
      {:ok, _event} = SymphonyElixir.TicketEvents.record("default", ticket.id, "files.attached", %{name: "prototype", about: "The design to build.", files: files}, actor: {:person, "the Director"})
      documents = [%{path: "docs/look.md", covers: "The tokens."}, %{path: "docs/screens.md", covers: "Each screen."}]
      declared = %{design_references: %{documents: documents, catalog?: true}}
      prompt = QaAgent.prompt(job(Map.put(declared, :issue, ticket)), parent)

      assert prompt =~ "Design (judge every screen and UI change against it, in this order):"
      assert prompt =~ "this ticket's and the parent's documents with `{{tool:linear_get_document}}`"
      assert prompt =~ "the parent's are under `parentDocuments`"
      assert prompt =~ "(without\n   arguments it lists them; the parent's are under `parentDocuments`), and the files below."
      assert prompt =~ "2. The repository's design documents, in this checkout:\n   - `docs/look.md`: The tokens.\n   - `docs/screens.md`: Each screen.\n"
      refute prompt =~ "declares no design document"
      assert prompt =~ "They are in `{{ticket_files_folder}}/`"
      assert prompt =~ "- `prototype`: The design to build.\n  `prototype/index.html`"
      refute prompt =~ "No files are attached"

      prompt = QaAgent.prompt(job(), nil)
      assert prompt =~ "1. The Screens documents and HTML screens: this ticket's documents"
      assert prompt =~ "No files are attached to this ticket or its parent"
      refute prompt =~ "the files below"

      assert prompt =~
               "2. The app's existing screens: the pages this change leaves as they were. This\n   repository declares no design document, which blocks nothing: do not look for one, and name none."

      assert prompt =~ "Say in `details` which of its screens you compared with."
      refute prompt =~ "docs/design/"

      # Screens attached, and no document declared.
      cataloged = QaAgent.prompt(job(%{issue: ticket, design_references: %{documents: [], catalog?: true}}), nil)
      assert cataloged =~ "- `prototype`: The design to build."
      assert cataloged =~ "the pages this change leaves as they were, and the changed stories of its component catalog. This\n"
      assert cataloged =~ "which of its screens or stories you compared with."

      # No Screens, and documents declared.
      documented = QaAgent.prompt(job(declared), nil)
      assert documented =~ "- `docs/look.md`: The tokens."
      assert documented =~ "No files are attached"

      epic = QaAgent.prompt(job(%{epic_review: true, base_ref: "origin/main"}), nil)
      assert epic =~ "No files are attached to this ticket or its parent"
    end

    test "lists QA's three jobs in order, with a Design check per UI deliverable at the QA target" do
      prompt = QaAgent.prompt(job(), nil) |> String.replace(~r/\s+/, " ")

      [_before, jobs] = String.split(prompt, "QA's three jobs, in this order: ", parts: 2)
      [jobs, _playbooks] = String.split(jobs, "Playbooks to follow:", parts: 2)

      assert jobs =~ ~r/^1\. Walk the walkthrough steps marked `Proved by: QA`.* 2\. Judge every UI deliverable by sight\..* 3\. The other checks of the running app/
      assert jobs =~ "Screenshot it in the real app at the QA target (its appearance and window size, for the Mac app)"
      assert jobs =~ "and in another appearance or size only when the ticket is about it"
      refute jobs =~ "in light and in dark"
      assert jobs =~ "layout, spacing, alignment, truncation, contrast, symbols, wording, and whether it looks finished"
      assert jobs =~ "Report one step per UI deliverable named `Design check: <deliverable>`, with its screenshots in `evidence`"
      assert jobs =~ "the design it compared with"
      assert jobs =~ "When no Screens cover the deliverable, judge it against what the design list above gives next, and name that in `details`: never a document the list does not hold."
      assert jobs =~ "A visible mismatch is `fail`, even when every structural check passes"
      assert prompt =~ "A `Design check` whose screenshots visibly differ from the design is such a defect."

      epic = QaAgent.prompt(job(%{epic_review: true, base_ref: "origin/main"}), nil)
      assert epic =~ "QA's three jobs, in this order:"
    end

    test "says the window's size and the appearance each check opens at, with no default, and the pass's target" do
      [macos_app] = Selection.playbooks(%{playbooks: %{"cli" => %{"enabled" => false}, "macos_app" => %{"build" => "make app", "app" => "build/App.app"}}})
      setting = %{source: "live", page: %{view: "tickets"}, window: %{name: "minimum", width: 1440, height: 900}, appearance: "light"}
      step = %{number: 1, text: "Open it.", proof: %{by: :qa}}
      steps = [Map.merge(step, %{check_id: "c2", setting: setting}), Map.merge(step, %{check_id: "c3", setting: %{source: "live", window: %{width: 2000, height: 1000}}}), step]
      prompt = fn fields -> job(fields) |> QaAgent.prompt(nil) |> String.replace(~r/\s+/, " ") end

      checked = prompt.(%{playbooks: [macos_app], journey: %{source: "the plan", text: "", steps: steps}})
      assert checked =~ "Neither has a default; a start that names none is refused."
      assert checked =~ "- Walkthrough step 1 (check c2) opens at 1440×900 px (`minimum`), in light appearance."
      assert checked =~ "(check c3) opens at 2000×1000 px, in each appearance it declares, if any, since no check names one."
      assert checked =~ "The QA target, for every start no check names them for: 1440×900 px (`minimum`), in light appearance."
      assert checked =~ "only when its ask or plan names another"
      # A design states px, the unit the tools take, and the density of the screen is apart.
      assert checked =~ "is in px, the unit the app is laid out in and its designs are written in: compare a design's value as it is"
      refute checked =~ ~r/\bpt\b/
      assert checked =~ "On every page the walkthrough visits, call `{{tool:ui_app_status}}`"
      assert checked =~ "To let a page settle first (a wide window can collapse seconds after it opens), call `{{tool:ui_wait_for}}`. Never sleep in your shell."
      refute checked =~ ~r/sleep \d/
      # TP-1677: what the app holds comes from the app's report, not from a picture.
      assert checked =~ "the page shown, the selection and the focus with `{{tool:ui_read}}` and `{{tool:ui_look}}`"
      # A picture says what it shows, and evidence is of the window or a crop.
      assert checked =~ "`target: \"window\"`, the app as a user sees it, or `target: \"crop\"` with its region for a detail"
      assert checked =~ "Evidence is one of the two."
      assert checked =~ "sizes, gaps and alignments of elements with `{{tool:ui_measure}}`"

      unchecked = prompt.(%{playbooks: [macos_app]})
      assert unchecked =~ "The QA target, for every start no check names them for: the app's `minimum` size when it declares one, in each appearance it declares, if any, since no check names one."

      # A web app has a window to size too, and no page checks of a Mac app; a command line has none.
      web = prompt.(%{playbooks: [%{kind: "web", paths: [], prompt: "Drive the app."}]})
      assert web =~ "The QA target, for every start"
      refute web =~ "(a layout loop)"
      refute QaAgent.prompt(job(), nil) =~ "The QA target, for every start"
    end

    test "the viewport passes name the layout defect rule and the finding format" do
      [_before, jobs] = QaAgent.prompt(job(), nil) |> String.replace(~r/\s+/, " ") |> String.split("3. The other checks of the running app", parts: 2)

      assert jobs =~ "(for the Mac app, at its QA target: `{{tool:ui_app_status}}` on every page the walkthrough visits, for a hang or a crash)"

      assert jobs =~
               "A defect is content clipped with no way to reach it, or a mechanism (scroll, collapse, resize) that doesn't work."

      assert jobs =~ "Horizontal scroll or a collapsed pane at a `functional` viewport is not a defect."
      assert jobs =~ "A finding names the viewport, the screen, the mechanism expected, the actual, and the evidence file."

      epic = QaAgent.prompt(job(%{epic_review: true, base_ref: "origin/main"}), nil) |> String.replace(~r/\s+/, " ")
      assert epic =~ "A finding names the viewport, the screen, the mechanism expected, the actual, and the evidence file."
    end

    test "each UI playbook runs the Design check between the walkthrough and its other checks; the macos_app one at the QA target" do
      macos_app = %{build: "make app", app: "build/App.app"}
      android_app = %{build: "./gradlew assembleDebug"}
      config = %{playbooks: %{macos_app: macos_app, android_app: android_app}}
      playbooks = Map.new(Selection.playbooks(config, dev_server?: true), &{&1.kind, String.replace(&1.prompt, ~r/\s+/, " ")})

      for kind <- ["web", "android_app"] do
        prompt = Map.fetch!(playbooks, kind)

        assert prompt =~
                 ~r/QA does three things, in this order: \(a\) the walkthrough steps marked `Proved by: QA`.*\(b\) the `Design check` of every UI deliverable, by sight, in light and dark.*\(c\)/

        assert prompt =~ ~r/A `Design check` whose light or dark (screenshot|picture) visibly differs from the design .* is a failing step/
      end

      for kind <- ["macos_app", "web", "android_app"] do
        prompt = Map.fetch!(playbooks, kind)
        assert prompt =~ "named `Design check: <deliverable>`", "#{kind} playbook must name the Design check step"
        assert prompt =~ "the design it compared with", "#{kind} playbook must name the design compared with"
        assert prompt =~ ~r/when no Screens\s+cover it, the design\s+document or the existing screens\s+that list names/, "#{kind} playbook must fall back to the design list"
        refute prompt =~ "docs/design/", "#{kind} playbook must name no document of Symphony's own repository"
      end

      macos = Map.fetch!(playbooks, "macos_app")

      assert macos =~
               ~r/QA does three things, in this order: \(a\) the walkthrough steps marked `Proved by: QA`.*\(b\) the `Design check` of every UI deliverable, by sight.*\(c\) nothing more: all of it at the QA target/

      assert macos =~ "in the QA target's appearance at its window size"
      assert macos =~ "Judge another appearance or size only when the ticket is about it"
      assert macos =~ "Judge the menu from that picture, not only from its items"

      assert macos =~
               "open it through `{{tool:ui_menu_bar}}`, take a `{{tool:ui_look}}` with `target: \"screen\"` (the menu hangs from the menu bar, outside the window) or a `crop` of it, then `{{tool:ui_key}}` with `key: \"escape\"` to close it"

      assert macos =~ ~r/7\. \*\*Design check\.\*\*.* 8\. \*\*Nothing on screen to judge\.\*\*/
      refute macos =~ "Wide pass"
      refute macos =~ ~s(do the same with `appearance: "light"`)

      assert Map.fetch!(playbooks, "web") =~ "`{{tool:ui_appearance}}` with `mode: \"dark\"`"
      assert Map.fetch!(playbooks, "web") =~ "dark is not applicable: judge light alone and say so in the step"
      refute Map.fetch!(playbooks, "cli") =~ "Design check"
    end

    test "carries the ticket's recorded decisions, which QA never fails the change for" do
      decision = SymphonyElixir.Decisions.entry("comment-1", ~D[2026-10-13], "Keep the old flag", "Drop the old flag here?", "Defer to TP-891")
      assert {:ok, [_decision]} = SymphonyElixir.RunStore.record_ticket_decisions("default", "issue-qa-decided", [decision])

      prompt = QaAgent.prompt(job(%{issue: issue(%{id: "issue-qa-decided", description: "Adds `symphony check`."})}), nil)

      assert prompt =~ ~r/<linear_issue_body>\s*Adds `symphony check`.\s*<\/linear_issue_body>/
      assert prompt =~ "D1: Drop the old flag here? Answer: Defer to TP-891 Scope: Deferred to TP-891."
      assert prompt =~ "Do not fail the change for work a recorded decision put out of scope or deferred"
      refute QaAgent.prompt(job(), nil) =~ "Recorded decisions"
    end

    test "an epic review judges the epic itself at the base branch head against the checks of its plan" do
      epic =
        issue(%{
          id: "issue-epic",
          identifier: "TP-823",
          title: "Land the epic path",
          description: "## Acceptance criteria\n\n- [ ] The settings window opens\n"
        })

      prompt =
        QaAgent.prompt(
          job(%{
            issue: epic,
            epic_review: true,
            epic_checks: [%{id: "c1", statement: "The settings window opens."}, %{id: "c3", statement: "The export works."}],
            base_ref: "origin/main",
            journey: %{
              source: "the epic's acceptance criteria",
              text: "- [ ] The settings window opens",
              steps: ProofSteps.steps("1. Open the settings window. Proved by: `test/settings_test.exs`")
            }
          }),
          nil
        )

      assert prompt =~ "You are the QA agent in Symphony's epic review"
      assert prompt =~ "Every sub-ticket of this epic has merged, and the epic now has to close itself"
      assert prompt =~ "the head of `origin/main`"
      assert prompt =~ "files every gap as a follow-up sub-ticket in `Todo`"
      assert prompt =~ "Epic checks (TP-823, the checks of this epic's plan in Symphony's record)"
      assert prompt =~ "- [c1] The settings window opens.\n- [c3] The export works."
      assert prompt =~ "You are verifying the epic itself, not running a script"
      assert prompt =~ "It never fails or blocks the ticket."
      assert prompt =~ "Journeys to verify, from the epic's acceptance criteria:\n- [ ] The settings window opens"
      assert String.replace(prompt, ~r/\s+/, " ") =~ "Do not walk it and do not read CI for it."
      assert prompt =~ ~s("check": "<the id of the epic's check the step resolves, such as c1>")
      refute prompt =~ "checklist"

      flat = String.replace(prompt, ~r/\s+/, " ")

      assert flat =~
               ~s(Every check below is a required step. Report each one as its own step with `"check"` set to its id and the status `pass` or `fail`)

      assert flat =~ "Symphony does not accept `pass` when no check is resolved or most of them are left unresolved"
      assert flat =~ "Symphony records each check you found met as proved on the epic."
      assert flat =~ "a follow-up sub-ticket"

      # A follow-up must be checkable on its own PR; one that needs another merge first is two.
      assert flat =~ "Each gap must be checkable on its own PR, before that PR merges"
      assert flat =~ "the QA tools are served by the running Symphony app, not by that head"

      assert flat =~
               "A gap whose check needs another ticket that has not merged, or needs the change running in Symphony " <>
                 "(a new QA tool, or orchestrator behaviour on Symphony's own repository), is two gaps: " <>
                 "the first makes the change, the second checks it and is blocked by the first."

      assert flat =~ "name what a gap waits on in its `\"blocked_by\"`: the `gap` labels of failing steps in this answer, or the identifiers of this epic's sub-tickets"
      assert prompt =~ ~s("gap": "<optional: a short label for a failing step>")
      assert prompt =~ ~s("blocked_by": [)

      # One follow-up per defect: steps that fail for one cause name the same defect.
      assert prompt =~ ~s("defect": "<for a failing step: a few words naming the defect it rests on>")
      assert flat =~ "Symphony files one follow-up per defect, titled after it, listing every step that rests on it."

      assert flat =~
               "a plan-level step that fails only because another step (a design check, say) failed names that step's defect, not a defect of its own"

      # The epic is its own parent: no parent section and no verification ticket.
      refute prompt =~ "Parent issue (this is a sub-ticket"
      refute prompt =~ "Verification checklist"
      refute prompt =~ "running the parent walkthrough"
      refute prompt =~ "so the executor can fix it"

      # An epic whose plan names no journeys: the review derives them itself.
      derived = QaAgent.prompt(job(%{issue: epic, epic_review: true, base_ref: "origin/main"}), nil)

      assert derived =~
               "Journeys to verify: derive them from the epic's description, its acceptance criteria and its plan documents."
    end

    test "a walkthrough with cli and macos_app keeps running the CLI checks when the app part is blocked" do
      config = %{playbooks: %{"macos_app" => %{"build" => "make -C macos app", "app" => "macos/build/Symphony.app"}}}
      assert [%{kind: "cli"}, %{kind: "macos_app"}] = playbooks = Selection.playbooks(config)

      verification = issue(%{id: "issue-fv", identifier: "TP-910", title: "Final verification: Parent", description: "- [ ] child criterion"})
      parent = issue(%{id: "issue-parent", identifier: "TP-243", title: "Parent", description: "- [ ] parent criterion"})
      prompt = QaAgent.prompt(job(%{issue: parent, verification_issue: verification, base_ref: "origin/main", playbooks: playbooks}), nil)

      assert prompt =~ "### Playbook: cli"
      assert prompt =~ ~r/When one playbook is blocked, mark its steps `blocked` and continue with the other playbooks'\s+steps: report `pass` or `fail` for every step that could run\./
      assert prompt =~ ~r/The verdict stays `blocked` while\s+any step is blocked/
      assert prompt =~ ~r/A tool that answers `environment_fault` names what the host lacks: mark each app step you\s+could\s+not\s+check\s+`blocked`/
      assert prompt =~ ~r/continue\s+with\s+the\s+steps\s+of\s+the\s+other\s+playbooks\s+offered\s+to\s+you\s+\(such\s+as\s+`cli`\s+or\s+`web`\)/
      refute prompt =~ "stop and answer `blocked`"
    end

    test "a job carrying the ticket's journey states the journeys to verify" do
      journey = %{source: "the ticket's `## User walkthrough`", text: "1. Run `symphony check`."}
      prompt = QaAgent.prompt(job(%{journey: journey}), nil)

      assert prompt =~ "You are verifying user journeys, not running a script."
      assert prompt =~ "Automated end-to-end suites (Playwright and friends) belong to CI"
      assert prompt =~ "read the parent's plan documents with `{{tool:linear_get_document}}`"
      assert prompt =~ "Journeys to verify, from the ticket's `## User walkthrough`:"
      assert prompt =~ "1. Run `symphony check`."
      assert prompt =~ "anything under an `After release` heading, is not yours to run"
      assert prompt =~ "It never fails or blocks the ticket."
    end

    test "a walkthrough that mixes named-test and QA steps lists the proved steps and the steps to walk" do
      description = """
      ## User walkthrough

      Nothing changes on screen.

      1. Preview the workflow → it states the rule. Proved by: `backend-ci` › the workflow preview tests.
      2. Open the window in light mode
         → it looks finished. Proved by: QA
      3. Click Save → saved.
      """

      section = SymphonyElixir.Walkthrough.section(description)
      journey = %{source: "the ticket's `## User walkthrough`", text: section, steps: ProofSteps.steps(section)}
      prompt = QaAgent.prompt(job(%{issue: issue(%{description: description}), journey: journey}), nil)
      flat = String.replace(prompt, ~r/\s+/, " ")

      assert flat =~
               "A step ending in `Proved by: <test>` is proved by that named automated test: its test was recorded on the ticket, " <>
                 "and CI runs it on the pull request and gates the merge. Do not walk it and do not read CI for it."

      assert flat =~ "Walk every step that says `Proved by: QA` or names no proof."
      assert flat =~ "and walk yourself every step that no named test proves"
      refute flat =~ "gh run list --commit"
      refute flat =~ "never ran on"
      refute flat =~ "proof check"

      # The older form's check name is dropped: the step is proved by its test.
      assert prompt =~
               "Steps a named test proves (proved, do not walk them):\n" <>
                 "- 1. Preview the workflow → it states the rule. Proved by: `the workflow preview tests`\n"

      assert prompt =~
               "Steps to walk (`Proved by: QA`, or no proof named):\n" <>
                 "- 2. Open the window in light mode → it looks finished.\n" <>
                 "- 3. Click Save → saved.\n"

      refute flat =~ "but walk the journeys yourself"
    end

    test "a walkthrough whose steps a named test proves all has no steps to walk" do
      journey = %{
        source: "the ticket's `## User walkthrough`",
        text: "1. Parse it. Proved by: `test/parse_test.exs`",
        steps: ProofSteps.steps("1. Parse it. Proved by: `test/parse_test.exs`")
      }

      prompt = QaAgent.prompt(job(%{journey: journey}), nil)

      assert prompt =~ "- 1. Parse it. Proved by: `test/parse_test.exs`\n"
      assert prompt =~ "Steps to walk (`Proved by: QA`, or no proof named):\n- none\n"
    end

    test "a walkthrough with no named-test step is walked whole, whatever its Proved by: lines say" do
      text = "1. Run `symphony check`. Proved by: QA\n2. Read it."
      journey = %{source: "the ticket's `## User walkthrough`", text: text, steps: ProofSteps.steps(text)}
      prompt = QaAgent.prompt(job(%{journey: journey}), nil)

      assert prompt =~ "No walkthrough step is proved by a recorded test: walk every step, whatever its `Proved by:` line says."
      refute prompt =~ "gh run list --commit"
      refute prompt =~ "Steps a named test proves"
      refute prompt =~ "Steps to walk"
    end

    test "a journey with no text asks the run to derive it from the ticket" do
      journey = %{source: "the ticket's walkthrough and acceptance criteria", text: nil}
      prompt = QaAgent.prompt(job(%{journey: journey}), nil)

      assert prompt =~
               "Journeys to verify: derive them from this ticket's walkthrough and acceptance criteria below."
    end

    test "a job with no journey renders no journey section, so the Auto Review prompts are unchanged" do
      prompt = QaAgent.prompt(job(), nil)

      refute prompt =~ "You are verifying user journeys"
      refute prompt =~ "Journeys to verify"
    end

    test "every QA prompt records evidence per walkthrough step, with its environment, before the verdict, which stays the verdict tool's" do
      flat = job() |> QaAgent.prompt(nil) |> String.replace(~r/\s+/, " ")

      assert flat =~
               "Record what you proved on the ticket's history before the verdict, with the `{{tool:ticket_record}}` tool: one `evidence` event for each walkthrough step you walked"

      assert flat =~ "the environment you proved it in (the committed fixtures or the live server"

      assert flat =~
               "Name the same environment on the verdict's step (`environment`: `fixture` for the committed fixtures, `live` for the live server, `host` for the app you drove in the host's sandbox)"

      assert flat =~ ~s("environment": "fixture" | "live" | "host",)
      assert flat =~ "The verdict is not an event you record: the `{{tool:qa_verdict}}` tool records it, and `{{tool:ticket_record}}` refuses one."
      [evidence, verdict] = Enum.map(["one `evidence` event for each walkthrough step", "Your last act is to record the verdict"], &(:binary.match(flat, &1) |> elem(0)))
      assert evidence < verdict
    end

    test "every QA prompt says files go in the tool's top-level artifacts, and names the step answer and measure shapes (TP-1680)" do
      flat = job() |> QaAgent.prompt(nil) |> String.replace(~r/\s+/, " ")

      assert flat =~ "with the step's logs and other files as the tool's top-level `artifacts` list, beside `type` and `payload`: never inside `payload`"
      assert flat =~ "its answer as `result` (`status`, `expected`, `actual`, and `measures`)"
      assert flat =~ "with what was measured (`name`), the number (`value`), its `unit` and the number expected (`expected`) when there is one"

      # The stepped pass's walk and design-check prompts say the same, and its answer's measured values.
      for {kind, step} <- [{"app", "walk"}, {"app", "design_check"}, {"cli", "walk"}] do
        text = Path.join([File.cwd!(), "priv", "qa_steps", kind, step <> ".md"]) |> File.read!() |> String.replace(~r/\s+/, " ")
        assert text =~ "`measures`", "#{kind}/#{step}"
        assert text =~ ~s("value"), "#{kind}/#{step}"
      end

      # The instructions for the runs that write the code say it too.
      for file <- ["091-step-2-execution.md", "093-step-4-rework.md"] do
        text = Path.join([File.cwd!(), ".symphony", "instructions", file]) |> File.read!()
        assert text =~ "the files as the tool's top-level `artifacts` list", file
        assert text =~ "never inside `payload`", file
        assert text =~ "`measures`", file
        assert text =~ "`name`", file
        assert text =~ "`unit`", file
      end
    end

    test "no QA prompt asks a run to record a picture a ui_look call took: taking it records it (TP-1681)" do
      flat = job() |> QaAgent.prompt(nil) |> String.replace(~r/\s+/, " ")

      assert flat =~ "A picture a `{{tool:ui_look}}` call took is on the ticket's history already"
      assert flat =~ "never pass it in `artifacts` or record it again; name its path in the verdict step's `evidence`"
      refute flat =~ "step's screenshots"

      for step <- ["walk", "design_check"] do
        text = "macos_app" |> StepPrompts.prompt(step) |> String.replace(~r/\s+/, " ")
        assert text =~ ~r/never record it again with `{{tool:ticket_record}}`/i, step
        assert text =~ "name its path in your answer's `evidence`", step
        refute text =~ "top-level `artifacts` list", step
        refute text =~ ~r/Record each screenshot/i, step
      end
    end

    test "every QA prompt forbids starting an emulator or simulator, and an Android pass reaches its emulator through the ui_* tools" do
      parent = issue(%{id: "issue-parent", identifier: "TP-243", title: "Parent", description: "- [ ] parent criterion"})
      verification = issue(%{id: "issue-fv", identifier: "TP-910", title: "Final verification: Parent", description: "- [ ] child criterion"})
      android_app = %{kind: "android_app", paths: [], prompt: "Test the Android app.", build: "./gradlew assembleDebug"}

      for prompt <- [
            QaAgent.prompt(job(), nil),
            QaAgent.prompt(job(%{issue: parent, verification_issue: verification, base_ref: "origin/main"}), nil),
            QaAgent.prompt(job(%{playbooks: [android_app]}), nil)
          ] do
        assert prompt =~ ~r/Never start an emulator, a simulator or a device tool yourself \(`emulator`, `qemu-\*`,\s+`xcrun simctl boot`, `adb start-server`/
        refute prompt =~ "this Mac"
      end

      assert QaAgent.prompt(job(%{playbooks: [android_app]}), nil) =~ "The emulator is the `android-appium` adapter's: reach it only through the `{{tool_family:ui_}}` tools."
      refute QaAgent.prompt(job(), nil) =~ "android-appium"
    end

    test "QA prompts and built-in playbooks leave the test suite to CI" do
      epic = issue(%{id: "issue-epic", identifier: "TP-243", title: "Epic", description: "- [ ] epic criterion"})

      pr_prompt = QaAgent.prompt(job(), nil)
      assert pr_prompt =~ ~r/Do not run the test suite, `make all`, coverage or static analysis such as Dialyzer: CI already\s+ran them green on this PR head/

      walkthrough = QaAgent.prompt(job(%{issue: epic, epic_review: true, base_ref: "origin/main"}), nil)
      assert walkthrough =~ ~r/Do not run the test suite, `make all`, coverage or static analysis such as Dialyzer: CI runs\s+them on every merge to `origin\/main`/
      refute walkthrough =~ "covered by CI on"
      refute walkthrough =~ "ran them green on this PR head"

      macos_app = %{build: "make app", app: "build/App.app"}
      android_app = %{build: "./gradlew assembleDebug"}
      config = %{playbooks: %{macos_app: macos_app, android_app: android_app}}
      built_ins = Selection.playbooks(config, dev_server?: true)
      assert Enum.map(built_ins, & &1.kind) == ["cli", "macos_app", "android_app", "web"]

      for %{kind: kind, prompt: prompt} <- built_ins do
        assert prompt =~ ~r/Do not\s+run the project's test suite, `make all`, coverage or (Dialyzer|static analysis): CI already\s+ran them/,
               "#{kind} playbook must leave the test suite to CI"
      end
    end

    test "an epic review judges test, coverage and CI criteria by CI's run on the base branch head" do
      epic = issue(%{id: "issue-epic", identifier: "TP-243", title: "Epic", description: "- [ ] make all is green"})
      walkthrough = QaAgent.prompt(job(%{issue: epic, epic_review: true, base_ref: "origin/main"}), nil)

      [_intro, rule] = String.split(walkthrough, "Do not run the test suite", parts: 2)
      [rule, _rest] = String.split(rule, "\nYou are verifying the epic itself", parts: 2)

      assert String.trim_trailing("Do not run the test suite" <> rule) <> "\n" == """
             Do not run the test suite, `make all`, coverage or static analysis such as Dialyzer: CI runs
             them on every merge to `origin/main`. Judge a criterion that asks for tests, coverage or CI to
             pass by CI's runs on `#{@sha}`, the commit you are on:

             - Read the runs with the `{{tool:github_ci_runs}}` tool (`commit`: `#{@sha}`).
             - Every run completed with conclusion `success`: mark the criterion `pass` and put each run's URL
               and conclusion in `details`.
             - A run failed (any conclusion other than `success`, `skipped`, `neutral` or `cancelled`): mark
               the criterion `fail`, and in `details` and `findings` name the failing workflow and job
               (`{{tool:github_ci_runs}}` with its `run_id`) with the run URL. A red `origin/main` is a defect.
               Read the failed job's log with the `{{tool:github_ci_log}}` tool (`run_id`, or `job_id`) before you
               say why it failed, and quote the lines that name the cause (the failing step's last lines and
               its annotations): never guess the cause from the job's name or the diff. Symphony quotes the
               same log in the follow-up it files for the run you name.
             - A run with conclusion `cancelled` did not run: GitHub cancels a run it can't find a machine
               for, and Symphony reruns it before your review. It is no defect: never fail the criterion or
               file a follow-up for it. Judge the criterion by the other runs, and name the cancelled run with
               its URL in `details`.
             - Mark it `skipped` only when no run can be read (the tool answers an error, or CI has no run for
               this commit) or a run is still in progress, and say which in `details`, with the run URL when
               there is one.

             Build only what you need to use the feature, and judge it by what a user sees.
             """

      refute QaAgent.prompt(job(), nil) =~ "github_ci_runs"
    end

    test "an epic review on a host judges CI by the runs Symphony passed in, and names no worktree, gh or Mac QA tool" do
      epic = issue(%{id: "issue-epic", identifier: "TP-243", title: "Epic", description: "- [ ] make all is green"})
      red = %{id: "7", workflow_name: "CI", status: "completed", conclusion: "failure", url: "https://ci/7", created_at: nil}
      unnamed = %{id: "8", workflow_name: nil, status: nil, conclusion: nil, url: nil, created_at: nil}
      on_host = fn runs -> QaAgent.prompt(job(%{issue: epic, epic_review: true, base_ref: "origin/main", on_host: true, ci_runs: runs, playbooks: []}), nil) end

      prompt = on_host.([red, unnamed])
      assert prompt =~ "- CI: completed, conclusion `failure`, https://ci/7"
      assert prompt =~ "- a workflow: unknown, conclusion `none`, no URL"
      assert prompt =~ "the run's fresh, disposable checkout in a sandbox on a host"
      assert prompt =~ "Symphony stops anything still running in the\nsandbox"

      for text <- ["worktree", "gh run", "api.github.com", "github_ci_log", "linear_attach_file", "qa_android_"] do
        refute prompt =~ text, "the host form names #{text}"
      end

      assert on_host.([]) =~ "CI runs: none; CI has no run for this commit."
      assert on_host.(nil) =~ "CI runs: Symphony could not read the runs on this commit."
      assert QaAgent.prompt(job(%{on_host: true}), nil) =~ "checkout in a sandbox on a host"
    end

    test "the cli and android_app playbooks say how a host keeps their evidence, through the ui_* tools" do
      android = %{"build" => "./gradlew :app:assembleDebug"}
      [cli, android] = Selection.playbooks(%{playbooks: %{"android_app" => android}})

      prompt = String.replace(QaAgent.prompt(job(%{on_host: true, playbooks: [cli, android]}), nil), ~r/\s+/, " ")
      assert prompt =~ "keep it with `{{tool:ui_keep_file}}` and put the path it answers in each step's `evidence` list"
      assert prompt =~ "`{{tool:ui_upload}}` puts a file you wrote into the emulator's `Download/` folder"
      assert prompt =~ "never a `{{evidence_folder}}/` path or a Linear URL"
    end

    test "a PR pass skips a criterion only an agent-protected path can meet once it is handed off, and fails a missing unprotected change" do
      ticket = issue(%{description: "- [ ] WORKFLOW.md Step 3 describes the re-review\n- [ ] docs/configuration.md describes the re-review"})
      prompt = QaAgent.prompt(job(%{issue: ticket}), nil)

      assert prompt =~ ~r/Agents cannot change these paths: the sandbox denies the writes and CI fails a PR whose own\s+commits touch them: `WORKFLOW.md`, /
      assert prompt =~ "`.agents/skills`"
      assert prompt =~ "`.claude/settings.json`"
      assert prompt =~ ~r/it files a sub-issue or names the follow-up ticket in a\s+`note` on the ticket's record\./

      assert prompt =~
               ~r/When\s+such a hand-off exists, the criterion is out of this PR's scope: mark its step `skipped`, name the\s+follow-up ticket's identifier in `details`, and do not fail the verdict on it\./

      assert prompt =~ ~r/Without a hand-off,\s+mark it `fail`/
      assert prompt =~ ~r/Never skip a criterion that a\s+change outside these paths could meet, such as one under `docs\/` or to `README.md`: a missing\s+change there is `fail`\./
      assert prompt =~ ~r/A failed `protected-paths-check` check on the PR is not a defect and not a\s+block: only a person clears it, and Symphony asks them before the merge\./

      for path <- AgentSandboxConfig.workspace_protected_paths(), do: assert(prompt =~ "`#{path}`")

      refute QaAgent.prompt(job(%{issue: ticket, epic_review: true, base_ref: "origin/main"}), nil) =~ "Agents cannot change these paths"

      handed_off = %{"name" => "Docs: WORKFLOW.md Step 3 describes the re-review", "status" => "skipped", "details" => "Protected path; handed off to TP-521."}
      docs = %{"name" => "Docs: docs/configuration.md describes the re-review", "status" => "pass", "details" => "git diff shows the paragraph"}

      assert {:ok, %{verdict: :pass, steps: [%{status: "skipped", details: "Protected path; handed off to TP-521."}, %{status: "pass"}]} = passed} =
               QaAgent.parse_response(Jason.encode!(%{"verdict" => "pass", "steps" => [handed_off, docs]}))

      assert QaAgent.failure_findings(passed) == []

      missing_docs = %{docs | "status" => "fail", "details" => "git diff --quiet origin/main HEAD -- docs/ shows no change"}

      assert {:ok, %{verdict: :fail} = failed} = QaAgent.parse_response(Jason.encode!(%{"verdict" => "fail", "steps" => [handed_off, missing_docs]}))

      assert QaAgent.failure_findings(failed) == [
               "Docs: docs/configuration.md describes the re-review: git diff --quiet origin/main HEAD -- docs/ shows no change"
             ]
    end
  end

  describe "Report" do
    test "renders a passing report with steps, evidence and accounting" do
      body =
        Report.render(%{
          verdict: :pass,
          sha: @sha,
          target_state: "In Review",
          summary: "All good.",
          steps: [
            %{name: "check", status: "pass", details: "$ bin/symphony check\n```\nexit: 0", evidence: ["https://u/t.md"]},
            %{name: "help", status: "skipped", details: " ", evidence: []}
          ],
          findings: [],
          playbooks: ["cli"],
          runtime_seconds: 83,
          tokens: %{total_tokens: 85_412}
        })

      assert body =~ "## Symphony QA Report"
      assert body =~ "**Verdict:** pass → In Review"
      assert body =~ "`0123456789ab` · playbooks: cli · 1m 23s · 85412 tokens"
      assert body =~ "All good."
      assert body =~ "- **pass** check (evidence: https://u/t.md)"
      assert body =~ "  exit: 0"
      assert body =~ "'''"
      assert body =~ "- **skipped** help\n"
    end

    test "names the artifact a step's evidence file was kept as, and leaves a link as it is" do
      body =
        Report.render(%{
          verdict: :pass,
          sha: @sha,
          target_state: "Merging",
          steps: [%{name: "open", status: "pass", details: "", evidence: ["./open.png", "https://u/open.png", "gone.png"]}],
          artifacts: %{files: %{"open.png" => "artifact-open", "https://u/open.png" => "artifact-link"}}
        })

      assert body =~ "open.png (artifact `artifact-open`), https://u/open.png, gone.png"
    end

    test "renders fail, escalation, skip and blocked outcomes" do
      fail =
        Report.render(%{verdict: :fail, sha: @sha, target_state: "In Progress", fix_attempt: 1, max_fix_attempts: 2, findings: ["exit 0 on bad config"]})

      assert fail =~ "fail (fix attempt 1 of 2) → In Progress"
      assert fail =~ "### Findings\n\n- exit 0 on bad config"

      escalated = Report.render(%{verdict: :fail, sha: @sha, target_state: "In Review", escalated: true, tokens: %{}, runtime_seconds: 0})
      assert escalated =~ "fix attempts used up"
      refute escalated =~ "follow-up"

      followed_up = Report.render(%{verdict: :fail, sha: @sha, target_state: "In Progress", findings: ["x"], follow_ups: 2})
      assert followed_up =~ "`0123456789ab` · verdict after 2 follow-ups"

      assert Report.render(%{verdict: :pass, sha: @sha, target_state: "Merging", follow_ups: 1}) =~ "verdict after 1 follow-up"
      assert Report.render(%{verdict: :pass, sha: @sha, target_state: "Merging", verdict_retries: 1}) =~ " · pass run again once after a missing verdict"
      refute Report.render(%{verdict: :pass, sha: @sha, target_state: "Merging", verdict_retries: nil}) =~ "missing verdict"

      skip = Report.render(%{verdict: :skip, sha: nil, target_state: "In Review", reason: "docs only"})
      assert skip =~ "**Verdict:** skipped → In Review"
      assert skip =~ "Reason: docs only"

      blocked = Report.render(%{verdict: :blocked, sha: @sha, target_state: "In Review", reason: "no mix", summary: "ignored"})
      assert blocked =~ "Reason: no mix"
      refute blocked =~ "ignored"

      inconclusive = Report.render(%{verdict: :inconclusive, sha: @sha, target_state: "QA (inconclusive, rerunning)", reason: "no wide pass", summary: "ignored"})
      assert inconclusive =~ "**Verdict:** inconclusive → QA (inconclusive, rerunning)"
      assert inconclusive =~ "Reason: no wide pass"
      refute inconclusive =~ "ignored"

      nothing = Report.render(%{verdict: :pass, scope: :none, sha: @sha, target_state: "Merging", reason: "the change touches no screen", summary: ""})
      assert nothing =~ "**Verdict:** pass (nothing on screen to judge; the app built and launched) → Merging"
      assert nothing =~ "\nWhy nothing was judged on screen: the change touches no screen\n"

      long = Report.render(%{verdict: :pass, sha: @sha, target_state: "In Review", steps: [%{name: "x", status: "pass", details: String.duplicate("a", 2_100), evidence: []}]})
      assert long =~ "[... truncated ...]"
    end

    test "renders a parent walkthrough with the base branch commit, the verification ticket and filed tickets" do
      body =
        Report.render(%{
          verdict: :fail,
          sha: @sha,
          ref: "origin/main",
          target_state: "Backlog",
          target_issue: "TP-910",
          findings: ["Settings is empty"],
          filed: [%{identifier: "TP-912", title: "Parent walkthrough fails: open Settings"}]
        })

      assert body =~ "**Verdict:** fail → TP-910 Backlog"
      assert body =~ "**Commit:** `0123456789ab` (head of `origin/main`)"
      refute body =~ "PR head"
      assert body =~ "### Filed tickets\n\n- TP-912 Parent walkthrough fails: open Settings"
    end

    test "renders the epic review's pre-checks, and nothing when a run carries none" do
      body =
        Report.render(%{
          verdict: :pass,
          sha: @sha,
          target_state: "Done",
          checks: [
            %{name: :artifacts, status: :ok, detail: "all 2 sub-issue(s) terminal"},
            %{name: :comments, status: :attention, detail: "1 comment(s) to account for, the newest from kim"}
          ]
        })

      assert body =~
               "### Pre-checks\n\n- **ok** artifacts: all 2 sub-issue(s) terminal\n" <>
                 "- **attention** comments: 1 comment(s) to account for, the newest from kim"

      # The QA and walkthrough reports carry no pre-checks, so their format is unchanged.
      refute Report.render(%{verdict: :pass, sha: @sha, target_state: "In Review"}) =~ "### Pre-checks"
      refute Report.render(%{verdict: :pass, sha: @sha, target_state: "In Review", checks: []}) =~ "### Pre-checks"
    end

    test "creates the report comment on Linear and then rewrites it in place" do
      write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear")
      recipient = self()

      client = fn comments ->
        fn query, variables, _opts ->
          send(recipient, {:linear, query, variables})

          cond do
            query =~ "comments(" ->
              {:ok, %{"data" => %{"issue" => %{"comments" => %{"nodes" => comments}}}}}

            query =~ "commentCreate" ->
              {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "c-new"}}}}}

            query =~ "commentUpdate" ->
              {:ok, %{"data" => %{"commentUpdate" => %{"success" => true}}}}
          end
        end
      end

      assert :ok = Report.publish(issue(), "## Symphony QA Report\n\nnew", linear_client: client.([%{"id" => "w", "body" => "## Progress"}, %{"body" => nil}]))
      assert_receive {:linear, create, %{body: "## Symphony QA Report\n\nnew"}}
      assert create =~ "commentCreate"

      existing = [%{"id" => "c-qa", "body" => "## Symphony QA Report\n\nold"}]
      assert :ok = Report.publish(issue(), "## Symphony QA Report\n\nv2", linear_client: client.(existing))
      assert_receive {:linear, update, %{id: "c-qa", body: "## Symphony QA Report\n\nv2"}}
      assert update =~ "commentUpdate"

      failing = fn _query, _variables, _opts -> {:ok, %{"data" => %{"commentCreate" => %{"success" => false}}, "x" => 1}} end
      assert {:error, _reason} = Report.publish(issue(), "## Symphony QA Report", linear_client: failing)
    end

    test "posts a new comment on other trackers" do
      write_workflow_file!(Workflow.workflow_file_path())
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_recipient) end)
      assert :ok = Report.publish(issue(), "## Symphony QA Report\n")
      assert_receive {:memory_tracker_comment, "issue-qa", "## Symphony QA Report\n"}
      assert Report.heading() == "## Symphony QA Report"
    end
  end
end
