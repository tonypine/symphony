defmodule SymphonyElixir.Infrastructure.Compose do
  @moduledoc """
  Renders what one environment runs as a Docker Compose project: the project's name, its
  `compose.yml` and the application secrets it reads (`SymphonyElixir.Infrastructure.manifest_for_host/1`).

  A project is named `<repository>-<environment>`, so environments sharing a host never share a
  container, a network or a volume. Each service keeps its data in a named volume of its project:
  the agent never removes one. The volume of `file-storage` has a size limit (`storage_limit_mb/2`), so the agent makes it
  before the project starts (`volumes`) and the compose file names it as external. A secret reaches a container as a Compose secret, a file the agent
  writes from the agent channel under the project's `secrets/` folder; the compose file names the
  file, never the value.

  `project/3` is the environment's data: `postgres`, `redis` and `file-storage` (an S3 server, VersityGW), which outlive
  every version of the app. `app/1` is one deploy of the app's own services (`SymphonyElixir.RepoManifest.Deploy`),
  a project of its own beside the data's and beside the version it replaces. Its containers' service
  names end with the deploy, so two versions on one network never answer for each other, and each has
  its plain name (`api`) on the project's own network. A service joins the data's network only when it
  needs it; the web apps, which the addresses reach, join `edge_network/0`, where the host's connector to
  Cloudflare is (`edge/1`). No port is published on the host.

  No password is in a command line, an environment variable or the compose file: postgres makes its
  database from the file and starts without it, redis reads its configuration from its standard input,
  and the app reads each connection address from a file (`DATABASE_URL_FILE`, `REDIS_URL_FILE`). The file storage's
  server takes its keys only from its own environment, which its start fills from their files: `docker inspect` does not
  show them, root on the host can. The app has the same files (`FILE_STORAGE_ACCESS_KEY_ID_FILE`,
  `FILE_STORAGE_SECRET_ACCESS_KEY_FILE`), and the rest of what it needs in plain variables (`given_variables/1`). So it does each
  secret a person set for the environment (`SymphonyElixir.Infrastructure.EnvironmentVariables`): `NAME_FILE` names the
  file `NAME` is in.

  Each container has the memory limit the environment was saved with (`memory_mb/2`), and may use no more. A rollback
  that also undoes migrations has their command as one more service, `undo`, from the image that ran them.

  The compose file is JSON, which Compose reads as YAML, so the rendering is a plain, ordered encode.
  """

  alias SymphonyElixir.Infrastructure.EnvironmentVariables
  alias SymphonyElixir.RepoManifest

  @images %{
    "postgres" => "postgres:17-alpine",
    "redis" => "redis:7-alpine",
    "file-storage" => "versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158"
  }
  @rendered Map.keys(@images)
  @edge "symphony_edge"
  # The end-to-end test names another (`config :symphony_elixir, :connector_image`), as a later release would.
  @cloudflared "cloudflare/cloudflared:2026.12.1"
  # Where the connector says whether it is connected, inside its own container only.
  @connector_metrics "127.0.0.1:2000"
  # What answers a site's visitors while it is stopped for a move (`maintenance/4`); images/base/images.txt has it too,
  # for the host end-to-end test.
  @maintenance_image "nginx:1.30.9-alpine"
  # How many seconds the maintenance page asks a visitor to wait before asking again.
  @retry_after_seconds 120
  # A container's memory limit unless the environment says another, in MB: far above what it uses, so one gone wrong
  # takes no more.
  @memory_mb %{"postgres" => 1024, "redis" => 384, "file-storage" => 256, "app" => 512, "cloudflared" => 256, "maintenance" => 32}
  # The most a data service's volume may hold unless the environment says another, in MB. Those absent have no limit.
  @storage_limit_mb %{"file-storage" => 5120}

  # Where the file storage's server listens and keeps its buckets. The host's agent puts a site's files there, and the
  # mark beside them that has the server start read-only, when the site moves.
  @file_storage_port 7070
  @file_storage_buckets "/data/buckets"
  @file_storage_read_only "/data/read-only"
  # The bucket the host's agent makes before the app starts.
  @file_storage_bucket "files"

  @typedoc "A variable an app is given for a data service it needs: its `value`, nil for a `secret` one, which it reads from the file `<name>_FILE` names."
  @type given_variable :: %{name: String.t(), value: String.t() | nil, secret: boolean()}

  @typedoc "A secret a project reads: its name in Symphony's store, and its file in the project's folder."
  @type secret :: %{name: String.t(), file: String.t()}

  @typedoc "A volume with a size limit, which the host's agent makes under its whole name for one service."
  @type volume :: %{name: String.t(), service: String.t(), size_limit_mb: pos_integer()}

  @typedoc "A rendered project: its name, its files by path, the secrets it reads, its services and images, and its `volumes` with a size limit when it has any."
  @type project :: %{
          :name => String.t(),
          :files => %{String.t() => String.t()},
          :secrets => [secret()],
          :services => [String.t()],
          :images => [String.t()],
          :memory_mb => pos_integer(),
          optional(:volumes) => [volume(), ...],
          optional(:keep_until_healthy) => boolean()
        }

  @typedoc """
  What `app/1` renders: the deploy `id` of the environment `name` of `repository_id`, its manifest's `deploy`
  block, the app services that run (`services`), each one's `images` by digest, the `data` services that are
  on and the project they run in (`data_project`). `limits` are the services as the environment was saved with them
  (`memory_mb/2`), `hostnames` the address each web app has, and `undo` the command that undoes migrations: the `service`
  as the version that ran them has it, its `image` by digest and the `command`.
  """
  @type app :: %{
          :id => String.t(),
          :repository_id => String.t(),
          :name => String.t(),
          :deploy => RepoManifest.Deploy.t(),
          :services => [String.t()],
          :images => %{String.t() => String.t()},
          :data => [String.t()],
          :data_project => String.t(),
          optional(:limits) => map(),
          optional(:hostnames) => %{optional(String.t()) => String.t()},
          optional(:undo) => %{service: RepoManifest.Deploy.Service.t(), image: String.t(), command: [String.t()]} | nil
        }

  @doc "The services that hold an environment's data, which this renderer turns into containers."
  @spec rendered_services() :: [String.t()]
  def rendered_services, do: @rendered

  @doc "The most memory `service` may use, in MB: what `services`, an environment's revision's, says, else the usual for it."
  @spec memory_mb(String.t(), map()) :: pos_integer()
  def memory_mb(service, services \\ %{}) do
    case services[service] do
      %{"memory_mb" => memory_mb} when is_integer(memory_mb) -> memory_mb
      _not_said -> @memory_mb[service] || @memory_mb["app"]
    end
  end

  @doc "The most the volume of `service` may hold, in MB: what `services`, an environment's revision's, says, else the usual for it. Nil for a service without such a limit."
  @spec storage_limit_mb(String.t(), map()) :: pos_integer() | nil
  def storage_limit_mb(service, services \\ %{}) do
    case {@storage_limit_mb[service], services[service]} do
      {usual_mb, %{"storage_limit_mb" => limit_mb}} when usual_mb != nil and is_integer(limit_mb) -> limit_mb
      {usual_mb, _not_said} -> usual_mb
    end
  end

  @doc "The variables an app that needs the data service `service` is given."
  @spec given_variables(String.t()) :: [given_variable()]
  def given_variables("postgres"), do: [secret_variable("DATABASE_URL")]
  def given_variables("redis"), do: [secret_variable("REDIS_URL")]

  def given_variables("file-storage") do
    [
      %{name: "FILE_STORAGE_ENDPOINT", value: "http://file-storage:#{@file_storage_port}", secret: false},
      %{name: "FILE_STORAGE_REGION", value: "us-east-1", secret: false},
      %{name: "FILE_STORAGE_BUCKET", value: @file_storage_bucket, secret: false},
      secret_variable("FILE_STORAGE_ACCESS_KEY_ID"),
      secret_variable("FILE_STORAGE_SECRET_ACCESS_KEY")
    ]
  end

  defp secret_variable(name), do: %{name: name, value: nil, secret: true}

  @doc "The most memory the connector of a host may use, in MB."
  @spec connector_memory_mb() :: pos_integer()
  def connector_memory_mb, do: @memory_mb["cloudflared"]

  @doc """
  The project of the environment `name` of `repository_id` running `services` (a revision's
  services: a service absent is off). Nil when none of its services renders yet.
  """
  @spec project(String.t(), String.t(), map()) :: project() | nil
  def project(repository_id, name, services) when is_binary(repository_id) and is_binary(name) and is_map(services) do
    on = services |> Map.keys() |> Enum.map(&to_string/1) |> Enum.filter(&(&1 in @rendered)) |> Enum.sort()

    if on != [] do
      project = project_name(repository_id, name)
      secrets = Enum.flat_map(on, &secrets(repository_id, name, &1))

      limited_volumes =
        for service <- on, limit_mb = storage_limit_mb(service, services) do
          %{name: "#{project}_#{volume(service)}", service: service, size_limit_mb: limit_mb}
        end

      compose = %{
        "name" => project,
        "services" => Map.new(on, &{&1, service(&1, memory_mb(&1, services))}),
        "volumes" => on |> Map.new(&{volume(&1), %{}}) |> Map.merge(Map.new(limited_volumes, &{volume(&1.service), external(&1.name)})),
        "secrets" => Map.new(secrets, &{Path.basename(&1.file), %{"file" => "./" <> &1.file}})
      }

      rendered = %{
        name: project,
        files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n"},
        secrets: secrets,
        services: on,
        images: Enum.map(on, &@images[&1]),
        memory_mb: on |> Enum.map(&memory_mb(&1, services)) |> Enum.sum()
      }

      # Left out when there is none, so that what a host without one is told stays as it was.
      if limited_volumes == [], do: rendered, else: Map.put(rendered, :volumes, limited_volumes)
    end
  end

  @doc "The network a host's connector and the services the address reaches share."
  @spec edge_network() :: String.t()
  def edge_network, do: @edge

  @doc "The connector's service as a host's report names it: healthy while it has a connection to Cloudflare."
  @spec connector() :: String.t()
  def connector, do: "#{@edge}/#{connector_service()}"

  # Another version is another service, so that the agent runs it beside the one it replaces.
  defp connector_service do
    definition = :crypto.hash(:sha256, Jason.encode!(connector_container()))
    "cloudflared-" <> (definition |> Base.encode16(case: :lower) |> binary_part(0, 8))
  end

  defp connector_image, do: Application.get_env(:symphony_elixir, :connector_image, @cloudflared)

  defp connector_container do
    Map.merge(common(@memory_mb["cloudflared"]), %{
      "image" => connector_image(),
      "command" => ["tunnel", "--no-autoupdate", "--metrics", @connector_metrics, "run"],
      "healthcheck" => %{
        "test" => ["CMD", "cloudflared", "tunnel", "--metrics", @connector_metrics, "ready"],
        "interval" => "10s",
        "timeout" => "5s",
        "retries" => 3
      },
      # cloudflared ends what it serves before it goes, for 30 s at most.
      "stop_grace_period" => "35s",
      "environment" => %{"TUNNEL_TOKEN_FILE" => "/run/secrets/tunnel_token"},
      "secrets" => ["tunnel_token"],
      "networks" => ["edge"]
    })
  end

  @doc """
  The project of a host's connector to Cloudflare, which reads its tunnel's token from the secret `token_name`.
  A tunnel takes several connectors, so the one a release replaces stays until the new one is connected.
  """
  @spec edge(String.t()) :: project()
  def edge(token_name) do
    service = connector_service()

    compose = %{
      "name" => @edge,
      "services" => %{service => connector_container()},
      "networks" => %{"edge" => external(@edge)},
      "secrets" => %{"tunnel_token" => %{"file" => "./secrets/tunnel_token"}}
    }

    %{
      name: @edge,
      files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n"},
      secrets: [%{name: token_name, file: "secrets/tunnel_token"}],
      services: [service],
      images: [connector_image()],
      memory_mb: @memory_mb["cloudflared"],
      keep_until_healthy: true
    }
  end

  @doc "The project of one deploy of the app (see the moduledoc). Its `migration`, when it has one, is the service that migrates, and its `undo` the one that undoes migrations."
  @spec app(app()) :: %{
          required(:project) => project(),
          required(:migration) => String.t() | nil,
          required(:data) => String.t() | nil,
          optional(:undo) => String.t()
        }
  def app(%{deploy: deploy} = app) do
    running = Map.new(app.services, &{app_service(&1, app.id), app_container(deploy.services[&1], app)})
    migration = migration(app)
    undo = undo(app)
    secrets = Enum.flat_map(Enum.sort(app.data), &given_secrets(app, &1)) ++ person_secrets(app)

    compose = %{
      "name" => app_project_name(app),
      "services" => running |> Map.merge(migration || %{}) |> Map.merge(undo || %{}),
      "networks" => networks(app),
      "secrets" => Map.new(secrets, &{Path.basename(&1.file), %{"file" => "./" <> &1.file}})
    }

    rendered = %{
      project: %{
        name: compose["name"],
        files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n"},
        secrets: secrets,
        services: running |> Map.keys() |> Enum.sort(),
        images: (Map.values(app.images) ++ List.wrap(app[:undo] && app.undo.image)) |> Enum.uniq() |> Enum.sort(),
        memory_mb: app.services |> Enum.map(&memory_mb(&1, limits(app))) |> Enum.sum()
      },
      migration: migration && migration |> Map.keys() |> hd(),
      data: if(app.data != [], do: app.data_project)
    }

    if undo, do: Map.put(rendered, :undo, undo |> Map.keys() |> hd()), else: rendered
  end

  @doc "The image of the maintenance page (`maintenance/4`), which a host pulls ahead of the moment it shows it."
  @spec maintenance_image() :: String.t()
  def maintenance_image, do: @maintenance_image

  @doc """
  The maintenance page of the environment `name` of `repository_id` (`<project>-maintenance`), which stands in for its
  app while a move holds it stopped. It joins the edge network under the name and port the connector reaches each web app
  by (`upstreams`, each `http://<service>:<port>`), so no address is touched, and answers every request with
  503, a plain page and `Retry-After`. It joins no other network and reads no secret: it can't reach the site's data.
  `started` is how many times Symphony started it again: each is a label of its own, so the host makes it anew.
  """
  @spec maintenance(String.t(), String.t(), [String.t(), ...], non_neg_integer()) :: project()
  def maintenance(repository_id, name, [_one | _more] = upstreams, started \\ 0) do
    reached = Enum.map(upstreams, &URI.parse/1)
    ports = reached |> Enum.map(& &1.port) |> Enum.uniq()

    page =
      Map.merge(common(@memory_mb["maintenance"]), %{
        "image" => @maintenance_image,
        # nginx itself, without the image's start scripts: it listens as soon as its name is on the network.
        "entrypoint" => ["nginx", "-g", "daemon off;"],
        "volumes" => ["./maintenance.conf:/etc/nginx/conf.d/default.conf:ro"],
        "networks" => %{"edge" => %{"aliases" => Enum.map(reached, & &1.host)}},
        # busybox's wget says the status it was refused with.
        "healthcheck" => healthcheck("wget -O /dev/null http://127.0.0.1:#{hd(ports)}/ 2>&1 | grep -q 'HTTP/1.1 503'")
      })

    page = if started > 0, do: Map.put(page, "labels", %{"symphony.started" => Integer.to_string(started)}), else: page

    project = maintenance_project_name(repository_id, name)
    compose = %{"name" => project, "services" => %{"maintenance" => page}, "networks" => %{"edge" => external(@edge)}}

    %{
      name: compose["name"],
      files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n", "maintenance.conf" => maintenance_config(ports)},
      secrets: [],
      services: ["maintenance"],
      images: [@maintenance_image],
      memory_mb: @memory_mb["maintenance"]
    }
  end

  # Every path and method gets the page: no file is served, so no extension picks another type.
  defp maintenance_config(ports) do
    """
    server {
        #{Enum.map_join(ports, "\n    ", &"listen #{&1} default_server;")}
        server_tokens off;
        location / {
            types { }
            default_type "text/html; charset=utf-8";
            add_header Retry-After #{@retry_after_seconds} always;
            add_header Cache-Control "no-store" always;
            return 503 '#{maintenance_page()}';
        }
    }
    """
  end

  defp maintenance_page do
    ~s(<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Down for maintenance</title></head>) <>
      ~s(<body><h1>Down for maintenance</h1><p>This site will be back in a few minutes.</p></body></html>)
  end

  @doc "The name the connector reaches `service` of the deploy `id` by."
  @spec app_service(String.t(), String.t()) :: String.t()
  def app_service(service, id), do: "#{service}-#{suffix(id)}"

  @doc "The project name of a deploy: its environment's, then the deploy."
  @spec app_project_name(%{
          :id => String.t(),
          :repository_id => String.t(),
          :name => String.t(),
          optional(atom()) => term()
        }) :: String.t()
  def app_project_name(%{id: id, repository_id: repository_id, name: name}), do: "#{project_name(repository_id, name)}-#{suffix(id)}"

  # The random end of the deploy's id, which no other deploy shares.
  defp suffix(id), do: id |> String.slice(-10, 10) |> String.downcase()

  defp app_container(service, app) do
    Map.merge(service_container(service, app), %{
      "networks" => service |> service_networks(app) |> Map.put("default", %{"aliases" => [service.name]}),
      "depends_on" => Map.new(for(need <- service.needs, need in app.services, do: {app_service(need, app.id), %{"condition" => "service_healthy"}}))
    })
  end

  defp service_container(service, app) do
    data = Enum.sort(for need <- service.needs, need in app.data, do: need)
    {secret, plain} = data |> Enum.flat_map(&given_variables/1) |> Enum.split_with(& &1.secret)
    secrets = Enum.map(secret, & &1.name) ++ Enum.sort(Map.keys(service.secrets))
    files = for variable <- secrets, into: %{}, do: {variable <> "_FILE", "/run/secrets/" <> String.downcase(variable)}
    hostnames = app[:hostnames] || %{}

    addresses =
      for {variable, %{service: web_app, value: value}} <- service.address_env,
          hostname = hostnames[web_app],
          into: %{} do
        {variable, address_value(value, hostname)}
      end

    Map.merge(common(memory_mb(service.name, limits(app))), %{
      "image" => app.images[service.name],
      "environment" => service.env |> Map.new(fn {name, value} -> {name, literal(value)} end) |> Map.merge(addresses) |> Map.merge(Map.new(plain, &{&1.name, &1.value})) |> Map.merge(files),
      "secrets" => Enum.map(secrets, &String.downcase/1)
    })
  end

  @doc "What a variable made from a web app's address says: its `origin` or its `hostname`."
  @spec address_value(String.t(), String.t()) :: String.t()
  def address_value("origin", hostname), do: "https://" <> hostname
  def address_value("hostname", hostname), do: hostname

  # Of every service with a container in the project, those run once too.
  defp person_secrets(app) do
    once = List.wrap(app.deploy.migrate && app.deploy.services[app.deploy.migrate.service]) ++ List.wrap(app[:undo] && app.undo.service)
    names = for service <- Enum.map(app.services, &app.deploy.services[&1]) ++ once, {name, _limits} <- service.secrets, uniq: true, do: name
    for name <- Enum.sort(names), do: %{name: EnvironmentVariables.secret_name(app.repository_id, app.name, name), file: "secrets/" <> String.downcase(name)}
  end

  defp limits(app), do: app[:limits] || %{}

  defp service_networks(service, app) do
    data = if Enum.any?(service.needs, &(&1 in app.data)), do: %{"data" => %{}}, else: %{}
    if service.name in app.deploy.public, do: Map.put(data, "edge", %{}), else: data
  end

  defp migration(%{deploy: %{migrate: nil}}), do: nil
  defp migration(%{deploy: %{migrate: %{service: name, command: command}, services: services}} = app), do: run_once("migrate", services[name], command, app)

  # The version that runs has no word for what a newer one did: the service, its image and the command are that one's.
  defp undo(%{undo: %{service: service, image: image, command: command}} = app),
    do: run_once("undo", service, command, %{app | images: %{service.name => image}})

  defp undo(_nothing), do: nil

  # In a profile of its own, so that no `up` runs it again: the agent starts it by its name, once.
  defp run_once(profile, service, command, app) do
    container =
      service
      |> service_container(app)
      |> Map.merge(%{
        "command" => Enum.map(command, &literal/1),
        "restart" => "no",
        "profiles" => [profile],
        "healthcheck" => %{"disable" => true},
        "networks" => service |> service_networks(app) |> Map.delete("edge") |> Map.put("default", %{})
      })

    %{app_service(profile, app.id) => container}
  end

  defp networks(app) do
    data = if app.data == [], do: %{}, else: %{"data" => external(app.data_project <> "_default")}
    edge = if app.deploy.public != [], do: %{"edge" => external(@edge)}, else: %{}
    %{"default" => %{}} |> Map.merge(data) |> Map.merge(edge)
  end

  defp external(name), do: %{"name" => name, "external" => true}

  # What the app reads of the data service `data` from files, each named as its variable.
  defp given_secrets(app, data), do: for(%{name: name, secret: true} <- given_variables(data), do: named_secret(app.repository_id, app.name, name))
  defp named_secret(repository_id, name, variable), do: %{name: "#{repository_id}/#{name}/#{variable}", file: "secrets/" <> String.downcase(variable)}

  @doc """
  The password secret a connection address is made from, and the address: `<repository>/<environment>/DATABASE_URL`
  from its `POSTGRES_PASSWORD`, `REDIS_URL` from its `REDIS_PASSWORD`. Nil for any other name.
  """
  @spec derived_secret(String.t()) :: {String.t(), (String.t() -> String.t())} | nil
  def derived_secret(name) when is_binary(name) do
    case String.split(name, "/") do
      [repository_id, environment, "DATABASE_URL"] ->
        {"#{repository_id}/#{environment}/POSTGRES_PASSWORD", &"postgres://app:#{escape(&1)}@postgres:5432/app"}

      [repository_id, environment, "REDIS_URL"] ->
        {"#{repository_id}/#{environment}/REDIS_PASSWORD", &"redis://:#{escape(&1)}@redis:6379"}

      _other ->
        nil
    end
  end

  defp escape(password), do: URI.encode(password, &URI.char_unreserved?/1)

  # Compose reads `$` as a variable of its own unless it is doubled.
  defp literal(text), do: String.replace(text, "$", "$$")

  defp common(memory_mb) do
    %{
      "restart" => "unless-stopped",
      "mem_limit" => "#{memory_mb}m",
      "logging" => %{"driver" => "json-file", "options" => %{"max-size" => "10m", "max-file" => "5"}}
    }
  end

  @doc "The project of the maintenance page of the environment `name` of `repository_id`: its own project's and `-maintenance`."
  @spec maintenance_project_name(String.t(), String.t()) :: String.t()
  def maintenance_project_name(repository_id, name), do: project_name(repository_id, name) <> "-maintenance"

  @doc "Whether `project` is named as a maintenance page's: no environment's own project may be (`maintenance_project_name/2`)."
  @spec maintenance_project_name?(String.t()) :: boolean()
  def maintenance_project_name?(project), do: String.ends_with?(project, "-maintenance")

  @doc "The project name of an environment: `<repository>-<environment>`, lowercase, safe for Compose."
  @spec project_name(String.t(), String.t()) :: String.t()
  def project_name(repository_id, name) do
    "#{repository_id}-#{name}" |> String.downcase() |> String.replace(~r/[^a-z0-9_-]+/, "-")
  end

  # The application secrets a service reads: the file storage's keys, which are the app's too, else
  # `<repository>/<environment>/<SERVICE>_PASSWORD`.
  defp secrets(repository_id, name, "file-storage"), do: given_secrets(%{repository_id: repository_id, name: name}, "file-storage")
  defp secrets(repository_id, name, service), do: [named_secret(repository_id, name, String.upcase(service) <> "_PASSWORD")]

  defp volume(service), do: service <> "_data"

  # The image's own start exports the password to the server for as long as it runs. So the database is
  # made first, when there is none, and the server started without the password's file.
  defp service("postgres", memory_mb) do
    start = "docker-ensure-initdb.sh postgres && exec env -u POSTGRES_PASSWORD_FILE docker-entrypoint.sh postgres"

    Map.merge(common(memory_mb), %{
      "image" => @images["postgres"],
      "environment" => %{"POSTGRES_USER" => "app", "POSTGRES_DB" => "app", "POSTGRES_PASSWORD_FILE" => "/run/secrets/postgres_password"},
      "entrypoint" => ["sh", "-c", start],
      "shm_size" => "128m",
      "secrets" => ["postgres_password"],
      "volumes" => ["postgres_data:/var/lib/postgresql/data"],
      "healthcheck" => healthcheck("pg_isready -h 127.0.0.1 -U app -d app")
    })
  end

  # Redis takes no password file: it reads its configuration, the password in it, from its standard
  # input, and the health check's password goes to redis-cli the same way. `$$` keeps Compose from interpolating.
  defp service("redis", memory_mb) do
    start = """
    exec docker-entrypoint.sh redis-server - <<CONFIG
    appendonly yes
    requirepass "$$(cat /run/secrets/redis_password)"
    CONFIG
    """

    Map.merge(common(memory_mb), %{
      "image" => @images["redis"],
      "entrypoint" => ["sh", "-c", start],
      "secrets" => ["redis_password"],
      "volumes" => ["redis_data:/data"],
      "healthcheck" => healthcheck(~S[printf 'AUTH %s\nPING\n' "$$(cat /run/secrets/redis_password)" | redis-cli | grep -q PONG])
    })
  end

  # The server takes its keys from its environment alone, so its start reads them from their files. The buckets
  # have a folder of their own: the read-only mark beside it is no bucket. A write is answered once it is on the
  # disk (`VGW_FSYNC`: without it a power cut loses what was answered). An upload has 255 parts at most: the list
  # of more does not fit in what the volume keeps beside a file, and the server would lose it.
  defp service("file-storage", memory_mb) do
    start = """
    ROOT_ACCESS_KEY_ID="$$(cat /run/secrets/file_storage_access_key_id)"
    ROOT_SECRET_ACCESS_KEY="$$(cat /run/secrets/file_storage_secret_access_key)"
    export ROOT_ACCESS_KEY_ID ROOT_SECRET_ACCESS_KEY
    mkdir -p #{@file_storage_buckets}
    if [ -e #{@file_storage_read_only} ]; then export VGW_READ_ONLY=true; fi
    exec /usr/local/bin/docker-entrypoint.sh
    """

    Map.merge(common(memory_mb), %{
      "image" => @images["file-storage"],
      "entrypoint" => ["/bin/sh", "-ec", start],
      "environment" => %{
        "VGW_BACKEND" => "posix",
        "VGW_BACKEND_ARG" => @file_storage_buckets,
        "VGW_FSYNC" => "true",
        "VGW_HEALTH" => "/_/health",
        "VGW_MP_MAX_PARTS" => "255"
      },
      "secrets" => ["file_storage_access_key_id", "file_storage_secret_access_key"],
      "volumes" => ["#{volume("file-storage")}:/data"],
      "healthcheck" => healthcheck(["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:#{@file_storage_port}/_/health"])
    })
  end

  defp healthcheck(command) when is_binary(command), do: health_test(["CMD-SHELL", command])
  defp healthcheck(program) when is_list(program), do: health_test(["CMD" | program])
  defp health_test(test), do: %{"test" => test, "interval" => "10s", "timeout" => "5s", "retries" => 5}
end
