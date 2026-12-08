defmodule SymphonyElixir.Runner.AppServices do
  @moduledoc """
  The `app.services` of a QA run's products, started by the host agent as containers beside the
  sandbox, on its network, each reachable at its name (`postgres:5432`): `start/3` asks for them
  before the walk (`POST /run/app-services` on the agent socket, `SymphonyElixir.Runner.AgentSocket`)
  and `stop/2` removes them after it (`DELETE`).

  A service is the manifest's `services` entry of that name: its `version` is the image's tag
  (`latest` when it pins none). The names the manifest schema knows are images of their own
  (`postgres`, `redis`, `mongo` for `mongodb`, ...); any other name is its image, and its last path
  segment its address (`authzed/spicedb` at `spicedb`). A database
  starts open to the app with no password (`POSTGRES_HOST_AUTH_METHOD=trust`, and the like), and
  `sqlite` is a file of the app's, so no container.

  A service's `port` is the one it listens on inside its container: for a service the schema
  names, the one its image listens on (`5432` for `postgres`, ...), whatever the entry says, since
  a repository's `port` is often its CI's host mapping; for any other image, the entry's `port`.
  An unknown image with no port has none.

  The agent answers the start once every service is running, healthy where its image declares a
  healthcheck, and answering on its port where it has one: it pulls the images it lacks within 10
  minutes, then waits up to 3 minutes for the services to be ready, so the start is waited for 14
  minutes.

  A host that cannot start them (a macOS host, a refused image, a pull or a service past its bound)
  is an environment fault naming why, which the products that need them answer at their start
  (`SymphonyElixir.Runner.UiTools`).
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.Runner.AgentSocket

  @path "/run/app-services"
  # The agent's bounds (a pull of 10 minutes, then 3 for the services to be ready) and a minute more.
  @start_timeout_ms 14 * 60_000
  @images %{
    "postgres" => "postgres",
    "mysql" => "mysql",
    "mariadb" => "mariadb",
    "redis" => "redis",
    "valkey" => "valkey/valkey",
    "memcached" => "memcached",
    "clickhouse" => "clickhouse/clickhouse-server",
    "mongodb" => "mongo",
    "elasticsearch" => "elasticsearch",
    "opensearch" => "opensearchproject/opensearch",
    "rabbitmq" => "rabbitmq",
    "kafka" => "apache/kafka",
    "nats" => "nats",
    "minio" => "minio/minio",
    "mailpit" => "axllent/mailpit",
    "mailhog" => "mailhog/mailhog",
    "mailcatcher" => "sj26/mailcatcher",
    "localstack" => "localstack/localstack"
  }
  @ports %{
    "postgres" => 5432,
    "mysql" => 3306,
    "mariadb" => 3306,
    "redis" => 6379,
    "valkey" => 6379,
    "memcached" => 11_211,
    "clickhouse" => 8123,
    "mongodb" => 27_017,
    "elasticsearch" => 9200,
    "opensearch" => 9200,
    "rabbitmq" => 5672,
    "kafka" => 9092,
    "nats" => 4222,
    "minio" => 9000,
    "mailpit" => 1025,
    "mailhog" => 1025,
    "mailcatcher" => 1025,
    "localstack" => 4566
  }
  @open_env %{
    "postgres" => %{"POSTGRES_HOST_AUTH_METHOD" => "trust"},
    "mysql" => %{"MYSQL_ALLOW_EMPTY_PASSWORD" => "yes"},
    "mariadb" => %{"MARIADB_ALLOW_EMPTY_ROOT_PASSWORD" => "1"},
    "elasticsearch" => %{"discovery.type" => "single-node", "xpack.security.enabled" => "false"},
    "opensearch" => %{"discovery.type" => "single-node", "DISABLE_SECURITY_PLUGIN" => "true"}
  }
  @fileless ~w(sqlite)

  @typedoc """
  One service to start: its name (its address on the network), its image, its environment and,
  when known, the port it is ready once it answers on.
  """
  @type service :: %{
          required(:name) => String.t(),
          required(:image) => String.t(),
          required(:env) => %{String.t() => String.t()},
          optional(:port) => pos_integer()
        }

  @doc """
  The services the products of `manifest` with an app environment name in `app.services`, once
  each, in the order they are named.
  """
  @spec needed(RepoManifest.t()) :: [service()]
  def needed(%RepoManifest{products: products, raw: raw}) do
    entries = raw |> Map.get("services", []) |> List.wrap() |> Map.new(&{&1["name"], &1})

    products
    |> Enum.flat_map(fn
      %Product{app: %Product.App{services: names}} -> names
      _product -> []
    end)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in @fileless))
    |> Enum.map(&service(&1, Map.get(entries, &1, %{})))
  end

  defp service(name, entry) do
    image = Map.get(@images, name, name) <> ":" <> (entry["version"] || "latest")
    service = %{name: name |> String.split("/") |> List.last(), image: image, env: Map.get(@open_env, name, %{})}

    case Map.get(@ports, name) || entry["port"] do
      port when is_integer(port) and port > 0 -> Map.put(service, :port, port)
      _none -> service
    end
  end

  @doc """
  Asks the host agent at `socket` to start `services` for the pass `pass_id`. `:ok` when there are
  none to start; `{:error, detail}`, the environment fault's words, when the agent cannot.
  """
  @spec start(Path.t() | nil, [service()], String.t()) :: :ok | {:error, String.t()}
  def start(_socket, [], _pass_id), do: :ok

  def start(socket, services, pass_id) do
    body = %{services: services, pass_id: pass_id}

    case AgentSocket.request(socket, "POST", @path, body, timeout_ms: @start_timeout_ms) do
      {:ok, 200, _body} -> :ok
      {:ok, status, body} -> {:error, "the host could not start the app services #{names(services)} (#{status}): #{String.trim(body)}"}
      {:error, reason} -> {:error, "the app services #{names(services)} could not be asked for: #{describe(reason)}"}
    end
  end

  @doc "Asks the host agent at `socket` to remove the services of pass `pass_id`; `:ok` once it did, or had none."
  @spec stop(Path.t() | nil, String.t()) :: :ok | {:error, String.t()}
  def stop(socket, pass_id) do
    case AgentSocket.request(socket, "DELETE", @path <> "?" <> URI.encode_query(%{"pass" => pass_id}), nil) do
      {:ok, 200, _body} -> :ok
      {:ok, status, body} -> {:error, "the host could not remove the app services (#{status}): #{String.trim(body)}"}
      {:error, reason} -> {:error, "the app services could not be removed: #{describe(reason)}"}
    end
  end

  defp names(services), do: Enum.map_join(services, ", ", & &1.name)

  defp describe({:agent_unreachable, detail}), do: detail
  defp describe(reason), do: inspect(reason)
end
