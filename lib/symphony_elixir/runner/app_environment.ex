defmodule SymphonyElixir.Runner.AppEnvironment do
  @moduledoc """
  A QA pass's app environment in the run's sandbox: the products a target needs, started in the
  order `SymphonyElixir.RepoManifest.app_order/2` gives (each product's `app.needs` first).

  For each product with an `app`, on every platform, `start/2` runs its `prepare` steps in the
  sandbox, then its `start` (in the background when `foreground`, holding the process until
  `stop/1`), and waits for `ready` (a URL answering 2xx, or a command exiting 0) for at most
  `ready_timeout_ms`. Only the launch of a desktop app (`desktop_app?/1`: a macOS app, run by
  `symphony-desktop` in the host's desktop session) is not done here: its UI adapter launches it
  (`ui.target`), and nothing is written for `symphony-desktop`.

  Each command runs in its own process group (an Erlang port's OS process leads its own session),
  and a stop signals the whole group: TERM, then KILL after a grace period. A dev server a script
  started in the background goes with it, so a later start never finds the old one on its port.

  A foreground app's keeper writes a record of its process group while it runs (`records_dir/1`:
  its `pgid`, product, command, the runner's OS pid as `owner` and the keeper's Erlang pid), and
  removes it once the group is gone. A runner killed before it could stop its apps leaves its
  record, so `start/2` first stops every group whose record no live start holds: its owner is gone,
  or it is this runner's and its keeper is gone (TERM, a grace period, then KILL). A group that
  refuses the signal, and a record of another live runner, are kept. Then, before a product's
  `start`, the port of its local ready URL must be free: a leftover of this runner's is stopped and
  the port checked once more; any other holder (`SymphonyElixir.Runner.PortHolder`: another start of
  this runner, another user's process, one no record names) is never stopped, and the start fails
  as `{:port_held, product, port, holder}` (a holder it could not name carries why, as
  `{:unnamed, reason}`). `close_owned/1` stops what this runner still holds.

  Every command gets only the allow-listed variables of the runner's environment (`PATH`, `HOME`,
  `TMPDIR` and zsh's `TMPPREFIX`, `LANG`, `LC_*`, the CA bundle the host agent names (`SSL_CERT_FILE`, `HEX_CACERTS_PATH`:
  a macOS sandbox cannot read the system's roots any other way), and the proxy variables `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` and their
  lowercase forms, with `NODE_USE_ENV_PROXY`, which has Node read them: in the sandbox the only way out is the host agent's proxy, and they hold no
  credential; one whose URL carries userinfo is dropped), the tools' homes the runner set
  (`SymphonyElixir.Runner.ToolHomes`: `MIX_HOME`, `GOPATH`, ...; without them mise points them into
  the host's read-only runtime cache), the product's `app.env`, the step's own `env`, and the secrets named
  in `app.secrets`, read through the run's secret reader, and the connection variables of the
  services the run started (the `service_env` option: `DATABASE_URL`, `REDIS_URL`, ...,
  `SymphonyElixir.Runner.AppServices.connection_env/1`), which `app.env` and the secrets override.
  Nothing else of the runner's environment (its run token, the model's credentials, a
  `DATABASE_URL` no started service gives) reaches the app. What leaves this module of the app's
  output (`log_lines/2`, `log_contents/2`, error messages) has the secrets' values redacted.

  What the commands print goes to one log file per product in `log_directory`
  (`app-<product>.log`), as they print it, secrets included, so the directory is none a pass's files
  are kept from (`SymphonyElixir.Runner.QaEvidence.log_folder/1`). `ui_logs` reads it redacted,
  and `ui_app_status` names a redacted copy as a crash report when a started app exits. `app.services` are the host's, started beside the sandbox
  (`SymphonyElixir.Runner.AppServices`), started and ready before the first product's `prepare`:
  this module starts none, and passes their connection variables on (`service_env`).
  """

  alias SymphonyElixir.AgentEnv
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.{BuildStore, PortHolder, Prepare, Runtimes, SecretRedaction, ToolHomes}

  require Logger

  @local_hosts ["localhost", "127.0.0.1", "::1", "0.0.0.0"]
  @port_probe_timeout_ms 1_000
  @stop_grace_ms 2_000
  # How long a killed group has to be gone: a busy machine ends it a moment after the signal.
  @killed_within_ms 5_000
  @close_wait_ms 10_000
  @kept_variables ~w(PATH HOME TMPDIR TMPPREFIX LANG SSL_CERT_FILE HEX_CACERTS_PATH HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy NODE_USE_ENV_PROXY)
  @ready_timeout_ms 120_000
  @command_timeout_ms 600_000
  @ready_poll_ms 500
  @ready_check_timeout_ms 5_000
  @tail_bytes 4_000

  defstruct products: [], started: [], options: []

  @typedoc "One product started: its name, its log file and the process holding its foreground app, if any."
  @type started :: %{
          product: String.t(),
          log: Path.t(),
          keeper: pid() | nil,
          stop: map() | nil,
          environment: [{charlist(), charlist() | false}],
          secret_values: [String.t()],
          directory: Path.t()
        }

  @type t :: %__MODULE__{products: [String.t()], started: [started()], options: keyword()}

  @typedoc "How a started product's app is: running, or exited with its status."
  @type health :: %{product: String.t(), log: Path.t(), state: :running | {:exited, integer()}}

  @doc "Whether a product's app runs on the host's desktop rather than in the sandbox: a macOS app."
  @spec desktop_app?(Product.t()) :: boolean()
  def desktop_app?(%Product{platform: platform}), do: platform == :macos

  @typedoc "Secrets the run holds no value for: the product whose app names them, and their names."
  @type missing_secrets :: {:missing_secrets, String.t(), [String.t()]}

  @typedoc """
  A `prepare` step that exited non-zero: the change's own code did not build. The product, the
  step's command, its exit status and the end of what it printed, secrets redacted.
  """
  @type build_failed :: {:build_failed, String.t(), build()}

  @typedoc "A command that exited non-zero: the command, its exit status and the end of what it printed."
  @type build :: %{command: String.t(), exit_status: pos_integer(), output: String.t()}

  @typedoc """
  A port the product's server needs (its local ready URL's), held by a process the start must not
  stop: the product, the port, and the holder (`SymphonyElixir.Runner.PortHolder.holder/0`, with
  the `product` of this runner's environment that holds it, if one does), or `{:unnamed, reason}`
  when it could not be named, with the lookup's error (`SymphonyElixir.Runner.PortHolder.lookup/2`).
  """
  @type port_held :: {:port_held, String.t(), :inet.port_number(), map() | nil | {:unnamed, term()}}

  @doc """
  Starts `products` in order (see the moduledoc). Options: `workspace` (required), `log_directory`
  (required), `secrets` (the run's secret reader, `name -> value | nil`), `toolchain` (its
  runtimes wrap each command), `service_env` (the started services' connection variables), `ready_timeout_ms` and `command_timeout_ms`. On a failure the
  products already started are stopped and the answer says which step failed, with the end of
  what it printed; a `prepare` step that exited non-zero is `{:build_failed, product, build}`
  (`t:build_failed/0`), since it builds the change's own code; or, when the run holds no value for
  secrets a product's app names, `{:missing_secrets, product, names}`, since only a person can give
  them; or, when the port its server needs is held by a process it must not stop,
  `{:port_held, product, port, holder}` (`t:port_held/0`).

  More options: `records_dir` (`records_dir/1`), `signal` (`signal/2` by default), `stop_grace_ms`,
  `agent_socket` (the host agent's, which names a port's holder on macOS) and `port_holder` (a
  function of a port answering as `SymphonyElixir.Runner.PortHolder.lookup/2`).

  The output an error carries is the end of what the command that failed printed itself, never what the
  product's earlier commands (its build) left in the log before it.
  """
  @typedoc "Why a start failed (see `start/2`)."
  @type start_error :: String.t() | missing_secrets() | build_failed() | port_held()

  @spec start([Product.t()], keyword()) :: {:ok, t()} | {:error, start_error()}
  def start(products, options) do
    environment = %__MODULE__{products: Enum.map(products, & &1.name), options: options}
    sweep(options)

    Enum.reduce_while(products, {:ok, environment}, fn product, {:ok, environment} ->
      case start_product(product, options) do
        :skipped ->
          {:cont, {:ok, environment}}

        {:ok, started} ->
          {:cont, {:ok, %{environment | started: environment.started ++ [started]}}}

        {:error, reason} ->
          stop(environment)
          {:halt, {:error, reason}}
      end
    end)
  end

  defp start_product(%Product{app: nil}, _options), do: :skipped

  defp start_product(%Product{name: name, app: app}, options) do
    log = log_path(Keyword.fetch!(options, :log_directory), name)
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, "")

    with {:ok, environment, secret_values} <- environment(app, options),
         started = %{
           product: name,
           log: log,
           keeper: nil,
           stop: app.stop,
           environment: environment,
           secret_values: secret_values,
           directory: Keyword.fetch!(options, :workspace)
         },
         :ok <- run_prepare(app.prepare, started, options),
         :ok <- check_port(app, name, options),
         {:ok, started} <- run_start(app, name, started, options),
         :ok <- await_ready(app.ready, started, options) do
      {:ok, started}
    else
      {:error, reason, started} ->
        stop_started(started, options)
        {:error, "#{name}: #{reason}"}

      {:error, {:missing_secrets, secrets}} ->
        {:error, {:missing_secrets, name, secrets}}

      {:error, {:build_failed, build}} ->
        {:error, {:build_failed, name, build}}

      {:error, {:port_held, _product, _port, _holder} = held} ->
        {:error, held}

      {:error, reason} ->
        {:error, "#{name}: #{reason}"}
    end
  end

  @doc "The log file of product `name` in `log_directory`."
  @spec log_path(Path.t(), String.t()) :: Path.t()
  def log_path(log_directory, name), do: Path.join(log_directory, "app-#{String.replace(name, ~r/[^A-Za-z0-9_.-]/, "_")}.log")

  # The app's variables: the allow-listed ones of the runner, then the started services' connection
  # variables (`service_env`), then app.env, then its secrets. A secret the reader does not hold
  # stops the start, naming them (never a value). The secrets' values come back too, to redact
  # what the app prints.
  defp environment(%App{env: env, secrets: secrets}, options) do
    read_secret = Keyword.get(options, :secrets, fn _name -> nil end)
    missing = Enum.reject(secrets, &read_secret.(&1))

    if missing == [] do
      secret_values = Map.new(secrets, &{&1, read_secret.(&1)})
      values = options |> Keyword.get(:service_env, %{}) |> Map.merge(env) |> Map.merge(secret_values)
      variables = Enum.map(values, fn {name, value} -> {String.to_charlist(name), String.to_charlist(value)} end)
      {:ok, unset_variables(Map.keys(values)) ++ variables, SecretRedaction.values(secrets, read_secret)}
    else
      {:error, {:missing_secrets, missing}}
    end
  end

  @doc "The words for secrets the run holds no value for, as an error names them."
  @spec missing_secrets_text([String.t()]) :: String.t()
  def missing_secrets_text(secrets), do: "the run holds no value for the secrets #{Enum.join(secrets, ", ")}"

  defp unset_variables(set) do
    for {name, value} <- System.get_env(),
        not kept?(name, value),
        name not in set,
        do: {String.to_charlist(name), false}
  end

  defp kept?(name, value) do
    (name in @kept_variables or name in ToolHomes.names() or String.starts_with?(name, "LC_")) and not AgentEnv.credentialed_proxy?(name, value)
  end

  defp run_steps([], _label, _started, _options), do: :ok

  defp run_steps([step | rest], label, started, options) do
    started = printing_from_here(started)

    case run_command(step, started, options) do
      {:ok, 0} -> run_steps(rest, label, started, options)
      {:ok, status} -> {:error, "#{label} `#{step["run"]}` exited with status #{status}: #{redacted_tail(started)}"}
      {:error, reason} -> {:error, "#{label} `#{step["run"]}` #{reason}: #{redacted_tail(started)}"}
    end
  end

  # A prepare step builds the change's own code: one that exits non-zero is the change's build
  # failure, kept apart from a step that could not run or did not end, which is the environment's.
  defp run_prepare([], _started, _options), do: :ok

  defp run_prepare([step | rest], started, options) do
    started = printing_from_here(started)

    case run_command(step, started, options) do
      {:ok, 0} -> run_prepare(rest, started, options)
      {:ok, status} -> {:error, {:build_failed, build(step, status, started)}}
      {:error, reason} -> {:error, "prepare `#{step["run"]}` #{reason}: #{redacted_tail(started)}"}
    end
  end

  defp build(step, status, started), do: %{command: step["run"], exit_status: status, output: redacted_tail(started)}

  defp run_start(%App{start: nil}, _name, started, _options), do: {:ok, started}

  defp run_start(%App{start: step, foreground: true}, name, started, options) do
    started = printing_from_here(started)
    record = %{directory: records_dir(options), product: name, command: step["run"]}
    {:ok, keeper} = __MODULE__.Keeper.start_link(spawn_options(step, started, options), started.log, record)
    {:ok, %{started | keeper: keeper}}
  end

  defp run_start(%App{start: step}, _name, started, options) do
    case run_steps([step], "start", started, options) do
      :ok -> {:ok, started}
      {:error, reason} -> {:error, reason, started}
    end
  end

  # The ready check runs until it passes, the app's foreground process exits, or the bound.
  defp await_ready(nil, _started, _options), do: :ok

  defp await_ready(ready, started, options) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(options, :ready_timeout_ms, @ready_timeout_ms)
    poll_ready(ready, started, options, deadline)
  end

  # An app that exited is never ready, whatever answers on its port.
  defp poll_ready(ready, started, options, deadline) do
    cond do
      exited = exit_status(started.keeper) ->
        {:error, "exited with status #{exited} before `#{ready}` answered: #{printed(started)}", started}

      ready?(ready, started, options) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, "was not ready: `#{ready}` did not answer within #{Keyword.get(options, :ready_timeout_ms, @ready_timeout_ms)} ms: #{printed(started)}", started}

      true ->
        Process.sleep(@ready_poll_ms)
        poll_ready(ready, started, options, deadline)
    end
  end

  defp ready?("http" <> _rest = url, _started, _options) do
    match?({:ok, %Req.Response{status: status}} when status in 200..299, Req.get(url, retry: false, receive_timeout: @ready_check_timeout_ms))
  end

  defp ready?(command, started, options), do: run_command(%{"run" => command}, started, Keyword.put(options, :command_timeout_ms, @ready_check_timeout_ms)) == {:ok, 0}

  defp exit_status(nil), do: nil

  defp exit_status(keeper) do
    case __MODULE__.Keeper.state(keeper) do
      {:exited, status} -> status
      :running -> nil
    end
  end

  @doc "How each started product's app is: a product with a foreground process reports whether it still runs."
  @spec health(t()) :: [health()]
  def health(%__MODULE__{started: started}) do
    for product <- started do
      state = if status = exit_status(product.keeper), do: {:exited, status}, else: :running
      %{product: product.product, log: product.log, state: state}
    end
  end

  @doc """
  The last `count` lines each started product printed, oldest first, with the product's name; secrets
  redacted. Its first `earlier` lines (`log_line_counts/1`, taken before) are left out.
  """
  @spec log_lines(t(), pos_integer(), %{String.t() => non_neg_integer()}) :: [{String.t(), String.t()}]
  def log_lines(%__MODULE__{started: started}, count, earlier \\ %{}) do
    for product <- started,
        line <- product |> lines() |> Enum.drop(Map.get(earlier, product.product, 0)) |> Enum.take(-count),
        do: {product.product, line}
  end

  @doc "How many lines each started product has printed so far, by its name: `log_lines/3`'s `earlier`."
  @spec log_line_counts(t()) :: %{String.t() => non_neg_integer()}
  def log_line_counts(%__MODULE__{started: started}), do: Map.new(started, &{&1.product, length(lines(&1))})

  defp lines(started), do: started |> redacted_log() |> String.split("\n", trim: true)

  @doc "What started product `name` printed, secrets redacted (empty for a product not started)."
  @spec log_contents(t(), String.t()) :: String.t()
  def log_contents(%__MODULE__{started: started}, name) do
    case Enum.find(started, &(&1.product == name)) do
      nil -> ""
      product -> redacted_log(product)
    end
  end

  defp redacted_log(started), do: started.log |> read_log() |> SecretRedaction.redact(started.secret_values)

  # What `started`'s log holds now came before the command about to run: its own output starts after it.
  defp printing_from_here(started), do: Map.put(started, :earlier_bytes, byte_size(read_log(started.log)))

  # The end of what the last command wrote to the log (see `start/2`).
  defp redacted_tail(%{earlier_bytes: earlier} = started) do
    log = read_log(started.log)
    log |> binary_part(min(earlier, byte_size(log)), max(byte_size(log) - earlier, 0)) |> SecretRedaction.redact(started.secret_values) |> last_part()
  end

  defp printed(started), do: with("" <- started |> redacted_tail() |> String.trim_trailing(), do: "it printed nothing")

  @doc """
  Runs `step` (a manifest step: `run`, optional `dir` and `env`) once in the sandbox, with the
  variables `product`'s app gets, as `ui_install` builds one of its `app.builds`: its exit status,
  or why it could not run. What it prints is added to the product's log; a step that exits
  non-zero also answers the end of what it printed, secrets redacted. `options` as `start/2`'s.
  """
  @spec run_step(Product.t(), map(), keyword()) ::
          {:ok, 0} | {:exited, pos_integer(), String.t()} | {:error, String.t()}
  def run_step(%Product{name: name, app: app}, step, options) do
    log = log_path(Keyword.fetch!(options, :log_directory), name)
    File.mkdir_p!(Path.dirname(log))

    with {:ok, environment, secret_values} <- environment(app || %App{}, options),
         started = printing_from_here(%{log: log, environment: environment, secret_values: secret_values, directory: Keyword.fetch!(options, :workspace)}),
         {:ok, status} when status != 0 <- run_command(step, started, options) do
      {:exited, status, redacted_tail(started)}
    else
      {:error, {:missing_secrets, secrets}} -> {:error, missing_secrets_text(secrets)}
      other -> other
    end
  end

  @doc "The end of a log file, for an error message."
  @spec tail(Path.t()) :: String.t()
  def tail(log), do: log |> read_log() |> last_part()

  defp last_part(text), do: if(byte_size(text) > @tail_bytes, do: "…" <> SecretRedaction.last_bytes(text, @tail_bytes), else: text)

  defp read_log(log) do
    case File.read(log) do
      {:ok, contents} -> contents
      {:error, _reason} -> ""
    end
  end

  # -- what earlier passes left behind ------------------------------------------------

  @doc """
  The folder of the records of the foreground apps started (see the moduledoc): the `records_dir`
  option, else the application's `app_environment_records_dir`, else
  `$HOME/.symphony/app-environments`, which a sandbox's user writes and keeps across runs.
  """
  @spec records_dir(keyword()) :: Path.t()
  def records_dir(options), do: Keyword.get(options, :records_dir) || Application.get_env(:symphony_elixir, :app_environment_records_dir, default_records_dir())

  @doc """
  The records' folder of a machine whose starts follow one another (a sandbox, a CI runner): a start there stops what
  one that was killed left. The unit tests' configuration names a folder of each test run's own instead, so a check
  that starts real apps under `mix test` passes this one as `records_dir`.
  """
  @spec default_records_dir() :: Path.t()
  def default_records_dir, do: Path.join(System.user_home!(), ".symphony/app-environments")

  @doc """
  Sends `signal` (`-TERM`, `-KILL`, `-0`) to `target` (a pid, or `-<pgid>` for a process group):
  `:ok`, or why not: `:esrch` when no such process is left, `:eperm` when it is another user's or
  outside the sandbox, else what `kill` said.
  """
  @spec signal(String.t(), String.t()) :: :ok | {:error, :esrch | :eperm | String.t()}
  def signal(signal, target) do
    case System.cmd("kill", [signal, "--", target], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, _status} -> {:error, kill_error(output)}
    end
  end

  defp kill_error(output) do
    cond do
      output =~ ~r/no such process/i -> :esrch
      output =~ ~r/not permitted/i -> :eperm
      true -> String.trim(output)
    end
  end

  # Stops the process group of every record no live start holds: one whose runner (its owner OS
  # process) is gone, or one of this runner whose keeper is gone. A record whose owner answers
  # EPERM is another user's runner, alive: it is kept, as is one whose group refuses the kill.
  defp sweep(options) do
    for record <- records(options), stale?(record, options), do: stop_record(record, options)
    :ok
  end

  defp records(options) do
    directory = records_dir(options)

    case File.ls(directory) do
      {:ok, names} -> for name <- Enum.sort(names), String.ends_with?(name, ".json"), record = read_record(Path.join(directory, name)), do: record
      {:error, _reason} -> []
    end
  end

  defp read_record(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{"pgid" => pgid, "owner" => owner, "keeper" => keeper} = record} when is_integer(pgid) and is_binary(owner) and is_binary(keeper) <- Jason.decode(contents) do
      %{path: path, pgid: pgid, owner: owner, keeper: keeper, product: record["product"]}
    else
      _unreadable -> nil
    end
  end

  defp stale?(%{owner: owner} = record, options) do
    if owner == System.pid(), do: not keeper_alive?(record.keeper), else: signaller(options).("-0", owner) == {:error, :esrch}
  end

  defp keeper_alive?(keeper) do
    pid = keeper_pid(keeper)
    pid != nil and Process.alive?(pid)
  end

  # The keeper's Erlang pid, written as text: a pid of this node, else nil.
  defp keeper_pid(keeper) do
    pid = keeper |> String.to_charlist() |> :erlang.list_to_pid()
    if node(pid) == node(), do: pid
  rescue
    ArgumentError -> nil
  end

  # TERM, a grace period, then KILL and the group's end: the next server finds its port free. The record goes once
  # the group took the signals or was gone.
  defp stop_record(record, options) do
    signal = signaller(options)
    group = "-#{record.pgid}"

    case signal.("-TERM", group) do
      :ok ->
        now = System.monotonic_time(:millisecond)

        unless group_gone?(signal, group, now + Keyword.get(options, :stop_grace_ms, @stop_grace_ms)) do
          signal.("-KILL", group)
          group_gone?(signal, group, System.monotonic_time(:millisecond) + @killed_within_ms)
        end

        forget(record)

      {:error, :esrch} ->
        forget(record)

      {:error, reason} ->
        Logger.warning("App environment: the process group #{record.pgid} of #{record.product} an earlier pass left could not be stopped: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp group_gone?(signal, group, deadline) do
    cond do
      signal.("-0", group) != :ok ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(50)
        group_gone?(signal, group, deadline)
    end
  end

  defp forget(record) do
    _removed = File.rm(record.path)
    :ok
  end

  defp signaller(options), do: Keyword.get(options, :signal, &signal/2)

  # The port of a ready URL on this host is the port the product's server needs. Held by another
  # process before the start, it is a leftover of this runner's own (stopped, then checked once
  # more), or it is a holder Symphony never stops: the start fails, naming the port and the holder.
  defp check_port(%App{start: nil}, _name, _options), do: :ok

  defp check_port(%App{ready: ready}, name, options) do
    port = local_port(ready)
    if port && listening?(port), do: claim_port(name, port, options), else: :ok
  end

  defp local_port("http" <> _rest = url) do
    uri = URI.parse(url)
    if uri.scheme in ["http", "https"] and uri.host in @local_hosts, do: uri.port
  end

  defp local_port(_ready), do: nil

  defp listening?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], @port_probe_timeout_ms) do
      {:ok, socket} -> :gen_tcp.close(socket) == :ok
      {:error, _reason} -> false
    end
  end

  defp claim_port(name, port, options) do
    case port_holder(options).(port) do
      :none -> :ok
      {:ok, holder} -> claim_from(holder, name, port, options)
      {:error, reason} -> {:error, {:port_held, name, port, {:unnamed, reason}}}
    end
  end

  defp claim_from(holder, name, port, options) do
    record = Enum.find(records(options), &(&1.pgid == holder.pgid))

    cond do
      record == nil -> {:error, {:port_held, name, port, holder}}
      not stale?(record, options) -> {:error, {:port_held, name, port, Map.put(holder, :product, record.product)}}
      stop_record(record, options) == :ok and not listening?(port) -> :ok
      true -> {:error, {:port_held, name, port, holder}}
    end
  end

  defp port_holder(options), do: Keyword.get(options, :port_holder, &PortHolder.lookup(&1, Keyword.take(options, [:agent_socket])))

  @unnamed "a process Symphony could not name"

  @doc "The words for a port a product's server needs and another process holds (`t:port_held/0`)."
  @spec port_held_text(port_held()) :: String.t()
  def port_held_text({:port_held, product, port, holder}), do: "#{product} could not start: port #{port}, which its server needs, is held by #{holder_text(holder)}"

  defp holder_text(nil), do: @unnamed
  defp holder_text({:unnamed, reason}), do: "#{@unnamed}: #{unnamed_text(reason)}"
  defp holder_text(%{product: owner} = holder), do: "#{owner}'s app environment, still running (#{process_text(holder)})"
  defp holder_text(holder), do: process_text(holder)

  # Why the host agent could not name a port's holder (`SymphonyElixir.Runner.PortHolder.agent/2`).
  defp unnamed_text({:port_holder_refused, 404, _body}),
    do: "the host agent does not answer /run/port-holder (HTTP 404), its build is older than this runner"

  defp unnamed_text({:port_holder_refused, status, _body}), do: "the host agent refused /run/port-holder (HTTP #{status})"
  defp unnamed_text(:no_agent_socket), do: "no host agent socket to ask"
  defp unnamed_text({:port_holder_unreadable, _body}), do: "the host agent's answer could not be read"
  defp unnamed_text(other), do: "the host agent could not be asked (#{FailureCause.describe(other)})"

  defp process_text(holder), do: "#{holder.command}, pid #{holder.pid}, process group #{holder.pgid}, user #{holder.user}"

  @doc """
  Stops every foreground app this runner (this BEAM) started that a record still names: the runner
  calls it when its walk was killed (a cancel, a crash, a stop that did not end in time), so no app
  outlives the runner, whatever became of the process that held it. A keeper still alive is waited
  for first, up to `wait_ms` in all, as it stops its own group. Options: `records_dir`, `signal`,
  `stop_grace_ms` and `wait_ms`.
  """
  @spec close_owned(keyword()) :: :ok
  def close_owned(options \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(options, :wait_ms, @close_wait_ms)

    for record <- records(options), record.owner == System.pid() do
      await_keeper(keeper_pid(record.keeper), deadline)
      stop_record(record, options)
    end

    :ok
  end

  defp await_keeper(nil, _deadline), do: :ok

  defp await_keeper(keeper, deadline) do
    monitor = Process.monitor(keeper)

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> Process.demonitor(monitor, [:flush])
    end
  end

  @doc "Stops every started product, last first: its `app.stop` step, then its foreground process."
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{started: started, options: options}) do
    started |> Enum.reverse() |> Enum.each(&stop_started(&1, options))
  end

  defp stop_started(started, options) do
    if started.stop, do: run_command(started.stop, started, options)
    if started.keeper, do: __MODULE__.Keeper.stop(started.keeper)
    :ok
  end

  defp run_command(step, started, options) do
    __MODULE__.Keeper.run(spawn_options(step, started, options), started.log, Keyword.get(options, :command_timeout_ms, @command_timeout_ms))
  end

  defp spawn_options(step, started, options) do
    step = BuildStore.stored(step)
    command = Prepare.in_runtimes(step["run"], Keyword.get(options, :toolchain), Keyword.get_lazy(options, :added_runtimes, &Runtimes.added/0))
    variables = Enum.map(step["env"] || %{}, fn {name, value} -> {String.to_charlist(name), String.to_charlist(value)} end)
    directory = Path.join(started.directory, step["dir"] || ".")
    environment = started.environment ++ variables
    [:binary, :exit_status, :stderr_to_stdout, args: ["-c", command], cd: directory, env: environment]
  end

  defmodule Keeper do
    @moduledoc """
    Holds one command of an app environment: writes what it prints to the product's log and keeps
    its exit status. `run/3` runs a command to its end (or its bound); `start_link/2` keeps one in
    the background, as a foreground app's `start`, until `stop/1`.
    """

    use GenServer

    @stop_grace_ms 2_000
    # How long a killed group has to be gone: a busy machine ends it a moment after the signal.
    @killed_within_ms 5_000

    @doc "Runs a command to its end and answers its exit status, or why it did not end."
    @spec run(keyword(), Path.t(), pos_integer()) :: {:ok, integer()} | {:error, String.t()}
    def run(port_options, log, timeout_ms) do
      {:ok, keeper} = GenServer.start(__MODULE__, {port_options, log, self(), nil})
      monitor = Process.monitor(keeper)

      receive do
        {__MODULE__, ^keeper, {:exited, status}} ->
          Process.demonitor(monitor, [:flush])
          stop(keeper)
          {:ok, status}

        {:DOWN, ^monitor, :process, _pid, reason} ->
          {:error, "could not run: #{FailureCause.describe(reason)}"}
      after
        timeout_ms ->
          Process.demonitor(monitor, [:flush])
          stop(keeper)
          {:error, "did not end within #{timeout_ms} ms"}
      end
    end

    @doc """
    Starts a command in the background. With `record` (`%{directory, product, command}`), its
    process group is recorded in `directory` while it runs (see the moduledoc of
    `SymphonyElixir.Runner.AppEnvironment`).
    """
    @spec start_link(keyword(), Path.t(), map() | nil) :: GenServer.on_start()
    def start_link(port_options, log, record \\ nil), do: GenServer.start_link(__MODULE__, {port_options, log, nil, record})

    @doc "Whether the command still runs, or how it exited."
    @spec state(pid()) :: :running | {:exited, integer()}
    def state(keeper), do: GenServer.call(keeper, :state)

    @doc "Stops the command: its process group is sent TERM, then KILL after a grace period."
    @spec stop(pid()) :: :ok
    def stop(keeper) do
      GenServer.stop(keeper, :normal)
    catch
      :exit, _reason -> :ok
    end

    # The port's OS process leads its own session, so its pid is its process group's id. A keeper
    # run for a caller (`run/3`) ends with it.
    @impl true
    def init({port_options, log, notify, record}) do
      Process.flag(:trap_exit, true)
      if notify, do: Process.monitor(notify)
      port = Port.open({:spawn_executable, "/bin/sh"}, port_options)
      process_group = process_group(port)
      record = write_record(record, process_group)
      {:ok, %{port: port, process_group: process_group, log: log, notify: notify, state: :running, record: record}}
    end

    # A command that ends at once can close its port before the pid is read: it has no group left
    # to stop.
    defp process_group(port), do: with({:os_pid, pid} <- Port.info(port, :os_pid), do: pid)

    @impl true
    def handle_call(:state, _from, keeper), do: {:reply, keeper.state, keeper}

    @impl true
    def handle_info({port, {:data, data}}, %{port: port} = keeper) do
      File.write(keeper.log, data, [:append])
      {:noreply, keeper}
    end

    def handle_info({port, {:exit_status, status}}, %{port: port} = keeper) do
      if keeper.notify, do: send(keeper.notify, {__MODULE__, self(), {:exited, status}})
      {:noreply, %{keeper | state: {:exited, status}}}
    end

    def handle_info({:DOWN, _monitor, :process, notify, _reason}, %{notify: notify} = keeper), do: {:stop, :normal, keeper}

    def handle_info(_message, keeper), do: {:noreply, keeper}

    # The whole group goes, the background processes the command left included, even when the
    # command itself has already exited.
    @impl true
    def terminate(_reason, %{process_group: nil}), do: :ok

    def terminate(_reason, %{process_group: process_group} = keeper) do
      group = "-#{process_group}"

      if signal(["-TERM", group]) and not gone?(group, System.monotonic_time(:millisecond) + @stop_grace_ms) do
        signal(["-KILL", group])
        gone?(group, System.monotonic_time(:millisecond) + @killed_within_ms)
      end

      # The record goes with the group; a group that is still there keeps it, for the next sweep.
      if Map.get(keeper, :record) && not signal(["-0", group]), do: File.rm(keeper.record)
      :ok
    end

    # The record of a foreground app's group, written as it starts; nil when it has none.
    defp write_record(record, group) when is_nil(record) or is_nil(group), do: nil

    defp write_record(record, group) do
      path = Path.join(record.directory, "#{group}.json")
      keeper = self() |> :erlang.pid_to_list() |> to_string()
      body = Jason.encode!(%{pgid: group, product: record.product, command: record.command, owner: System.pid(), keeper: keeper})

      with :ok <- File.mkdir_p(record.directory),
           :ok <- File.write(path, body) do
        path
      else
        {:error, _reason} -> nil
      end
    end

    defp gone?(group, deadline) do
      cond do
        not signal(["-0", group]) ->
          true

        System.monotonic_time(:millisecond) >= deadline ->
          false

        true ->
          Process.sleep(50)
          gone?(group, deadline)
      end
    end

    # Whether the group took the signal: false once no process of it is left.
    defp signal([signal, group]), do: match?({_output, 0}, System.cmd("kill", [signal, "--", group], stderr_to_stdout: true))
  end
end
