defmodule SymphonyElixir.AgentPython do
  @moduledoc """
  The agent's own Python for the sessions Symphony starts on its own machine (a code review, a
  landing, an epic review, the Conductor's turns that read code): `python3` for the scripts an agent
  writes. It is the one a run on a host has (`SymphonyElixir.Runner.Runtimes`): python-build-standalone's
  build of the same version, which the run image (`images/run/Dockerfile`) and a Mac VM's set-up
  (`host_agent/internal/sandbox/macuser/vmsetup.go`) pin too. A test holds the three together; an
  upgrade changes the version, the release and every digest in all of them.

  ## Where it is

  Symphony gets it itself, before the first session that has a shell, checks the archive against its
  SHA-256 below and keeps it in `<user cache>/symphony/tools/python-<version>+<release>`
  (`~/Library/Caches` on macOS), beside the agents' cache folder (`SymphonyElixir.AgentCaches`). Not in
  the state root, where `cloudflared` is: on macOS that is in `~/Library/Application Support`, which no
  agent may read. A sandbox reads this folder and never writes it. macOS may clear a cache, so each
  session's start runs the Python once and installs it again when it doesn't work.

  ## Only on the agent's PATH

  `prepare_session_env/1` is what the harness's process starts with; Symphony's own environment never
  has it, so the commands Symphony runs keep their PATH. The folder comes first: macOS's older
  `python3` is in `/usr/bin`, and nothing else puts a repository's runtime on a local session's PATH
  (`mise exec` puts its own before it). A shell may set the PATH again as it starts, so the folder is
  put first once more where that ends:

    * Claude Code reads `CLAUDE_ENV_FILE` before each command;
    * a login `bash` (`bash -lc`, Codex's) reads `BASH_ENV` after its profile. Any other `bash` keeps
      the PATH it is given, which `mise exec` or a virtual environment may have set;
    * a login zsh reads `.zprofile` from `ZDOTDIR` after the system's. The files there read the
      user's own first;
    * OpenCode is started by a login `sh`, which reads nothing after its profile: `prefix_command/2`.

  A login `sh` an agent starts itself (`sh -lc`) keeps what the profile leaves: the folder, behind the
  system's on macOS, and not at all on Linux.
  """

  require Logger

  alias SymphonyElixir.Infrastructure.Cloudflared

  @version "3.15.3"
  @release "20261215"
  @releases_url "https://github.com/astral-sh/python-build-standalone/releases/download"
  @connect_timeout_ms 10_000
  @receive_timeout_ms 60_000
  @zsh_files ~w(.zshenv .zprofile .zshrc .zlogin)

  # Keyed by the platforms Symphony names machines by: the build's target, and its archive's SHA-256.
  @archives %{
    "darwin-arm64" => {"aarch64-apple-darwin", "84b278fa787bc1df60ca98b94e717170ac663718e63e0babaa5777d152578646"},
    "darwin-amd64" => {"x86_64-apple-darwin", "db6b7cd50c3ef04829f2d188d1ca78c4c3a5779f3dc9818229d83d08686ad198"},
    "linux-amd64" => {"x86_64-unknown-linux-gnu", "8b24d2ebd7326059c68fabc9101526523421fc54b3a56e89e77b113111677da5"},
    "linux-arm64" => {"aarch64-unknown-linux-gnu", "f3cc37a6c2bc9e6e7b1dbae6c4b831a9c40721e06030b8421d0dc1669057e46d"}
  }

  @doc "The pinned version and python-build-standalone's release of it."
  @spec pinned() :: {String.t(), String.t()}
  def pinned, do: {@version, @release}

  @doc "The SHA-256 of the pinned archive for each platform."
  @spec digests() :: %{String.t() => String.t()}
  def digests, do: Map.new(@archives, fn {platform, {_target, digest}} -> {platform, digest} end)

  @doc """
  The variables that put the agent's Python first on the PATH of a local session's shell, installing
  it first when it isn't there. When it can't be, the reason is logged and there are none: the session
  runs with what its machine has. `opts` are `install/1`'s, by default those of
  `config :symphony_elixir, agent_python:`, where `false` turns it off, as in tests.
  """
  @spec prepare_session_env() :: %{String.t() => String.t()}
  def prepare_session_env, do: prepare_session_env(Application.get_env(:symphony_elixir, :agent_python, []))

  @doc false
  @spec prepare_session_env(keyword() | false) :: %{String.t() => String.t()}
  def prepare_session_env(false), do: %{}

  def prepare_session_env(opts) do
    case install(opts) do
      {:ok, folder} ->
        %{
          "PATH" => Enum.join([bin(folder) | List.wrap(System.get_env("PATH"))], ":"),
          "CLAUDE_ENV_FILE" => path_file(folder),
          "BASH_ENV" => bash_file(folder),
          "ZDOTDIR" => zsh_folder(folder)
        }

      {:error, reason} ->
        Logger.warning("agent_python.unavailable version=#{@version} reason=#{inspect(reason)}: this session's shell has the machine's own python3, if any")
        %{}
    end
  end

  @doc "`command` with the agent's Python first on its PATH, for a command a login `sh` runs in a session with `env`."
  @spec prefix_command(String.t(), %{String.t() => String.t()}) :: String.t()
  def prefix_command(command, %{"CLAUDE_ENV_FILE" => path_file}), do: ". #{quoted(path_file)}; #{command}"
  def prefix_command(command, _env), do: command

  @doc """
  The folder that holds the pinned Python and its shells' startup files, installed first when it isn't
  there or doesn't work. One caller installs at a time. `opts`: `:root` (the folder it is kept in),
  `:platform`, `:req_options` (merged into the download's) and `:archives` (in place of the pinned
  ones), for tests.
  """
  @spec install(keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def install(opts) do
    root = Keyword.get(opts, :root, default_root())
    folder = Path.join(root, "python-#{@version}+#{@release}")

    :global.trans({{__MODULE__, root}, self()}, fn ->
      with :ok <- ensure_python(folder, opts), :ok <- write_startup_files(folder), do: {:ok, folder}
    end)
  end

  @doc "The folder it is kept in: in the user's cache folder, which agents may read."
  @spec default_root() :: Path.t()
  def default_root, do: Path.join(:filename.basedir(:user_cache, "symphony"), "tools")

  defp ensure_python(folder, opts) do
    platform = Keyword.get_lazy(opts, :platform, &Cloudflared.platform/0)

    case {check_python(folder), Map.fetch(Keyword.get(opts, :archives, @archives), platform)} do
      {:ok, _archive} -> :ok
      {_failed, {:ok, archive}} -> install_archive(folder, archive, Keyword.get(opts, :req_options, []))
      {_failed, :error} -> {:error, "Symphony has no Python for this machine (#{platform})."}
    end
  end

  # `-I -B`: nothing of the caller's folder is imported, and no bytecode is written.
  defp check_python(folder) do
    python = Path.join(bin(folder), "python3")

    with true <- File.regular?(python),
         {_output, 0} <- System.cmd(python, ["-I", "-B", "-c", "import json, sqlite3, ssl"], stderr_to_stdout: true) do
      :ok
    else
      false -> {:error, "it holds no python3"}
      {output, status} -> {:error, "its python3 exits #{status}: #{String.trim(output)}"}
    end
  rescue
    error in ErlangError -> {:error, "its python3 doesn't start: #{Exception.message(error)}"}
  end

  # Unpacked beside, then moved into place, so a folder of that name always holds a whole Python.
  defp install_archive(folder, {target, digest}, req_options) do
    partial = folder <> ".partial"
    _left = File.rm_rf(partial)

    with {:ok, archive} <- download(target, req_options),
         :ok <- verify(archive, digest),
         :ok <- unpack(archive, partial),
         :ok <- check_unpacked(partial),
         :ok <- replace(folder, partial) do
      remove_other_versions(folder)
      Logger.info("agent_python.installed version=#{@version} path=#{folder}")
    else
      {:error, reason} ->
        _left = File.rm_rf(partial)
        {:error, reason}
    end
  end

  defp download(target, req_options) do
    [
      method: :get,
      url: "#{@releases_url}/#{@release}/cpython-#{@version}+#{@release}-#{target}-install_only_stripped.tar.gz",
      raw: true,
      # The address GitHub sends the download to is signed.
      redirect_log_level: false,
      retry: false,
      receive_timeout: @receive_timeout_ms,
      connect_options: [timeout: @connect_timeout_ms]
    ]
    |> Keyword.merge(req_options)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:error, "Couldn't download Python: GitHub answered #{status}."}
      {:error, exception} -> {:error, "Couldn't download Python: #{Exception.message(exception)}."}
    end
  end

  defp verify(archive, digest) do
    if :sha256 |> :crypto.hash(archive) |> Base.encode16(case: :lower) == digest, do: :ok, else: {:error, "The Python download didn't match its checksum."}
  end

  defp unpack(archive, partial) do
    with :ok <- File.mkdir_p(partial),
         :ok <- :erl_tar.extract({:binary, archive}, [:compressed, {:cwd, String.to_charlist(partial)}]) do
      :ok
    else
      {:error, reason} -> {:error, "Couldn't unpack Python in #{partial}: #{inspect(reason)}."}
    end
  end

  defp check_unpacked(partial) do
    with {:error, reason} <- check_python(partial), do: {:error, "The Python download doesn't work here: #{reason}."}
  end

  defp replace(folder, partial) do
    _damaged = File.rm_rf(folder)
    with {:error, reason} <- File.rename(partial, folder), do: {:error, "Couldn't keep Python in #{folder}: #{:file.format_error(reason)}."}
  end

  defp remove_other_versions(folder) do
    for other <- Path.wildcard(Path.join(Path.dirname(folder), "python-*")), other != folder, do: File.rm_rf(other)
  end

  # --- What the agent's shells read: POSIX sh, bash and zsh ---

  defp bin(folder), do: Path.join([folder, "python", "bin"])
  defp path_file(folder), do: Path.join([folder, "shell", "path.sh"])
  defp bash_file(folder), do: Path.join([folder, "shell", "bash.sh"])
  defp zsh_folder(folder), do: Path.join([folder, "shell", "zsh"])

  # A shell of a session under way may be reading one, so each is replaced whole, and only when it differs.
  defp write_startup_files(folder) do
    Enum.reduce_while(startup_files(folder), :ok, fn {path, contents}, :ok ->
      with false <- File.read(path) == {:ok, contents},
           :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(path <> ".partial", contents),
           :ok <- File.rename(path <> ".partial", path) do
        {:cont, :ok}
      else
        true -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, "Couldn't write #{path}: #{:file.format_error(reason)}."}}
      end
    end)
  end

  defp startup_files(folder) do
    read_path_file = ". #{quoted(path_file(folder))}\n"

    zsh =
      for name <- @zsh_files do
        own = ~s(if [ -r "$HOME/#{name}" ]; then . "$HOME/#{name}"; fi\nZDOTDIR=#{quoted(zsh_folder(folder))}\n)
        {Path.join(zsh_folder(folder), name), if(name == ".zprofile", do: own <> read_path_file, else: own)}
      end

    [
      {path_file(folder), "PATH=#{quoted(bin(folder))}:$PATH\nexport PATH\n"},
      {bash_file(folder), "if shopt -q login_shell; then #{String.trim(read_path_file)}; fi\n"}
      | zsh
    ]
  end

  defp quoted(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"
end
