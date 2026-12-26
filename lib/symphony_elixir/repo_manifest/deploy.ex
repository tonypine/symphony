defmodule SymphonyElixir.RepoManifest.Deploy do
  @moduledoc """
  A repo manifest's `deploy` block: what Symphony needs to run the repository on a host
  (`SymphonyElixir.Infrastructure.Deploys`). It names each app service (its image without a tag,
  the port it listens on, its plain environment, the `secrets` a person sets for each environment, what it is told
  of a web app's address (`address_env`), what it `needs` and the names of its `stack`), its web
  apps (`public`, each reached at an address of its own; the manifest may name one or list several) and the
  migration run once before a new version starts (`migrate`: the service whose image holds it, its command, the
  glob its files are at, which a plan names the new ones of, and how it is undone, `undo`: a command and the glob
  of the undo scripts). `workflow` is the GitHub Actions workflow file that builds the images, so that a version without them says how
  that one went and not another (`SymphonyElixir.Infrastructure.VersionStatus`). Symphony knows nothing else of the repository: the stack's names are only shown.

  `problems/1` holds what the JSON schema cannot say: every service named is declared, what
  services need does not come back round, and no service sets the variables Symphony gives it
  itself, and none has a name Symphony gives its own (`DATABASE_URL_FILE`, `REDIS_URL_FILE` and the `FILE_STORAGE_*` ones, or
  the plain name of a file's, which would put a secret in an environment variable). A service has each variable from one place only, and is told the address of a web app only.
  """

  @data_services ~w(file-storage postgres redis)
  # A deploy's project holds these beside the app's services, or beside its data.
  @reserved @data_services ++ ~w(migrate undo)
  # The variables Symphony gives a service that needs each data service, by that service.
  @given %{
    "postgres" => ~w(DATABASE_URL DATABASE_URL_FILE),
    "redis" => ~w(REDIS_URL REDIS_URL_FILE),
    "file-storage" =>
      ~w(FILE_STORAGE_ENDPOINT FILE_STORAGE_REGION FILE_STORAGE_BUCKET FILE_STORAGE_ACCESS_KEY_ID FILE_STORAGE_ACCESS_KEY_ID_FILE FILE_STORAGE_SECRET_ACCESS_KEY FILE_STORAGE_SECRET_ACCESS_KEY_FILE)
  }

  defmodule Service do
    @moduledoc "One app service of a `deploy` block."

    @enforce_keys [:name, :image, :port]
    defstruct [:name, :image, :port, env: %{}, secrets: %{}, address_env: %{}, needs: [], stack: []]

    @type t :: %__MODULE__{
            name: String.t(),
            image: String.t(),
            port: pos_integer(),
            env: %{optional(String.t()) => String.t()},
            secrets: %{optional(String.t()) => %{min_length: pos_integer()}},
            address_env: %{optional(String.t()) => %{service: String.t(), value: String.t()}},
            needs: [String.t()],
            stack: [String.t()]
          }
  end

  @enforce_keys [:services]
  defstruct services: %{}, public: [], migrate: nil, workflow: nil

  @type t :: %__MODULE__{
          services: %{String.t() => Service.t()},
          public: [String.t()],
          migrate: migrate() | nil,
          workflow: String.t() | nil
        }

  @type migrate :: %{service: String.t(), command: [String.t()], files: String.t() | nil, undo: undo() | nil}
  @type undo :: %{command: [String.t()], files: String.t()}

  @doc "The `deploy` block of a validated manifest document; nil when it has none."
  @spec from_document(map()) :: t() | nil
  def from_document(%{"deploy" => %{"services" => services} = deploy}) do
    %__MODULE__{
      services: Map.new(services, fn {name, service} -> {name, service(name, service)} end),
      public: List.wrap(deploy["public"]),
      migrate: migrate(deploy["migrate"]),
      workflow: deploy["workflow"]
    }
  end

  def from_document(_document), do: nil

  defp migrate(nil), do: nil
  defp migrate(%{"service" => service, "command" => command} = migrate), do: %{service: service, command: command, files: migrate["files"], undo: undo(migrate["undo"])}

  defp undo(nil), do: nil
  defp undo(%{"command" => command, "files" => files}), do: %{command: command, files: files}

  defp service(name, %{"image" => image, "port" => port} = service) do
    %Service{
      name: name,
      image: image,
      port: port,
      env: service["env"] || %{},
      secrets: Map.new(service["secrets"] || %{}, fn {secret, limits} -> {secret, %{min_length: limits["min_length"] || 1}} end),
      address_env: Map.new(service["address_env"] || %{}, fn {variable, from} -> {variable, %{service: from["service"], value: from["value"]}} end),
      needs: service["needs"] || [],
      stack: service["stack"] || []
    }
  end

  @doc "What is wrong with a document's `deploy` block beyond its schema (see the moduledoc), each naming its place."
  @spec problems(map()) :: [String.t()]
  def problems(document) do
    case from_document(document) do
      nil ->
        []

      deploy ->
        rules = [&reserved/1, &undeclared/1, &loops/1, &given/1, &given_twice/1, &not_web_apps/1]
        Enum.flat_map(rules, & &1.(deploy))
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
    for {name, service} <- sorted(deploy),
        {place, variables} <- places(service),
        variable <- variables,
        {data_service, given} <- @given,
        variable in given do
      "#/deploy/services/#{name}/#{place}/#{variable}: Symphony gives it to a service that needs #{data_service}; leave it out"
    end
  end

  defp places(service), do: [{"env", names(service.env)}, {"secrets", names(service.secrets)}, {"address_env", names(service.address_env)}]
  defp names(variables), do: variables |> Map.keys() |> Enum.sort()

  # A secret takes its plain name too: beside its file, a plain variable of that name would be read in its place.
  defp given_twice(deploy) do
    for {name, service} <- sorted(deploy),
        plain = names(service.env) ++ names(service.address_env),
        {place, variable} <- [
          {"address_env", Enum.find(names(service.address_env), &is_map_key(service.env, &1))},
          {"secrets", Enum.find(names(service.secrets), &(&1 in plain or (&1 <> "_FILE") in plain))}
        ],
        variable != nil do
      "#/deploy/services/#{name}/#{place}/#{variable}: #{name} is given #{variable} twice; name it in one place"
    end
  end

  defp not_web_apps(deploy) do
    for {name, service} <- sorted(deploy), variable <- names(service.address_env), web_app = service.address_env[variable].service, web_app not in deploy.public do
      "#/deploy/services/#{name}/address_env/#{variable}: #{web_app} is no web app of this deploy, so it has no address"
    end
  end

  defp sorted(deploy), do: Enum.sort_by(deploy.services, &elem(&1, 0))
end
