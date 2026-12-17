defmodule SymphonyElixir.RepoManifest.Deploy do
  @moduledoc """
  A repo manifest's `deploy` block: what Symphony needs to run the repository on a host
  (`SymphonyElixir.Infrastructure.Deploys`). It names each app service (its image without a tag,
  the port it listens on, its plain environment and what it `needs`), the service the
  environment's address reaches (`public`) and the migration run once before a new version starts
  (`migrate`: the service whose image holds it, its command, and the glob its files are at, which a plan
  names the new ones of). Symphony knows nothing else of
  the repository: not its language, not its framework.

  `problems/1` holds what the JSON schema cannot say: every service named is declared, what
  services need does not come back round, and no service sets the variables Symphony gives it
  itself (`DATABASE_URL_FILE` and `REDIS_URL_FILE`, or the plain ones, which would put a secret in
  an environment variable).
  """

  @data_services ~w(postgres redis)
  @given ~w(DATABASE_URL DATABASE_URL_FILE REDIS_URL REDIS_URL_FILE)

  defmodule Service do
    @moduledoc "One app service of a `deploy` block."

    @enforce_keys [:name, :image, :port]
    defstruct [:name, :image, :port, env: %{}, needs: []]

    @type t :: %__MODULE__{
            name: String.t(),
            image: String.t(),
            port: pos_integer(),
            env: %{optional(String.t()) => String.t()},
            needs: [String.t()]
          }
  end

  @enforce_keys [:services]
  defstruct services: %{}, public: nil, migrate: nil

  @type t :: %__MODULE__{
          services: %{String.t() => Service.t()},
          public: String.t() | nil,
          migrate: %{service: String.t(), command: [String.t()], files: String.t() | nil} | nil
        }

  @doc "The `deploy` block of a validated manifest document; nil when it has none."
  @spec from_document(map()) :: t() | nil
  def from_document(%{"deploy" => %{"services" => services} = deploy}) do
    %__MODULE__{
      services: Map.new(services, fn {name, service} -> {name, service(name, service)} end),
      public: deploy["public"],
      migrate: migrate(deploy["migrate"])
    }
  end

  def from_document(_document), do: nil

  defp migrate(nil), do: nil
  defp migrate(%{"service" => service, "command" => command} = migrate), do: %{service: service, command: command, files: migrate["files"]}

  defp service(name, %{"image" => image, "port" => port} = service) do
    %Service{name: name, image: image, port: port, env: service["env"] || %{}, needs: service["needs"] || []}
  end

  @doc "What is wrong with a document's `deploy` block beyond its schema (see the moduledoc), each naming its place."
  @spec problems(map()) :: [String.t()]
  def problems(document) do
    case from_document(document) do
      nil -> []
      deploy -> undeclared(deploy) ++ loops(deploy) ++ given(deploy)
    end
  end

  defp undeclared(deploy) do
    named =
      [{"#/deploy/public", deploy.public}, {"#/deploy/migrate/service", deploy.migrate && deploy.migrate.service}] ++
        for {name, service} <- sorted(deploy), need <- service.needs, need not in @data_services, do: {"#/deploy/services/#{name}/needs", need}

    for {at, name} <- named, is_binary(name), not is_map_key(deploy.services, name), do: "#{at}: #{name} is no service of this deploy"
  end

  defp loops(deploy) do
    for {name, _service} <- sorted(deploy), name in needed(deploy, [name], []), do: "#/deploy/services/#{name}/needs: #{name} needs itself, through what it needs"
  end

  # Every app service `names` need, at any depth.
  defp needed(deploy, names, seen) do
    next =
      for name <- names, %Service{} = service <- [deploy.services[name]], need <- service.needs, need not in seen, uniq: true do
        need
      end

    if next == [], do: seen, else: needed(deploy, next, seen ++ next)
  end

  defp given(deploy) do
    for {name, service} <- sorted(deploy), variable <- Enum.sort(Map.keys(service.env)), variable in @given do
      "#/deploy/services/#{name}/env/#{variable}: Symphony gives it, as a file, to a service that needs postgres or redis; leave it out"
    end
  end

  defp sorted(deploy), do: Enum.sort_by(deploy.services, &elem(&1, 0))
end
