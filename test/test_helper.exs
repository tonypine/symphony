# ExUnit's 100 ms default for `assert_receive` misses messages that come after real work (a task,
# file I/O, a GenServer's hooks) on a loaded CI runner. A passing assertion returns as soon as its
# message arrives, so the longer default only delays a failing one. It says nothing of how fast the
# product is: 20 ms of work takes over a second once 400 processes share the cores.
# `refute_receive` keeps 100 ms: it waits out its whole window on every pass.
ExUnit.start(assert_receive_timeout: 15_000)

# Each test process has a temp folder of its own, removed at exit: `System.unique_integer/1` counts
# the same in every VM, so the names tests make from it repeat across the processes
# `mix cover.changed` and `scripts/test-parts.sh` run at once, and one would delete another's repo.
# The OS pid tells them apart, and the name is short for the Unix sockets made under it.
# What must outlive the run (the evidence CI reads after it) goes in the folder it was started with.
Application.put_env(:symphony_elixir, :kept_tmp_dir, System.tmp_dir!())
own_tmp_dir = Path.join(System.tmp_dir!(), "t#{System.pid()}")

# A run that was killed leaves its folder, with the read-only folders the product makes in it (a
# ticket's files), and the OS gives its pid to a later one: what is left is made writable, then removed.
remove_own_tmp_dir = fn ->
  if File.dir?(own_tmp_dir), do: System.cmd("chmod", ["-R", "u+w", own_tmp_dir], stderr_to_stdout: true)
  File.rm_rf(own_tmp_dir)
end

{:ok, _removed} = remove_own_tmp_dir.()
File.mkdir_p!(own_tmp_dir)
System.put_env("TMPDIR", own_tmp_dir)

Code.require_file("support/app_failures.exs", __DIR__)
SymphonyElixir.AppFailures.keep()
Code.require_file("support/snapshot_support.exs", __DIR__)
Code.require_file("support/test_support.exs", __DIR__)
Code.require_file("support/saved_environments.exs", __DIR__)
Code.require_file("support/workspace_test_support.exs", __DIR__)
Code.require_file("support/pr_watch_support.exs", __DIR__)
Code.require_file("support/pr_watch_parity.exs", __DIR__)
Code.require_file("support/png_fixture.exs", __DIR__)
Code.require_file("support/free_port.exs", __DIR__)
Code.require_file("support/bare_tool_names.exs", __DIR__)
Code.require_file("support/review_trace.exs", __DIR__)
Code.require_file("support/store_pass_services.exs", __DIR__)
Code.require_file("support/host_dispatch_double.exs", __DIR__)
Code.require_file("support/qa_map.exs", __DIR__)
Code.require_file("support/qa_verification_support.exs", __DIR__)
Code.require_file("support/agent_runner_progress_support.exs", __DIR__)
Code.require_file("support/fake_tailscale.exs", __DIR__)
Code.require_file("support/fake_adapter.exs", __DIR__)
Code.require_file("support/heavy_steps_agent.exs", __DIR__)
Code.require_file("support/playwright_run.exs", __DIR__)
Code.require_file("support/deploy_world.exs", __DIR__)
Code.require_file("support/ui_adapter_conformance.exs", __DIR__)
Code.require_file("support/ui_adapter_window_checks.exs", __DIR__)
Code.require_file("support/ui_tools_exercise.exs", __DIR__)

System.put_env(
  "SYMPHONY_SECRET_KEY_BASE",
  System.get_env("SYMPHONY_SECRET_KEY_BASE", String.duplicate("s", 64))
)

# Include the OS pid so concurrent `mix test` runs sharing TMPDIR cannot
# collide on the same suite-global directories (unique_integer/1 sequences are
# nearly identical across separate VM boots).
audit_dir = Path.join(System.tmp_dir!(), "symphony-elixir-test-audit-#{System.pid()}-#{System.unique_integer([:positive])}")
state_root = Path.join(System.tmp_dir!(), "symphony-elixir-test-state-#{System.pid()}-#{System.unique_integer([:positive])}")
logs_root = Path.join(System.tmp_dir!(), "symphony-elixir-test-logs-#{System.pid()}-#{System.unique_integer([:positive])}")
run_store_dir = Application.fetch_env!(:symphony_elixir, :run_store_dir)
# Agent runs and dev servers make their temp folders here, removed at exit, so the ones failed
# runs keep don't stay behind. Its name is short, and it is in `/tmp` where that is writable
# (not macOS's long `/var/folders/...` TMPDIR), so a dev server's unix socket in it still fits
# the 104-byte `sun_path` limit; sandboxed agent runs, which can't write `/tmp`, have a short
# TMPDIR of their own.
agent_run_tmp_root =
  ["/tmp", System.tmp_dir!()]
  |> Enum.map(&Path.join(&1, "st-#{System.pid()}"))
  |> Enum.find(&(File.mkdir_p(&1) == :ok))

Application.put_env(:symphony_elixir, :agent_run_tmp_bases, [agent_run_tmp_root])
Application.put_env(:symphony_elixir, :state_root, state_root)
Application.put_env(:symphony_elixir, :logs_root, logs_root)
Application.put_env(:symphony_elixir, :audit_log_dir, audit_dir)

