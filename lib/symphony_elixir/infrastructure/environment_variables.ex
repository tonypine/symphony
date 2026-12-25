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

  alias SymphonyElixir.RepoManifest

  @max_bytes 32_768
  @set_at_label "symphony.variables_set_at"
  @data %{"postgres" => "DATABASE_URL", "redis" => "REDIS_URL"}

  @typedoc "A secret a person sets: the services that read it, the fewest characters they take, when it was set (nil: never) and the services of the live version that are being started again with it."
  @type set_by_person :: %{name: String.t(), services: [String.t()], min_length: pos_integer(), set_at: String.t() | nil, restarts: [String.t()], restarting: boolean()}

  @typedoc "A variable Symphony fills in: its `value`, nil when it is a secret (`secret`) or the web app has no address, and where it comes from (`from`): `address`, `manifest` or a data service."
  @type given :: %{name: String.t(), services: [String.t()], value: String.t() | nil, secret: boolean(), from: String.t()}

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

  @doc "The label of a container that reads `names`: when the newest of them was set; none when nobody set any. Runs inside a transaction."
  @spec labels(map(), [String.t()]) :: %{optional(String.t()) => String.t()}
  def labels(environment, names) do
    case environment |> set_ats() |> Map.take(names) |> Map.values() do
      [] -> %{}
      set -> %{@set_at_label => Enum.max(set)}
    end
  end

  # Runs inside a transaction.
  defp set_ats(environment) do
    scope = secret_name(environment.repository_id, environment.name, "")

    for %{name: name, updated_at: at} <- Store.where(Secret, :kind, "application_secret"), is_binary(name) and String.starts_with?(name, scope), into: %{} do
      {String.replace_prefix(name, scope, ""), at}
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
  person sets, by name, and those Symphony fills in. `view` is `SymphonyElixir.Infrastructure.environment/1`'s.
  """
  @spec list(map(), RepoManifest.t() | nil, map()) :: %{set_by_person: [set_by_person()], given: [given()]}
  def list(_view, nil, _health), do: %{set_by_person: [], given: []}

  def list(%{environment: environment, revision: revision, live: live, host: host}, %{deploy: deploy}, health) do
    {set, reached} = Store.read(fn -> {set_ats(environment), values_reached(live, host)} end)

    by_person =
      for {name, %{services: services, min_length: least}} <- Enum.sort(declared(deploy, revision)) do
        restarts = readers(live, name)
        again? = restarts != [] and is_binary(set[name]) and set[name] > live.created_at
        restarting? = again? and not DeployPlan.silent?(host) and Enum.any?(restarts, &((reached[&1] || "") < set[name] or health[&1] == "starting"))
        %{name: name, services: services, min_length: least, set_at: set[name], restarts: restarts, restarting: restarting?}
      end

    %{set_by_person: by_person, given: given(deploy, revision)}
  end

  # When the newest secret each service of the live version runs with was set, by service: as the last manifest its host
  # applied has it, which is the one before while it applies another.
  defp values_reached(nil, _host), do: %{}

  defp values_reached(live, %{last_report: report} = host) do
    report = report || %{}
    manifests = HostManifest |> Store.where(:host_id, host.id) |> Enum.reverse() |> Enum.drop_while(&(&1.id != report["host_manifest_id"]))
    applied = if report["status"] == "applying", do: Enum.at(manifests, 1), else: List.first(manifests)

    case applied && Enum.find(applied.deploys, &(&1["id"] == live.id)) do
      %{"project" => %{"files" => %{"compose.yml" => compose}}} ->
        containers = Jason.decode!(compose)["services"]
        for service <- Map.keys(live.plan["variables"] || %{}), %{"labels" => labels} <- [containers[Compose.app_service(service, live.id)]], into: %{}, do: {service, labels[@set_at_label]}

      nil ->
        %{}
    end
  end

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
    from_data = for service <- services, need <- service.needs, name = @data[need], do: {{name, nil, true, need}, service.name}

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
    with {:ok, %{environment: environment, revision: revision, live: live}} <- read(environment_id, name),
         {:ok, least} <- least_length(environment, revision, name),
         :ok <- fits(name, value, least),
         {:ok, _secret_id} <- Infrastructure.put_secret("application_secret", secret_name(environment.repository_id, environment.name, name), value) do
      if readers(live, name) != [], do: Deploys.tell(live.host_id), else: :ok
    end
  end

  defp read(environment_id, name) do
    Store.read(fn ->
      environment = Store.get(Environment, environment_id)
      deploys = Store.where(Deploy, :environment_id, environment_id)
      running = Enum.find(deploys, &(&1.state == "running" and readers(&1, name) != []))
      move = environment && EnvironmentMove.find_deploy_blocker(environment_id)

      cond do
        environment == nil -> {:error, {:not_found, environment_id}}
        Map.get(environment, :removal) -> {:error, {:environment_removing, "#{environment.name} is being removed."}}
        move -> {:error, {:deploy_running, EnvironmentMove.busy_message(move)}}
        running -> {:error, {:deploy_running, Deploys.busy_message(running)}}
        Enum.any?(deploys, &Deploys.undoing_migrations?/1) -> {:error, {:deploy_running, "The migrations of #{environment.name} are being undone."}}
        true -> {:ok, %{environment: environment, revision: revision(environment), live: Enum.find(deploys, &(&1.state == "live"))}}
      end
    end)
  end

  defp revision(environment), do: environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)

  defp least_length(environment, revision, name) do
    with {:ok, %{deploy: deploy}} <- EnvironmentServices.read_manifest(environment.repository_id),
         %{^name => %{min_length: least}} <- declared(deploy, revision) do
      {:ok, least}
    else
      {:error, sentence} -> {:error, {:cannot_set_variable, sentence}}
      %{} -> {:error, {:cannot_set_variable, "#{environment.repository_id}'s .symphony/manifest.yml names no secret #{name}."}}
    end
  end

  defp fits(name, value, least) do
    cond do
      String.length(value) < least -> {:error, {:cannot_set_variable, "#{name} needs #{least} character#{if least > 1, do: "s"} or more."}}
      byte_size(value) > @max_bytes -> {:error, {:cannot_set_variable, "#{name} is longer than a secret can be."}}
      not String.valid?(value) or value =~ "\0" -> {:error, {:cannot_set_variable, "#{name} has characters a secret can't have."}}
      true -> :ok
    end
  end
end
