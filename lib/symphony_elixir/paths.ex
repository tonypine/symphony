defmodule SymphonyElixir.Paths do
  @moduledoc """
  Resolves filesystem paths used for Symphony runtime state: under ~/Library on macOS, in the XDG
  base directories elsewhere (`default_state_root/0`, `default_logs_root/0`).
  """

  @app :symphony_elixir
  @state_root_env "SYMPHONY_STATE_ROOT"
  @logs_root_env "SYMPHONY_LOGS_ROOT"
  @state_root_override_key :state_root_override
  @logs_root_override_key :logs_root_override
  @release_root_env "SYMPHONY_RELEASE_ROOT"
  @release_subdir "release"

  @spec state_root() :: Path.t()
  def state_root do
    configured_root(@state_root_override_key) ||
      env_root(@state_root_env) ||
      configured_root(:state_root) ||
      default_state_root()
  end

  @doc """
  Every state root a Symphony on this machine may use: the one in use, the default one (`mix run`, the
  escript) and the packaged release's inside it. One given elsewhere (`SYMPHONY_STATE_ROOT`) is known
  only to the Symphony it was given to.
  """
  @spec state_roots() :: [Path.t()]
  def state_roots, do: Enum.uniq([state_root(), base_state_root(), Path.join(base_state_root(), @release_subdir)])

  @spec logs_root() :: Path.t()
  def logs_root do
    configured_root(@logs_root_override_key) ||
      env_root(@logs_root_env) ||
      configured_root(:logs_root) ||
      default_logs_root()
  end

  @spec log_file() :: Path.t()
  def log_file do
    Path.join(logs_root(), "symphony.log")
  end

  @spec run_store_dir() :: Path.t()
  def run_store_dir do
    Path.join(state_root(), "run_store")
  end

  @spec artifacts_dir() :: Path.t()
  def artifacts_dir do
    Path.join(state_root(), "artifacts")
  end

  @doc "Where the readings of what the VMs and machines used are kept (`SymphonyElixir.Infrastructure.UsageFiles`)."
  @spec usage_dir() :: Path.t()
  def usage_dir, do: Path.join(state_root(), "usage")

  @doc "Where the history of the providers' usage readings is kept (`SymphonyElixir.UsageReadingFiles`)."
  @spec usage_readings_dir() :: Path.t()
  def usage_readings_dir, do: Path.join(state_root(), "usage_readings")

  @spec audit_dir() :: Path.t()
  def audit_dir do
    Path.join(state_root(), "audit")
  end

  @spec secret_key_base_file(Path.t()) :: Path.t()
  def secret_key_base_file(root \\ state_root()), do: Path.join(root, "secret_key_base")

  @spec erlang_cookie_file(Path.t()) :: Path.t()
  def erlang_cookie_file(root \\ state_root()), do: Path.join(root, "erlang_cookie")

  @spec control_token_file(Path.t()) :: Path.t()
  def control_token_file(root \\ state_root()), do: Path.join(root, "control_token")

  @spec github_webhook_secret_file(Path.t()) :: Path.t()
  def github_webhook_secret_file(root \\ state_root()), do: Path.join(root, "github_webhook_secret")

  @doc """
  The file the macOS app keeps its secrets in (`MigratingSecretStore` in `SecretStore.swift`): beside
  the packaged release's default state, where no `SYMPHONY_STATE_ROOT` moves it.
  """
  @spec app_secrets_file() :: Path.t()
  def app_secrets_file do
    Path.join([System.user_home!(), "Library", "Application Support", "symphony", @release_subdir, "secrets.json"])
  end

  @spec control_url_file() :: Path.t()
  def control_url_file do
    Path.join(state_root(), "control_url")
  end

  @spec set_state_root(Path.t()) :: :ok
  def set_state_root(root) when is_binary(root) do
    Application.put_env(@app, @state_root_override_key, Path.expand(root))
    :ok
  end

  @spec set_logs_root(Path.t()) :: :ok
  def set_logs_root(root) when is_binary(root) do
    expanded_root = Path.expand(root)
    Application.put_env(@app, @logs_root_override_key, expanded_root)
    Application.put_env(@app, :log_file, Path.join(expanded_root, "symphony.log"))
    :ok
  end

  @spec set_state_root_from_env() :: :ok
  def set_state_root_from_env do
    set_root_from_env(@state_root_env, :state_root)
  end

  @spec set_logs_root_from_env() :: :ok
  def set_logs_root_from_env do
    set_root_from_env(@logs_root_env, :logs_root)
  end

  defp set_root_from_env(env_name, app_env_key) do
    case env_root(env_name) do
      nil -> :ok
      root -> Application.put_env(@app, app_env_key, root)
    end

    :ok
  end

  defp configured_root(key) do
    @app
    |> Application.get_env(key)
    |> normalize_root()
  end

  defp env_root(name) do
    name
    |> System.get_env()
    |> normalize_root()
  end

  defp normalize_root(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      root -> Path.expand(root)
    end
  end

  defp normalize_root(_value), do: nil

  # On macOS, the app's folders under ~/Library. Elsewhere (a Linux server, CI), the XDG base
  # directories: state in the data home (`$XDG_DATA_HOME`, else ~/.local/share), logs in the state
  # home (`$XDG_STATE_HOME`, else ~/.local/state), so neither sits inside the other.
  defp default_state_root, do: maybe_append_release_subdir(base_state_root())

  defp base_state_root do
    case platform() do
      :darwin -> Path.join([System.user_home!(), "Library", "Application Support", "symphony"])
      _other -> Path.join(xdg_home("XDG_DATA_HOME", [".local", "share"]), "symphony")
    end
  end

  defp default_logs_root do
    case platform() do
      :darwin -> Path.join([System.user_home!(), "Library", "Logs", "symphony"])
      _other -> Path.join(xdg_home("XDG_STATE_HOME", [".local", "state"]), "symphony")
    end
    |> maybe_append_release_subdir()
  end

  # An XDG variable is used only when it names an absolute path, as the specification says.
  defp xdg_home(variable, fallback) do
    case System.get_env(variable) do
      "/" <> _rest = path -> path
      _unset_or_relative -> Path.join([System.user_home!() | fallback])
    end
  end

  # `:paths_platform` (`:darwin` or `:linux`) lets tests pick the platform's defaults.
  defp platform do
    case Application.get_env(@app, :paths_platform) do
      platform when platform in [:darwin, :linux] -> platform
      _unset -> elem(:os.type(), 1)
    end
  end

  defp maybe_append_release_subdir(base) do
    if running_as_release?(), do: Path.join(base, @release_subdir), else: base
  end

  # The release service runs as `symphony@127.0.0.1` (`SymphonyElixir.ReleaseNode`) while
  # `mix run` / escript runs default to `nonode@nohost`. Mnesia tags every
  # disc_copies replica with `node()`, so a single state dir can't be shared
  # across the two. Route the release to its own subdirectory so the two modes
  # never see each other's schema unless the operator explicitly opts in by
  # setting SYMPHONY_STATE_ROOT.
  defp running_as_release? do
    case Application.fetch_env(@app, :running_as_release) do
      {:ok, value} when is_boolean(value) -> value
      _ -> detect_packaged_release()
    end
  end

  defp detect_packaged_release do
    System.get_env(@release_root_env) not in [nil, ""]
  end
end