# Agents launched in tests keep their tool caches here, seeded from host caches that don't
# exist, so a test never writes the operator's cache folder or copies their Hex packages.
agent_cache_dir = Path.join(System.tmp_dir!(), "symphony-elixir-test-agent-cache-#{System.pid()}-#{System.unique_integer([:positive])}")

Application.put_env(:symphony_elixir, :agent_caches,
  root: Path.join(agent_cache_dir, "agent"),
  host_hex_home: Path.join(agent_cache_dir, "host-hex"),
  host_elixir_make_cache: Path.join(agent_cache_dir, "host-elixir-make")
)

# Agents launched in tests name no list of certificate authorities, on macOS as on Linux; a test
# that is about it gives its own.
Application.put_env(:symphony_elixir, :agent_root_certificates, list_command: nil)

# Verification dev servers in tests start through a stand-in for `sandbox-exec` that drops the
# profile and runs the command, so they also start on Linux and inside the agent sandbox, where
# Seatbelt can't nest. The `:seatbelt` tests use the real one, and only run where it works; the
# `sandbox-ci` workflow runs them on a macOS runner.
fake_sandbox_exec = Path.join(agent_run_tmp_root, "fake-sandbox-exec")
File.write!(fake_sandbox_exec, "#!/bin/sh\n# Drops `-p <profile>` and runs the command unsandboxed.\nshift 2\nexec \"$@\"\n")
File.chmod!(fake_sandbox_exec, 0o755)

Application.put_env(:symphony_elixir, :verification_dev_server_sandbox,
  os_type: {:unix, :darwin},
  executable: fake_sandbox_exec,
  check_confinement: false
)

with true <- File.exists?("/usr/bin/sandbox-exec"),
     {_output, 0} <- System.cmd("/usr/bin/sandbox-exec", ["-p", "(version 1)(allow default)", "/usr/bin/true"], stderr_to_stdout: true) do
  :ok
