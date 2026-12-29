defmodule SymphonyElixir.Runner.RunServices do
  @moduledoc """
  The services a remote run works with (a database, a cache, a queue), and the two tools the
  runner answers itself about them: `services` reads them, `start_service` starts one.

  A service starts for a run only when it is asked for. The manifest's `services` are the
  catalogue of what the repository knows (each one's image, version and port): a name such as
  `redis` is resolved from it (`SymphonyElixir.Runner.AppServices.named/3`), and nothing of it
  starts by itself but what the manifest says the run's apps and tests need, each unless it runs
  already: an app's services as the app is started (`start_for_app/5`), and a test runner's as it is
  run, by `run_tests` or a tests step (`start_for_tests/6`). Two kinds are started before the walk
  (`SymphonyElixir.Runner.Walk`): a QA run's products' services, and the ones the Conductor
  attached to the ticket's runs at planning (`spec.services`, `attached/1`,
  `SymphonyElixir.TicketServices`), so the agent finds them running.

    * `services` answers, for every service or the one named, whether the manifest declares it,
      whether it runs for this run, and how the run reaches it: its host, its port and the
      variables its clients read (`REDIS_URL`, `DATABASE_URL`, `FILE_STORAGE_ENDPOINT`, `AppServices.connection_env/2`),
      and, where the tests have their own place on it, the ones that differ for them (`tests_env`).
      The agent asks again whenever it needs them.
    * `start_service` has the host agent start one beside the sandbox, on its network
      (`AppServices.add/5`), next to the ones that run, until the run ends, and answers the same
      details. Asked for one that runs, it answers the same again.

  The services started for a run before its walk are made known with `provisioned/3`. Each service
  started is recorded on the ticket (`service.started`, with who asked for it: `manifest` for an
  app's and a test runner's, `conductor` for an attached one, `agent` for the tool's), and the runner keeps the run's list (`running/1`, a file beside
  the agent's env file), which each run starts anew.

  The variables of the running services reach every command of the run: the agent's shell through
  its env file (`SymphonyElixir.Runner.Runtimes.set_variables/2`), and the commands the runner
  starts (machine steps, `run_tests`, `run_checks`) through the runner's own environment
  (`SymphonyElixir.AgentEnv.pass_through/1`). They are the app's (`t:SymphonyElixir.Runner.AppServices.reader/0`);
  a test runner's command gets the tests' over them (`start_for_tests/6`), so the tests never read what the
  app, its seed or the agent's own commands stored, nor write where they do. With them goes `NO_PROXY` with the services' names: one
  that speaks HTTP (file-storage, elasticsearch) is on the sandbox's own network, and the host agent's proxy,
  which every other host is reached by, serves only what is outside it.
  """

  require Logger

  alias SymphonyElixir.{AgentEnv, RepoManifest}
  alias SymphonyElixir.Runner.{AppServices, ReportBuffer, Runtimes}

  @start_tool "start_service"
  @read_tool "services"
  @service_description "A name the manifest declares, a known name (redis, postgres, mysql, mariadb, valkey, mongodb, rabbitmq, nats, kafka, elasticsearch, file-storage, mailpit, ...) or a Docker Hub image (valkey/valkey:8)."
  @tool_specs [
    %{
      "name" => @read_tool,
      "description" =>
        "The services of this run (databases, caches, queues, file storage): for each, whether the repository's manifest declares it, whether it is running for this run, " <>
          "and its host, port and the variables your commands read it from (REDIS_URL, DATABASE_URL, FILE_STORAGE_ENDPOINT, ...). " <>
          "The tests' data is kept apart from the app's: `tests_env` has the variables that differ for them. Name one to read only it; ask again whenever you need the details.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"service" => %{"type" => "string", "description" => "Read only this one. " <> @service_description}}
      }
    },
    %{
      "name" => @start_tool,
      "description" =>
        "Start a service your work needs beside the sandbox and wait until it is ready. It answers what `{{tool:services}}` answers for it: its host, port and variables, " <>
          "which your commands have from the next one. It runs until the run ends; for one that runs already, the answer is the same.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["service"],
        "properties" => %{
          "service" => %{"type" => "string", "description" => @service_description},
          "version" => %{
            "type" => "string",
            "description" =>
              "The image's tag: 16, 7-alpine. Default: the manifest's, else postgres 17-alpine, redis 7-alpine, else latest. file-storage and minio always run the version Symphony pins."
          },
          "env" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}, "description" => "Variables for the service's container, such as POSTGRES_DB."},
          "port" => %{"type" => "integer", "description" => "The port an image listens on, when it is not a known name: the start waits until it answers."}
        }
      }
    }
  ]

  @typedoc "A service running for the run: the service, and who asked for it."
  @type running :: %{service: AppServices.service(), by: String.t()}

  @doc "The specs of the two tools, as the runner lists them beside Symphony's tools."
  @spec tool_specs() :: [map()]
  def tool_specs, do: @tool_specs

  @doc "The names of the two tools."
  @spec tool_names() :: [String.t()]
  def tool_names, do: [@read_tool, @start_tool]

  @doc """
  Answers the tool `name` (`services` or `start_service`) with `arguments` for run `run_id`, in the
  sandbox whose host agent answers `socket`. Options: `manifest` (the repository's, whose services
  are the catalogue), `workspace` (the clone, whose manifest's services are the catalogue while Symphony takes it), `app_services` (a module with `add/3` and `add/4`, `AppServices` by default), `home` (the
  sandbox user's home, where the agent's env file and the run's list live), `report_buffer` (takes
  the `service.started` report), `set_env` (sets the variables for the commands the runner starts;
  in the runner's own environment by default) and `on_asked` (called before the host is asked, so
  the run's end removes what started).
  """
  @spec call(String.t(), Path.t() | nil, String.t(), map() | nil, keyword()) :: map()
  def call(name, socket, run_id, arguments, options) do
    if name == @read_tool, do: read(arguments, options), else: start(socket, run_id, arguments, options)
  end

  defp read(arguments, options) do
    manifest = catalogue(options)
    running = running(home(options))

    case blank_to_nil((arguments || %{})["service"]) do
      nil ->
        declared = AppServices.declared(manifest)
        undeclared = for %{service: service} <- running, not Enum.any?(declared, &(&1.name == service.name)), do: service
        answer(true, %{"services" => Enum.map(declared ++ undeclared, &details(&1, manifest, running))})

      asked ->
        case AppServices.named(asked, %{}, manifest) do
          {:ok, service} -> answer(true, details(service, manifest, running))
          {:error, detail} -> answer(false, %{"error" => error(detail)})
        end
    end
  end

  defp start(socket, run_id, arguments, options) do
    arguments = arguments || %{}
    manifest = catalogue(options)

    with {:ok, service} <- AppServices.named(to_string(arguments["service"] || ""), arguments, manifest),
         _told = Keyword.get(options, :on_asked, fn -> :ok end).(),
         :ok <- Keyword.get(options, :app_services, AppServices).add(socket, [service], run_id) do
      running = keep(running(home(options)), service, "agent")
      export(running, options)
      report(service, "agent", Keyword.get(options, :report_buffer))
      answer(true, service |> details(manifest, running) |> Map.merge(next(service, manifest)))
    else
      {:error, refusal} -> answer(false, %{"error" => error(refusal)})
    end
  end

  @doc """
  Starts the services the test runner `runner` (its entry of the run's manifest, with those the
  workspace's manifest adds to it now) needs for `files`
  (`SymphonyElixir.Runner.AppServices.list_needed_for_tests/3`) and that do not run yet, beside the ones
  that do, each until the run ends, as `start_service` does; they are recorded as the manifest's.
  Answers the variables the tests reach the run's services with, every one it has, so none is left reading
  the app's data, or why the first one that did not start did not, naming it.
  They all start within `timeout_ms`. `options` as `call/5`'s.
  """
  @spec start_for_tests(Path.t() | nil, String.t(), map(), [String.t()], pos_integer(), keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def start_for_tests(socket, run_id, runner, files, timeout_ms, options) do
    manifest = catalogue(options)
    needed = AppServices.list_needed_for_tests(manifest, runner_now(runner, manifest), files)

    with {:error, {service, why}} <- start_needed(needed, :tests, socket, run_id, timeout_ms, options),
         do: {:error, "the service #{service.name}, which these tests need, did not start, so none of them ran: #{why}"}
  end

  @doc """
  Starts the services the app of `product` and the apps it connects to need, as `manifest` (the one
  of the checkout the run works in) says (`SymphonyElixir.Runner.AppServices.needed/2`), and that do
  not run yet, as `start_for_tests/6` does a test runner's. Answers the variables of every service
  the run has, the ones attached to it or that its agent started among them, or why the first one
  that did not start did not, naming it. They all start within the host agent's own bounds. `options` as `call/5`'s.
  """
  @spec start_for_app(Path.t() | nil, String.t(), RepoManifest.t(), String.t(), keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def start_for_app(socket, run_id, manifest, product, options) do
    needed = AppServices.needed(manifest, [product])
    timeout_ms = AppServices.start_timeout_ms()

    with {:error, {service, why}} <- start_needed(needed, :app, socket, run_id, timeout_ms, options),
         do: {:error, "the service #{service.name}, which the app of #{product} needs, did not start, so #{product} was not started: #{why}"}
  end

  # A change that makes the tests need another service names it in its own manifest.
  defp runner_now(%{"services" => names} = runner, manifest), do: %{runner | "services" => Enum.uniq(names ++ RepoManifest.test_services(manifest.raw, runner))}
  defp runner_now(runner, _manifest), do: runner

  # Answers the variables `reader` reads every service of the run with: those kept in the run's list, and those needed.
  defp start_needed(needed, reader, socket, run_id, timeout_ms, options) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    started =
      Enum.reduce_while(needed, {:ok, %{}}, fn service, {:ok, variables} ->
        case start_unless_running(socket, run_id, service, deadline, options) do
          {:ok, running} -> {:cont, {:ok, Map.merge(variables, AppServices.connection_env(running, reader))}}
          {:error, refusal} -> {:halt, {:error, {service, join_lines(error(refusal)["detail"])}}}
        end
      end)

    with {:ok, variables} <- started, do: {:ok, options |> listed() |> variables(reader) |> Map.merge(variables)}
  end

  defp start_unless_running(socket, run_id, service, deadline, options) do
    running = listed(options)

    case Enum.find(running, &(&1.service.name == service.name)) do
      nil ->
        Keyword.get(options, :on_asked, fn -> :ok end).()

        with :ok <- Keyword.get(options, :app_services, AppServices).add(socket, [service], run_id, max(deadline - System.monotonic_time(:millisecond), 1)) do
          export(keep(running, service, "manifest"), options)
          report(service, "manifest", Keyword.get(options, :report_buffer))
          {:ok, service}
        end

      %{service: started} ->
        {:ok, started}
    end
  end

  defp join_lines(text), do: text |> String.split() |> Enum.join(" ")

  # The services the workspace's manifest declares now, under the rules of the run's own
  # (`RepoManifest.with_software_of/2`), so one the change declares starts as it is declared. A manifest
  # Symphony does not take declares none: the run's own is read.
  defp catalogue(options) do
    with %RepoManifest{} = started <- Keyword.get(options, :manifest),
         workspace when is_binary(workspace) <- Keyword.get(options, :workspace),
         {:ok, yaml} <- File.read(Path.join(workspace, RepoManifest.manifest_path())),
         {:ok, branch} <- RepoManifest.parse(yaml),
         {:ok, manifest} <- RepoManifest.with_software_of(started, branch) do
      manifest
    else
      _none -> Keyword.get(options, :manifest)
    end
  end

  # A service that runs keeps who first asked for it.
  defp keep(running, service, by) do
    if Enum.any?(running, &(&1.service.name == service.name)), do: running, else: running ++ [%{service: service, by: by}]
  end

  # What both tools answer of a service: the one running under its name, else as it would start.
  defp details(service, manifest, running) do
    started = Enum.find(running, &(&1.service.name == service.name))
    service = if started, do: started.service, else: service
    env = AppServices.connection_env(service)
    tests_env = Map.reject(AppServices.connection_env(service, :tests), fn {name, value} -> env[name] == value end)

    details = %{
      "service" => service.name,
      "image" => service.image,
      "declared" => Enum.any?(AppServices.declared(manifest), &(&1.name == service.name)),
      "running" => started != nil,
      "host" => service.name,
      "port" => service[:port],
      "env" => env
    }

    if tests_env == %{}, do: details, else: Map.put(details, "tests_env", tests_env)
  end

  defp next(service, manifest) do
    if Enum.any?(AppServices.declared(manifest), &(&1.name == service.name)),
      do: %{},
      else: %{"next" => "When the repository will keep needing this service, declare it in .symphony/manifest.yml (services) in your change."}
  end

  defp error(detail) when is_binary(detail), do: %{"code" => "invalid_service", "detail" => detail}

  defp error({:refused, 501, detail}),
    do: %{
      "code" => "no_container_runtime",
      "detail" => "This run's host starts no service containers: #{detail}. Services run on Linux hosts: say in your result that the ticket needs a Linux host for this service."
    }

  defp error({:refused, 422, detail}),
    do: %{
      "code" => "image_unavailable",
      "detail" =>
        "The host could not get the image: #{detail}. Name an image and tag that exist on Docker Hub; an image on another registry is declared in the manifest, under a product's app.services."
    }

  defp error({:refused, 400, detail}), do: %{"code" => "invalid_service", "detail" => detail}
  defp error({:refused, _status, detail}), do: %{"code" => "service_not_started", "detail" => detail}
  defp error({:not_ready, detail}), do: %{"code" => "service_not_started", "detail" => detail}
  defp error({:unreachable, detail}), do: %{"code" => "host_agent_unreachable", "detail" => "The host agent could not be asked: #{detail}"}

  @doc """
  Starts the services `wanted` before the walk of run `run_id`, in place of an earlier run's: the ones
  that started, and why each other one did not, by its name. The host starts them all at once; when
  it could not, each is asked for alone, so one that does not start keeps none of the others from it.
  `options` as `call/5`'s.
  """
  @spec start_before_walk(Path.t() | nil, String.t(), [running()], keyword()) ::
          {[running()], %{String.t() => String.t()}}
  def start_before_walk(_socket, _run_id, [], _options), do: {[], %{}}

  def start_before_walk(socket, run_id, wanted, options) do
    app_services = Keyword.get(options, :app_services, AppServices)
    # Told before the host is asked, so a stop during the start removes what started.
    Keyword.get(options, :on_asked, fn -> :ok end).()

    case {app_services.start(socket, Enum.map(wanted, & &1.service), run_id), wanted} do
      {:ok, _all} -> {wanted, %{}}
      {{:error, why}, [%{service: only}]} -> {[], %{only.name => why}}
      {{:error, _why_one_did_not}, _several} -> start_each(app_services, socket, run_id, wanted)
    end
  end

  defp start_each(app_services, socket, run_id, wanted) do
    asked = Enum.map(wanted, &{&1, app_services.add(socket, [&1.service], run_id)})

    faults =
      for {%{service: service}, {:error, refusal}} <- asked, into: %{} do
        {service.name, join_lines(error(refusal)["detail"])}
      end

    {for({one, :ok} <- asked, do: one), faults}
  end

  @doc """
  Makes the services started for a run before its walk known (see the moduledoc): they become the
  run's list, in place of an earlier run's, with their variables, and each is reported as
  `service.started` by who asked for it (`"manifest"`: the repository's manifest names it for a QA
  pass; `"conductor"`: the Conductor attached it to the ticket's runs). Options: `home`,
  `report_buffer` and `set_env`, as `call/5`'s.
  """
  @spec provisioned([running()], keyword()) :: :ok
  def provisioned(started, options) do
    export(started, options)
    Enum.each(started, &report(&1.service, &1.by, Keyword.get(options, :report_buffer)))
  end

  @doc """
  The services a spec attaches to its run (`spec.services`), as the host agent takes them; an
  entry that is not one is left out.
  """
  @spec attached(map()) :: [AppServices.service()]
  def attached(spec) do
    for %{"name" => name, "image" => image} = entry <- List.wrap(spec["services"]), is_binary(name), is_binary(image) do
      service = %{name: name, image: image, env: if(is_map(entry["env"]), do: entry["env"], else: %{})}
      if is_integer(entry["port"]), do: Map.put(service, :port, entry["port"]), else: service
    end
  end

  @doc "The services running for the run, read from the home the options name (`home`, the user's by default), as `running/1`."
  @spec listed(keyword()) :: [running()]
  def listed(options), do: running(home(options))

  @doc "The services running for the run whose sandbox user's home is `home`, in the order they started."
  @spec running(Path.t()) :: [running()]
  def running(home) do
    with {:ok, body} <- File.read(list_file(home)), {:ok, kept} when is_list(kept) <- Jason.decode(body) do
      for %{"name" => name, "image" => image, "by" => by} = entry <- kept do
        service = %{name: name, image: image, env: entry["env"] || %{}}
        %{service: if(entry["port"], do: Map.put(service, :port, entry["port"]), else: service), by: by}
      end
    else
      _none -> []
    end
  end

  defp list_file(home), do: Path.join(Path.dirname(Runtimes.env_file(home)), "services.json")

  # The run's list is kept, and its variables reach the agent's shell through its env file and the
  # commands the runner starts through the runner's own environment. A run with no service, after
  # one with none, writes nothing.
  defp export(running, options) do
    home = home(options)
    variables = running |> variables() |> Map.merge(reached_straight(running))

    with true <- running(home) != running,
         :ok <- File.mkdir_p(Path.dirname(list_file(home))),
         :ok <- File.write(list_file(home), Jason.encode!(Enum.map(running, &Map.put(&1.service, :by, &1.by)))),
         :ok <- Runtimes.set_variables(variables, home) do
      :ok
    else
      false -> :ok
      {:error, reason} -> Logger.warning("Runner could not keep its run's services for the agent's shell: #{inspect(reason)}")
    end

    Keyword.get(options, :set_env, &set_runner_env/1).(variables)
  end

  @doc "The variables `reader`'s clients of the `running` services read (`AppServices.connection_env/2`)."
  @spec variables([running()], AppServices.reader()) :: %{String.t() => String.t()}
  def variables(running, reader \\ :app), do: Enum.reduce(running, %{}, &Map.merge(&2, AppServices.connection_env(&1.service, reader)))

  defp reached_straight([]), do: %{}

  defp reached_straight(running) do
    already = "NO_PROXY" |> System.get_env("") |> String.split(",", trim: true)
    hosts = Enum.join(Enum.uniq(already ++ Enum.map(running, & &1.service.name)), ",")
    %{"NO_PROXY" => hosts, "no_proxy" => hosts}
  end

  defp set_runner_env(variables) do
    System.put_env(variables)
    AgentEnv.pass_through(Map.keys(variables))
  end

  defp home(options), do: Keyword.get_lazy(options, :home, &System.user_home!/0)

  defp report(_service, _by, nil), do: :ok

  defp report(service, by, buffer) do
    _seq = ReportBuffer.append("service.started", %{service: service.name, image: service.image, by: by}, nil, server: buffer)
    :ok
  end

  defp blank_to_nil(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))
  defp blank_to_nil(_none), do: nil

  defp answer(success, body), do: %{"output" => Jason.encode!(body), "success" => success}
end
