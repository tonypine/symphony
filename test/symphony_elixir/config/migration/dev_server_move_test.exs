defmodule SymphonyElixir.Config.Migration.DevServerMoveTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.Config.{Migration, RepoWorkflowSchema, Schema, SystemSchema}
  alias SymphonyElixir.Config.Migration.DevServerMove
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.{Verification, Workflow}

  @backup "symphony.yml.before-v1"
  @fixtures Path.expand("../../../fixtures/previous_release", __DIR__)
  @repo_root Path.expand("../../../..", __DIR__)

  # A repository's WORKFLOW.md as the new code loads it, turned into the settings a run reads.
  defp workflow_settings!(path) do
    assert {:ok, {front_matter, _body}} = path |> File.read!() |> Workflow.parse_document()
    assert {:ok, workflow} = RepoWorkflowSchema.parse(front_matter)
    config = RepoWorkflowSchema.to_config_map(workflow)
    assert {:ok, settings} = Schema.parse(Map.merge(%{"tracker" => %{"kind" => "memory"}}, config))
    settings
  end

  # The build command and the app bundle sit in the operator's symphony.yml, so they are added here.
  defp macos_app(settings) do
    playbooks = Map.update(settings.auto_review.playbooks, "macos_app", %{}, &Map.merge(%{"build" => "make app", "app" => "build/App.app"}, &1))

    %{settings.auto_review | playbooks: playbooks}
    |> Selection.playbooks(Verification.selection_opts(settings))
    |> Enum.find(&(&1.kind == "macos_app"))
  end

  describe "migrate/1" do
    test "a macos_app playbook with dev_server: true drops the server it started beside the app" do
      document = %{
        "verification" => %{"enabled" => false, "dev_server" => %{"start_cmd" => "start", "health_check_url" => "http://x"}},
        "auto_review" => %{"playbooks" => %{"macos_app" => %{"app" => "A.app", "dev_server" => true}, "cli" => nil}}
      }

      assert DevServerMove.migrate(document) == %{
               "verification" => %{"enabled" => false},
               "auto_review" => %{"playbooks" => %{"macos_app" => %{"app" => "A.app"}, "cli" => nil}}
             }
    end

    test "a live block, or a retired runs rule, drops the server, and a verification left empty with it" do
      live = %{
        "verification" => %{"dev_server" => %{"start_cmd" => "dash-start"}},
        "auto_review" => %{"playbooks" => %{"macos_app" => %{"live" => %{"start_cmd" => "live-start", "walkthrough_mentions" => ["Director"]}}}}
      }

      assert DevServerMove.migrate(live) == %{"auto_review" => %{"playbooks" => %{"macos_app" => %{}}}}

      for runs <- ["every_qa_pass", "live_qa_pass"] do
        document = %{"verification" => %{"dev_server" => %{"start_cmd" => "start", "runs" => runs}}}
        assert DevServerMove.needed?(document)
        assert DevServerMove.migrate(document) == %{"auto_review" => %{"playbooks" => %{}}}
      end
    end

    test "a server on Symphony's host stays, and a false flag goes alone" do
      document = %{
        "verification" => %{"enabled" => true, "dev_server" => %{"start_cmd" => "start", "runs" => "symphony_host"}},
        "auto_review" => %{"playbooks" => %{"web" => %{}, "macos_app" => %{"dev_server" => false}}}
      }

      assert DevServerMove.migrate(document) == put_in(document, ["auto_review", "playbooks", "macos_app"], %{})
    end

    test "drops the keys from every playbook, and leaves a file without them as it is" do
      document = %{"auto_review" => %{"playbooks" => %{"macos_app" => %{"dev_server" => false, "live" => "on"}, "server" => %{"dev_server" => true}}}}
      assert DevServerMove.migrate(document) == %{"auto_review" => %{"playbooks" => %{"macos_app" => %{}, "server" => %{}}}}

      for unchanged <- [%{}, %{"auto_review" => "x"}, %{"auto_review" => %{"playbooks" => %{"macos_app" => %{"app" => "A.app"}}}}] do
        refute DevServerMove.needed?(unchanged)
        assert DevServerMove.migrate(unchanged) == unchanged
      end
    end
  end

  describe "a symphony.yml rewritten in place" do
    test "drops the live recipe and the server it described, keeps comments, and has nothing left to move" do
      text = """
      # The project's server.
      verification:
        dev_server:
          build_cmd: scripts/qa-dashboard-build.sh
          start_cmd: scripts/qa-dashboard-server.sh
      auto_review:
        playbooks:
          macos_app:
            appearance: light
            live:
              start_cmd: scripts/qa-server-start.sh
              walkthrough_mentions: [Director, Inbox]
      """

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)
      version = BuildInfo.current().version

      assert note ==
               "v#{version} removed `verification.dev_server` and the macos_app playbook's `dev_server` and `live` keys from your settings: " <>
                 "the server a QA pass starts is a product of the repo manifest (`app.needs`), and this one never ran on Symphony's host"

      assert migrated =~ "# The project's server.\n"
      assert migrated =~ "# Symphony: #{note} (feat/remote-runs). The file as it was: #{@backup}.\n"
      refute migrated =~ "walkthrough_mentions"
      refute migrated =~ "qa-dashboard"

      assert {:ok, document} = YamlElixir.read_from_string(migrated)
      refute Map.has_key?(document, "verification")
      assert document["auto_review"]["playbooks"]["macos_app"] == %{"appearance" => "light"}
      assert Migration.plan(migrated, @backup) == {:ok, migrated, []}
    end

    test "drops a retired runs rule's server, keeps the rest of verification, and leaves an emptied playbook as {}" do
      text = """
      verification:
        enabled: false
        dev_server:
          start_cmd: bin/hub
          runs: every_qa_pass
      auto_review:
        playbooks:
          macos_app:
            dev_server: true
      """

      assert {:ok, migrated, [_note]} = Migration.plan(text, @backup)
      assert migrated =~ "macos_app: {}"
      assert {:ok, document} = YamlElixir.read_from_string(migrated)
      assert document["verification"] == %{"enabled" => false}
      assert document["auto_review"]["playbooks"]["macos_app"] == %{}
    end

    test "a removed false flag says so and leaves verification alone" do
      text = """
      verification:
        dev_server:
          start_cmd: bin/server
      auto_review:
        playbooks:
          macos_app:
            app: A.app
            dev_server: false
      """

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)
      assert note =~ "removed the macos_app playbook's `dev_server` and `live` keys"
      refute note =~ "`verification.dev_server`"
      assert {:ok, document} = YamlElixir.read_from_string(migrated)
      assert document["auto_review"]["playbooks"]["macos_app"] == %{"app" => "A.app"}
      assert document["verification"]["dev_server"] == %{"start_cmd" => "bin/server"}
    end

    test "names a key it can't rewrite, written inside {...}" do
      text = "auto_review:\n  playbooks:\n    macos_app: {app: A.app, dev_server: true}\n"
      assert {:error, {:not_migrated, [{"auto_review.playbooks.macos_app.dev_server", 3}]}} = Migration.plan(text, @backup)

      inline = "verification: {enabled: false, dev_server: {start_cmd: x}}\nauto_review:\n  playbooks:\n    macos_app:\n      dev_server: true\n"

      assert {:error, {:not_migrated, [{"verification.dev_server", 1}, {"auto_review.playbooks.macos_app.dev_server", 5}]}} =
               Migration.plan(inline, @backup)
    end

    test "an earlier migration's error stands" do
      text = "ledger: {artifact_retention_days: 3}\nauto_review:\n  playbooks:\n    macos_app:\n      dev_server: true\n"
      assert Migration.plan(text, @backup) == {:error, {:not_migrated, [{"ledger.artifact_retention_days", 1}]}}
    end
  end

  describe "a previous release's files load with the new code, with no edit by a person" do
    test "Symphony's WORKFLOW.md drops the live recipe: the Director's server is the manifest's" do
      settings = workflow_settings!(Path.join(@fixtures, "symphony_workflow.md"))

      assert settings.verification.dev_server.start_cmd == nil
      refute Verification.dev_server_command_configured?(settings)
      macos_app = macos_app(settings)
      refute Map.has_key?(macos_app, :live_server)
      refute Map.has_key?(macos_app, :dev_server)
    end

    test "Job Search Hub's WORKFLOW.md drops the server it ran beside the Mac app, and its port and environment" do
      settings = workflow_settings!(Path.join(@fixtures, "job_search_hub_workflow.md"))

      assert settings.verification.dev_server.start_cmd == nil
      refute settings.verification.enabled
      macos_app = macos_app(settings)
      for key <- [:dev_server, :dev_server_port, :launch_env, :live_server], do: refute(Map.has_key?(macos_app, key))
    end

    test "Symphony's symphony.yml migrates and loads" do
      text = File.read!(Path.join(@fixtures, "symphony_config.yml"))
      assert {:ok, migrated, _notes} = Migration.plan(text, @backup)
      assert {:ok, %{} = document} = YamlElixir.read_from_string(migrated)
      assert {:ok, _config} = SystemSchema.parse(document)
    end
  end

  describe "Symphony's own files" do
    test "the WORKFLOW.md server, on a retired rule, is dropped as it loads; symphony.yml has nothing left to move" do
      assert {:ok, {front_matter, _body}} = @repo_root |> Path.join("WORKFLOW.md") |> File.read!() |> Workflow.parse_document()
      assert {:ok, workflow} = RepoWorkflowSchema.parse(front_matter)
      assert workflow.verification.dev_server.start_cmd == nil

      text = @repo_root |> Path.join("symphony.yml") |> File.read!()
      assert Migration.plan(text, @backup) == {:ok, text, []}
      refute text =~ "walkthrough_mentions"
      refute text =~ ~r/^#\s+dev_server: true/m
    end
  end
end
