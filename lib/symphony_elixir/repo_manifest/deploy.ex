defmodule SymphonyElixir.RepoManifest.Deploy do
  @moduledoc """
  A repo manifest's `deploy` block: what Symphony needs to run the repository on a host
  (`SymphonyElixir.Infrastructure.Deploys`). It names each app service (its image without a tag,
  the port it listens on, its plain environment, what it `needs` and the names of its `stack`), its web
  apps (`public`, each reached at an address of its own; the manifest may name one or list several) and the
  migration run once before a new version starts (`migrate`: the service whose image holds it, its command, the
  glob its files are at, which a plan names the new ones of, and how it is undone, `undo`: a command and the glob
  of the undo scripts). Symphony knows nothing else of the repository: the stack's names are only shown.

  `problems/1` holds what the JSON schema cannot say: every service named is declared, what
  services need does not come back round, and no service sets the variables Symphony gives it
  itself, and none has a name Symphony gives its own (`DATABASE_URL_FILE` and `REDIS_URL_FILE`, or the plain ones, which would put a secret in
  an environment variable).
  """

  @data_services ~w(postgres redis)
  # A deploy's project holds these beside the app's services, or beside its data.
  @reserved @data_services ++ ~w(migrate undo)
  @given ~w(DATABASE_URL DATABASE_URL_FILE REDIS_URL REDIS_URL_FILE)

  defmodule Service do
    @moduledoc "One app service of a `deploy` block."

    @enforce_keys [:name, :image, :port]
    defstruct [:name, :image, :port, env: %{}, needs: [], stack: []]

    @type t :: %__MODULE__{
            name: String.t(),
            image: String.t(),
            port: pos_integer(),
            env: %{optional(String.t()) => String.t()},
            needs: [String.t()],
            stack: [String.t()]
          }
  end

  @enforce_keys [:services]
  defstruct services: %{}, public: [], migrate: nil

  @type t :: %__MODULE__{
          services: %{String.t() => Service.t()},
          public: [String.t()],
          migrate: migrate() | nil
        }

  @type migrate :: %{service: String.t(), command: [String.t()], files: String.t() | nil, undo: undo() | nil}
  @type undo :: %{command: [String.t()], files: String.t()}

  @doc "The `deploy` block of a validated manifest document; nil when it has none."
  @spec from_document(map()) :: t() | nil
  def from_document(%{"deploy" => %{"services" => services} = deploy}) do
    %__MODULE__{
      services: Map.new(services, fn {name, service} -> {name, service(name, service)} end),
      public: List.wrap(deploy["public"]),
      migrate: migrate(deploy["migrate"])
    }
  end

  def from_document(_document), do: nil

  defp migrate(nil), do: nil
  defp migrate(%{"service" => service, "command" => command} = migrate), do: %{service: service, command: command, files: migrate["files"], undo: undo(migrate["undo"])}

  defp undo(nil), do: nil
  defp undo(%{"command" => command, "files" => files}), do: %{command: command, files: files}

  defp service(name, %{"image" => image, "port" => port} = service) do
    given = %Service{name: name, image: image, port: port, env: service["env"] || %{}}
    %{given | needs: service["needs"] || [], stack: service["stack"] || []}
  end

  @doc "What is wrong with a document's `deploy` block beyond its schema (see the moduledoc), each naming its place."
  @spec problems(map()) :: [String.t()]
  def problems(document) do
    case from_document(document) do
      nil -> []
      deploy -> reserved(deploy) ++ undeclared(deploy) ++ loops(deploy) ++ given(deploy)
    end
  end

  @doc "The services that hold an environment's data, which Symphony runs itself when an app service needs one."
  @spec data_services() :: [String.t()]
  def data_services, do: @data_services

  defp reserved(deploy) do
    for {name, _service} <- sorted(deploy), name in @reserved, do: "#/deploy/services/#{name}: Symphony runs its own #{name}; name the service something else"
  end

  defp undeclared(deploy) do
    named =
      Enum.map(deploy.public, &{"#/deploy/public", &1}) ++
        [{"#/deploy/migrate/service", deploy.migrate && deploy.migrate.service}] ++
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
