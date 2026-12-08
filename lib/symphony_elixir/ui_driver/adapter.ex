defmodule SymphonyElixir.UiDriver.Adapter do
  @moduledoc """
  A UI adapter's folder, `adapters/<adapter>/`, and how to start it.

  An adapter is named `<platform>-<tool>` (`web-playwright`, `macos-appium`, `android-appium`):
  the same string is its folder, the manifest's `ui.adapter`, its registry key and its image
  `symphony-ui-adapter-<adapter>`. Its folder holds:

  - `bin/adapter`, an executable that speaks the protocol on its stdin and stdout, one JSON
    object per line, and writes its pictures under `$UI_EVIDENCE_DIR`;
  - `capabilities.json` (`SymphonyElixir.UiDriver.Capabilities`);
  - `conformance.json`, its fixture hookup: `{"fixtures": {"<name>": fixture}}`, where a fixture
    is the `target` its app starts from (the protocol's `app_target`), the `views` the
    conformance suite opens by location (`home` and `other`), and, when the adapter declares
    `ui_install`, the `build` it installs. The fixture named `main` is the default.
  """

  alias SymphonyElixir.UiDriver.Session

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
  Starts the adapter's executable with `UI_EVIDENCE_DIR` set, its stdio the session's stream. The
  adapter's stderr is not part of the stream.
  """
  @spec connect(Path.t(), Path.t()) :: Session.connect()
  def connect(folder, evidence_directory) do
    fn ->
      executable = executable(folder)

      if File.regular?(executable) do
        environment = [{~c"UI_EVIDENCE_DIR", String.to_charlist(evidence_directory)}]
        {:ok, Port.open({:spawn_executable, executable}, [:binary, :exit_status, :use_stdio, cd: folder, env: environment])}
      else
        {:error, {:no_executable, executable}}
      end
    end
  end
end
