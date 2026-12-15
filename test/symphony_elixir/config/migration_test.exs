defmodule SymphonyElixir.Config.MigrationTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.Config.{Migration, SystemSchema}

  @backup "symphony.yml.before-v1"
  @active_states_note "v0.0.1.1223 removed `issues.states.active` from your settings: the states that get runs are Symphony's own flow, the same for every install"
  @qa_machine_note "v0.0.1.1223 removed `auto_review.worker_host` from your settings: QA runs on Symphony's hosts, so there is no QA machine to name"
  @android_note "v0.0.1.1223 removed `auto_review.android` from your settings: Android QA runs on a host's emulator, which the repo manifest's product names"
  @qa_host_tools_note "v0.0.1.1223 removed `auto_review.playbooks.macos_app.requires` from your settings: QA runs on a host, whose tools the repo manifest's toolchain names"
  @relay_note "v0.0.1.1256 removed `github.webhooks.relay` from your settings: Symphony's address in Settings › Symphony decides where GitHub delivers"
  @window_width_note "v0.0.1.1276 renamed `auto_review.playbooks.macos_app.window_width` to `window_width_pixels` in your settings: " <>
                       "QA sizes are in pixels of its screen, 2 for each point, so the window stays the size it was"
  @build_timeout_note "v0.0.1.1223 removed `auto_review.playbooks.macos_app.build_timeout_ms` from your settings: QA runs on a host, which builds the app from the repo manifest's product"
  @server_port_note "v0.0.1.1223 removed `auto_review.playbooks.macos_app.dev_server_port` from your settings: QA runs on a host, where the repo manifest's product names the server's port"
  @launch_env_note "v0.0.1.1223 removed `auto_review.playbooks.macos_app.launch_env` from your settings: QA runs on a host, which starts the app with the repo manifest's `app.env` and launch settings"
  @server_rule_note "v0.0.1.1223 removed `verification.dev_server.runs` from your settings: the project's server runs only on Symphony's host; a QA pass's server is a product of the repo manifest"

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-migration-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    on_exit(fn ->
      File.chmod(root, 0o755)
      File.rm_rf(root)
    end)

    {:ok, root: root}
  end

  describe "plan/2" do
    test "renames a block in place, keeps its neighbours and comments, and marks it with the ticket" do
      text = """
      # My settings.
      issues:
        provider: memory

      # The reviewer.
      pre_push_review: # inline
        enabled: true  # stays
        run_on: first_push
        # a note
        model: claude-opus-5-5
        max_iterations: 2

      ledger:
        artifact_max_bytes: 10
      """

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)

      assert note == "v0.0.1.691 renamed `pre_push_review` to `code_review` in your settings"

      assert migrated == """
             # My settings.
             issues:
               provider: memory

             # The reviewer.
             # Symphony: #{note} (TP-1203). The file as it was: #{@backup}.
             code_review: # inline
               enabled: true  # stays
               # a note
               model: claude-opus-5-5

             ledger:
               artifact_max_bytes: 10
             """
    end

    test "an old reviewer run profile is renamed, then moves to runs with the agent section" do
      text = """
      agent:
        runtime: claude
        command: claude
        model: m
        run_profiles:
          pre_push_review:
            model: a
          qa:
            model: b
      repositories:
        - key: one
          agent:
            run_profiles:
              pre_push_review:
                model: c
        - key: two
          workflow: WORKFLOW.md
        - key: three
          agent:
            run_profiles:
              code_review:
                model: d
              pre_push_review:
                model: e
      """

      assert {:ok, migrated, notes} = Migration.plan(text, @backup)
      assert {:ok, document} = YamlElixir.read_from_string(migrated)

      assert document["runs"]["code_review"] == %{"model" => "a"}
      assert document["runs"]["qa"] == %{"model" => "b"}
      assert [one, two, three] = document["repositories"]
      assert one["runs"] == %{"code_review" => %{"model" => "c"}}
      assert two == %{"key" => "two", "workflow" => "WORKFLOW.md"}
      assert three["runs"] == %{"code_review" => %{"model" => "d"}}, "your new name stays"
      refute Map.has_key?(document, "agent")

      assert "v0.0.1.691 renamed `agent.run_profiles.pre_push_review` to `code_review` in your settings" in notes
      assert "v0.0.1.691 renamed `repositories[].agent.run_profiles.pre_push_review` to `code_review` in your settings" in notes

      assert "v0.0.1.691 renamed `repositories[].agent.run_profiles.pre_push_review` to `code_review`; your `code_review` stays and the old block is gone" in notes
      assert List.last(notes) == "v#{BuildInfo.current().version} moved `agent` to `execution` and `runs` in your settings"
    end

    test "reads a list at its parent's column" do
      text =
        "agent:\n  runtime: claude\n  command: claude\n  model: m\n" <>
          "repositories:\n- key: one\n  agent:\n    run_profiles:\n      pre_push_review:\n        model: a\n- key: two\n"

      assert {:ok, migrated, [_renamed, _moved]} = Migration.plan(text, @backup)
      assert {:ok, %{"repositories" => [one, two]}} = YamlElixir.read_from_string(migrated)
      assert one["runs"] == %{"code_review" => %{"model" => "a"}}
      assert two == %{"key" => "two"}
    end

    test "when both names are set, the new one stays and the old block goes" do
      text = "code_review:\n  enabled: false\npre_push_review:\n  enabled: true\n  model: a\nledger:\n  artifact_max_bytes: 10\n"

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)

      assert note =~ "your `code_review` stays"
      assert {:ok, document} = YamlElixir.read_from_string(migrated)
      assert document == %{"code_review" => %{"enabled" => false}, "ledger" => %{"artifact_max_bytes" => 10}}
    end

    test "removes a key that is gone and says why, keeping what follows it" do
      text = "ledger:\n  artifact_retention_days: 30\n\n  # keep this\n  other: 1\n"

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)

      assert note == "v0.0.1.688 removed `ledger.artifact_retention_days` from your settings: Symphony keeps every screenshot and run transcript now"

      assert migrated == "ledger:\n  # Symphony: #{note} (TP-1201). The file as it was: #{@backup}.\n\n  # keep this\n  other: 1\n"
    end

    test "removes the retired wide pass sizes of the macos_app playbook, keeping its target" do
      text =
        "auto_review:\n  playbooks:\n    macos_app:\n      build: make app\n      wide_pass_width: 3008\n" <>
          "      wide_pass_height: 1692\n      window_width: 1440\n"

      assert {:ok, migrated, [width_note, height_note, @window_width_note]} = Migration.plan(text, @backup)
      assert width_note =~ "removed `auto_review.playbooks.macos_app.wide_pass_width` from your settings: QA checks the app at its target window"
      assert height_note =~ "`auto_review.playbooks.macos_app.wide_pass_height`"

      assert {:ok, %{"auto_review" => %{"playbooks" => %{"macos_app" => playbook}}}} = YamlElixir.read_from_string(migrated)
      assert playbook == %{"build" => "make app", "window_width_pixels" => 2880}
    end

    test "a QA size in points becomes the same real size in pixels, keeping its comment; a pixel key already set wins" do
      text =
        "auto_review:\n  playbooks:\n    macos_app:\n      window_width: 1440  # a laptop's 1440\n" <>
          "      window_height: 900\n      window_height_pixels: 2000\n"

      assert {:ok, migrated, [@window_width_note, height_note]} = Migration.plan(text, @backup)
      assert height_note =~ "window_height_pixels"
      assert migrated =~ "      window_width_pixels: 2880  # a laptop's 1440\n"
      assert {:ok, %{"auto_review" => %{"playbooks" => %{"macos_app" => playbook}}}} = YamlElixir.read_from_string(migrated)
      assert playbook == %{"window_width_pixels" => 2880, "window_height_pixels" => 2000}
      assert {:ok, ^migrated, []} = Migration.plan(migrated, @backup)

      # A value that is no size is left for the config check to name.
      assert {:ok, migrated, [@window_width_note]} = Migration.plan("auto_review:\n  playbooks:\n    macos_app:\n      window_width: wide\n", @backup)
      assert migrated =~ "window_width_pixels: wide\n"
    end

    test "a block whose only key is removed stays as an empty map, its comment kept" do
      text = "issues:\n  provider: memory\nledger: # retention\n  artifact_retention_days: 30\n"

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)

      assert migrated ==
               "issues:\n  provider: memory\nledger: {} # retention\n  # Symphony: #{note} (TP-1201). The file as it was: #{@backup}.\n"

      assert {:ok, %{"ledger" => %{}, "issues" => %{"provider" => "memory"}}} = YamlElixir.read_from_string(migrated)
    end

    test "the only-key removal migrates beside a rename" do
      text = "pre_push_review:\n  enabled: true\nledger:\n  artifact_retention_days: 30\n"

      assert {:ok, migrated, [_rename, _removal]} = Migration.plan(text, @backup)
      assert {:ok, %{"code_review" => %{"enabled" => true}, "ledger" => %{}}} = YamlElixir.read_from_string(migrated)
    end

    test "a renamed block whose every key is dropped stays as an empty map" do
      text = "pre_push_review:\n  run_on: first_push\n  max_iterations: 2\n"

      assert {:ok, migrated, [_note]} = Migration.plan(text, @backup)
      assert {:ok, %{"code_review" => %{}}} = YamlElixir.read_from_string(migrated)
    end

    test "a block holding more after its colon is refused, naming the key" do
      assert Migration.plan("ledger: &l\n  artifact_retention_days: 30\n", @backup) ==
               {:error, {:not_migrated, [{"ledger.artifact_retention_days", 2}]}}
    end

    test "leaves a file with nothing to migrate as it is" do
      text = "issues:\n  provider: memory\n# pre_push_review:\nledger:\n  pre_push_review: looks like it but isn't\n"

      assert Migration.plan(text, @backup) == {:ok, text, []}
    end

    test "leaves what isn't a YAML map for the load to report" do
      assert Migration.plan("issues: [\n", @backup) == {:ok, "issues: [\n", []}
      assert Migration.plan("- a\n- b\n", @backup) == {:ok, "- a\n- b\n", []}
    end

    test "refuses a key that isn't on a line of its own, naming it" do
      assert Migration.plan("ledger: {artifact_retention_days: 3}\n", @backup) == {:error, {:not_migrated, [{"ledger.artifact_retention_days", 1}]}}

      assert {:error, {:not_migrated, [{"repositories[].agent.run_profiles.pre_push_review", 1}]}} =
               Migration.plan("repositories:\n  - {key: a, agent: {run_profiles: {pre_push_review: {model: b}}}}\n", @backup)

      assert {:error, {:not_migrated, [{"ledger.artifact_retention_days", nil}]}} =
               Migration.plan("{ledger: {artifact_retention_days: 3}}\n", @backup)
    end

    test "names only the key the rewrite couldn't move, and its line" do
      text = "pre_push_review:\n  enabled: true\nagent:\n  run_profiles: {pre_push_review: {effort: high}, qa: {effort: low}}\n"

      assert {:error, {:not_migrated, [{"agent.run_profiles.pre_push_review", 4}]} = reason} = Migration.plan(text, @backup)

      assert Migration.format_error(reason) ==
               "Lines it can't rewrite: 4 (`agent.run_profiles.pre_push_review`). " <>
                 "Write each of those keys as an indented block, on a line of its own"
    end

    test "a section that isn't a block is left alone" do
      text = "agent: nothing\nrepositories: none\nledger: 3\n"

      assert Migration.plan(text, @backup) == {:ok, text, []}
    end

    test "the old headroom share moves to Anthropic's reserve, keeping the file's comments" do
      text = """
      # My settings.
      execution:
        # Limits.
        usage_limit:
          auto_pause: true # stays
          headroom_utilization: 0.85 # leave room
        mcp:
          inherit: false
      """

      assert {:ok, migrated, [note]} = Migration.plan(text, @backup)
      assert note == "v0.0.1.998 moved `execution.usage_limit.headroom_utilization` to `execution.providers.anthropic.reserve` in your settings"

      assert migrated == """
             # My settings.
             execution:
               providers:
                 anthropic:
                   reserve: 0.85
               # Limits.
               usage_limit:
                 auto_pause: true # stays
                 # Symphony: #{note} (TP-1535). The file as it was: #{@backup}.
               mcp:
                 inherit: false
             """
    end

    test "a reserve already set stays, and a null headroom share moves nowhere" do
      set = """
      execution:
        providers:
          anthropic:
            reserve: 0.7
        usage_limit:
          auto_pause: true
          headroom_utilization: 0.9
      """

      assert {:ok, migrated, [note]} = Migration.plan(set, @backup)
      assert note =~ "your `execution.providers.anthropic.reserve` stays and the old key is gone"

      assert {:ok, %{"execution" => %{"providers" => %{"anthropic" => %{"reserve" => 0.7}}, "usage_limit" => %{"auto_pause" => true}}}} =
               YamlElixir.read_from_string(migrated)

      null = """
      execution:
        usage_limit:
          auto_pause: true
          headroom_utilization: null
      """

      assert {:ok, migrated, [_note]} = Migration.plan(null, @backup)
      assert {:ok, %{"execution" => %{"usage_limit" => %{"auto_pause" => true}} = execution}} = YamlElixir.read_from_string(migrated)
      refute Map.has_key?(execution, "providers")
    end

    test "a headroom share whose new key can't be written is refused, naming it and its line" do
      text = """
      execution:
        providers: {openai: {}}
        usage_limit:
          headroom_utilization: 0.9
      """

      assert {:error, {:not_migrated, [{"execution.usage_limit.headroom_utilization", 4}]}} = Migration.plan(text, @backup)
    end

    test "a rename of a scalar value keeps the value" do
      assert {:ok, migrated, [_note]} = Migration.plan("pre_push_review: 3\n", @backup)
      assert {:ok, %{"code_review" => 3}} = YamlElixir.read_from_string(migrated)
    end
  end

  describe "a previous release's live file" do
    @live Path.expand("../../fixtures/previous_release/symphony_live_config.yml", __DIR__)

    test "loads once its coding phases, active states, old QA machine settings and webhook relay are removed, keeping phases.qa, the terminal states and the QA target" do
      text = File.read!(@live)
      assert {:error, {:invalid_symphony_config, _refused}} = text |> YamlElixir.read_from_string!() |> SystemSchema.parse()

      assert {:ok, migrated, notes} = Migration.plan(text, @backup)
      assert length(notes) == 10
      assert @window_width_note in notes
      assert @relay_note in notes
      assert @active_states_note in notes
      assert @qa_machine_note in notes
      assert @android_note in notes
      assert @build_timeout_note in notes
      assert {:ok, %{} = document} = YamlElixir.read_from_string(migrated)
      assert Map.keys(document["phases"]) == ["qa"]
      assert Map.keys(document["issues"]["states"]) == ["terminal"]
      refute Map.has_key?(document["auto_review"], "worker_host")
      refute Map.has_key?(document["auto_review"], "android")
      assert Map.has_key?(document["auto_review"]["playbooks"], "macos_app")
      refute Map.has_key?(document["auto_review"]["playbooks"]["macos_app"], "build_timeout_ms")
      assert %{"window_width_pixels" => 2880, "window_height_pixels" => 1800} = document["auto_review"]["playbooks"]["macos_app"]
      assert document["github"]["webhooks"] == %{"secret" => "REDACTED", "enabled" => true}
      assert {:ok, _config} = SystemSchema.parse(document)
    end
  end

  describe "migrate_file/1" do
    test "rewrites the file, keeps its permissions and leaves it as it was beside it", %{root: root} do
      path = Path.join(root, "symphony.yml")
      content = "pre_push_review:\n  enabled: true\n"
      File.write!(path, content)
      File.chmod!(path, 0o640)

      assert {:ok, [note], backup} = Migration.migrate_file(path)

      assert backup == path <> ".before-v#{BuildInfo.current().version}"
      assert File.read!(backup) == content
      assert File.read!(path) =~ "# Symphony: #{note} (TP-1203). The file as it was: symphony.yml.before-v"
      assert File.read!(path) =~ "\ncode_review:\n  enabled: true\n"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o640
      assert Enum.sort(File.ls!(root)) == Enum.sort(["symphony.yml", Path.basename(backup)])

      assert Migration.migrate_file(path) == {:ok, [], nil}, "once: a migrated file has nothing left to move"
    end

    test "a previous release's file setting the force keys loses them and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
        concurrency:
          max_total: 4
          force_label: expedite
          forced_max: 1
          forced_stale_after_hours: 72
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      old = YamlElixir.read_from_file!(path)

      assert {:error, {:invalid_symphony_config, refused}} = SystemSchema.parse(old)
      assert refused =~ "execution.concurrency.force"

      assert {:ok, notes, _backup} = Migration.migrate_file(path)

      assert notes == [
               "v0.0.1.1068 removed `execution.concurrency.force_label` from your settings: a ticket with that label is dispatched like any other now",
               "v0.0.1.1068 removed `execution.concurrency.forced_max` from your settings: Symphony no longer forces tickets ahead of the queue",
               "v0.0.1.1068 removed `execution.concurrency.forced_stale_after_hours` from your settings: Symphony no longer forces tickets ahead of the queue"
             ]

      migrated = File.read!(path)
      assert migrated =~ "(TP-1611)"
      refute migrated =~ ~r/^\s*force/m

      document = YamlElixir.read_from_file!(path)
      assert document["execution"]["concurrency"] == %{"max_total" => 4}
      assert {:ok, _config} = SystemSchema.parse(document)
    end

    test "a previous release's file setting the finishing, state and epic lane limits loses them and then loads",
         %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
        concurrency:
          max_total: 4
          finishing_max: 2
          max_by_issue_state:
            todo: 1
            "In Progress": 3
          epic_lanes: 2
        limits:
          max_turns: 7
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      old = YamlElixir.read_from_file!(path)

      assert {:error, {:invalid_symphony_config, refused}} = SystemSchema.parse(old)
      assert refused =~ "execution.concurrency"

      assert {:ok, notes, _backup} = Migration.migrate_file(path)

      assert notes == [
               "v0.0.1.1072 removed `execution.concurrency.finishing_max` from your settings: a ticket keeps its slot through Merging, so landing takes no allowance of its own",
               "v0.0.1.1072 removed `execution.concurrency.max_by_issue_state` from your settings: a slot belongs to one ticket until it is done, whatever its state",
               "v0.0.1.1072 removed `execution.concurrency.epic_lanes` from your settings: spare slots go to the sub-tickets of started tickets first, with no lanes reserved"
             ]

      migrated = File.read!(path)
      assert migrated =~ "(TP-1616)"
      refute migrated =~ ~r/^\s*(finishing_max|max_by_issue_state|epic_lanes|todo|"In Progress"):/m

      document = YamlElixir.read_from_file!(path)
      assert document["execution"]["concurrency"] == %{"max_total" => 4}
      assert document["execution"]["limits"] == %{"max_turns" => 7}
      assert {:ok, _config} = SystemSchema.parse(document)
    end

    test "a previous release's file setting the plan approval's state, run profile and steps loses them and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
        states:
          active: [Todo, In Progress]
          plan_review: Plan Review
          epic_review: Epic Review
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
        breakdown: { effort: xhigh }
        landing: { effort: low }
      phases:
        breakdown:
          steps:
            - id: plan
              title: Write the plan
        qa:
          stepped: true
      repositories:
        - key: web
          workflow: WORKFLOW.md
          runs:
            breakdown:
              effort: high
            landing: { effort: medium }
      """)

      old = YamlElixir.read_from_file!(path)
      assert {:error, {:invalid_symphony_config, _refused}} = SystemSchema.parse(old)

      assert {:ok, notes, _backup} = Migration.migrate_file(path)

      assert Enum.sort(notes) ==
               Enum.sort([
                 "v0.0.1.1186 removed `issues.states.plan_review` from your settings: the Plan Review state is retired: the Conductor plans every ticket and nobody approves a plan",
                 "v0.0.1.1186 removed `runs.breakdown` from your settings: a ticket labelled plan is planned by the Conductor like any other, so no breakdown run starts",
                 "v0.0.1.1186 removed `repositories[].runs.breakdown` from your settings: a ticket labelled plan is planned by the Conductor like any other, so no breakdown run starts",
                 "v0.0.1.1186 removed `phases.breakdown` from your settings: a ticket labelled plan is planned by the Conductor like any other, so no breakdown run starts",
                 @active_states_note
               ])

      migrated = File.read!(path)
      # The comment left in the file names the change that removed the key.
      assert migrated =~ "no breakdown run starts (#1163). The file as it was: "
      refute migrated =~ ~r/^\s*(plan_review|breakdown):/m

      document = YamlElixir.read_from_file!(path)
      assert document["issues"]["states"] == %{"epic_review" => "Epic Review"}
      assert document["runs"]["landing"] == %{"effort" => "low"}
      assert document["phases"] == %{"qa" => %{"stepped" => true}}
      assert [%{"runs" => %{"landing" => %{"effort" => "medium"}}}] = document["repositories"]
      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "the coding kinds' phases are removed, phases.qa stays, and the file as it was is kept", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      phases:
        qa:
          stepped: true
        implementation:
          steps:
            - id: code
              title: Write the code
              mode: delegated
            - id: build
              title: Build
              mode: machine
              command:
                - {run: cd macos && make build, when: macos_changed}
              on_fail: code
        rework:
          steps:
            - {id: code, title: Write the code, mode: delegated}
        ci_fix:
          steps:
            - {id: fix, title: Fix, mode: delegated}
            - id: tests
              title: Tests
              mode: machine
              when: elixir_source_changed
              command: mix test
              on_fail: fix
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      original = File.read!(path)
      assert {:error, {:invalid_symphony_config, refused}} = path |> YamlElixir.read_from_file!() |> SystemSchema.parse()
      assert refused =~ "phases"

      assert {:ok, notes, backup} = Migration.migrate_file(path)

      assert Enum.sort(notes) ==
               Enum.sort(
                 for kind <- ~w(implementation rework ci_fix),
                     do: "v0.0.1.1223 removed `phases.#{kind}` from your settings: coding steps are central; commands come from the repo manifest"
               )

      assert File.read!(backup) == original
      migrated = File.read!(path)
      assert migrated =~ "commands come from the repo manifest (feat/remote-runs). The file as it was: "
      refute migrated =~ ~r/^\s*(implementation|rework|ci_fix):/m

      document = YamlElixir.read_from_file!(path)
      assert document["phases"] == %{"qa" => %{"stepped" => true}}
      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "the review-feedback phase, a coding kind's now, is removed and the file loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      phases:
        landing:
          steps:
            - {id: land, title: Land it, mode: delegated}
        review_feedback:
          steps:
            - {id: answer, title: Answer the comments, mode: delegated}
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:error, {:invalid_symphony_config, _refused}} = path |> YamlElixir.read_from_file!() |> SystemSchema.parse()

      assert {:ok, [note], _backup} = Migration.migrate_file(path)
      assert note =~ "removed `phases.review_feedback` from your settings: a review-feedback run writes code on a host"

      document = YamlElixir.read_from_file!(path)
      assert Map.keys(document["phases"]) == ["landing"]
      assert {:ok, _config} = SystemSchema.parse(document)
    end

    test "a concurrency block holding only the removed limits is left empty and loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
        concurrency:
          finishing_max: 2
          epic_lanes: 1
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:ok, [_finishing, _lanes], _backup} = Migration.migrate_file(path)

      document = YamlElixir.read_from_file!(path)
      assert document["execution"]["concurrency"] == %{}
      assert {:ok, _config} = SystemSchema.parse(document)
    end

    test "a previous release's file listing the active states loses them, with a note, and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
        states:
          active: [Todo, In Progress, Merging, Rework]
          terminal: [Done, Canceled]
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:error, {:invalid_symphony_config, message}} = path |> YamlElixir.read_from_file!() |> SystemSchema.parse()
      assert message =~ "issues.states"

      assert {:ok, [@active_states_note], backup} = Migration.migrate_file(path)
      assert File.read!(backup) =~ "active: [Todo, In Progress, Merging, Rework]"

      migrated = File.read!(path)
      assert migrated =~ "# Symphony: #{@active_states_note} (feat/remote-runs). The file as it was: "
      refute migrated =~ ~r/^\s*active:/m

      document = YamlElixir.read_from_file!(path)
      assert document["issues"]["states"] == %{"terminal" => ["Done", "Canceled"]}
      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "a previous release's file naming the old QA machine and Android emulator loses them, with a note, and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      auto_review:
        enabled: true
        worker_host: qa@qa-vm.local
        android:
          avd: Pixel_3a_API_34
          sdk_root: ~/Library/Android/sdk
        playbooks:
          android_app:
            build: ./gradlew :app:assembleDebug
            apk_path: app/build/outputs/apk/debug/app-debug.apk
            apk_paths: [app/build/outputs/apk/debug/app-debug.apk]
            application_ids: [com.example.app]
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:error, {:invalid_symphony_config, message}} = path |> YamlElixir.read_from_file!() |> SystemSchema.parse()
      assert message =~ "auto_review"

      assert {:ok, notes, backup} = Migration.migrate_file(path)
      assert [@qa_machine_note, @android_note | playbook_notes] = notes

      assert playbook_notes ==
               for(
                 key <- ~w(apk_path apk_paths application_ids),
                 do:
                   "v0.0.1.1223 removed `auto_review.playbooks.android_app.#{key}` from your settings: " <>
                     "Android QA runs on a host, where the repo manifest's product names the app"
               )

      assert File.read!(backup) =~ "worker_host: qa@qa-vm.local"

      document = YamlElixir.read_from_file!(path)
      assert document["auto_review"] == %{"enabled" => true, "playbooks" => %{"android_app" => %{"build" => "./gradlew :app:assembleDebug"}}}
      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "a previous release's file naming the Mac app QA host's tools and build timeout loses them, with a note, and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      auto_review:
        enabled: true
        playbooks:
          macos_app:
            build: make -C macos qa-app
            app: macos/build/Symphony.app
            requires: [go, pg_ctl]
            build_timeout_ms: 1200000
            window_width: 1440
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:ok, notes, backup} = Migration.migrate_file(path)
      assert notes == [@qa_host_tools_note, @build_timeout_note, @window_width_note]
      assert File.read!(backup) =~ "requires: [go, pg_ctl]"
      assert File.read!(backup) =~ "build_timeout_ms: 1200000"

      document = YamlElixir.read_from_file!(path)

      assert document["auto_review"]["playbooks"]["macos_app"] == %{
               "build" => "make -C macos qa-app",
               "app" => "macos/build/Symphony.app",
               "window_width_pixels" => 2880
             }

      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "a previous release's file naming the Mac app's server port and launch environment loses them, with a note, and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      auto_review:
        enabled: true
        playbooks:
          macos_app:
            build: make -C macos qa-app
            app: macos/build/Symphony.app
            dev_server_port: 8091
            launch_env:
              HUB_API_URL: "http://127.0.0.1:$SYMPHONY_VERIFICATION_PORT"
            window_width: 1440
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:ok, notes, backup} = Migration.migrate_file(path)
      assert notes == [@server_port_note, @launch_env_note, @window_width_note]
      assert File.read!(backup) =~ "dev_server_port: 8091"
      assert File.read!(backup) =~ "HUB_API_URL"

      document = YamlElixir.read_from_file!(path)

      assert document["auto_review"]["playbooks"]["macos_app"] == %{
               "build" => "make -C macos qa-app",
               "app" => "macos/build/Symphony.app",
               "window_width_pixels" => 2880
             }

      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "a previous release's file setting the server's `runs` rule loses it, keeps the server and then loads", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      verification:
        enabled: true
        dev_server:
          start_cmd: bin/server
          health_check_url: "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/health"
          runs: symphony_host  # on this host
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:ok, [@server_rule_note], backup} = Migration.migrate_file(path)
      assert File.read!(backup) =~ "runs: symphony_host"

      document = YamlElixir.read_from_file!(path)

      assert document["verification"]["dev_server"] == %{
               "start_cmd" => "bin/server",
               "health_check_url" => "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/health"
             }

      assert {:ok, _config} = SystemSchema.parse(document)
      assert Migration.migrate_file(path) == {:ok, [], nil}
    end

    test "a previous release's file with a retired `runs` rule loses the server before the table drops the rule", %{root: root} do
      path = Path.join(root, "symphony.yml")

      File.write!(path, """
      issues:
        provider: memory
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: { harness: codex, provider: openai, model: gpt-test }
      verification:
        dev_server:
          start_cmd: bin/server
          runs: live_qa_pass
      auto_review:
        playbooks:
          macos_app:
            dev_server_port: 8091
      repositories:
        - key: web
          workflow: WORKFLOW.md
      """)

      assert {:ok, [server_note, @server_port_note], _backup} = Migration.migrate_file(path)
      assert server_note =~ "removed `verification.dev_server`"

      document = YamlElixir.read_from_file!(path)
      refute Map.has_key?(document, "verification")
      assert {:ok, _config} = SystemSchema.parse(document)
    end

    test "writes nothing when nothing migrates or the file can't be read", %{root: root} do
      path = Path.join(root, "symphony.yml")

      assert Migration.migrate_file(path) == {:ok, [], nil}

      File.write!(path, "issues: {}\n")
      assert Migration.migrate_file(path) == {:ok, [], nil}
      assert File.ls!(root) == ["symphony.yml"]
    end

    test "says what stopped it and leaves the file", %{root: root} do
      path = Path.join(root, "symphony.yml")
      File.write!(path, "ledger: {artifact_retention_days: 3}\n")
      assert {:error, {:not_migrated, _keys}} = Migration.migrate_file(path)

      content = "pre_push_review:\n  enabled: true\n"
      File.write!(path, content)
      File.chmod!(root, 0o500)

      assert {:error, reason} = Migration.migrate_file(path)
      assert Migration.format_error(reason) =~ "couldn't write the migrated file: "
      assert File.read!(path) == content
    end
  end

  describe "migrated_copy/1" do
    test "writes a hidden sibling and leaves the file alone", %{root: root} do
      path = Path.join(root, "symphony.yml")
      content = "pre_push_review:\n  enabled: true\n"
      File.write!(path, content)

      assert {:ok, copy, [_note]} = Migration.migrated_copy(path)

      assert Path.dirname(copy) == root
      assert String.starts_with?(Path.basename(copy), ".symphony.yml.migrate-")
      assert File.read!(copy) =~ "\ncode_review:\n"
      assert File.read!(path) == content
    end

    test "has nothing to write when nothing migrates", %{root: root} do
      path = Path.join(root, "symphony.yml")
      File.write!(path, "issues: {}\n")

      assert Migration.migrated_copy(path) == {:ok, :unchanged}
    end

    test "says what stopped it", %{root: root} do
      path = Path.join(root, "symphony.yml")
      assert Migration.migrated_copy(path) == {:error, :enoent}

      File.write!(path, "pre_push_review:\n  enabled: true\n")
      File.chmod!(root, 0o500)
      assert {:error, reason} = Migration.migrated_copy(path)
      assert is_atom(reason)
    end
  end

  describe "refused_lines/2" do
    test "names each key the build can't read, with its line in the original", %{root: root} do
      original = Path.join(root, "symphony.yml")
      File.write!(original, "pre_push_review:\n  enabled: true\nissues: {}\ntracker:\n  kind: linear\nnonsense: 1\ndispatch: {max_concurrent: 2}\n")
      checked = Path.join(root, ".copy")
      File.write!(checked, "# a note\ncode_review:\n  enabled: true\nissues: {}\ntracker:\n  kind: linear\nnonsense: 1\ndispatch: {max_concurrent: 2}\n")

      assert Migration.refused_lines(checked, original) ==
               " Lines it can't read: `dispatch.max_concurrent`, 6 (`nonsense`), 4 (`tracker`)."
    end

    test "is empty when there is nothing to name", %{root: root} do
      path = Path.join(root, "symphony.yml")
      missing = Path.join(root, "missing.yml")

      assert Migration.refused_lines(missing, path) == ""

      File.write!(path, "issues: [\n")
      assert Migration.refused_lines(path, path) == ""

      File.write!(path, "issues: {}\n")
      assert Migration.refused_lines(path, missing) == ""
      assert Migration.refused_lines(path, path) == ""
    end
  end

  test "the table is printed for the release's version.json" do
    assert %{"key" => "pre_push_review", "to" => "code_review", "ticket" => "TP-1203", "release" => "0.0.1.691"} =
             Migration.migrations_json() |> Jason.decode!() |> hd()

    table = Jason.decode!(Migration.migrations_json())
    assert %{"key" => "ledger.artifact_retention_days", "to" => nil} = Enum.find(table, &(&1["key"] == "ledger.artifact_retention_days"))

    assert %{"to" => "execution.providers.anthropic.reserve", "ticket" => "TP-1535"} =
             Enum.find(table, &(&1["key"] == "execution.usage_limit.headroom_utilization"))
  end
end
