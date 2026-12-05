defmodule SymphonyElixir.Infrastructure.Compose do
  @moduledoc """
  Renders what one environment runs as a Docker Compose project: the project's name, its
  `compose.yml` and the application secrets it reads (`SymphonyElixir.Infrastructure.manifest_for_host/1`).

  A project is named `<repository>-<environment>`, so environments sharing a host never share a
  container, a network or a volume. Each service keeps its data in a named volume of its project:
  the agent never removes one. A secret reaches a container as a Compose secret, a file the agent
  writes from the agent channel under the project's `secrets/` folder; the compose file names the
  file, never the value.

  Only the catalogue's data services render today: `postgres` and `redis`. `site`, `api` and `worker`
  run the repository's own images, which only a deploy names, so they render once deploys exist.
  The compose file is JSON, which Compose reads as YAML, so the rendering is a plain, ordered encode.
  """

  @images %{"postgres" => "postgres:17-alpine", "redis" => "redis:7-alpine"}
  @rendered Map.keys(@images)

  @typedoc "A rendered project: its name, its files by path, the secrets it reads, its services and images."
  @type project :: %{
          name: String.t(),
          files: %{String.t() => String.t()},
          secrets: [%{name: String.t(), file: String.t()}],
          services: [String.t()],
          images: [String.t()]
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
        images: Enum.map(on, &@images[&1])
      }
    end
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

  defp service("postgres") do
    %{
      "image" => @images["postgres"],
      "restart" => "unless-stopped",
      "environment" => %{"POSTGRES_USER" => "app", "POSTGRES_DB" => "app", "POSTGRES_PASSWORD_FILE" => "/run/secrets/postgres_password"},
      "secrets" => ["postgres_password"],
      "volumes" => ["postgres_data:/var/lib/postgresql/data"],
      "healthcheck" => healthcheck("pg_isready -U app -d app")
    }
  end

  defp service("redis") do
    # Redis takes no password file: the shell reads it, and `$$` keeps Compose from interpolating.
    %{
      "image" => @images["redis"],
      "restart" => "unless-stopped",
      "command" => ["sh", "-c", "exec redis-server --appendonly yes --requirepass \"$$(cat /run/secrets/redis_password)\""],
      "secrets" => ["redis_password"],
      "volumes" => ["redis_data:/data"],
      "healthcheck" => healthcheck("redis-cli -a \"$$(cat /run/secrets/redis_password)\" --no-auth-warning ping | grep -q PONG")
    }
  end

  defp healthcheck(command), do: %{"test" => ["CMD-SHELL", command], "interval" => "10s", "timeout" => "5s", "retries" => 5}
end
