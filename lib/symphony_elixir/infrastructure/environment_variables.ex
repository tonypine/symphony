defmodule SymphonyElixir.Infrastructure.EnvironmentVariables do
  @moduledoc """
  The variables an environment's services are given, read from the deploy block of the repository's manifest
  (`SymphonyElixir.RepoManifest.Deploy`): the secrets a person sets, once for each environment, and those Symphony fills
  in from the environment's addresses, the manifest and the data. What a variable means only the repository knows.

  A secret a person set is an application secret, `<repository>/<environment>/variables/<NAME>`, so it is in no record,
  no event and no answer of the API: only its name and when it was set are. Its environment's hosts read it as they do
  its passwords, and it goes with the environment (`SymphonyElixir.Infrastructure.EnvironmentRemoval`). A deploy of a
  version that needs one nobody has set is refused (`missing/2`).

  Setting one again is how it is replaced: each container that reads it has when that was in a label (`labels/2`,
  `SymphonyElixir.Infrastructure.HostProjects`), so its host makes that container anew, with the new value, and no other.
  """

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    Compose,
    Deploy,
    DeployPlan,
    Deploys,
    Environment,
    EnvironmentMove,
    EnvironmentRevision,
    EnvironmentServices,
    HostManifest,
    Secret,
    Store
  }

  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.RepoManifest

  @max_bytes 32_768
  @set_at_label "symphony.variables_set_at"

  @typedoc "A secret a person sets: the services that read it, the fewest characters they take, when it was set (nil: never) and the services of the live version that are being started again with it."
  @type set_by_person :: %{
          name: String.t(),
          services: [String.t()],
          min_length: pos_integer(),
          set_at: String.t() | nil,
          restarts: [String.t()],
          restarting: boolean()
        }

  @typedoc "A variable Symphony fills in: its `value`, nil when it is a secret (`secret`) or the web app has no address, and where it comes from (`from`): `address`, `manifest` or a data service."
  @type given :: %{
          name: String.t(),
          services: [String.t()],
          value: String.t() | nil,
          secret: boolean(),
          from: String.t()
        }

  @doc "The application secret that holds the variable `name` of an environment."
  @spec secret_name(String.t(), String.t(), String.t()) :: String.t()
  def secret_name(repository_id, environment, name), do: "#{repository_id}/#{environment}/variables/#{name}"

  @doc "Those of `names` nobody has set for `environment`, sorted."
  @spec missing(map(), [String.t()]) :: [String.t()]
  def missing(_environment, []), do: []

  def missing(environment, names) do
    set = Store.read(fn -> set_ats(environment) end)
    names |> Enum.uniq() |> Enum.sort() |> Enum.reject(&is_map_key(set, &1))
  end

  @doc "The secrets the newest version of the repository needs that nobody has set for `environment`; nil when its manifest can't be read."
  @spec missing(map(), map() | nil, RepoManifest.t() | nil) :: [String.t()] | nil
  def missing(_environment, _revision, nil), do: nil
  def missing(environment, revision, manifest), do: missing(environment, manifest.deploy |> declared(revision) |> Map.keys())

  @doc """
  What keeps a version whose services ask for `least`, the fewest characters of each secret by name, from being deployed
  to `environment`, by name: one nobody has set, or whose value is shorter. One the newest version no longer names can't
  be set any more, unless the live version reads it: `settable` is false.
  """
  @spec problems(map(), map() | nil, %{optional(String.t()) => pos_integer()}) :: [
          %{name: String.t(), problem: String.t(), settable: boolean()}
        ]
  def problems(environment, revision, least) do
    {rows, live} = Store.read(fn -> {rows(environment), live(environment.id)} end)

    case for({name, least} <- Enum.sort(least), problem = problem(name, rows[name], least), do: {name, problem}) do
      [] ->
        []

      unfit ->
        named = environment.repository_id |> EnvironmentServices.manifest() |> least_lengths(revision, live)
        for {name, problem} <- unfit, do: %{name: name, problem: problem, settable: is_map_key(named, name)}
    end
  end

  defp problem(name, nil, _least), do: "#{name} is not set."

  defp problem(name, %{id: secret_id}, least) do
    case Vault.fetch(secret_id) do
      {:ok, value} -> if String.length(value) < least, do: too_short(name, least)
      {:error, _reason} -> "The value of #{name} can't be read: set it again."
    end
  end

  defp too_short(name, least), do: "#{name} needs #{least} character#{if least > 1, do: "s"} or more."

  # The secrets a person can set, with the fewest characters of each: those of the newest version of the repository, and
  # those the live version was started with.
  defp least_lengths(manifest, revision, live) do
    named = if manifest, do: Map.new(declared(manifest.deploy, revision), fn {name, %{min_length: least}} -> {name, least} end), else: %{}
    Map.merge(Map.new(names_read(live), &{&1, 1}), named)
  end

  defp live(environment_id), do: Deploy |> Store.where(:environment_id, environment_id) |> Enum.find(&(&1.state == "live"))

  @doc "The label of a container that reads `names`: when the newest of them was set; none when nobody set any. Runs inside a transaction."
  @spec labels(map(), [String.t()]) :: %{optional(String.t()) => String.t()}
  def labels(environment, names) do
    case environment |> set_ats() |> Map.take(names) |> Map.values() do
      [] -> %{}
      set -> %{@set_at_label => Enum.max(set)}
    end
  end

  # Runs inside a transaction.
  defp set_ats(environment), do: Map.new(rows(environment), fn {name, row} -> {name, row.updated_at} end)

  # Runs inside a transaction.
  defp rows(environment) do
    scope = secret_name(environment.repository_id, environment.name, "")

    for %{name: name} = row <- Store.where(Secret, :kind, "application_secret"), is_binary(name) and String.starts_with?(name, scope), into: %{} do
      {String.replace_prefix(name, scope, ""), row}
    end
  end

  # The secrets the services that run with `revision` name, each with the services and the most any of them asks for.
  defp declared(deploy, revision) do
    named = for service <- running(deploy, revision), {name, %{min_length: least}} <- service.secrets, do: {name, service.name, least}

    named
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {name, of} -> {name, %{services: Enum.map(of, &elem(&1, 1)), min_length: of |> Enum.map(&elem(&1, 2)) |> Enum.max()}} end)
  end

  # The app services, by name: every one but a web app `revision` has off, and the one that migrates whatever it has.
  defp running(deploy, revision) do
    off = deploy.public -- Map.keys((revision && revision.services) || %{})
    off = if deploy.migrate, do: off -- [deploy.migrate.service], else: off
    for {name, service} <- Enum.sort_by(deploy.services, &elem(&1, 0)), name not in off, do: service
  end

  @doc """
  The variables of an environment as its page lists them, of the newest version of the repository (`manifest`): those a
  person sets, by name, with those only the live version still reads, and those Symphony fills in. `view` is `SymphonyElixir.Infrastructure.environment/1`'s.
  """
  @spec list(map(), RepoManifest.t() | nil, map()) :: %{set_by_person: [set_by_person()], given: [given()]}
  def list(_view, nil, _health), do: %{set_by_person: [], given: []}

  def list(%{environment: environment, revision: revision, live: live, host: host}, %{deploy: deploy}, health) do
    {set, reached} = Store.read(fn -> {set_ats(environment), values_reached(live, host)} end)

    by_person =
      for {name, %{services: services, min_length: least}} <- deploy |> declared(revision) |> with_live(live) |> Enum.sort() do
        restarts = readers(live, name)
        again? = restarts != [] and is_binary(set[name]) and set[name] > live.created_at
        restarting? = again? and not DeployPlan.silent?(host) and Enum.any?(restarts, &((reached[&1] || "") < set[name] or health[&1] == "starting"))

        %{
          name: name,
          services: services,
          min_length: least,
          set_at: set[name],
          restarts: restarts,
          restarting: restarting?
        }
      end

    %{set_by_person: by_person, given: given(deploy, revision)}
  end

  defp with_live(declared, live), do: live |> names_read() |> Map.new(&{&1, %{services: readers(live, &1), min_length: 1}}) |> Map.merge(declared)

  # When the newest secret each service of the live version runs with was set, by service: as the last manifest its host
  # applied has it, which is the one before while it applies another. A host also says it is applying while a service of
  # its is starting, whoever's: then its services' own health says who is. One whose agent just started names no
  # manifest: it is the last one it was given.
  defp values_reached(nil, _host), do: %{}

  defp values_reached(live, %{last_report: report} = host) do
    applied = HostManifest |> Store.where(:host_id, host.id) |> Enum.reverse() |> applied(report || %{})

    case applied && Enum.find(applied.deploys, &(&1["id"] == live.id)) do
      %{"project" => %{"files" => %{"compose.yml" => compose}}} ->
        containers = Jason.decode!(compose)["services"]
        for service <- Map.keys(live.plan["variables"] || %{}), %{"labels" => labels} <- [containers[Compose.app_service(service, live.id)]], into: %{}, do: {service, labels[@set_at_label]}

      nil ->
        %{}
    end
  end

  defp applied(manifests, %{"host_manifest_id" => id} = report) when id not in [nil, ""] do
    applying? = report["status"] == "applying" and "starting" not in Map.values(report["services"] || %{})

    case Enum.drop_while(manifests, &(&1.id != id)) do
      [_applying | before] when applying? -> List.first(before)
      known -> List.first(known)
    end
  end

  defp applied(manifests, _report), do: List.first(manifests)

  defp names_read(live), do: for({_service, names} <- (live && live.plan["variables"]) || %{}, name <- names, uniq: true, do: name)

  # The services of the live version that read the secret `name`.
  defp readers(live, name), do: for({service, names} <- (live && live.plan["variables"]) || %{}, name in names, service in live.plan["services"], do: service) |> Enum.sort()

  defp given(deploy, revision) do
    addresses = (revision && revision.addresses) || %{}
    services = running(deploy, revision)

    from_address =
      for service <- services, {name, %{service: web_app, value: value}} <- service.address_env do
        hostname = with %{"name" => hostname} <- addresses[web_app], do: hostname
        {{name, hostname && Compose.address_value(value, hostname), false, "address"}, service.name}
      end

    from_manifest = for service <- services, {name, value} <- service.env, do: {{name, value, false, "manifest"}, service.name}

    from_data =
      for service <- services, need <- service.needs, need in Compose.rendered_services(), given <- Compose.given_variables(need), do: {{given.name, given.value, given.secret, need}, service.name}

    for given <- [from_address, from_manifest, from_data], {{name, value, secret?, from}, services} <- given |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Enum.sort() do
      %{name: name, services: services, value: value, secret: secret?, from: from}
    end
  end

  @doc """
  Sets the variable `name` of an environment to `value`, for the first time or again: the services of the live version
  that read it are then started again with it. Refused while something else changes what those services run.
  """
  @spec put(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def put(environment_id, name, value) when is_binary(environment_id) and is_binary(name) and is_binary(value) do
    with {:ok, %{environment: environment, revision: revision, live: live}} <- Store.read(fn -> read(environment_id) end),
         {:ok, least} <- least_length(environment, revision, live, name),
         :ok <- fits(name, value, least),
         secret = secret_name(environment.repository_id, environment.name, name),
         # What may have begun meanwhile refuses it too.
         {:ok, _id} <- Infrastructure.put_application_secret(secret, value, fn -> unchanged(environment_id) end) do
      if readers(live, name) != [], do: Deploys.tell(live.host_id), else: :ok
    end
  end

  defp unchanged(environment_id), do: with({:ok, _still} <- read(environment_id), do: :ok)

  # Runs inside a transaction.
  defp read(environment_id) do
    environment = Store.get(Environment, environment_id)
    deploys = Store.where(Deploy, :environment_id, environment_id)
    running = Enum.find(deploys, &(&1.state == "running"))
    move = environment && EnvironmentMove.find_deploy_blocker(environment_id)

    cond do
      environment == nil -> {:error, {:not_found, environment_id}}
      Map.get(environment, :removal) -> {:error, {:environment_removing, "#{environment.name} is being removed."}}
      move -> {:error, {:deploy_running, EnvironmentMove.busy_message(move)}}
      running -> {:error, {:deploy_running, Deploys.busy_message(running)}}
      Enum.any?(deploys, &Deploys.undoing_migrations?/1) -> {:error, {:deploy_running, "The migrations of #{environment.name} are being undone."}}
      true -> {:ok, %{environment: environment, revision: revision(environment), live: live(environment_id)}}
    end
  end

  defp revision(environment), do: environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)

  defp least_length(environment, revision, live, name) do
    with {:ok, manifest} <- EnvironmentServices.read_manifest(environment.repository_id),
         %{^name => least} <- least_lengths(manifest, revision, live) do
      {:ok, least}
    else
      {:error, sentence} -> {:error, {:cannot_set_variable, sentence}}
      %{} -> {:error, {:cannot_set_variable, "#{environment.repository_id}'s .symphony/manifest.yml names no secret #{name}."}}
    end
  end

  defp fits(name, value, least) do
    cond do
      String.length(value) < least -> {:error, {:cannot_set_variable, too_short(name, least)}}
      byte_size(value) > @max_bytes -> {:error, {:cannot_set_variable, "#{name} is longer than a secret can be."}}
      not String.valid?(value) or value =~ "\0" -> {:error, {:cannot_set_variable, "#{name} has characters a secret can't have."}}
      true -> :ok
    end
  end
end
