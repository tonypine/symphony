defmodule SymphonyElixir.Infrastructure.Compose do
  @moduledoc """
  Renders what one environment runs as a Docker Compose project: the project's name, its
  `compose.yml` and the application secrets it reads (`SymphonyElixir.Infrastructure.manifest_for_host/1`).

  A project is named `<repository>-<environment>`, so environments sharing a host never share a
  container, a network or a volume. Each service keeps its data in a named volume of its project:
  the agent never removes one. A secret reaches a container as a Compose secret, a file the agent
  writes from the agent channel under the project's `secrets/` folder; the compose file names the
  file, never the value.

  `project/3` is the environment's data: the catalogue's `postgres` and `redis`, which outlive every
  version of the app. `app/1` is one deploy of the app's own services (`SymphonyElixir.RepoManifest.Deploy`),
  a project of its own beside the data's and beside the version it replaces. Its containers' service
  names end with the deploy, so two versions on one network never answer for each other, and each has
  its plain name (`api`) on the project's own network. A service joins the data's network only when it
  needs it; the one the address reaches joins `edge_network/0`, where the host's connector to
  Cloudflare is (`edge/1`). No port is published on the host.

  No password is in a command line, an environment variable or the compose file: postgres makes its
  database from the file and starts without it, redis reads its configuration from its standard input,
  and the app reads each connection address from a file (`DATABASE_URL_FILE`, `REDIS_URL_FILE`).

  The compose file is JSON, which Compose reads as YAML, so the rendering is a plain, ordered encode.
  """

  alias SymphonyElixir.RepoManifest

  @images %{"postgres" => "postgres:17-alpine", "redis" => "redis:7-alpine"}
  @rendered Map.keys(@images)
  @edge "symphony_edge"
  # The end-to-end test names another (`config :symphony_elixir, :connector_image`), as a later release would.
  @cloudflared "cloudflare/cloudflared:2026.12.1"
  # Where the connector says whether it is connected, inside its own container only.
  @connector_metrics "127.0.0.1:2000"
  # What answers a site's visitors while it is stopped for a move (`maintenance/3`); images/base/images.txt has it too,
  # for the host end-to-end test.
  @maintenance_image "nginx:1.30.9-alpine"
  # How many seconds the maintenance page asks a visitor to wait before asking again.
  @retry_after_seconds 120
  # The page's name inside the page's container, which no request reaches but through the 503.
  @page_file "symphony-maintenance-page.html"
  # A container's memory limit, in MB: far above what it uses, so one gone wrong takes no more.
  @memory_mb %{"postgres" => 1024, "redis" => 384, "app" => 512, "cloudflared" => 256, "maintenance" => 32}

  @typedoc "A rendered project: its name, its files by path, the secrets it reads, its services and images."
  @type project :: %{
          :name => String.t(),
          :files => %{String.t() => String.t()},
          :secrets => [%{name: String.t(), file: String.t()}],
          :services => [String.t()],
          :images => [String.t()],
          :memory_mb => pos_integer(),
          optional(:keep_until_healthy) => boolean(),
          optional(:base64_files) => %{String.t() => String.t()}
        }

  @typedoc """
  What `app/1` renders: the deploy `id` of the environment `name` of `repository_id`, its manifest's `deploy`
  block, the app services that run (`services`), each one's `images` by digest, the `data` services that are
  on and the project they run in (`data_project`).
  """
  @type app :: %{
          id: String.t(),
          repository_id: String.t(),
          name: String.t(),
          deploy: RepoManifest.Deploy.t(),
          services: [String.t()],
          images: %{String.t() => String.t()},
          data: [String.t()],
          data_project: String.t()
        }

  @doc "The catalogue's services this renderer turns into containers."
  @spec rendered_services() :: [String.t()]
  def rendered_services, do: @rendered

  @doc """
  The project of the environment `name` of `repository_id` running `services` (a revision's
  services: a service absent is off). Nil when none of its services renders yet.
  """
  @spec project(String.t(), String.t(), map()) :: project() | nil
  def project(repository_id, name, services) when is_binary(repository_id) and is_binary(name) and is_map(services) do
    on = services |> Map.keys() |> Enum.map(&to_string/1) |> Enum.filter(&(&1 in @rendered)) |> Enum.sort()

    if on != [] do
      secrets = Enum.map(on, &secret(repository_id, name, &1))

      compose = %{
        "name" => project_name(repository_id, name),
        "services" => Map.new(on, &{&1, service(&1)}),
        "volumes" => Map.new(on, &{volume(&1), %{}}),
        "secrets" => Map.new(secrets, &{Path.basename(&1.file), %{"file" => "./" <> &1.file}})
      }

      %{
        name: compose["name"],
        files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n"},
        secrets: secrets,
        services: on,
        images: Enum.map(on, &@images[&1]),
        memory_mb: on |> Enum.map(&@memory_mb[&1]) |> Enum.sum()
      }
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
    Map.merge(common("cloudflared"), %{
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

  @doc "The project of one deploy of the app (see the moduledoc). Its `migration`, when it has one, is the service that migrates."
  @spec app(app()) :: %{project: project(), migration: String.t() | nil, data: String.t() | nil}
  def app(%{deploy: deploy} = app) do
    running = Map.new(app.services, &{app_service(&1, app.id), app_container(deploy.services[&1], app)})
    migration = migration(app)
    urls = for data <- Enum.sort(app.data), do: url(app, data)

    compose = %{
      "name" => app_project_name(app),
      "services" => Map.merge(running, migration || %{}),
      "networks" => networks(app),
      "secrets" => Map.new(urls, &{Path.basename(&1.file), %{"file" => "./" <> &1.file}})
    }

    %{
      project: %{
        name: compose["name"],
        files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n"},
        secrets: urls,
        services: running |> Map.keys() |> Enum.sort(),
        images: app.images |> Map.values() |> Enum.uniq() |> Enum.sort(),
        memory_mb: max(length(app.services), 1) * @memory_mb["app"]
      },
      migration: migration && migration |> Map.keys() |> hd(),
      data: if(app.data != [], do: app.data_project)
    }
  end

  @doc """
  The maintenance page of the environment `name` of `repository_id` (`<project>-maintenance`), which stands in for its
  app while a move holds it stopped. It joins the edge network under the name and port the connector reaches the public
  service by (`upstream`, `http://<service>:<port>`), so the address is not touched, and answers every request with
  503, the page and `Retry-After`; a file of the page's folder is answered with a 200 at its path inside the folder.
  `page` is what the move read (`SymphonyElixir.Infrastructure.MaintenancePage`): the site's own page and its folder,
  or nil and a generic one for Symphony's own. The files come in the project, the folder's in base64
  (`base64_files`); nginx reads them as root, since the agent writes a project's files for root alone. It joins no
  other network and reads no secret: it can't reach the site's data.
  """
  @spec maintenance(String.t(), String.t(), String.t(), map() | nil) :: project()
  def maintenance(repository_id, name, upstream, page \\ nil) when is_binary(upstream) do
    %URI{host: service, port: port} = URI.parse(upstream)
    {html, assets} = page_files(page)
    folder = if assets == %{}, do: [], else: ["./assets:/srv/maintenance/assets:ro"]

    container =
      Map.merge(common("maintenance"), %{
        "image" => @maintenance_image,
        # nginx itself, without the image's start scripts: it listens as soon as its name is on the network.
        "entrypoint" => ["nginx", "-g", "daemon off;"],
        "volumes" => ["./nginx.conf:/etc/nginx/nginx.conf:ro", "./page.html:/srv/maintenance/page/#{@page_file}:ro" | folder],
        "networks" => %{"edge" => %{"aliases" => [service]}},
        # busybox's wget says the status it was refused with.
        "healthcheck" => healthcheck("wget -O /dev/null http://127.0.0.1:#{port}/ 2>&1 | grep -q 'HTTP/1.1 503'")
      })

    compose = %{"name" => project_name(repository_id, name) <> "-maintenance", "services" => %{"maintenance" => container}, "networks" => %{"edge" => external(@edge)}}

    %{
      name: compose["name"],
      files: %{"compose.yml" => Jason.encode!(compose, pretty: true) <> "\n", "nginx.conf" => maintenance_config(port), "page.html" => html},
      base64_files: Map.new(assets, fn {path, content} -> {"assets/" <> path, content} end),
      secrets: [],
      services: ["maintenance"],
      images: [@maintenance_image],
      memory_mb: @memory_mb["maintenance"]
    }
  end

  defp page_files(%{"source" => "repository", "html" => html, "assets" => assets}), do: {html, assets}
  defp page_files(_generic), do: {generic_page(), %{}}

  # A file of the folder is answered as it is; every other address, and every method, gets the page with its 503.
  defp maintenance_config(port) do
    """
    user root;
    worker_processes 1;
    events { worker_connections 256; }
    http {
        include /etc/nginx/mime.types;
        charset utf-8;
        server_tokens off;
        server {
            listen #{port} default_server;
            root /srv/maintenance/assets;
            add_header Retry-After #{@retry_after_seconds} always;
            add_header Cache-Control "no-store" always;
            error_page 503 /#{@page_file};
            location / {
                try_files $uri @maintenance;
            }
            location @maintenance {
                return 503;
            }
            location = /#{@page_file} {
                internal;
                root /srv/maintenance/page;
            }
        }
    }
    """
  end

  defp generic_page do
    ~s(<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Down for maintenance</title></head>) <>
      ~s(<body><h1>Down for maintenance</h1><p>This site will be back in a few minutes.</p></body></html>\n)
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
    files = for need <- data, into: %{}, do: {"#{url_variable(need)}_FILE", "/run/secrets/#{url_file(need)}"}

    Map.merge(common("app"), %{
      "image" => app.images[service.name],
      "environment" => service.env |> Map.new(fn {name, value} -> {name, literal(value)} end) |> Map.merge(files),
      "secrets" => Enum.map(data, &url_file/1)
    })
  end

  defp service_networks(service, app) do
    data = if Enum.any?(service.needs, &(&1 in app.data)), do: %{"data" => %{}}, else: %{}
    if service.name == app.deploy.public, do: Map.put(data, "edge", %{}), else: data
  end

  # In a profile of its own, so that no `up` runs it again: the agent starts it by its name, once.
  defp migration(%{deploy: %{migrate: nil}}), do: nil

  defp migration(%{deploy: %{migrate: %{service: name, command: command}, services: services}} = app) do
    service = services[name]

    container =
      service
      |> service_container(app)
      |> Map.merge(%{
        "command" => Enum.map(command, &literal/1),
        "restart" => "no",
        "profiles" => ["migrate"],
        "healthcheck" => %{"disable" => true},
        "networks" => service |> service_networks(app) |> Map.delete("edge") |> Map.put("default", %{})
      })

    %{app_service("migrate", app.id) => container}
  end

  defp networks(app) do
    data = if app.data == [], do: %{}, else: %{"data" => external(app.data_project <> "_default")}
    edge = if app.deploy.public, do: %{"edge" => external(@edge)}, else: %{}
    %{"default" => %{}} |> Map.merge(data) |> Map.merge(edge)
  end

  defp external(name), do: %{"name" => name, "external" => true}

  defp url(app, data), do: %{name: "#{app.repository_id}/#{app.name}/#{url_variable(data)}", file: "secrets/#{url_file(data)}"}
  defp url_variable("postgres"), do: "DATABASE_URL"
  defp url_variable("redis"), do: "REDIS_URL"
  defp url_file(data), do: data |> url_variable() |> String.downcase()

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

  defp common(service) do
    %{
      "restart" => "unless-stopped",
      "mem_limit" => "#{@memory_mb[service]}m",
      "logging" => %{"driver" => "json-file", "options" => %{"max-size" => "10m", "max-file" => "5"}}
    }
  end

  @doc "The project name of an environment: `<repository>-<environment>`, lowercase, safe for Compose."
  @spec project_name(String.t(), String.t()) :: String.t()
  def project_name(repository_id, name) do
    "#{repository_id}-#{name}" |> String.downcase() |> String.replace(~r/[^a-z0-9_-]+/, "-")
  end

  # The application secret a service reads: `<repository>/<environment>/<SERVICE>_PASSWORD`.
  defp secret(repository_id, name, service) do
    %{name: "#{repository_id}/#{name}/#{String.upcase(service)}_PASSWORD", file: "secrets/#{service}_password"}
  end

  defp volume(service), do: service <> "_data"

  # The image's own start exports the password to the server for as long as it runs. So the database is
  # made first, when there is none, and the server started without the password's file.
  defp service("postgres") do
    start = "docker-ensure-initdb.sh postgres && exec env -u POSTGRES_PASSWORD_FILE docker-entrypoint.sh postgres"

    Map.merge(common("postgres"), %{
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
  defp service("redis") do
    start = """
    exec docker-entrypoint.sh redis-server - <<CONFIG
    appendonly yes
    requirepass "$$(cat /run/secrets/redis_password)"
    CONFIG
    """

    Map.merge(common("redis"), %{
      "image" => @images["redis"],
      "entrypoint" => ["sh", "-c", start],
      "secrets" => ["redis_password"],
      "volumes" => ["redis_data:/data"],
      "healthcheck" => healthcheck(~S[printf 'AUTH %s\nPING\n' "$$(cat /run/secrets/redis_password)" | redis-cli | grep -q PONG])
    })
  end

  defp healthcheck(command), do: %{"test" => ["CMD-SHELL", command], "interval" => "10s", "timeout" => "5s", "retries" => 5}
end
