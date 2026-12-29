defmodule SymphonyElixir.Runner.AppServices do
  @moduledoc """
  The `app.services` of a run's products, started by the host agent as containers beside the
  sandbox, on its network, each reachable at its name (`postgres:5432`): `start/4` asks for them
  before the walk (`POST /run/app-services` on the agent socket, `SymphonyElixir.Runner.AgentSocket`)
  and `stop/2` removes them after it (`DELETE`). `add/5` starts more beside them while the run
  works, the ones its agent asks for (`SymphonyElixir.Runner.RunServices`): the running ones keep
  running, and one that runs already is left as it is. The ones a test runner needs
  (`list_needed_for_tests/3`) and the ones an app needs (`needed/2`) are added so too, before it runs. An added service is one the manifest
  declares, one of the names below or any image of Docker Hub (`named/3`); the host refuses an
  image on another registry unless a product of the manifest names it.

  A service the run can reach is told to its commands in the variables its clients read by
  convention (`connection_env/2`): `REDIS_URL` for `redis` and `valkey`, `DATABASE_URL` for
  `postgres`, `mysql` and `mariadb`, `MONGODB_URL`, `AMQP_URL` (`rabbitmq`) and `NATS_URL`.

  The run's app and its tests use the same servers and never the same data: the app's is what QA's
  seed fills, and the tests start from what they put there themselves, as in CI. So the tests have
  a place of their own on each server that has places (`t:reader/0`): the database `tests` of
  `postgres`, `mysql`, `mariadb` and `mongodb`, the database 1 of `redis` and `valkey`, the bucket
  `tests` of `file-storage`. A server of another kind is the same for both.

  `file-storage` is S3-compatible file storage (VersityGW), the service a deployed app gets under the
  same name, and its clients read the variables a deploy gives: `FILE_STORAGE_ENDPOINT`,
  `FILE_STORAGE_REGION`, `FILE_STORAGE_BUCKET`, and `FILE_STORAGE_ACCESS_KEY_ID_FILE` and
  `FILE_STORAGE_SECRET_ACCESS_KEY_FILE`, which name files that hold the keys. Once its server is ready,
  `start/4` and `add/5` write those files and create the app's bucket and the tests', from the sandbox the runner is in, so
  both are there before an app or a test uses them. `minio` is the same server at MinIO's port with
  MinIO's default keys: no variables, and no bucket. Both run the one version Symphony pins, whatever
  the manifest's says; `minio/minio` with a version is MinIO's own image, as any other image is.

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

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{MapRules, Ownership, Product}
  alias SymphonyElixir.Runner.AgentSocket

  @path "/run/app-services"
  # The agent's bounds (a pull of 10 minutes, then 3 for the services to be ready) and a minute more.
  @start_timeout_ms 14 * 60_000
  # Within the runner's wait for a stopped walk (`SymphonyElixir.Runner`), which removes them last.
  @stop_timeout_ms 30_000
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
    "mailpit" => "axllent/mailpit",
    "mailhog" => "mailhog/mailhog",
    "mailcatcher" => "sj26/mailcatcher",
    "localstack" => "localstack/localstack"
  }
  @versitygw_image "versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158"
  # The images whose version Symphony chooses, tag and digest: the manifest's version is not read.
  @pinned_images %{"file-storage" => @versitygw_image, "minio" => @versitygw_image}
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
    "file-storage" => 7070,
    "minio" => 9000,
    "mailpit" => 1025,
    "mailhog" => 1025,
    "mailcatcher" => 1025,
    "localstack" => 4566
  }
  # Not secrets: fixed, public test values that open only a run's own throwaway file storage, which
  # nothing outside the run's network reaches. The app reads them from files all the same, as it reads
  # its real ones where it is deployed.
  @file_storage_access_key_id "symphony-run-access-key-id"
  @file_storage_secret_access_key "symphony-run-secret-access-key"
  @file_storage_region "us-east-1"
  @file_storage_buckets %{app: "files", tests: "tests"}
  # Fixed, so `connection_env/2` answers the same paths in Symphony and in the run's sandbox.
  @file_storage_key_folder "/tmp/symphony-file-storage"
  @access_key_id_file "file_storage_access_key_id"
  @secret_access_key_file "file_storage_secret_access_key"
  @bucket_timeout_ms 10_000
  # The settings a deploy gives the server, but for the data folder: the image holds this one, and a
  # run's service has no volume.
  @versitygw_env %{
    "VGW_BACKEND" => "posix",
    "VGW_BACKEND_ARG" => "/tmp/vgw",
    "VGW_FSYNC" => "true",
    "VGW_HEALTH" => "/_/health",
    "VGW_MP_MAX_PARTS" => "255"
  }
  @open_env %{
    "file-storage" =>
      Map.merge(@versitygw_env, %{
        "ROOT_ACCESS_KEY_ID" => @file_storage_access_key_id,
        "ROOT_SECRET_ACCESS_KEY" => @file_storage_secret_access_key
      }),
    "minio" =>
      Map.merge(@versitygw_env, %{
        "VGW_PORT" => ":9000",
        "ROOT_ACCESS_KEY_ID" => "minioadmin",
        "ROOT_SECRET_ACCESS_KEY" => "minioadmin"
      }),
    # Each of the three creates the database named, the tests', beside the one it always has, the app's.
    "postgres" => %{"POSTGRES_HOST_AUTH_METHOD" => "trust", "POSTGRES_DB" => "tests"},
    "mysql" => %{"MYSQL_ALLOW_EMPTY_PASSWORD" => "yes", "MYSQL_DATABASE" => "tests"},
    "mariadb" => %{"MARIADB_ALLOW_EMPTY_ROOT_PASSWORD" => "1", "MARIADB_DATABASE" => "tests"},
    "elasticsearch" => %{"discovery.type" => "single-node", "xpack.security.enabled" => "false"},
    "opensearch" => %{"discovery.type" => "single-node", "DISABLE_SECURITY_PLUGIN" => "true"}
  }
  @fileless ~w(sqlite)
  # The tag of a service asked for by name with no version (`named/3`).
  @default_tags %{"postgres" => "17-alpine", "redis" => "7-alpine"}
  @service_name ~r/\A[a-z0-9][a-z0-9_.-]{0,62}\z/
  @image ~r/\A[A-Za-z0-9][A-Za-z0-9_.\/:@-]{0,254}\z/
  @variable ~r/\A[A-Za-z_][A-Za-z0-9_.]{0,127}\z/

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

  @typedoc "Who reads a service's data: the run's app (and its agent's own commands), or its tests."
  @type reader :: :app | :tests

  @doc """
  The services the products of `manifest` with an app environment name in `app.services`, once
  each, in the order they are named. Given `subjects` (the products a QA pass drives), only those
  of the subjects and of what they connect to, started before them (`RepoManifest.app_order/2`):
  a pass starts the services of the parts it runs, no other.
  """
  @spec needed(RepoManifest.t(), [String.t()]) :: [service()]
  def needed(%RepoManifest{} = manifest, subjects \\ []), do: services_of(manifest, started_products(manifest, subjects))

  defp started_products(%RepoManifest{products: products}, []), do: products

  defp started_products(manifest, subjects) do
    subjects
    |> Enum.flat_map(fn subject ->
      case RepoManifest.app_order(manifest, subject) do
        {:ok, ordered} -> ordered
        {:error, _cycle} -> []
      end
    end)
    |> Enum.uniq_by(& &1.name)
  end

  defp services_of(%RepoManifest{raw: raw}, products) do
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

  @doc "The file storage server's image, tag and digest: the one a run starts and a deploy runs."
  @spec file_storage_image() :: String.t()
  def file_storage_image, do: @versitygw_image

  @doc "The name a service the manifest calls `name` has on the sandbox's network: an image's last path segment."
  @spec network_name(String.t()) :: String.t()
  def network_name(name), do: name |> String.split("/") |> List.last()

  defp service(name, entry) do
    image = Map.get(@pinned_images, name) || Map.get(@images, name, name) <> ":" <> (entry["version"] || "latest")
    service = %{name: network_name(name), image: image, env: Map.get(@open_env, name, %{})}

    case Map.get(@ports, name) || entry["port"] do
      port when is_integer(port) and port > 0 -> Map.put(service, :port, port)
      _none -> service
    end
  end

  @doc """
  The services `manifest` declares (its `services`), whatever product names them: what the
  repository knows of each (its version, its port), as `needed/1` reads them. None for no manifest.
  """
  @spec declared(RepoManifest.t() | nil) :: [service()]
  def declared(%RepoManifest{raw: raw}) do
    for %{"name" => name} = entry <- raw |> Map.get("services", []) |> List.wrap(), is_binary(name), name not in @fileless, do: service(name, entry)
  end

  def declared(nil), do: []

  @doc """
  The services a test runner of `manifest` needs: the ones its entry (`runner`, of `toolchain.tests`)
  names in its own `services`, none for an empty list; for an entry that names none, every service
  the manifest says the tests need (`required_by` with `stage: tests`). A need that names `parts` counts
  only for a run on `files` (paths from the repository's root) one of those parts owns, or on
  everything (no `files`). `sqlite` is a file, so never among them.
  """
  @spec list_needed_for_tests(RepoManifest.t(), map(), [String.t()]) :: [service()]
  def list_needed_for_tests(%RepoManifest{raw: raw}, runner, files) do
    entries = raw |> Map.get("services", []) |> List.wrap()
    needed? = needed_by(runner, raw, files)

    for %{"name" => name} = entry <- entries, name not in @fileless, needed?.(entry), do: service(name, entry)
  end

  defp needed_by(%{"services" => names}, _raw, _files), do: &(&1["name"] in names)
  defp needed_by(_runner, raw, files), do: &required_by_tests?(&1, raw, files)

  defp required_by_tests?(entry, raw, files) do
    Enum.any?(entry["required_by"] || [], fn
      %{"stage" => "tests", "parts" => parts} -> files == [] or Enum.any?(files, &owned_by_any?(&1, parts, raw))
      need -> need["stage"] == "tests"
    end)
  end

  defp owned_by_any?(file, parts, raw), do: raw |> MapRules.claims() |> Ownership.find_owners(file) |> Enum.any?(&(&1 in Enum.map(parts, fn id -> {:part, id} end)))

  @doc """
  The service asked for as `name` (`start_service`'s `service`): one `manifest` declares, as it
  declares it; else one of the names the manifest schema knows (`redis`, `postgres`, ...), or an
  image of any other (`valkey/valkey:8`, `axllent/mailpit`). `options` are the tool's other
  arguments: `version`, its tag when the name carries none (with neither, the manifest's, else
  `postgres:17-alpine`, `redis:7-alpine`, else `latest`; `file-storage` and `minio` have the one
  Symphony pins), `env`, set over what opens a database to the run, and `port`, the one an image the schema does not know listens on. `{:error, detail}`
  for a name that is no image, a variable that is no name, and `sqlite`, a file.
  """
  @spec named(String.t(), map(), RepoManifest.t() | nil) :: {:ok, service()} | {:error, String.t()}
  def named(name, options \\ %{}, manifest \\ nil) when is_binary(name) and is_map(options) do
    {repository, tag} = repository_and_tag(String.trim(name))
    service = service(repository, tag_and_port(repository, tag, options, entry(manifest, repository)))
    env = options["env"] || %{}

    cond do
      repository in @fileless ->
        {:error, "#{repository} is a file of the app's, not a service: nothing to start"}

      not (service.name =~ @service_name and service.image =~ @image) ->
        {:error, "#{inspect(name)} names no service: give a name such as redis or postgres, or a Docker Hub image such as valkey/valkey:8"}

      not is_map(env) or not Enum.all?(env, &variable?/1) ->
        {:error, "env takes variables with text values, such as {\"POSTGRES_DB\": \"app\"}"}

      true ->
        {:ok, %{service | env: Map.merge(service.env, env)}}
    end
  end

  defp tag_and_port(repository, tag, options, entry) do
    tag = tag || blank_to_nil(options["version"]) || blank_to_nil(entry["version"]) || Map.get(@default_tags, repository, "latest")
    %{"version" => tag, "port" => options["port"] || entry["port"]}
  end

  defp entry(%RepoManifest{raw: raw}, name), do: raw |> Map.get("services", []) |> List.wrap() |> Enum.find(%{}, &(is_map(&1) and &1["name"] == name))
  defp entry(nil, _name), do: %{}

  defp variable?({name, value}), do: is_binary(name) and name =~ @variable and is_binary(value)

  # `redis:7` is redis at 7, `registry:5000/acme/queue` has no tag: a tag follows the last `/`.
  defp repository_and_tag(name) do
    case Regex.run(~r/\A(.+):([^\/:]+)\z/, name) do
      [_all, repository, tag] -> {repository, tag}
      nil -> {name, nil}
    end
  end

  defp blank_to_nil(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))
  defp blank_to_nil(_none), do: nil

  @doc "Where the run reaches `service`: its name on the sandbox's network and, when known, its port."
  @spec address(service()) :: String.t()
  def address(%{name: name} = service), do: if(service[:port], do: "#{name}:#{service.port}", else: name)

  @doc """
  The variables a client of `service` reads by convention, with the service's address as the run
  reaches it; none for a service with no such convention. A database is open, as it started; the
  keys of `file-storage` are in the files its variables name. The app and the tests each have
  their own place on it (see the moduledoc): `reader` says whose.
  """
  @spec connection_env(service(), reader()) :: %{String.t() => String.t()}
  def connection_env(service, reader \\ :app), do: get_connection_variables(service, address(service), reader)

  defp get_connection_variables(%{name: "file-storage", image: "versity/versitygw:" <> _version}, address, reader) do
    %{
      "FILE_STORAGE_ENDPOINT" => "http://#{address}",
      "FILE_STORAGE_REGION" => @file_storage_region,
      "FILE_STORAGE_BUCKET" => @file_storage_buckets[reader],
      "FILE_STORAGE_ACCESS_KEY_ID_FILE" => Path.join(@file_storage_key_folder, @access_key_id_file),
      "FILE_STORAGE_SECRET_ACCESS_KEY_FILE" => Path.join(@file_storage_key_folder, @secret_access_key_file)
    }
  end

  defp get_connection_variables(%{name: "postgres"} = service, address, reader),
    do: %{"DATABASE_URL" => "postgres://postgres@#{address}/#{get_database(service, reader, "POSTGRES_DB", "postgres")}"}

  defp get_connection_variables(%{name: "mysql"} = service, address, reader),
    do: %{"DATABASE_URL" => "mysql://root@#{address}/#{get_database(service, reader, "MYSQL_DATABASE", "mysql")}"}

  defp get_connection_variables(%{name: "mariadb"} = service, address, reader),
    do: %{"DATABASE_URL" => "mysql://root@#{address}/#{get_database(service, reader, "MARIADB_DATABASE", "mysql")}"}

  defp get_connection_variables(%{name: name}, address, :app) when name in ~w(redis valkey), do: %{"REDIS_URL" => "redis://#{address}"}
  defp get_connection_variables(%{name: name}, address, :tests) when name in ~w(redis valkey), do: %{"REDIS_URL" => "redis://#{address}/1"}
  defp get_connection_variables(%{name: "mongodb"}, address, :app), do: %{"MONGODB_URL" => "mongodb://#{address}"}
  defp get_connection_variables(%{name: "mongodb"}, address, :tests), do: %{"MONGODB_URL" => "mongodb://#{address}/tests"}
  defp get_connection_variables(%{name: "rabbitmq"}, address, _reader), do: %{"AMQP_URL" => "amqp://#{address}"}
  defp get_connection_variables(%{name: "nats"}, address, _reader), do: %{"NATS_URL" => "nats://#{address}"}
  defp get_connection_variables(_other, _address, _reader), do: %{}

  # The tests' database is the one the service was started with (`variable`), so it exists; one started
  # without has only the database it always has.
  defp get_database(%{env: env}, :tests, variable, always), do: Map.get(env, variable, always)
  defp get_database(_service, :app, _variable, always), do: always

  @doc """
  Asks the host agent at `socket` to start `services` for the pass `pass_id`. `:ok` when there are
  none to start; `{:error, detail}`, the environment fault's words, when the agent cannot, or when
  `file-storage` runs but has no keys' files or buckets. Options, a test's: `key_folder` (where those
  files are written) and `req_options` (`Req`'s, for the calls that create the buckets).
  """
  @spec start(Path.t() | nil, [service()], String.t(), keyword()) :: :ok | {:error, String.t()}
  def start(socket, services, pass_id, options \\ []), do: if(services == [], do: :ok, else: start_all(socket, services, pass_id, options))

  defp start_all(socket, services, pass_id, options) do
    with :ok <- request(socket, %{services: services, pass_id: pass_id}),
         :ok <- prepare_file_storage(services, options) do
      :ok
    else
      {:error, {:not_ready, detail}} -> {:error, detail}
      {:error, {:refused, status, body}} -> {:error, "the host could not start the app services #{names(services)} (#{status}): #{body}"}
      {:error, {:unreachable, detail}} -> {:error, "the app services #{names(services)} could not be asked for: #{detail}"}
    end
  end

  @doc "How long the start of services is waited for: the host agent's own bounds and a minute more."
  @spec start_timeout_ms() :: pos_integer()
  def start_timeout_ms, do: @start_timeout_ms

  @typedoc """
  Why the host started no service: it answered `status` with its words (501 on a host with no
  container runtime, 422 for an image it may not or could not pull, 400 for a request that names
  no service, else a service that did not run or get ready), or it could not be asked. `:not_ready` is
  a `file-storage` the host started that the runner could not give its keys' files or its buckets.
  """
  @type refusal :: {:refused, pos_integer(), String.t()} | {:unreachable, String.t()} | {:not_ready, String.t()}

  @doc """
  Asks the host agent at `socket` to start `services` beside the ones the run `pass_id` has
  running, which keep running: one that runs already with the same image is left as it is. `:ok`
  once every one is ready. The answer is waited for `timeout_ms` at most, and never longer than the
  agent's own bounds. `options` as `start/4`'s.
  """
  @spec add(Path.t() | nil, [service()], String.t(), pos_integer(), keyword()) :: :ok | {:error, refusal()}
  def add(socket, services, pass_id, timeout_ms \\ @start_timeout_ms, options \\ []) do
    with :ok <- request(socket, %{services: services, pass_id: pass_id, add: true}, min(timeout_ms, @start_timeout_ms)),
         do: prepare_file_storage(services, options)
  end

  # What the clients of `file-storage` expect to find: the files its variables name and its buckets. Done
  # again for one that runs already, it changes nothing.
  defp prepare_file_storage(services, options) do
    with %{image: "versity/versitygw:" <> _version} = service <- Enum.find(services, :ok, &(&1.name == "file-storage")),
         :ok <- write_file_storage_keys(Keyword.get(options, :key_folder, @file_storage_key_folder)),
         :ok <- create_file_storage_buckets(service, Keyword.get(options, :req_options, [])) do
      :ok
    else
      {:error, why} -> {:error, {:not_ready, "app service file-storage started, but #{why}"}}
      _no_file_storage -> :ok
    end
  end

  defp write_file_storage_keys(folder) do
    with :ok <- File.mkdir_p(folder),
         :ok <- File.write(Path.join(folder, @access_key_id_file), @file_storage_access_key_id),
         :ok <- File.write(Path.join(folder, @secret_access_key_file), @file_storage_secret_access_key) do
      :ok
    else
      {:error, reason} -> {:error, "the files of its keys could not be written in #{folder}: #{:file.format_error(reason)}"}
    end
  end

  # The runner is in the sandbox, on the service's network, so it asks the server itself. Req reads no
  # proxy variable, so the call goes straight to it. The empty body sends a Content-Length.
  defp create_file_storage_buckets(service, req_options) do
    @file_storage_buckets
    |> Map.values()
    |> Enum.find_value(:ok, fn bucket ->
      with :ok <- create_file_storage_bucket(service, bucket, req_options), do: nil
    end)
  end

  defp create_file_storage_bucket(service, bucket, req_options) do
    keys = [access_key_id: @file_storage_access_key_id, secret_access_key: @file_storage_secret_access_key]

    request = [
      method: :put,
      url: "http://#{address(service)}/#{bucket}",
      body: "",
      aws_sigv4: [service: :s3, region: @file_storage_region] ++ keys,
      retry: false,
      decode_body: false,
      receive_timeout: @bucket_timeout_ms,
      connect_options: [timeout: @bucket_timeout_ms]
    ]

    case Req.request(Keyword.merge(request, req_options)) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status, body: body}} -> if body =~ "BucketAlreadyOwnedByYou", do: :ok, else: {:error, "its bucket #{bucket} could not be created (#{status}): #{String.trim(body)}"}
      {:error, reason} -> {:error, "its bucket #{bucket} could not be created: #{FailureCause.describe(reason)}"}
    end
  end

  defp request(socket, body, timeout_ms \\ @start_timeout_ms) do
    case AgentSocket.request(socket, "POST", @path, body, timeout_ms: timeout_ms) do
      {:ok, 200, _body} -> :ok
      {:ok, status, body} -> {:error, {:refused, status, String.trim(body)}}
      {:error, reason} -> {:error, {:unreachable, FailureCause.describe(reason)}}
    end
  end

  @doc "Asks the host agent at `socket` to remove the services of pass `pass_id`; `:ok` once it did, or had none."
  @spec stop(Path.t() | nil, String.t()) :: :ok | {:error, String.t()}
  def stop(socket, pass_id) do
    path = @path <> "?" <> URI.encode_query(%{"pass" => pass_id})

    case AgentSocket.request(socket, "DELETE", path, nil, timeout_ms: @stop_timeout_ms) do
      {:ok, 200, _body} -> :ok
      {:ok, status, body} -> {:error, "the host could not remove the app services (#{status}): #{String.trim(body)}"}
      {:error, reason} -> {:error, "the app services could not be removed: #{FailureCause.describe(reason)}"}
    end
  end

  defp names(services), do: Enum.map_join(services, ", ", & &1.name)
end
