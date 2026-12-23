defmodule SymphonyElixir.CLITest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias SymphonyElixir.{CLI, Paths}
  alias SymphonyElixir.Infrastructure.Cloudflared

  @ack_flag "--i-understand-that-this-will-be-running-without-the-usual-guardrails"

  defp base_deps(overrides \\ %{}) do
    Map.merge(
      %{
        file_regular?: fn _path -> true end,
        init: fn _args -> {:ok, "Wrote symphony.yml"} end,
        set_symphony_file_path: fn _path -> :ok end,
        set_state_root: fn _path -> :ok end,
        set_state_root_from_env: fn -> :ok end,
        set_logs_root: fn _path -> :ok end,
        set_logs_root_from_env: fn -> :ok end,
        set_secrets_key_source_from_env: fn -> :ok end,
        set_server_host_override: fn _host -> :ok end,
        set_server_port_override: fn _port -> :ok end,
        ensure_all_started: fn -> {:ok, [:symphony_elixir]} end,
        run_one_shot: fn _identifier, _opts -> {:ok, %{}} end,
        control_url: fn -> "http://127.0.0.1:4000" end,
        run_dashboard: fn _url -> :ok end
      },
      overrides
    )
  end

  test "legacy acknowledgement flag is silently accepted for backward compatibility" do
    assert :ok = CLI.evaluate([@ack_flag], base_deps())
  end

  test "rejects unknown positional arguments" do
    assert {:error, message} = CLI.evaluate(["WORKFLOW.md"], base_deps())
    assert message =~ "Usage: symphony"
  end

  test "init subcommand skips runtime startup" do
    parent = self()

    deps =
      base_deps(%{
        init: fn args ->
          send(parent, {:init, args})
          {:ok, "Wrote /tmp/repo/symphony.yml"}
        end,
        file_regular?: fn _path ->
          send(parent, :file_checked)
          true
        end,
        ensure_all_started: fn ->
          send(parent, :started)
          {:ok, [:symphony_elixir]}
        end
      })

    output =
      capture_io(fn ->
        assert {:halt, 0} = CLI.evaluate(["init", "--force"], deps)
      end)

    assert output == "Wrote /tmp/repo/symphony.yml\n"
    assert_received {:init, ["--force"]}
    refute_received :file_checked
    refute_received :started
  end

  test "surfaces init errors verbatim without starting the runtime" do
    parent = self()

    deps =
      base_deps(%{
        init: fn _args -> {:error, "symphony.yml already exists"} end,
        ensure_all_started: fn ->
          send(parent, :started)
          {:ok, [:symphony_elixir]}
        end
      })

    assert {:error, "symphony.yml already exists"} = CLI.evaluate(["init"], deps)
    refute_received :started
  end

  test "runs one-shot mode with issue identifier and parsed options" do
    parent = self()

    deps =
      base_deps(%{
        run_one_shot: fn identifier, opts ->
          send(parent, {:run_one_shot, identifier, opts})
          {:ok, %{run_id: "run-1"}}
        end
      })

    assert {:halt, 0} = CLI.evaluate(["run", "ACME-3603", "--timeout", "30m", "--no-retry"], deps)
    assert_received {:run_one_shot, "ACME-3603", opts}
    assert opts[:timeout_ms] == 1_800_000
    assert opts[:no_retry] == true
  end

  test "one-shot mode maps failure, config, and timeout outcomes to documented exit codes" do
    assert {:error, _message, 1} =
             CLI.evaluate(
               ["run", "ACME-3603"],
               base_deps(%{run_one_shot: fn _identifier, _opts -> {:error, :boom} end})
             )

    assert {:error, _message, 2} =
             CLI.evaluate(
               ["run", "ACME-3603"],
               base_deps(%{run_one_shot: fn _identifier, _opts -> {:config_error, :bad_config} end})
             )

    assert {:halt, 124} =
             CLI.evaluate(
               ["run", "ACME-3603"],
               base_deps(%{run_one_shot: fn _identifier, _opts -> {:timeout, :timeout_exceeded} end})
             )
  end

  test "one-shot mode returns config error code for bad timeout syntax" do
    assert {:error, message, 2} = CLI.evaluate(["run", "ACME-3603", "--timeout", "later"], base_deps())
    assert message =~ "Invalid --timeout"
  end

  test "defaults to ./symphony.yml when --config is omitted" do
    parent = self()
    expected_path = Path.expand("symphony.yml")

    deps =
      base_deps(%{
        file_regular?: fn path ->
          send(parent, {:file_checked, path})
          true
        end,
        set_symphony_file_path: fn path ->
          send(parent, {:symphony_set, path})
          :ok
        end
      })

    assert :ok = CLI.evaluate([], deps)
    assert_received {:file_checked, ^expected_path}
    assert_received {:symphony_set, ^expected_path}
  end

  test "uses an explicit symphony config path override when provided" do
    parent = self()
    config_path = "tmp/custom/symphony.claude.yml"
    expanded_config_path = Path.expand(config_path)

    deps =
      base_deps(%{
        file_regular?: fn path ->
          send(parent, {:file_checked, path})
          path == expanded_config_path
        end,
        set_symphony_file_path: fn path ->
          send(parent, {:symphony_set, path})
          :ok
        end
      })

    assert :ok = CLI.evaluate(["--config", config_path], deps)
    assert_received {:file_checked, ^expanded_config_path}
    assert_received {:symphony_set, ^expanded_config_path}
  end

  test "returns not found when the symphony config does not exist" do
    deps = base_deps(%{file_regular?: fn _path -> false end})

    assert {:error, message} = CLI.evaluate(["--config", "missing.yml"], deps)
    assert message =~ "Symphony config file not found:"
  end

  test "returns not found when the default symphony.yml is missing" do
    deps = base_deps(%{file_regular?: fn _path -> false end})

    assert {:error, message} = CLI.evaluate([], deps)
    assert message =~ "Symphony config file not found:"
    assert message =~ "symphony.yml"
  end

  test "accepts --logs-root and passes an expanded root to runtime deps" do
    parent = self()

    deps =
      base_deps(%{
        set_logs_root: fn path ->
          send(parent, {:logs_root, path})
          :ok
        end
      })

    assert :ok = CLI.evaluate(["--logs-root", "tmp/custom-logs"], deps)
    assert_received {:logs_root, expanded_path}
    assert expanded_path == Path.expand("tmp/custom-logs")
  end

  test "accepts --state-root and passes an expanded root to runtime deps" do
    parent = self()

    deps =
      base_deps(%{
        set_state_root: fn path ->
          send(parent, {:state_root, path})
          :ok
        end
      })

    assert :ok = CLI.evaluate(["--state-root", "tmp/custom-state"], deps)
    assert_received {:state_root, expanded_path}
    assert expanded_path == Path.expand("tmp/custom-state")
  end

  test "accepts --qa-seed and passes the expanded seed directory to runtime deps" do
    parent = self()
    deps = base_deps(%{set_qa_seed_dir: fn dir -> send(parent, {:qa_seed, dir}) && :ok end})

    assert :ok = CLI.evaluate(["--qa-seed", "priv/qa_seed/symphony"], deps)
    assert_received {:qa_seed, dir}
    assert dir == Path.expand("priv/qa_seed/symphony")

    assert {:error, message} = CLI.evaluate(["--qa-seed", " "], deps)
    assert message =~ "[--qa-seed <dir>]"
  end

  test "configure and run read the secrets key source from the environment after the roots, and a bad one stops the boot" do
    parent = self()

    deps =
      base_deps(%{
        set_logs_root_from_env: fn ->
          send(parent, :logs_root_from_env)
          :ok
        end,
        set_secrets_key_source_from_env: fn ->
          send(parent, :secrets_key_source_from_env)
          :ok
        end
      })

    assert :ok = CLI.configure([], deps)
    assert_received :logs_root_from_env
    assert_received :secrets_key_source_from_env

    refused = base_deps(%{set_secrets_key_source_from_env: fn -> {:error, "SYMPHONY_SECRETS_KEY_SOURCE is \"vault\"; it takes keychain or file"} end})
    assert {:error, message} = CLI.configure([], refused)
    assert message =~ "keychain or file"
    assert {:error, ^message, 2} = CLI.evaluate(["run", "TP-1"], refused)
  end

  test "configure applies runtime inputs without starting the application" do
    parent = self()

    deps =
      base_deps(%{
        set_state_root: fn path ->
          send(parent, {:state_root, path})
          :ok
        end,
        ensure_all_started: fn ->
          send(parent, :started)
          {:ok, [:symphony_elixir]}
        end
      })

    assert :ok = CLI.configure(["--state-root", "tmp/configure-state"], deps)
    assert_received {:state_root, expanded_path}
    assert expanded_path == Path.expand("tmp/configure-state")
    refute_received :started
  end

  test "dashboard draws from the running Symphony's control URL without loading config" do
    parent = self()

    deps =
      base_deps(%{
        file_regular?: fn _path -> flunk("dashboard must not read symphony.yml") end,
        control_url: fn ->
          send(parent, :resolved_control_url)
          "http://127.0.0.1:4555/"
        end,
        run_dashboard: fn url_source ->
          send(parent, {:dashboard, url_source})
          :ok
        end
      })

    # Without --url the control URL is resolved on each poll, not once at startup.
    assert {:halt, 0} = CLI.evaluate(["dashboard"], deps)
    assert_received {:dashboard, url_source}
    refute_received :resolved_control_url
    assert url_source.() == "http://127.0.0.1:4555"
    assert_received :resolved_control_url
    assert url_source.() == "http://127.0.0.1:4555"
    assert_received :resolved_control_url

    assert {:halt, 0} = CLI.evaluate(["dashboard", "--url", "http://127.0.0.1:4777/"], deps)
    assert_received {:dashboard, url_source}
    assert url_source.() == "http://127.0.0.1:4777"
    refute_received :resolved_control_url
  end

  test "force is no longer a command: it is read as an unknown argument and nothing is called" do
    deps =
      base_deps(%{
        ensure_all_started: fn -> flunk("an unknown command must not start Symphony") end,
        control_url: fn -> flunk("an unknown command must not reach the control API") end
      })

    for args <- [["force", "MT-1"], ["force", "--clear", "MT-1"]] do
      assert {:error, message} = CLI.evaluate(args, deps)
      assert message =~ "Usage: symphony"
      refute message =~ "symphony force"
    end
  end

  test "report starts a report run on the period through the running Symphony and says how to read it" do
    parent = self()

    deps =
      base_deps(%{
        file_regular?: fn _path -> flunk("report must not read symphony.yml") end,
        start_report: fn from, to ->
          send(parent, {:report, from, to})
          {:ok, %{run_id: "report-1", events: 4, from: DateTime.to_iso8601(from), to: DateTime.to_iso8601(to), model: "claude-haiku-5-5"}}
        end
      })

    assert {{:halt, 0}, output} = evaluate_captured(deps, ["report", "--from", "2026-11-11T18:00:00Z", "--to", "2026-11-12T09:00:00Z"])

    assert output ==
             "Report run report-1 started on 4 notable events from 2026-11-11T18:00:00Z to 2026-11-12T09:00:00Z with claude-haiku-5-5; " <>
               "GET /api/v1/reports lists the report once it is published\n"

    assert_received {:report, ~U[2026-11-11 18:00:00Z], ~U[2026-11-12 09:00:00Z]}

    assert {{:halt, 0}, _output} = evaluate_captured(deps, ["report", "--from", "2 hours ago"])
    assert_received {:report, from, to}
    assert DateTime.diff(to, from) == 7_200
  end

  test "report explains a period it can't read, one with nothing to cite and a Symphony it can't reach" do
    usage = "Usage: symphony report --from <time> [--to <time>] (an ISO 8601 time, now, today or yesterday with an hour such as 18:00, or 2 hours ago)"
    deps = base_deps(%{control_url: fn -> "http://127.0.0.1:4555" end, start_report: fn _from, _to -> Process.get(:report_result) end})

    for args <- [["report"], ["report", "--from", "now", "extra"], ["report", "--since", "now"]] do
      assert {:error, message} = CLI.evaluate(args, deps)
      assert String.ends_with?(message, usage), inspect(args)
    end

    assert {:error, "--from \"soon\" is not a time" <> _rest} = CLI.evaluate(["report", "--from", "soon"], deps)

    for {result, message} <- [
          {{:error, :no_events}, "No notable event happened in that period, so there is nothing to report."},
          {{:error, {:invalid_request, %{"error" => %{"message" => "No notable event happened in that period, so there is nothing to report."}}}},
           "No notable event happened in that period, so there is nothing to report."},
          {{:error, :control_token_unavailable}, "No control token: start Symphony first, or set SYMPHONY_CONTROL_TOKEN to the token in <state-root>/control_token"},
          {{:error, {:unauthorized, %{}}}, "The running Symphony rejected the control token; check SYMPHONY_CONTROL_TOKEN"},
          {{:error, {:connection_failed, :econnrefused}}, "Could not reach Symphony at http://127.0.0.1:4555; is it running?"},
          {{:error, {:http_status, 409, %{"error" => %{"message" => "A report is already running"}}}}, "A report is already running"},
          {{:error, {:http_status, 500, "boom"}}, ~s(Could not start a report: {:http_status, 500, "boom"})},
          {:unavailable, "Symphony's orchestrator is unavailable; try again once it has started"}
        ] do
      Process.put(:report_result, result)
      assert {{:error, ^message}, ""} = evaluate_captured(deps, ["report", "--from", "yesterday"])
    end
  end

  describe "host ssh" do
    setup context do
      folder = Path.join(System.tmp_dir!(), "host-ssh-cli-#{System.unique_integer([:positive])}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf(folder) end)
      key_file = Path.join(folder, "id_ed25519")
      File.write!(key_file, "")
      connection = %{session_id: "ssh_1", address: "192.168.64.5", user: "symphony-operator", host_key: "ssh-ed25519 AAAA", key_file: key_file}
      parent = self()

      deps =
        base_deps(%{
          file_regular?: fn _path -> flunk("host ssh must not read symphony.yml") end,
          host_ssh_handoff_folder: fn -> folder end,
          person: fn -> "tony" end,
          start_operator_session: fn host, command, person, limit ->
            send(parent, {:started, host, command, person})
            if limit, do: send(parent, {:time_limit, limit})
            Map.get(context, :answer, {:ok, connection})
          end,
          finish_operator_session: fn session_id, status ->
            send(parent, {:ended, session_id, status})
            {:ok, %{ok: true}}
          end
        })

      %{folder: folder, connection: connection, deps: deps}
    end

    test "screenshot runs the agent's own command and keeps the picture in the file, a new one by default", %{deps: deps, folder: folder} do
      assert {:halt, 0} = CLI.evaluate(["host", "screenshot", "lab", Path.join(folder, "desk.png")], deps)
      assert_received {:started, "lab", "test -e /opt/symphony/screenshots-approved || " <> _run, "tony"}
      assert File.read!(Path.join(folder, "ssh.sh")) =~ "'#{folder}/desk.png'"

      assert CLI.evaluate(["host", "screenshot", "lab", folder], deps) == {:error, "#{folder} is a folder: name the picture's file"}
      refute_received {:started, _host, _command, _person}

      assert {:halt, 0} = CLI.evaluate(["host", "screenshot", "lab"], deps)
      assert File.read!(Path.join(folder, "ssh.sh")) =~ ~r|'#{Regex.escape(File.cwd!())}/symphony-screenshot-\d{4}-\d\d-\d\d-\d{6}\.png'|
    end

    test "records the start, then hands ssh to the launcher, and its end once ssh ended", %{folder: folder, deps: deps} do
      assert {{:halt, 0}, ""} = evaluate_captured(deps, ["host", "ssh", "symphony-host", "--", "sudo", "-n", "id", "-u"])
      assert_received {:started, "symphony-host", "sudo -n id -u", "tony"}
      assert File.read!(Path.join(folder, "ssh.sh")) =~ "'sudo -n id -u'"
      assert File.read!(Path.join(folder, "session")) == "ssh_1\n"
      refute_received {:ended, _session_id, _status}

      assert {{:halt, 0}, ""} = evaluate_captured(deps, ["host", "ssh", "symphony-host"])
      assert_received {:started, "symphony-host", nil, "tony"}

      assert {{:halt, 0}, ""} = evaluate_captured(deps, ["host", "ssh-ended", "ssh_1", "7"])
      assert_received {:ended, "ssh_1", 7}
    end

    @tag answer: {:ok, %{carried: true, session_id: "ssh_2", host_id: "hst_1", name: "pc", time_limit_seconds: 1_800}}
    test "a Linux host's command is handed to the launcher to carry, with the time limit given", %{folder: folder, deps: deps} do
      platform = Cloudflared.platform()
      binary = Path.join(folder, "symphony-agent-#{platform}")
      configured = Application.get_env(:symphony_elixir, :host_agent)
      Application.put_env(:symphony_elixir, :host_agent, Keyword.put(configured || [], :binary_dir, folder))

      on_exit(fn ->
        if configured,
          do: Application.put_env(:symphony_elixir, :host_agent, configured),
          else: Application.delete_env(:symphony_elixir, :host_agent)
      end)

      # A build without the agent ends the session it started, saying what is missing.
      assert {:error, missing, 255} = CLI.evaluate(["host", "ssh", "pc", "--", "id"], deps)
      assert missing =~ "holds no host agent for #{platform}"
      assert_received {:ended, "ssh_2", 255}
      assert_received {:started, "pc", "id", "tony"}
      File.write!(binary, "")

      assert {:halt, 0} = CLI.evaluate(["host", "ssh", "pc", "--timeout", "45m", "--", "docker", "ps"], deps)
      assert_received {:started, "pc", "docker ps", "tony"}
      assert_received {:time_limit, 2_700}
      assert File.read!(Path.join(folder, "session")) == "ssh_2\n"
      assert File.read!(Path.join(folder, "ssh.sh")) == "exec '#{binary}' 'carry-host-command' '#{folder}/session.json'\n"
      assert %{"control_url" => "http://127.0.0.1:4000", "session_id" => "ssh_2", "token_file" => token_file} = folder |> Path.join("session.json") |> File.read!() |> Jason.decode!()
      assert token_file == Paths.control_token_file()

      for {text, seconds} <- [{"90", 90}, {"90s", 90}, {"2h", 7_200}] do
        assert {:halt, 0} = CLI.evaluate(["host", "ssh", "pc", "--timeout", text, "--", "id"], deps)
        assert_received {:time_limit, ^seconds}
      end

      for text <- ["0", "-1", "1d", "soon"] do
        assert {:error, refusal} = CLI.evaluate(["host", "ssh", "pc", "--timeout", text, "--", "id"], deps)
        assert refusal =~ "#{text} is no time limit"
      end
    end

    test "a refusal is Symphony's sentence, and nothing is handed to the launcher", %{folder: folder, deps: deps} do
      for {answer, message} <- [
            {{:error, {:invalid_request, %{"error" => %{"message" => "lab is being recreated: try again once it reports."}}}}, "lab is being recreated: try again once it reports."},
            {{:error, {:connection_failed, :econnrefused}}, "Could not reach Symphony at http://127.0.0.1:4000; is it running?"},
            {{:error, {:http_status, 500, "boom"}}, ~s(Could not open the session: {:http_status, 500, "boom"})},
            {:unavailable, "Symphony is unavailable; try again once it has started"}
          ] do
        refusing = %{deps | start_operator_session: fn _host, _command, _person, _limit -> answer end}
        assert CLI.evaluate(["host", "ssh", "lab"], refusing) == {:error, message}
        refute File.exists?(Path.join(folder, "session"))
      end
    end

    test "a session ssh never opened is ended on the ledger", %{connection: connection, deps: deps} do
      File.rm!(connection.key_file)
      assert {:error, "Symphony's SSH key is not at " <> _rest, 255} = CLI.evaluate(["host", "ssh", "symphony-host"], deps)
      assert_received {:ended, "ssh_1", 255}

      failing = %{deps | finish_operator_session: fn _session_id, _status -> :unavailable end}
      assert {:error, message, 255} = CLI.evaluate(["host", "ssh", "symphony-host"], failing)
      assert message =~ "\nThe end of this session was not recorded. Symphony is unavailable"
    end

    test "without the launcher nothing is recorded, and other words get the usage, with its warning", %{deps: deps} do
      assert {:error, "symphony host ssh runs from the packaged symphony" <> _rest} = CLI.evaluate(["host", "ssh", "lab"], %{deps | host_ssh_handoff_folder: fn -> nil end})

      for args <- [
            [],
            ["screenshot"],
            ["screenshot", "--help"],
            ["screenshot", "lab", "a.png", "b.png"],
            ["ssh"],
            ["ssh", "--help"],
            ["ssh", "lab", "id"],
            ["ssh", "lab", "--"],
            ["ssh-ended", "ssh_1", "x"]
          ] do
        assert {:error, "Usage: symphony host ssh <host name or id> [--timeout 45m] [-- command...]\n       symphony host screenshot <host name or id> [file.png]\n" <> rest} =
                 CLI.evaluate(["host" | args], deps)

        assert rest =~ "the command's text are recorded: put no secret in the command."
      end

      refute_received {:started, _host, _command, _person}
    end

    test "vm shell hands the launcher the agent's carrier of the VM's live session; vm run is host ssh's command", %{folder: folder, deps: deps} do
      platform = Cloudflared.platform()
      binary = Path.join(folder, "symphony-agent-#{platform}")
      configured = Application.get_env(:symphony_elixir, :host_agent)
      Application.put_env(:symphony_elixir, :host_agent, Keyword.put(configured || [], :binary_dir, folder))

      on_exit(fn ->
        if configured,
          do: Application.put_env(:symphony_elixir, :host_agent, configured),
          else: Application.delete_env(:symphony_elixir, :host_agent)
      end)

      assert {:error, missing} = CLI.evaluate(["vm", "shell", "linux-1"], deps)
      assert missing =~ "holds no host agent for #{platform}"
      File.write!(binary, "")

      assert {:halt, 0} = CLI.evaluate(["vm", "shell", "linux-1"], deps)
      assert File.read!(Path.join(folder, "vm-session")) == "linux-1\n"
      assert File.read!(Path.join(folder, "ssh.sh")) == "exec '#{binary}' 'carry-vm-session' '#{folder}/session.json'\n"

      assert %{"control_url" => "http://127.0.0.1:4000", "vm" => "linux-1", "person" => "tony", "token_file" => token_file} =
               folder |> Path.join("session.json") |> File.read!() |> Jason.decode!()

      assert token_file == Paths.control_token_file()
      # Symphony records the session itself: nothing is started here.
      refute_received {:started, _host, _command, _person}

      assert {:error, "symphony vm shell runs from the packaged symphony" <> _rest} = CLI.evaluate(["vm", "shell", "linux-1"], %{deps | host_ssh_handoff_folder: fn -> nil end})

      assert {:halt, 0} = CLI.evaluate(["vm", "run", "symphony-host", "--", "uptime"], deps)
      assert_received {:started, "symphony-host", "uptime", "tony"}

      for args <- [[], ["shell"], ["shell", "--help"], ["run", "lab"], ["run", "lab", "--"], ["ls"]] do
        assert {:error, "Usage: symphony vm shell <VM name or id, or a ticket with a run going>\n" <> _rest} = CLI.evaluate(["vm" | args], deps)
      end
    end
  end

  test "openrouter-stub serves the stub and prints how to point a QA run at it" do
    test = self()
    deps = base_deps(%{start_openrouter_stub: fn port -> send(test, {:stub_port, port}) && {:ok, 4100} end})

    output = capture_io(fn -> assert :serve = CLI.evaluate(["openrouter-stub"], deps) end)
    assert_received {:stub_port, 0}
    assert output =~ "OpenRouter QA stub listening on http://127.0.0.1:4100/api"
    assert output =~ "Valid key: sk-or-v1-symphony-qa-stub"
    assert output =~ "symphony-qa/reasoning-tools, symphony-qa/tools-only, symphony-qa/no-tools"
    assert output =~ ~s(export SYMPHONY_BAR_QA_ROOT="$TMPDIR/qa-root" SYMPHONY_QA_OPENROUTER_URL=http://127.0.0.1:4100/api)

    capture_io(fn -> assert :serve = CLI.evaluate(["openrouter-stub", "--port", "4100"], deps) end)
    assert_received {:stub_port, 4100}
  end

  test "openrouter-stub reports bad arguments and a stub that can't start" do
    usage = "Usage: symphony openrouter-stub [--port <port>]"

    for args <- [["--port", "nope"], ["--port", "70000"], ["extra"], ["--host", "0.0.0.0"]] do
      assert {:error, ^usage} = CLI.evaluate(["openrouter-stub" | args], base_deps())
    end

    deps = base_deps(%{start_openrouter_stub: fn _port -> {:error, :eacces} end})
    assert {:error, "Could not start the OpenRouter QA stub: :eacces"} = CLI.evaluate(["openrouter-stub", "--port", "80"], deps)
  end

  test "openrouter-stub names a port that is already in use, in one line" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    message = "Could not start the OpenRouter QA stub: port #{port} is already in use"

    log = capture_log(fn -> assert {:error, ^message} = CLI.evaluate(["openrouter-stub", "--port", "#{port}"]) end)
    refute log =~ "already in use"
    assert capture_io(:stderr, fn -> assert CLI.finish({:error, message}) == 1 end) == message <> "\n"

    :gen_tcp.close(socket)
  end

  test "dashboard rejects unknown arguments with its usage" do
    assert {:error, "Usage: symphony dashboard [--url <control-url>]"} =
             CLI.evaluate(["dashboard", "--port", "4000"], base_deps())

    assert {:error, "Usage: symphony dashboard" <> _} = CLI.evaluate(["dashboard", "extra"], base_deps())
  end

  test "maybe_configure_packaged_runtime is a no-op outside a packaged build" do
    assert :ok = CLI.maybe_configure_packaged_runtime()
  end

  test "packaged_args reads the launcher's plain arguments only inside a packaged build" do
    assert CLI.packaged_args(nil, [~c"--help"]) == :not_packaged
    assert CLI.packaged_args("", [~c"--help"]) == :not_packaged

    # SYMPHONY_RELEASE_ROOT, set by rel/overlays/bin/symphony-app.
    assert CLI.packaged_args("/Applications/Symphony.app/Contents/Resources/symphony-release", [~c"check", ~c"--config", ~c"s y.yml"]) ==
             ["check", "--config", "s y.yml"]
  end

  test "reads root env overrides before applying flag overrides" do
    parent = self()

    deps =
      base_deps(%{
        set_state_root_from_env: fn ->
          send(parent, :state_root_from_env)
          :ok
        end,
        set_logs_root_from_env: fn ->
          send(parent, :logs_root_from_env)
          :ok
        end,
        set_state_root: fn path ->
          send(parent, {:state_root, path})
          :ok
        end,
        set_logs_root: fn path ->
          send(parent, {:logs_root, path})
          :ok
        end
      })

    assert :ok =
             CLI.evaluate(
               ["--state-root", "tmp/custom-state", "--logs-root", "tmp/custom-logs"],
               deps
             )

    assert_receive :state_root_from_env
    assert_receive :logs_root_from_env
    assert_receive {:state_root, state_root}
    assert_receive {:logs_root, logs_root}
    assert state_root == Path.expand("tmp/custom-state")
    assert logs_root == Path.expand("tmp/custom-logs")
  end

  test "accepts --host and passes it to runtime deps" do
    parent = self()

    deps =
      base_deps(%{
        set_server_host_override: fn host ->
          send(parent, {:host, host})
          :ok
        end
      })

    assert :ok = CLI.evaluate(["--host", "0.0.0.0"], deps)
    assert_received {:host, "0.0.0.0"}
  end

  test "rejects --host unix: with an empty socket path and exits non-zero naming it" do
    deps = base_deps(%{set_server_host_override: fn host -> flunk("unexpected host override #{inspect(host)}") end})

    assert {:error, message} = CLI.evaluate(["--host", "unix:"], deps)
    assert message =~ ~s(the socket path in host "unix:" is empty)
    assert capture_io(:stderr, fn -> assert CLI.finish({:error, message}) == 1 end) == message <> "\n"
  end

  test "returns startup error when app cannot start" do
    deps = base_deps(%{ensure_all_started: fn -> {:error, :boom} end})

    assert {:error, message} = CLI.evaluate([], deps)
    assert message =~ "Failed to start Symphony"
    assert message =~ ":boom"
  end

  test "prints the message of an exception raised while the app starts" do
    exit = {:EXIT, {%ArgumentError{message: "Could not clone repo web"}, []}}
    reason = {:symphony_elixir, {:bad_return, {{SymphonyElixir.Application, :start, [:normal, []]}, exit}}}

    deps = base_deps(%{ensure_all_started: fn -> {:error, reason} end})

    assert CLI.evaluate([], deps) == {:error, "Failed to start Symphony: Could not clone repo web"}
  end

  test "returns ok when symphony.yml exists and the app starts" do
    assert :ok = CLI.evaluate([], base_deps())
  end

  test "workflow preview renders the prompt to stdout" do
    path = Path.join(System.tmp_dir!(), "cli_preview_#{System.unique_integer([:positive])}.md")
    File.write!(path, "---\nprompts: {}\n---\nYou are working on `{{ issue.identifier }}`\n")
    on_exit(fn -> File.rm_rf(path) end)

    output =
      capture_io(fn ->
        assert {:halt, 0} = CLI.evaluate(["workflow", "preview", "--file", path], base_deps())
      end)

    assert output =~ "Symphony runtime context:"
    assert output =~ "You are working on `ABC-123`"
  end

  test "workflow preview forwards the repo key" do
    path = Path.join(System.tmp_dir!(), "cli_preview_#{System.unique_integer([:positive])}.md")
    File.write!(path, "---\nprompts: {}\n---\nrepo={{ repo_key }}\n")
    on_exit(fn -> File.rm_rf(path) end)

    output =
      capture_io(fn ->
        assert {:halt, 0} =
                 CLI.evaluate(["workflow", "preview", "--file", path, "--repo", "api"], base_deps())
      end)

    assert output =~ "repo=api"
  end

  test "workflow preview reports a friendly error for a missing file" do
    assert {:error, message} =
             CLI.evaluate(["workflow", "preview", "--file", "/no/such.md"], base_deps())

    assert message =~ "/no/such.md"
    assert message =~ "no such file or directory"
  end

  test "workflow without a known subcommand returns a usage hint, not a service start" do
    assert {:error, message} = CLI.evaluate(["workflow"], base_deps())
    assert message =~ "symphony workflow preview"

    assert {:error, message} = CLI.evaluate(["workflow", "bogus"], base_deps())
    assert message =~ "symphony workflow preview"
  end

  defp evaluate_captured(deps, args) do
    parent = self()
    output = capture_io(fn -> send(parent, {:result, CLI.evaluate(args, deps)}) end)
    assert_received {:result, result}
    {result, output}
  end
end
