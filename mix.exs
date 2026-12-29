defmodule SymphonyElixir.MixProject do
  use Mix.Project

  @version "0.0.1"

  def project do
    [
      app: :symphony_elixir,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      # `mix cover.changed` runs these whenever the file changes: its tests reach the schema's
      # modules through `Config` without naming them, and the groomed prompts' tests build a prompt
      # under the `PromptBuilder` alias of `test/support/test_support.exs`.
      cover_changed: [
        covering_tests: %{
          # What a template's error names is read in the workflow preview's tests.
          "lib/symphony_elixir/prompt_builder.ex" => ["test/symphony_elixir/groomed_prompts_test.exs", "test/symphony_elixir/workflow_preview_test.exs"],
          # The commands they refuse and the files a stopped run reached are read through the test runner.
          "lib/symphony_elixir/test_runner/jest.ex" => ["test/symphony_elixir/test_runner_test.exs", "test/symphony_elixir/test_runner/test_commands_test.exs"],
          "lib/symphony_elixir/test_runner/vitest.ex" => ["test/symphony_elixir/test_runner_test.exs", "test/symphony_elixir/test_runner/test_commands_test.exs"],
          # The plan usage it answers is asked for by Claude Code's own usage read.
          "lib/symphony_elixir/open_router/stub.ex" => ["test/symphony_elixir/claude_code/usage_test.exs"],
          # The first prompt of a ticket Symphony holds no record of is built in the agent runner's workspace tests.
          "lib/symphony_elixir/first_turn_prompt.ex" => ["test/symphony_elixir/core_agent_runner_workspace_test.exs"],
          # The changed answers a run starts with (record_corrections/3) are recorded in the agent runner's tests.
          "lib/symphony_elixir/phase_steps.ex" => ["test/symphony_elixir/agent_runner_test.exs"],
          # A run's end is decided in the tests of the runs that end: the agent runner's, and a finished run's.
          "lib/symphony_elixir/run_end.ex" => [
            "test/symphony_elixir/agent_runner_test.exs",
            "test/symphony_elixir/remote_runs/finished_run_test.exs",
            "test/symphony_elixir/remote_runs/finished_run_rework_test.exs"
          ],
          # The steps that prove the push check (check_steps/0) are read by the runner's walk.
          "lib/symphony_elixir/remote_runs/git_endpoint.ex" => ["test/symphony_elixir/runner/walk_test.exs"],
          # A host with no VM of its own, and a machine's settings before it has one, are read through the API; a
          # replace's own recreate in the replace's tests, and a size sent to a host with no VM in the placement's.
          "lib/symphony_elixir/infrastructure/host_vm.ex" => [
            "test/symphony_elixir_web/infrastructure_api_test.exs",
            "test/symphony_elixir/infrastructure/vm_limits_test.exs",
            "test/symphony_elixir/infrastructure/host_vm_replace_test.exs",
            "test/symphony_elixir/remote_runs/placement_test.exs"
          ],
          # The end of a commit's CI reaches the published images through the webhooks' ingest.
          "lib/symphony_elixir/infrastructure/published_images.ex" => ["test/symphony_elixir/pr_watch/ingest_test.exs"],
          # The Runs tab's read, with the orchestrator's own snapshot and the job waits, is asked through the API.
          "lib/symphony_elixir/infrastructure/run_records.ex" => ["test/symphony_elixir_web/infrastructure_api_test.exs"],
          # Whether a branch still owes a pull request is asked by the ticket ledger's tool, and a repository's CI by
          # the tools of a session with no checkout.
          "lib/symphony_elixir/agent_tools/github.ex" => [
            "test/symphony_elixir/agent_tools/ticket_ledger_test.exs",
            "test/symphony_elixir/agent_tools/ticket_repo_test.exs",
            "test/symphony_elixir/dynamic_tool_test.exs"
          ],
          # The stepped QA pass (walk/1, HostAgent) runs in the walk's tests, which reach it without naming it.
          "lib/symphony_elixir/runner/qa_steps.ex" => ["test/symphony_elixir/runner/walk_test.exs"],
          # A host VM's steps and the Director's host actions read in the ticket's history from the host VM tests.
          "lib/symphony_elixir/ticket_events/summary.ex" => [
            "test/symphony_elixir/infrastructure/host_vms_test.exs",
            "test/symphony_elixir/infrastructure/host_vm_test.exs",
            "test/symphony_elixir_web/infrastructure_api_test.exs"
          ],
          # A pass's close as the host answers it (settled_as/2, unchecked/2) runs in the UI sessions' tests, and a file
          # refused for a secret in it in the run's secrets' tests.
          "lib/symphony_elixir/runner/ui_tools.ex" => [
            "test/symphony_elixir/runner/ui_sessions_test.exs",
            "test/symphony_elixir/runner/run_secrets_test.exs"
          ],
          # The blocks of a pass's faults are read through its end, which names them by their cause.
          "lib/symphony_elixir/remote_runs/host_faults.ex" => [
            "test/symphony_elixir/remote_runs/qa_pass_test.exs",
            "test/symphony_elixir/remote_runs/qa_pass_verdicts_test.exs"
          ],
          # What a host runs is rendered for its manifest, which the deploys', moves' and take-overs' tests read.
          "lib/symphony_elixir/infrastructure/host_projects.ex" => [
            "test/symphony_elixir/infrastructure/environment_move_test.exs",
            "test/symphony_elixir/infrastructure/deploys_test.exs",
            "test/symphony_elixir/infrastructure/adoption_test.exs",
            "test/symphony_elixir/infrastructure/agent_channel_test.exs",
            "test/symphony_elixir/infrastructure_test.exs"
          ],
          # What a hand-off says of a proof that does not hold is read in the tests of the hand-off's own hold.
          "lib/symphony_elixir/ticket_journey.ex" => ["test/symphony_elixir/checks_hold_test.exs"],
          # A steer a host never took is recorded where the run's API hears of it.
          "lib/symphony_elixir/conductor/steer.ex" => ["test/symphony_elixir_web/run_api_test.exs"],
          # GitHub's report on a waiting run is decided from the watcher's ingest, which its tests drive.
          "lib/symphony_elixir/remote_runs/finished_run.ex" => ["test/symphony_elixir/pr_watch/ingest_test.exs"],
          # The code step's hold on failed tests runs in the run_tests tool's own tests.
          "lib/symphony_elixir/agent_tools/ticket_ledger.ex" => ["test/symphony_elixir/agent_tools/run_tests_test.exs"],
          # The map's findings are read when a run pushes its branch, which the GitHub tools' tests drive.
          "lib/symphony_elixir/repo_manifest.ex" => ["test/symphony_elixir/agent_tools_github_test.exs"],
          # A host whose machine can't be sent its VM's size after a run ended is read through the run's report, and the
          # manifest a ticket's run would go by through the services tool.
          "lib/symphony_elixir/remote_runs/dispatcher.ex" => [
            "test/symphony_elixir/remote_runs/report_test.exs",
            "test/symphony_elixir/agent_tools/services_test.exs"
          ],
          "lib/symphony_elixir/config/schema.ex" => [
            "test/symphony_elixir/agent_tools_linear_test.exs",
            "test/symphony_elixir/claude_code/app_server_test.exs",
            "test/symphony_elixir/cli_check_test.exs",
            "test/symphony_elixir/config/embed_dependencies_test.exs",
            "test/symphony_elixir/config/required_fields_test.exs",
            "test/symphony_elixir/config_settings_test.exs",
            "test/symphony_elixir/config_split_test.exs",
            "test/symphony_elixir/core_agent_runner_turns_test.exs",
            "test/symphony_elixir/core_agent_runner_workspace_test.exs",
            "test/symphony_elixir/core_orchestrator_test.exs",
            "test/symphony_elixir/core_test.exs",
            "test/symphony_elixir/dispatch_config_test.exs",
            "test/symphony_elixir/dynamic_tool_test.exs",
            "test/symphony_elixir/learnings_config_test.exs",
            "test/symphony_elixir/ledger_config_test.exs",
            "test/symphony_elixir/linear_client_candidates_test.exs",
            "test/symphony_elixir/linear_webhooks_config_test.exs",
            "test/symphony_elixir/qa_agent/playbook_settings_test.exs",
            "test/symphony_elixir/qa_agent_test.exs",
            "test/symphony_elixir/qa_mode_contract_test.exs",
            "test/symphony_elixir/qa_policy_test.exs",
            "test/symphony_elixir/quality_gate_config_test.exs",
            "test/symphony_elixir/repository_run_profiles_test.exs",
            "test/symphony_elixir/review_agent_config_test.exs",
            "test/symphony_elixir/run_profiles_config_test.exs",
            "test/symphony_elixir/state_machine_test.exs",
            "test/symphony_elixir/state_provisioning_test.exs",
            "test/symphony_elixir/sub_issue_wait_test.exs",
            "test/symphony_elixir/ticket_priority_filter_test.exs",
            "test/symphony_elixir/workspace_hooks_test.exs",
            "test/symphony_elixir/workspace_remote_test.exs",
            "test/symphony_elixir/workspace_remote_worktree_reuse_test.exs",
            "test/symphony_elixir/workspace_remote_worktree_test.exs",
            "test/symphony_elixir/workspace_worktree_branches_test.exs",
            "test/symphony_elixir/workspace_worktree_test.exs"
          ]
        }
      ],
      test_coverage: [
        tool: cover_tool(),
        summary: [
          threshold: 100
        ],
        ignore_modules: [
          SymphonyElixir.Config,
          SymphonyElixir.Config.Cache,
          SymphonyElixir.Config.RepoWorkflowSchema,
          SymphonyElixir.Config.Schema,
          SymphonyElixir.Config.SystemSchema,
          SymphonyElixir.Config.SystemSchema.Repo,
          SymphonyElixir.ControlClient,
          SymphonyElixir.GitHub.PullRequest,
          SymphonyElixir.Linear.Client,
          SymphonyElixir.Notifications,
          SymphonyElixir.Notifications.Channels.Slack,
          SymphonyElixir.Notifications.Channels.Webhook,
          SymphonyElixir.Notifications.Event,
          SymphonyElixir.Notifications.Notifier,
          SymphonyElixir.Repo.Supervisor,
          SymphonyElixir.SpecsCheck,
          SymphonyElixir.ChangedCoverage.Runner,
          SymphonyElixir.OneShot,
          SymphonyElixir.Orchestrator,
          SymphonyElixir.Orchestrator.State,
          SymphonyElixir.CiPoller,
          SymphonyElixir.PrReviewPoller,
          SymphonyElixir.McpServer,
          SymphonyElixir.Quality,
          SymphonyElixir.QualityGate.Anthropic,
          SymphonyElixir.QualityGate.OpenAI,
          SymphonyElixir.Reports.Anthropic,
          SymphonyElixir.Learnings.Reflection,
          SymphonyElixir.Learnings.Store,
          SymphonyElixir.RunStore,
          SymphonyElixir.AgentRunner,
          SymphonyElixir.ReviewAgent,
          SymphonyElixir.AuditLog,
          SymphonyElixir.ReviewAgent.Context,
          SymphonyElixir.Verification,
          SymphonyElixir.Verification.DevServer,
          SymphonyElixir.Verification.PortPool,
          SymphonyElixir.CLI,
          SymphonyElixir.ClaudeCode.AppServer,
          # Moved out of ClaudeCode.AppServer unchanged, with its untested branches.
          SymphonyElixir.Harnesses.EventStream,
          SymphonyElixir.Harnesses.ToolSession,
          SymphonyElixir.Codex.AppServer,
          SymphonyElixir.Codex.DynamicTool,
          SymphonyElixir.Codex.MessageHumanizer,
          SymphonyElixir.HttpServer,
          SymphonyElixir.StatusDashboard,
          SymphonyElixir.StatusDashboard.Renderer,
          SymphonyElixir.TerminalDashboard.Terminal,
          SymphonyElixir.LeftoverProcesses.Table,
          SymphonyElixir.LogFile,
          SymphonyElixir.Workflow,
          SymphonyElixir.WorkflowStore,
          SymphonyElixir.Workspace,
          SymphonyElixirWeb.AuditController,
          SymphonyElixirWeb.Endpoint,
          SymphonyElixirWeb.ErrorHTML,
          SymphonyElixirWeb.ErrorJSON,
          SymphonyElixirWeb.ControlApiController,
          SymphonyElixirWeb.ObservabilityApiController,
          SymphonyElixirWeb.Presenter,
          SymphonyElixirWeb.Router,
          SymphonyElixirWeb.Router.Helpers,
          Mix.Tasks.Symphony.Pause,
          Mix.Tasks.Symphony.Init,
          Mix.Tasks.Symphony.Audit,
          Mix.Tasks.Symphony.Resume,
          Mix.Tasks.Symphony.Stop,
          SymphonyElixir.Init,
          SymphonyElixir.AgentTools.Linear,
          SymphonyElixir.AgentTools.Linear.CommentRegistry
        ]
      ],
      test_ignore_filters: [
        "test/support/agent_runner_progress_support.exs",
        "test/support/bare_tool_names.exs",
        "test/support/fake_adapter.exs",
        "test/support/heavy_steps_agent.exs",
        "test/support/png_fixture.exs",
        "test/support/pr_watch_support.exs",
        "test/support/qa_verification_support.exs",
        "test/support/review_trace.exs",
        "test/support/snapshot_support.exs",
        "test/support/store_pass_services.exs",
        "test/support/test_support.exs",
        "test/support/ui_adapter_conformance.exs",
        "test/support/ui_adapter_window_checks.exs",
        "test/support/ui_tools_exercise.exs",
        "test/support/workspace_test_support.exs"
      ],
      dialyzer: [
        plt_add_apps: [:mix, :mnesia, :tools],
        # A Symphony agent's sandbox can't write the host's MIX_HOME, where Dialyxir keeps its
        # core PLTs by default, so an agent keeps them in its cache folder.
        plt_core_path: System.get_env("SYMPHONY_AGENT_CACHE_DIR")
      ],
      escript: escript(),
      releases: releases(),
      aliases: aliases(),
      deps: deps()
    ]
  end

  # A `mix test --cover` process that `mix cover.changed` starts names the modules it checks in
  # `SYMPHONY_COVER_MODULES`, and cover-compiles only those; any other run uses Mix's own tool.
  defp cover_tool do
    if System.get_env("SYMPHONY_COVER_MODULES"), do: SymphonyElixir.ChangedCoverage.Runner, else: Mix.Tasks.Test.Coverage
  end

  # `mix cover.changed` runs the tests with --cover, and `mix ui_adapters.conformance` runs the
  # conformance suite, so both need the test build.
  def cli do
    [preferred_envs: ["cover.changed": :test, "ui_adapters.conformance": :test, "ui_places.check": :test]]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {SymphonyElixir.Application, []},
      # `:xmerl` reads the JUnit XML reports of `run_tests` (`SymphonyElixir.TestRunner.JUnitReport`).
      extra_applications: [:logger, :xmerl],
      included_applications: [:mnesia],
      env: [build: build_env()]
    ]
  end

  # The release workflow sets these when it builds the binary, so the running app knows the
  # commit it was built from (see `SymphonyElixir.BuildInfo`). A build from a checkout has none.
  # The runner tree its remote runs run is `SYMPHONY_RUNNER_TREE` (`scripts/build-runner.sh` sets
  # it, building from an export with no git history), else the tree of `SYMPHONY_BUILD_SHA`. The run
  # image's tree is that of `images/run` at `SYMPHONY_BUILD_SHA` (`SymphonyElixir.BuildInfo.run_image_tree/0`).
  defp build_env do
    sha = System.get_env("SYMPHONY_BUILD_SHA")

    [
      sha: sha,
      repo: System.get_env("SYMPHONY_BUILD_REPO"),
      number: System.get_env("SYMPHONY_BUILD_NUMBER"),
      runner_tree: System.get_env("SYMPHONY_RUNNER_TREE") || tree_of(sha),
      run_image_tree: run_image_tree(sha),
      adapter_trees: adapter_trees(sha)
    ]
  end

  # The tree of each UI adapter's folder (`adapters/<name>`, not `_template`) at `sha`: the tree its
  # artifact is published under (`SymphonyElixir.BuildInfo.adapter_tree/1`).
  defp adapter_trees(sha) when is_binary(sha) and sha != "" do
    for name <- File.ls!("adapters"),
        not String.starts_with?(name, "_"),
        tree = folder_tree(sha, "adapters/" <> name),
        into: %{},
        do: {name, tree}
  rescue
    _no_git_or_folder -> %{}
  end

  defp adapter_trees(_sha), do: %{}

  defp run_image_tree(sha) when is_binary(sha) and sha != "" do
    folder_tree(sha, "images/run")
  rescue
    _no_git -> nil
  end

  defp run_image_tree(_sha), do: nil

  defp folder_tree(sha, path) do
    with {line, 0} <- System.cmd("git", ["ls-tree", "-d", sha, "--", path], stderr_to_stdout: true),
         [_mode, "tree", tree, ^path] <- String.split(line) do
      tree
    else
      _no_tree -> nil
    end
  end

  defp tree_of(sha) when is_binary(sha) and sha != "" do
    case System.cmd("git", ["rev-parse", "--verify", "--quiet", sha <> "^{tree}"], stderr_to_stdout: true) do
      {tree, 0} -> String.trim(tree)
      _no_tree -> nil
    end
  rescue
    _no_git -> nil
  end

  defp tree_of(_sha), do: nil

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:bandit, "~> 1.12"},
      {:phoenix, "~> 1.8.15"},
      {:req, "~> 0.7.4"},
      {:jason, "~> 1.4"},
      {:file_system, "~> 1.1"},
      {:yaml_elixir, "~> 2.13"},
      {:ex_json_schema, "~> 0.10"},
      {:solid, "~> 1.3"},
      {:ecto, "~> 3.14"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get"],
      build: ["escript.build"],
      "audit.run_store": ["cmd elixir scripts/audit_run_store_repo_key.exs"],
      # `test.coverage` fails on a table of percentages; `coverage.missing` then names the uncovered lines.
      "test.coverage": ["test.coverage", "coverage.missing"],
      lint: ["specs.check", "audit.run_store", "settings.ui_coverage", "credo --strict"],
      # Compiling prunes OTP apps the project doesn't depend on from the code path, and Dialyxir looks
      # `plt_add_apps` up there, so `:tools` (`:cover`, for `mix cover.changed`) goes back first.
      dialyzer: ["compile", fn _args -> Mix.ensure_application!(:tools) end, "dialyzer"]
    ]
  end

  defp escript do
    [
      app: nil,
      main_module: SymphonyElixir.CLI,
      name: "symphony",
      path: "bin/symphony"
    ]
  end

  defp releases do
    [
      symphony: [
        version: release_version(),
        include_executables_for: [:unix],
        applications: [
          symphony_elixir: :permanent
        ],
        steps: [:assemble, &prune_release/1]
      ],
      # The runner of a remote run (`SymphonyElixir.Runner`), started in its sandbox by
      # `bin/symphony_runner` (`rel/runner/overlays`). Symphony's application is only loaded, so its
      # tree (orchestrator, Linear, web endpoint, run store) never starts; the runner starts its
      # own (`SymphonyElixir.Runner.Application`). It reads no runtime config: everything comes in
      # its spec and environment.
      runner: [
        version: release_version(),
        include_erts: true,
        include_executables_for: [:unix],
        applications: [
          symphony_elixir: :load,
          logger: :permanent,
          jason: :permanent,
          req: :permanent
        ],
        rel_templates_path: "rel/runner",
        runtime_config_path: false,
        steps: [:assemble, &prune_release/1]
      ]
    ]
  end

  # Files the assembled release never uses at runtime, removed so Symphony.app's
  # zip stays small: ERTS's developer tools, OpenSSL's test engine, JavaScript
  # source maps, and the priv/ assets that are read only at compile time
  # (date_time_parser embeds its tzdata) or by mix generators (Phoenix's
  # templates and JavaScript).
  @release_bin_unused ~w(ct_run dialyzer dyn_erl erl_call erlc escript run_erl to_erl typer yielding_c_fun)
  @release_lib_unused ~w(
    crypto-*/priv/lib/otp_test_engine.so
    date_time_parser-*/priv
    phoenix-*/priv
    */priv/**/*.map
  )

  defp prune_release(%Mix.Release{path: path} = release) do
    bins = for name <- @release_bin_unused, do: Path.join([path, "erts-*", "bin", name])
    libs = for pattern <- @release_lib_unused, do: Path.join([path, "lib", pattern])
    Enum.each(bins ++ libs, fn pattern -> pattern |> Path.wildcard() |> Enum.each(&File.rm_rf!/1) end)
    release
  end

  # Each packaged build gets its own release version, the build number as a
  # semver pre-release (0.0.1-42), so its `releases/<vsn>/` boot files, and the
  # BEAM started from them, tell one build from another (the update e2e test
  # relies on it).
  defp release_version do
    case System.get_env("SYMPHONY_BUILD_NUMBER", "") do
      "" -> @version
      build -> "#{@version}-#{build}"
    end
  end
end
