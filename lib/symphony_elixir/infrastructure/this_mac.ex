defmodule SymphonyElixir.Infrastructure.ThisMac do
  @moduledoc """
  The Mac Symphony runs on is a machine like a Windows PC (a host of kind `machine` under the Owned
  account, `created_by` `symphony`), with a host VM it owns in tart where a Windows machine's is in
  Hyper-V. Symphony enrols it itself at every start, so it needs no pairing.

  At start (a task after the HTTP server, whose port the agent reaches): on a Mac with tart and the
  `darwin-arm64` agent built (`SymphonyElixir.Infrastructure.AgentBinary`), it keeps the machine's
  agent in `<state root>/machine-agent`:

  - `state/credential.json` (the agent's identity, the file the agent reads, 0600): kept while its
    credential still authenticates a machine (`SymphonyElixir.Infrastructure.authenticate_agent/1`),
    else the Mac is enrolled again (`SymphonyElixir.Infrastructure.enrol_machine/2`) under its
    hardware UUID (`machine_identity/1`), which finds the machine Symphony made for this Mac before
    and gives it a new credential: never a second machine;
  - `config/url`: the agent channel on the loopback, `http://127.0.0.1:<port>/agent`;
  - `symphony-agent`: the agent's program, copied from the served build when missing (after that
    `SymphonyElixir.Infrastructure.AgentUpdate` keeps it on the served build);
  - `vm/`: its host VM's owner file and tart's log;
  - the launchd job `com.tonypine.symphony.machine-agent` of the person's session
    (`~/Library/LaunchAgents`), kept alive, which runs the agent in machine mode with tart. It is
    loaded when it is not, and started again when its identity, address or program changed.

  Anything missing (not a Mac, no tart, no agent build, no port) skips it, saying why; a failure is
  logged, never raised: Symphony runs without its Mac's machine.

  Off where `SYMPHONY_THIS_MAC` is `off` in Symphony's environment
  (`SymphonyElixir.Config.this_mac_enabled?/1`): a Symphony that touches neither launchd nor tart.
  Off in tests (`config/config.exs` `this_mac: false`); `ensure/1` takes its surroundings
  (`surroundings/0`) as an argument.
  """

  require Logger

  alias SymphonyElixir.{HttpServer, Infrastructure, Paths}
  alias SymphonyElixir.Infrastructure.AgentBinary

  @label "com.tonypine.symphony.machine-agent"
  @owner_id "pac_owned"
  @ioreg "/usr/sbin/ioreg"
  @tart_paths ["~/.local/bin/tart", "/opt/homebrew/bin/tart", "/usr/local/bin/tart"]

  @typedoc "How a start ended: the machine's host id, a reason it was skipped, or why it failed."
  @type outcome :: {:ok, String.t()} | {:skipped, String.t()} | {:error, term()}

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {Task, :start_link, [fn -> log(ensure(Keyword.merge(surroundings(), opts))) end]}, restart: :temporary}
  end

  @doc "Where this Mac's agent keeps its credential: `<state root>/machine-agent/state`."
  @spec state_directory(Path.t()) :: Path.t()
  def state_directory(root \\ Paths.state_root()), do: Path.join(directory(root), "state")

  defp directory(root), do: Path.join(root, "machine-agent")

  @doc """
  This Mac's surroundings, which `ensure/1` takes: `os_type`, `tart` (its path, or nil),
  `agent_binary` (`{:ok, path}` or an error, as `AgentBinary.path/1`), `port` (the HTTP server's),
  `dir` (the agent's folder), `launch_agents` (the session's launchd jobs), `uid`, `name` (the
  machine's: the host name), `machine_identity` (the hardware UUID, or nil) and `launchctl` (its path).
  """
  @spec surroundings() :: keyword()
  def surroundings do
    [
      os_type: :os.type(),
      tart: System.find_executable("tart") || @tart_paths |> Enum.map(&Path.expand/1) |> Enum.find(&File.exists?/1),
      agent_binary: AgentBinary.path("darwin-arm64"),
      port: HttpServer.bound_port(),
      dir: directory(Paths.state_root()),
      launch_agents: Path.expand("~/Library/LaunchAgents"),
      uid: System.cmd("id", ["-u"]) |> elem(0) |> String.trim(),
      name: :inet.gethostname() |> elem(1) |> to_string() |> String.replace_suffix(".local", ""),
      machine_identity: machine_identity(@ioreg),
      launchctl: "/bin/launchctl"
    ]
  end

  @doc """
  The Mac's hardware UUID (`IOPlatformUUID`), as `ioreg` at `ioreg` says it; nil where there is no
  ioreg or it names none.
  """
  @spec machine_identity(Path.t()) :: String.t() | nil
  def machine_identity(ioreg) do
    with true <- File.exists?(ioreg),
         {output, 0} <- System.cmd(ioreg, ["-rd1", "-c", "IOPlatformExpertDevice"], stderr_to_stdout: true),
         [_line, uuid] <- Regex.run(~r/"IOPlatformUUID" = "([^"]+)"/, output) do
      uuid
    else
      _none -> nil
    end
  end

  @doc """
  Keeps this Mac's machine and its agent's launchd job, as the moduledoc says, in `mac`'s
  surroundings (`surroundings/0`); answers the machine's host id.
  """
  @spec ensure(keyword()) :: outcome()
  def ensure(mac) do
    with :ok <- on_a_mac(mac[:os_type]),
         {:ok, tart} <- tart(mac[:tart]),
         {:ok, binary} <- agent_binary(mac[:agent_binary]),
         {:ok, port} <- port(mac[:port]) do
      keep(Map.merge(Map.new(mac), %{tart: tart, binary: binary, port: port}))
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  @doc "The launchd job that runs the agent at `program` in machine mode, its folder `dir`, with `tart`."
  @spec job(Path.t(), Path.t(), Path.t()) :: String.t()
  def job(program, dir, tart) do
    arguments =
      [program, "-machine", "-config-dir", Path.join(dir, "config"), "-state-dir", Path.join(dir, "state"), "-vm-dir", Path.join(dir, "vm"), "-tart", tart, "-log", Path.join(dir, "agent.log")]
      |> Enum.map_join(fn argument -> "\t\t<string>#{escape(argument)}</string>\n" end)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>Label</key>
    \t<string>#{@label}</string>
    \t<key>ProgramArguments</key>
    \t<array>
    #{arguments}\t</array>
    \t<key>RunAtLoad</key>
    \t<true/>
    \t<key>KeepAlive</key>
    \t<true/>
    </dict>
    </plist>
    """
  end

  defp keep(%{dir: dir} = mac) do
    program = Path.join(dir, "symphony-agent")
    plist = Path.join(mac.launch_agents, @label <> ".plist")

    for folder <- ["config", "state", "vm"], do: File.mkdir_p!(Path.join(dir, folder))
    File.chmod!(dir, 0o700)

    with {:ok, host_id, enrolled?} <- identity(Path.join(dir, "state/credential.json"), mac) do
      changed =
        Enum.any?([
          enrolled?,
          write_changed(Path.join(dir, "config/url"), "http://127.0.0.1:#{mac.port}/agent"),
          copy_missing(mac.binary, program),
          write_changed(plist, job(program, dir, mac.tart))
        ])

      with :ok <- start(mac.launchctl, "gui/#{mac.uid}", plist, changed), do: {:ok, host_id}
    end
  end

  # The machine the credential stored authenticates, or a new one enrolled now (`true`).
  defp identity(path, mac) do
    with {:ok, data} <- File.read(path),
         {:ok, %{"agent_credential" => credential}} when is_binary(credential) <- Jason.decode(data),
         {:ok, %{kind: "machine", id: host_id}} <- Infrastructure.authenticate_agent(credential) do
      {:ok, host_id, false}
    else
      _none -> enrol(path, mac)
    end
  end

  defp enrol(path, mac) do
    machine = %{name: mac.name, created_by: "symphony", machine_identity: mac.machine_identity}

    with {:ok, %{host: host, agent_credential: credential}} <- Infrastructure.enrol_machine(@owner_id, machine) do
      write_secret(path, Jason.encode!(%{host_id: host.id, agent_credential: credential}))
      {:ok, host.id, true}
    end
  end

  # Loads the job when launchd holds none; starts it again when what it runs changed.
  defp start(launchctl, domain, plist, changed) do
    service = domain <> "/" <> @label

    {output, status} =
      case System.cmd(launchctl, ["print", service], stderr_to_stdout: true) do
        {_loaded, 0} when changed -> System.cmd(launchctl, ["kickstart", "-k", service], stderr_to_stdout: true)
        {_loaded, 0} -> {"", 0}
        _none -> System.cmd(launchctl, ["bootstrap", domain, plist], stderr_to_stdout: true)
      end

    if status == 0, do: :ok, else: {:error, {:launchctl, String.trim(output)}}
  end

  defp write_changed(path, content) do
    if File.read(path) == {:ok, content} do
      false
    else
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      true
    end
  end

  defp write_secret(path, content) do
    temporary = path <> ".tmp"
    File.write!(temporary, "")
    File.chmod!(temporary, 0o600)
    File.write!(temporary, content)
    File.rename!(temporary, path)
  end

  defp copy_missing(from, to) do
    if File.exists?(to) do
      false
    else
      File.cp!(from, to)
      File.chmod!(to, 0o755)
      true
    end
  end

  defp on_a_mac({:unix, :darwin}), do: :ok
  defp on_a_mac(_other), do: {:skipped, "not a Mac"}

  defp tart(path) when is_binary(path), do: {:ok, path}
  defp tart(_none), do: {:skipped, "tart is not installed"}

  defp agent_binary({:ok, path}), do: {:ok, path}
  defp agent_binary(_none), do: {:skipped, "the darwin-arm64 agent is not built"}

  defp port(port) when is_integer(port), do: {:ok, port}
  defp port(_none), do: {:skipped, "the HTTP server has no port"}

  defp escape(text), do: text |> String.replace("&", "&amp;") |> String.replace("<", "&lt;") |> String.replace(">", "&gt;")

  defp log({:ok, host_id}), do: Logger.info("this_mac.machine host_id=#{host_id}")
  defp log({:skipped, why}), do: Logger.info("this_mac.skipped reason=#{inspect(why)}")
  defp log({:error, reason}), do: Logger.warning("this_mac.failed reason=#{inspect(reason)}")
end
