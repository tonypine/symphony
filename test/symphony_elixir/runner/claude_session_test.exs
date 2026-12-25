defmodule SymphonyElixir.Runner.ClaudeSessionTest do
  # It changes the process environment (PATH, a credential, the run token) and Symphony's config path,
  # and stops Symphony's application, which a sandbox does not run.
  use ExUnit.Case, async: false

  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.{AgentProcesses, Config, Workflow}
  alias SymphonyElixir.Runner.{Mcp, ReportBuffer}
  alias SymphonyElixir.TestSupport

  @credential "RUNNER_SESSION_TEST_CREDENTIAL"
  @fake_credential "fake-credential-not-a-real-token"
  @fake_run_token "fake-run-token-not-a-real-token"

  setup do
    root = Path.join(System.tmp_dir!(), "runner-claude-session-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    bin = Path.join(root, "bin")
    File.mkdir_p!(workspace)
    File.mkdir_p!(bin)

    # A stub `claude`: it notes what it was started with, never a value, and answers one turn.
    claude = Path.join(bin, "claude")

    File.write!(claude, """
    #!/bin/sh
    out="#{root}/launched.txt"
    if [ "$#{@credential}" = "#{@fake_credential}" ]; then echo "credential: given" > "$out"; else echo "credential: missing" > "$out"; fi
    if [ -n "$SYMPHONY_RUN_TOKEN" ]; then echo "run token: seen" >> "$out"; else echo "run token: stripped" >> "$out"; fi
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-runner","cwd":"/tmp","tools":[],"mcp_servers":[],"model":"claude-opus-4-5","permissionMode":"default","apiKeySource":"env"}'
    printf '%s\\n' '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-runner","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
    """)

    File.chmod!(claude, 0o755)

    previous = Map.new(["PATH", @credential, "SYMPHONY_RUN_TOKEN"], &{&1, System.get_env(&1)})
    previous_config_path = Application.get_env(:symphony_elixir, :symphony_file_path)

    System.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    System.put_env(@credential, @fake_credential)
    System.put_env("SYMPHONY_RUN_TOKEN", @fake_run_token)
    # A sandbox has no Symphony application and no Symphony config, whose reading fails. The
    # application stops first: its orchestrator reads the config on a timer, and without one it
    # crashes and takes the application down, which ends every agent it tracks, this `claude` too.
    # What tracks the agents there is the runner's own (`SymphonyElixir.Runner.Application`).
    _stopped = Application.stop(:symphony_elixir)
    start_supervised!({AgentProcesses, ledger_path: Path.join(root, "agent_processes.json")})
    :ok = Workflow.set_symphony_file_path(Path.join(root, "no-symphony.yml"))

    buffer = :"claude_session_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer}, id: buffer)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      if previous_config_path,
        do: Workflow.set_symphony_file_path(previous_config_path),
        else: Workflow.clear_symphony_file_path()

      TestSupport.ensure_symphony_started!()
      File.rm_rf(root)
    end)

    %{root: root, workspace: workspace, buffer: buffer}
  end

  test "the runner's Claude session starts and launches the CLI without Symphony's config, with the spec's credential and no run token", ctx do
    assert_raise ArgumentError, fn -> Config.settings!() end

    spec = %{
      "run_id" => "run-1",
      "kind" => "implementation",
      "ticket" => %{"issue_id" => "issue-1", "repo_key" => "symphony"},
      "repo" => %{"base_branch" => "main"},
      "credentials" => [@credential]
    }

    options = Mcp.session_options(spec, "code", report_buffer: ctx.buffer)

    assert {:ok, session} = AppServer.start_session(ctx.workspace, options)

    try do
      refute inspect(session) =~ @fake_credential
      issue = %{id: "issue-1", identifier: "SY-9"}
      assert {:ok, _turn} = AppServer.run_turn(session, "Do the step.", issue, run_id: "run-1", settings: options[:settings])
    after
      AppServer.stop_session(session)
    end

    assert File.read!(Path.join(ctx.root, "launched.txt")) == "credential: given\nrun token: stripped\n"
  end

  # SY-31: a host run's settings denied every protected path, so a grant never let its agent edit one.
  test "the runner's Claude session lets the agent edit the protected paths the ticket's grants unlock, and no other", ctx do
    File.mkdir_p!(Path.join(ctx.workspace, ".github/workflows"))
    File.write!(Path.join(ctx.workspace, ".github/workflows/backend-ci.yml"), "on: push\n")
    spec = %{"run_id" => "run-1", "kind" => "ci_fix", "ticket" => %{"issue_id" => "issue-1", "repo_key" => "symphony"}, "repo" => %{"base_branch" => "main"}}
    grant = %{id: "q-1:.github/workflows/backend-ci.yml", decision: "D1", path: ".github/workflows/backend-ci.yml", answer: "Allow"}

    denied = fn grants ->
      options = Mcp.session_options(spec, "fix", report_buffer: ctx.buffer, path_unlocks: grants)
      {:ok, session} = AppServer.start_session(ctx.workspace, options)

      try do
        session.settings_path |> File.read!() |> Jason.decode!() |> get_in(["permissions", "deny"]) |> Enum.join("\n")
      after
        AppServer.stop_session(session)
      end
    end

    assert denied.([]) =~ "Edit(./.github)\n"
    unlocked = denied.([grant])
    refute unlocked =~ "Edit(./.github)\n"
    refute unlocked =~ "backend-ci.yml"
    assert unlocked =~ "Edit(./WORKFLOW.md)"
  end
end
