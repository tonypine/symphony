import Config

config :logger, :default_formatter,
  metadata: [
    :issue_id,
    :issue_identifier,
    :session_id,
    :age_ms,
    :orchestrator_mailbox_len,
    :orchestrator_alive?,
    :existing_owner,
    :self
  ]

config :phoenix, :json_library, Jason

config :symphony_elixir, SymphonyElixirWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  # The API is JSON only: an error renders as JSON whatever the request accepts. An HTML error view
  # needs Phoenix.HTML, which the release does not ship (TP-1323).
  render_errors: [
    formats: [json: SymphonyElixirWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: SymphonyElixir.PubSub,
  secret_key_base: String.duplicate("s", 64),
  server: false

if config_env() == :test do
  config :symphony_elixir,
    symphony_file_path: Path.expand("../test/fixtures/runtime/symphony.yml", __DIR__),
    # Include the OS pid: System.unique_integer/1 is only unique within one VM,
    # so concurrent `mix test` runs sharing TMPDIR would otherwise collide on
    # the same Mnesia run store directory (RunStore startup timeouts and
    # :no_such_log aborts when one run's after_suite removes the shared dir).
    state_root: Path.join(System.tmp_dir!(), "symphony-elixir-test-state-#{System.pid()}-#{System.unique_integer([:positive])}"),
    logs_root: Path.join(System.tmp_dir!(), "symphony-elixir-test-logs-#{System.pid()}-#{System.unique_integer([:positive])}"),
    run_store_dir: Path.join(System.tmp_dir!(), "symphony-elixir-test-run-store-#{System.pid()}-#{System.unique_integer([:positive])}"),
    # The run store asks the disk for no flush after a write: the test stores are temp folders, and
    # the flushes of several test processes at once queue on the one disk. A test of the flush
    # itself turns it back on.
    run_store_sync_log: false,
    # An app environment's records of the apps it started (`SymphonyElixir.Runner.AppEnvironment`)
    # go to a temp folder of the test run, never the home's.
    app_environment_records_dir: Path.join(System.tmp_dir!(), "symphony-elixir-test-app-environments-#{System.pid()}-#{System.unique_integer([:positive])}"),
    # The infrastructure secret store's key is held in memory in tests, never in the Keychain
    # (`SymphonyElixir.Infrastructure.Secrets.Store`). Set here: `mix test` boots the app, which
    # starts the store and reads its key, before the helper runs.
    infrastructure_secrets: [key_source: SymphonyElixir.Infrastructure.Secrets.MemoryKey],
    # Every request of an infrastructure driver (`SymphonyElixir.Infrastructure.Drivers.Driver`)
    # goes to the plug a test stubs under this name, answering from the driver's recorded fixture:
    # no test reaches a real provider or uses a real key.
    infrastructure_drivers: [req_options: [plug: {Req.Test, SymphonyElixir.Infrastructure.Drivers.Driver}]],
    # The download of cloudflared (`SymphonyElixir.Infrastructure.Cloudflared`) goes to the plug a
    # test stubs under this name: no test downloads it from GitHub.
    cloudflared: [req_options: [plug: {Req.Test, SymphonyElixir.Infrastructure.Cloudflared}]],
    # No test installs the agent's own Python for the sessions it starts
    # (`SymphonyElixir.AgentPython`); its own tests do, from a stand-in archive.
    agent_python: false,
    # The agent channel's address an enrolment's cloud-init carries: fixed in tests, so no test asks
    # this machine's Tailscale (`SymphonyElixir.Infrastructure.AgentUrl`). No HTTPS listener for
    # hosts binds a port in tests (`SymphonyElixir.Infrastructure.HostsListener`); its tests start one.
    host_agent: [url: "https://symphony.test/agent", tls_port: false],
    # No host agent is built in tests, whatever release build is on this machine's disk
    # (`SymphonyElixir.Infrastructure.AgentBinary`): a test that needs one writes its own.
    agent_build_dirs: [Path.join(System.tmp_dir!(), "symphony-elixir-test-no-agent-builds")],
    # A git fetch that fails on `cannot lock ref` is retried at once in tests.
    repo_fetch_retry_delay_ms: 0,
    # The app starts no config file watcher in tests: a watcher per folder bloats the host's file
    # events daemon (TP-1603). A test of the watcher starts one on its own temp folder.
    config_watch: false,
    # The orchestrator's boot starts the ticket events backfill, and the pause backfill after it, in
    # a task; in tests it would race the events and the state payload a test asserts, so it runs only
    # where a test starts it (`TicketEvents.Backfill.start/1`). Set here, not in `test_helper.exs`:
    # `mix test` boots the app before the helper runs.
    # Tests never start the real claude CLI to read Anthropic's plan usage, the app's boot read
    # included: the stand-in answers as a CLI with no plan login. Set here, not in
    # `test_helper.exs`: `mix test` boots the app, whose orchestrator reads at boot, before the
    # helper runs. A test that needs another answer passes `:request_fun` or stubs this.
    claude_code_usage_request: &SymphonyElixir.ClaudeCode.Usage.signed_out_request/3,
    ticket_events_backfill: false,
    # The boot's backfill of tickets parked before parks asked a question
    # (`SymphonyElixir.IdlePark.Backfill`) runs in a task too, and would write questions under the
    # tests of the store; it runs where a test starts it.
    park_backfill: false,
    # The boot's close of runs left without an end (`SymphonyElixir.TicketEvents.RunEnds`) would
    # write `run.ended` into the runs a suite records and asserts; its own test turns it on.
    close_unended_runs: false,
    # The pause projector (`SymphonyElixir.Pauses.Projector`) writes the labels and the Decisions
    # section in place of the holds and the decision store. Its tests and the ones that prove its
    # gates turn it on; off here, the suites of the holds and the decisions keep their own writes.
    pause_projector: false,
    # A ticket's situation event (`SymphonyElixir.Situation.Recorder`) would join the events each
    # suite asserts; its own test starts it.
    situation_recorder: false,
    # The report scheduler (`SymphonyElixir.Reports.Scheduler`) would start report runs over the
    # events each suite writes; its own test starts it.
    report_scheduler: false,
    # Symphony's build of a runner it does not hold (`SymphonyElixir.Infrastructure.RunnerBuild`)
    # would run the real `scripts/build-runner.sh` from the checkout the tests run in; off here, the
    # dispatch gate reads the runner as one this build carries none of. Its own tests start it with
    # a fake checkout.
    runner_build: false,
    # This Mac's own machine (`SymphonyElixir.Infrastructure.ThisMac`) would enrol the Mac the tests
    # run on and load its agent's launchd job; off here. Its own tests call it with fakes.
    # No test watches the network of the machine it runs on (`SymphonyElixir.Infrastructure.NetworkWatch`).
    network_watch: false,
    this_mac: false,
    # The GitHub jobs' runners (`SymphonyElixir.GitHubRunners`) would ask the machine's own `gh` about a test's
    # repositories, and also after a test restarts the application; off here. Its tests start their own, with a stand-in
    # for GitHub.
    github_runners: false,
    # The orchestrator's check of CI on an epic's base branch before dispatch
    # (`SymphonyElixir.EpicReview.MainCi`) would read the checkout's GitHub repository with `gh`; in
    # tests it reads none, so no epic waits, unless a test gives it its own options.
    main_ci_opts: [github_repo: nil]

  # No test reaches the network: every Req request goes through the guard, which lets 127.0.0.1 and
  # localhost through and raises `SymphonyElixir.OutboundConnectionInTestError` for any other host. A test
  # that stubs its requests (`plug:`, its own `adapter:`) replaces it.
  config :req, default_options: [adapter: SymphonyElixir.OutboundGuard]

  # The secrets the config resolves (`issues.linear.api_key` and the `$NAME` references, with
  # `LINEAR_API_KEY` and `LINEAR_ASSIGNEE` as fallbacks) come from the test, never from the shell
  # that runs `mix test`: they are cleared before the app boots, so a key the developer exported is
  # invisible to the suite and to every process it starts. A test that wants one sets it itself.
  for name <- ~w(LINEAR_API_KEY LINEAR_ASSIGNEE OPENROUTER_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY
                 GH_TOKEN GITHUB_TOKEN SLACK_WEBHOOK_URL SLACK_BOT_TOKEN WEBHOOK_URL),
      do: System.delete_env(name)
end
