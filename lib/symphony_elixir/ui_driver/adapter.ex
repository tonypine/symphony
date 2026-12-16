defmodule SymphonyElixir.UiDriver.Adapter do
  @moduledoc """
  A UI adapter's folder, `adapters/<adapter>/`, and how to start it.

  An adapter is named `<platform>-<tool>` (`web-playwright`, `macos-appium`, `android-appium`):
  the same string is its folder, the manifest's `ui.adapter`, its registry key and its image
  `symphony-ui-adapter-<adapter>`. Its folder holds:

  - `bin/adapter`, an executable that speaks the protocol on its stdin and stdout, one JSON
    object per line, and writes its pictures under `$UI_EVIDENCE_DIR`;
  - `bin/end-app`, only when the adapter's app, or a setting of the platform it changed, outlives its
    processes: the host agent ends the app, or puts the setting back, with this once the session has
    ended (`adapters/README.md`);
  - `capabilities.json` (`SymphonyElixir.UiDriver.Capabilities`);
  - `conformance.json`, its fixture hookup: `{"fixtures": {"<name>": fixture}}`, where a fixture
    is the `target` its app starts from (the protocol's `app_target`), the `views` the
    conformance suite opens by location (`home` and `other`), and, when the adapter declares
    `ui_install`, the `build` it installs. The fixture named `main` is the default.
  """

  alias SymphonyElixir.UiDriver.Session

  @kept_environment ~w(PATH HOME TMPDIR LANG)
  @name_pattern ~r/^[a-z]+-[a-z0-9]+$/
  @default_fixture "main"

  @type fixture :: %{required(String.t()) => term()}

  @doc "Whether `name` is an adapter name: `<platform>-<tool>`, lower case."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name_pattern, name)

  @doc "The platform an adapter drives: the part of its name before the dash."
  @spec platform(String.t()) :: String.t()
  def platform(name), do: name |> String.split("-", parts: 2) |> hd()

  @doc "The fixture the conformance suite runs when none is named."
  @spec default_fixture() :: String.t()
  def default_fixture, do: @default_fixture

  @doc "The adapter's executable in its folder."
  @spec executable(Path.t()) :: Path.t()
  def executable(folder), do: Path.join([folder, "bin", "adapter"])

  @doc "The adapter's `capabilities.json` in its folder."
  @spec capabilities_path(Path.t()) :: Path.t()
  def capabilities_path(folder), do: Path.join(folder, "capabilities.json")

  @doc "One fixture of the adapter's `conformance.json`."
  @spec fixture(Path.t(), String.t()) :: {:ok, fixture()} | {:error, String.t()}
  def fixture(folder, name) do
    path = Path.join(folder, "conformance.json")

    with {:ok, contents} <- read(path),
         {:ok, fixtures} <- decode(path, contents),
         {:ok, fixture} <- fetch_fixture(path, fixtures, name) do
      complete(path, name, fixture)
    end
  end

  defp complete(_path, _name, %{"target" => target, "views" => %{"home" => _home, "other" => _other}} = fixture) when is_map(target),
    do: {:ok, fixture}

  defp complete(path, name, _fixture), do: {:error, "#{path}: fixture #{name} needs a target and the views home and other"}

  defp read(path) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, "#{path} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp decode(path, contents) do
    case Jason.decode(contents) do
      {:ok, %{"fixtures" => fixtures}} when is_map(fixtures) -> {:ok, fixtures}
      {:ok, _other} -> {:error, "#{path} has no fixtures object"}
      {:error, error} -> {:error, "#{path} is not JSON: #{Exception.message(error)}"}
    end
  end

  defp fetch_fixture(path, fixtures, name) do
    case Map.fetch(fixtures, name) do
      {:ok, fixture} when is_map(fixture) -> {:ok, fixture}
      _missing -> {:error, "#{path} has no fixture #{name}; it has: #{fixtures |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"}
    end
  end

  @doc """
  Starts the adapter's executable with `UI_EVIDENCE_DIR` set, its stdio the session's stream, and
  `temporary_directory` (Symphony's own, when none is given) as its `TMPDIR`. The
  adapter's stderr is not part of the stream. Of Symphony's environment the adapter gets only
  `PATH`, `HOME`, `TMPDIR`, `LANG` and the `LC_*` variables: no token or secret enters it.

  The adapter runs under a shell (`@launcher`) that, when the adapter ends, writes how it ended as
  the stream's last line, the `$/ended` notification a host agent's relay writes, then reads the
  session's writes until the session closes. A write to an ended adapter is then never refused
  (a refused write ends a port before its exit status arrives, and the status is lost), and the
  session learns the adapter's exit status every time. Its stderr is not read here: the
  notification's is empty.
  """
  # The adapter is "$1", whatever its path holds. A shell's status above 128 is a signal's or the
  # adapter's own, which the shell cannot tell apart; 126 and 127 are the shell's own, for an
  # adapter it could not run or find, and are named as such. The notification starts with a newline, as
  # the relay's does: an adapter that died mid-line must not swallow it (the session skips the
  # empty line otherwise). A session closed before the adapter ended has nothing to read the
  # notification: the write fails, quietly.
  @launcher ~S"""
  "$1"
  status=$?
  case "$status" in
    126) ended="could not be run (not executable)" ;;
    127) ended="was not found" ;;
    *)
      if [ "$status" -gt 128 ]; then
        ended="was killed by signal $((status - 128)), or exited with status $status"
      else
        ended="exited with status $status"
      fi
      ;;
  esac
  printf '\n{"jsonrpc":"2.0","method":"$/ended","params":{"status":"%s","stderr":""}}\n' "$ended" 2>/dev/null
  exec /bin/cat >/dev/null
  """

  @spec connect(Path.t(), Path.t(), Path.t()) :: Session.connect()
  def connect(folder, evidence_directory, temporary_directory \\ System.tmp_dir!()) do
    fn ->
      executable = executable(folder)

      if File.regular?(executable) do
        set = [{~c"UI_EVIDENCE_DIR", String.to_charlist(evidence_directory)}, {~c"TMPDIR", String.to_charlist(temporary_directory)}]
        environment = set ++ unset_environment()
        arguments = ["-c", @launcher, "ui-adapter", executable]
        {:ok, Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, :use_stdio, cd: folder, env: environment, args: arguments])}
      else
        {:error, {:no_executable, executable}}
      end
    end
  end

  @doc "Whether the adapter keeps an environment variable of Symphony's."
  @spec kept_environment?(String.t()) :: boolean()
  def kept_environment?(name), do: name in @kept_environment or String.starts_with?(name, "LC_")

  # A port inherits Symphony's environment; every variable not kept is unset for the adapter.
  # UI_EVIDENCE_DIR is set for the adapter, so it is not unset as well.
  defp unset_environment do
    for {name, _value} <- System.get_env(), unset?(name), do: {String.to_charlist(name), false}
  end

  defp unset?(name), do: not kept_environment?(name) and name != "UI_EVIDENCE_DIR"
end
