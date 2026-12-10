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

  Every command gets only the allow-listed variables of the runner's environment (`PATH`, `HOME`,
  `TMPDIR`, `LANG`, `LC_*`, the CA bundle the host agent names (`SSL_CERT_FILE`, `HEX_CACERTS_PATH`:
  a macOS sandbox cannot read the system's roots any other way), and the proxy variables `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` and their
  lowercase forms: in the sandbox the only way out is the host agent's proxy, and they hold no
  credential; one whose URL carries userinfo is dropped), the tools' homes the runner set
  (`SymphonyElixir.Runner.ToolHomes`: `MIX_HOME`, `GOPATH`, ...; without them mise points them into
  the host's read-only runtime cache), the product's `app.env`, the step's own `env`, and the secrets named
  in `app.secrets`, read through the run's secret reader. Nothing else of the runner's environment
  (its run token, the model's credentials) reaches the app. What leaves this module of the app's
  output (`log_lines/2`, `log_contents/2`, error messages) has the secrets' values redacted.

  What the commands print goes to one log file per product in `log_directory`
  (`app-<product>.log`), which `ui_logs` reads and `ui_app_status` names as a crash report when a
  started app exits. `app.services` are the host's, started beside the sandbox
  (`SymphonyElixir.Runner.AppServices`): this module starts none.
  """

  alias SymphonyElixir.AgentEnv
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.{Prepare, ToolHomes}

  @kept_variables ~w(PATH HOME TMPDIR LANG SSL_CERT_FILE HEX_CACERTS_PATH HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy)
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

  @doc """
  Starts `products` in order (see the moduledoc). Options: `workspace` (required), `log_directory`
  (required), `secrets` (the run's secret reader, `name -> value | nil`), `toolchain` (its
  runtimes wrap each command), `ready_timeout_ms` and `command_timeout_ms`. On a failure the
  products already started are stopped and the answer says which step failed, with the end of
  what it printed; a `prepare` step that exited non-zero is `{:build_failed, product, build}`
  (`t:build_failed/0`), since it builds the change's own code; or, when the run holds no value for
  secrets a product's app names, `{:missing_secrets, product, names}`, since only a person can give
  them.
  """
  @spec start([Product.t()], keyword()) :: {:ok, t()} | {:error, String.t() | missing_secrets() | build_failed()}
  def start(products, options) do
    environment = %__MODULE__{products: Enum.map(products, & &1.name), options: options}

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

    with {:ok, environment, secret_values} <- environment(app, Keyword.get(options, :secrets, fn _name -> nil end)),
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
         {:ok, started} <- run_start(app, started, options),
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

      {:error, reason} ->
        {:error, "#{name}: #{reason}"}
    end
  end

  @doc "The log file of product `name` in `log_directory`."
  @spec log_path(Path.t(), String.t()) :: Path.t()
  def log_path(log_directory, name), do: Path.join(log_directory, "app-#{String.replace(name, ~r/[^A-Za-z0-9_.-]/, "_")}.log")

  # The app's variables: the allow-listed ones of the runner, then app.env, then its secrets. A
  # secret the reader does not hold stops the start, naming them (never a value). The secrets'
  # values come back too, to redact what the app prints.
  defp environment(%App{env: env, secrets: secrets}, read_secret) do
    missing = Enum.reject(secrets, &read_secret.(&1))

    if missing == [] do
      secret_values = Map.new(secrets, &{&1, read_secret.(&1)})
      values = Map.merge(env, secret_values)
      variables = Enum.map(values, fn {name, value} -> {String.to_charlist(name), String.to_charlist(value)} end)
      {:ok, unset_variables(Map.keys(values)) ++ variables, secret_values |> Map.values() |> Enum.reject(&(&1 == ""))}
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
    case run_command(step, started, options) do
      {:ok, 0} -> run_prepare(rest, started, options)
      {:ok, status} -> {:error, {:build_failed, build(step, status, started)}}
      {:error, reason} -> {:error, "prepare `#{step["run"]}` #{reason}: #{redacted_tail(started)}"}
    end
  end

  defp build(step, status, started), do: %{command: step["run"], exit_status: status, output: redacted_tail(started)}

  defp run_start(%App{start: nil}, started, _options), do: {:ok, started}

  defp run_start(%App{start: step, foreground: true}, started, options) do
    {:ok, keeper} = __MODULE__.Keeper.start_link(spawn_options(step, started, options), started.log)
    {:ok, %{started | keeper: keeper}}
  end

  defp run_start(%App{start: step}, started, options) do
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
        {:error, "exited with status #{exited} before `#{ready}` answered: #{redacted_tail(started)}", started}

      ready?(ready, started, options) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, "was not ready: `#{ready}` did not answer within #{Keyword.get(options, :ready_timeout_ms, @ready_timeout_ms)} ms", started}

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

  @doc "The last `count` lines each started product printed, oldest first, with the product's name; secrets redacted."
  @spec log_lines(t(), pos_integer()) :: [{String.t(), String.t()}]
  def log_lines(%__MODULE__{started: started}, count) do
    for product <- started,
        line <- product |> redacted_log() |> String.split("\n", trim: true) |> Enum.take(-count),
        do: {product.product, line}
  end

  @doc "What started product `name` printed, secrets redacted (empty for a product not started)."
  @spec log_contents(t(), String.t()) :: String.t()
  def log_contents(%__MODULE__{started: started}, name) do
    case Enum.find(started, &(&1.product == name)) do
      nil -> ""
      product -> redacted_log(product)
    end
  end

  defp redacted_log(started), do: started.log |> read_log() |> redact(started.secret_values)
  defp redacted_tail(started), do: started.log |> tail() |> redact(started.secret_values)

  defp redact(text, secret_values), do: Enum.reduce(secret_values, text, &String.replace(&2, &1, "[redacted]"))

  @doc """
  Runs `step` (a manifest step: `run`, optional `dir` and `env`) once in the sandbox, with the
  variables `product`'s app gets, as `ui_install` builds one of its `app.builds`: its exit status,
  or why it could not run. What it prints is added to the product's log; a step that exits
  non-zero also answers the end of that log, secrets redacted. `options` as `start/2`'s.
  """
  @spec run_step(Product.t(), map(), keyword()) ::
          {:ok, 0} | {:exited, pos_integer(), String.t()} | {:error, String.t()}
  def run_step(%Product{name: name, app: app}, step, options) do
    log = log_path(Keyword.fetch!(options, :log_directory), name)
    File.mkdir_p!(Path.dirname(log))

    with {:ok, environment, secret_values} <- environment(app || %App{}, Keyword.get(options, :secrets, fn _name -> nil end)),
         started = %{log: log, environment: environment, secret_values: secret_values, directory: Keyword.fetch!(options, :workspace)},
         {:ok, status} when status != 0 <- run_command(step, started, options) do
      {:exited, status, redacted_tail(started)}
    else
      {:error, {:missing_secrets, secrets}} -> {:error, missing_secrets_text(secrets)}
      other -> other
    end
  end

  @doc "The end of a log file, for an error message."
  @spec tail(Path.t()) :: String.t()
  def tail(log) do
    contents = read_log(log)
    size = byte_size(contents)
    if size > @tail_bytes, do: "…" <> binary_part(contents, size - @tail_bytes, @tail_bytes), else: contents
  end

  defp read_log(log) do
    case File.read(log) do
      {:ok, contents} -> contents
      {:error, _reason} -> ""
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
    command = Prepare.in_runtimes(step["run"], Keyword.get(options, :toolchain))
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

    @doc "Runs a command to its end and answers its exit status, or why it did not end."
    @spec run(keyword(), Path.t(), pos_integer()) :: {:ok, integer()} | {:error, String.t()}
    def run(port_options, log, timeout_ms) do
      {:ok, keeper} = GenServer.start(__MODULE__, {port_options, log, self()})
      monitor = Process.monitor(keeper)

      receive do
        {__MODULE__, ^keeper, {:exited, status}} ->
          Process.demonitor(monitor, [:flush])
          stop(keeper)
          {:ok, status}

        {:DOWN, ^monitor, :process, _pid, reason} ->
          {:error, "could not run: #{inspect(reason)}"}
      after
        timeout_ms ->
          Process.demonitor(monitor, [:flush])
          stop(keeper)
          {:error, "did not end within #{timeout_ms} ms"}
      end
    end

    @doc "Starts a command in the background."
    @spec start_link(keyword(), Path.t()) :: GenServer.on_start()
    def start_link(port_options, log), do: GenServer.start_link(__MODULE__, {port_options, log, nil})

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
    def init({port_options, log, notify}) do
      Process.flag(:trap_exit, true)
      if notify, do: Process.monitor(notify)
      port = Port.open({:spawn_executable, "/bin/sh"}, port_options)
      {:ok, %{port: port, process_group: process_group(port), log: log, notify: notify, state: :running}}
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

    def terminate(_reason, %{process_group: process_group}) do
      group = "-#{process_group}"

      if signal(["-TERM", group]) and not gone?(group, System.monotonic_time(:millisecond) + @stop_grace_ms) do
        signal(["-KILL", group])
      end

      :ok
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