else
  _unavailable -> ExUnit.configure(exclude: [:seatbelt | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# The `:bwrap` tests run the Linux sandbox for real, where bwrap can make its namespaces.
with bwrap when is_binary(bwrap) <- System.find_executable("bwrap"),
     socat when is_binary(socat) <- System.find_executable("socat"),
     {_output, 0} <-
       System.cmd(bwrap, ~w(--die-with-parent --unshare-all --ro-bind / / --dev /dev --proc /proc /bin/sh -c :), stderr_to_stdout: true) do
  :ok
else
  _unavailable -> ExUnit.configure(exclude: [:bwrap | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# The `:unix_socket` tests listen on a unix socket in the temp folder, as a verification dev
# server does on macOS. The agent sandbox refuses that bind, so they run in CI.
unix_socket_probe = Path.join(System.tmp_dir!(), "unix-socket-probe-#{System.pid()}.sock")

case :gen_tcp.listen(0, ip: {:local, unix_socket_probe}) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    File.rm(unix_socket_probe)

  {:error, _reason} ->
    ExUnit.configure(exclude: [:unix_socket | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# The qa-dashboard end-to-end test fetches deps and builds this checkout; it runs only on
# `mix test --include qa_dashboard_e2e`.
ExUnit.configure(exclude: [:qa_dashboard_e2e | Keyword.get(ExUnit.configuration(), :exclude, [])])

# The UI driver conformance suite runs against a real adapter, only through
# `mix ui_adapters.conformance <adapter>`, which includes it,
# and the exercise of every QA tool on a real app, through `mix ui_adapters.conformance <adapter> --product <product>`.
ExUnit.configure(exclude: [:ui_adapter_conformance, :ui_tools_exercise, :ui_places_check | Keyword.get(ExUnit.configuration(), :exclude, [])])

# Tests never reach openrouter.ai: a test that needs the models API stubs this itself.
offline_models_request = fn _url, _opts -> {:error, :network_disabled_in_tests} end
Application.put_env(:symphony_elixir, :openrouter_models_request, offline_models_request)

# Tests never reach OpenCode Go's usage API: a test that needs it passes `:request_fun` or stubs this.
Application.put_env(:symphony_elixir, :opencode_go_usage_request, fn _url, _opts ->
  {:error, :network_disabled_in_tests}
end)

# The ticket pull request lookup a repo poll starts never reaches GitHub in tests: a test that
# needs it passes `:gh_runner` itself.
Application.put_env(:symphony_elixir, :ticket_pull_request_gh_runner, fn _args, _opts -> {"gh is offline in tests", 1} end)

# The comment that ends a pull request's run on a host never reaches GitHub in tests: a test that
# reads it puts its own runner.
Application.put_env(:symphony_elixir, :pull_request_run_gh_runner, fn _args, _opts -> {"gh is offline in tests", 1} end)

# The description a QA pass reads of its pull request never reaches GitHub in tests: a test that needs
# it passes `:gh_runner` itself.
Application.put_env(:symphony_elixir, :qa_pull_request_gh_runner, fn _args, _opts -> {"gh is offline in tests", 1} end)

# QA passes in tests find no leftover processes; a test that needs the real
# process table passes `:table` itself.
Application.put_env(:symphony_elixir, :leftover_process_table, fn -> {:ok, []} end)

# The `:flock` tests hold a remote worker's worktree lock with util-linux `flock`, which Linux
# hosts have and macOS lacks.
with flock when is_binary(flock) <- System.find_executable("flock"),
     {_output, 0} <- System.cmd(flock, ["--version"], stderr_to_stdout: true) do
  :ok
else
  _unavailable -> ExUnit.configure(exclude: [:flock | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# Tests that stop real detached processes need `ps`, which sandboxed agent runs
# (macOS Seatbelt) deny.
case SymphonyElixir.LeftoverProcesses.Table.read() do
  {:ok, [_ | _]} -> :ok
  _denied -> ExUnit.configure(exclude: [:process_table | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# Tests that read another process's environment with `ps eww` need it to show a child's
# environment, which some sandboxes hide even where `ps` itself runs and this VM's own environment
# shows. The probe does what those tests do: it starts a child with a marker variable and looks for
# it, for up to a second.
process_environment_readable? =
  try do
    marker = "symphony-probe-#{System.unique_integer([:positive])}"
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["5"], env: [{~c"SYMPHONY_PS_PROBE", String.to_charlist(marker)}]])
    {:os_pid, pid} = Port.info(port, :os_pid)

    try do
      Enum.any?(1..20, fn _attempt ->
        {output, _status} = System.cmd("/bin/ps", ["eww", "-o", "command=", "-p", "#{pid}"], stderr_to_stdout: true)
        shown? = output =~ marker
        unless shown?, do: Process.sleep(50)
        shown?
      end)
    after
      System.cmd("/bin/kill", ["#{pid}"], stderr_to_stdout: true)
    end
  rescue
    _denied -> false
  end

unless process_environment_readable? do
  ExUnit.configure(exclude: [:process_environment | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# Tests that start the real `claude` binary run only with `--only real_claude`, so no default run
# (CI's, `mix cover.changed`'s) depends on whether or which `claude` is installed.
ExUnit.configure(exclude: [:real_claude | Keyword.get(ExUnit.configuration(), :exclude, [])])

# The test that checks the dev server's record of the agent profiles' mach services against an SRT
# install runs only with `--only srt_profile`; the `sandbox-profile-check` workflow runs it.
ExUnit.configure(exclude: [:srt_profile | Keyword.get(ExUnit.configuration(), :exclude, [])])

# The test that runs an AppKit program in the agent sandbox puts windows and a crash dialog on
# screen, so it runs only with `--only appkit_dialog`, on the `macos-dialog-check` workflow's macOS runner.
ExUnit.configure(exclude: [:appkit_dialog | Keyword.get(ExUnit.configuration(), :exclude, [])])

# The QA dev server's keychain exists only where macOS's `security` does.
unless File.exists?("/usr/bin/security"), do: ExUnit.configure(exclude: [:keychain | Keyword.get(ExUnit.configuration(), :exclude, [])])

# Tests that measure an agent's niceness need `setpriority`, which sandboxed
# agent runs deny; `nice` then warns and runs the command unchanged.
case System.cmd("nice", ["-n", "1", "true"], stderr_to_stdout: true) do
  {"", 0} -> :ok
  _denied -> ExUnit.configure(exclude: [:setpriority | Keyword.get(ExUnit.configuration(), :exclude, [])])
end

# Sandboxed agent runs (Claude Code, SRT) deny writes to `/tmp` itself but
# expose a writable TMPDIR such as `/tmp/claude-501`, or a run's own
# `/tmp/symphony-run-<hash>/claude-501`. Keep MCP socket dirs there when it is
# short, so `<root>/symphony-mcp-<id>/sock` still fits the 104-byte Unix
# `sun_path` limit; use `/tmp` when TMPDIR is long (macOS `/var/folders/...`)
# and `/tmp` is writable, else TMPDIR, where sessions name their socket dir
# after a short hash. An explicit `SYMPHONY_MCP_SOCKET_ROOT` still wins.
mcp_test_socket_root =
  case System.tmp_dir!() |> String.trim_trailing("/") do
    short when byte_size(short) <= 32 ->
      short

    long ->
      probe = Path.join("/tmp", "symphony-mcp-probe-#{System.pid()}")

      case File.mkdir(probe) do
        :ok ->
          File.rmdir(probe)
          "/tmp"

        {:error, _reason} ->
          long
      end
  end

Application.put_env(:symphony_elixir, :mcp_socket_root, mcp_test_socket_root)

# Clean up at VM exit, not in `ExUnit.after_suite/1`: with
# `mix test --repeat-until-failure` the after-suite callbacks run after every
# repetition, and deleting the run store under a live Mnesia breaks the next one.
System.at_exit(fn _status ->
  File.rm_rf(audit_dir)
  File.rm_rf(state_root)
  File.rm_rf(logs_root)
  File.rm_rf(run_store_dir)
  File.rm_rf(agent_cache_dir)
  File.rm_rf(agent_run_tmp_root)
  remove_own_tmp_dir.()
end)
