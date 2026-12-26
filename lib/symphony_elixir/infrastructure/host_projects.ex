defmodule SymphonyElixir.Infrastructure.HostProjects do
  @moduledoc """
  What a host must run, from the deploys placed on it (`render/1`): never from what an environment was last
  saved as, so a save starts nothing. Each environment's data project is the one its newest deploy froze; an
  environment applied before deploys existed keeps the revision it was applied at. The host's connector to
  Cloudflare runs once the host has a tunnel. A project a person started that Symphony took over is kept as it
  is, and its app removed once a deploy replaced it.

  A secret set again changes what a host must run, so that the containers that read it are made anew
  (`SymphonyElixir.Infrastructure.EnvironmentVariables`).

  A failed deploy is in no host's projects: its agent then takes it down, and what it stood beside never stopped.
  A replaced one stays while its old address is still being removed, which may reach it until then.

  While a site moves to another host (`SymphonyElixir.Infrastructure.EnvironmentMove`), the data on either host is in the
  state its move wants (`site_data`), the version on the new one is held until that data is there, and the services no
  visitor waits for are idle on both for as long as the site can't save. The old host runs the site's maintenance page
  (`EnvironmentMove.maintenance_pages/2`) while the site is stopped there, every service of it idle.

  Nothing runs of an environment that is being removed from the host: `removals` names its projects, which the agent takes
  away with their data (`SymphonyElixir.Infrastructure.EnvironmentRemoval`). `reserved_memory_mb` is what every environment saved
  on the host may use, deployed or not (`SymphonyElixir.Infrastructure.HostMemory`).
  """

  alias SymphonyElixir.Infrastructure.{
    Compose,
    Deploy,
    Entity,
    Environment,
    EnvironmentMove,
    EnvironmentRemoval,
    EnvironmentRevision,
    EnvironmentVariables,
    Host,
    HostMemory,
    Store
  }

  @typedoc "What a host's manifest is made of, `projects` each with the revision it renders when a report of it settles that."
  @type rendered :: %{
          projects: [map()],
          revision_ids: [String.t()],
          deploys: [map()],
          adopted: [map()],
          networks: [String.t()],
          site_data: [map()],
          pull_ahead: [String.t()],
          removals: [map()],
          reserved_memory_mb: non_neg_integer()
        }

  @doc "What the host `host_id` must run. Runs inside a transaction (`Store.read/1`)."
  @spec render(String.t()) :: rendered() | {:error, {:unknown_host, String.t()}}
  def render(host_id) when is_binary(host_id) do
    case Store.get(Host, host_id) do
      nil -> {:error, {:unknown_host, host_id}}
      host -> render_host(host)
    end
  end

  defp render_host(host) do
    removals = EnvironmentRemoval.on_host(host.id)
    removing = Enum.map(removals, & &1["id"])
    deploys = Deploy |> Store.where(:host_id, host.id) |> Enum.reject(&(&1.environment_id in removing))
    addressed = addressed(deploys)
    up = Enum.filter(deploys, &(&1.kind == "deploy" and (up?(&1) or &1.id in addressed)))
    legacy = legacy(host, removing ++ Enum.map(deploys, & &1.environment_id))
    data = for deploy <- newest(up), project = deploy.plan["data_project"], do: project
    edge = if tunnel(host), do: [Entity.data(Compose.edge(tunnel_secret(host.id)))], else: []
    moves = Enum.reject(EnvironmentMove.on_host(host.id), &(&1.environment_id in removing))
    pages = for page <- EnvironmentMove.maintenance_pages(moves, host.id), do: Entity.data(page)
    projects = Enum.sort_by(data ++ edge ++ pages ++ Enum.map(legacy, &elem(&1, 0)), & &1["name"])
    adopted = adopted(deploys, addressed, edge != [])

    %{
      projects: projects,
      revision_ids: legacy |> Enum.sort_by(fn {project, _id} -> project["name"] end) |> Enum.map(&elem(&1, 1)),
      deploys: Enum.map(up, &(&1 |> deploy(up) |> Map.merge(EnvironmentMove.deploy_limits(moves, &1)))),
      adopted: adopted,
      networks: networks(up ++ adopted ++ edge),
      site_data: EnvironmentMove.site_data(moves, host.id),
      pull_ahead: EnvironmentMove.pull_ahead(moves, host.id),
      removals: removals,
      reserved_memory_mb: HostMemory.reserved_mb(Enum.reject(HostMemory.promises(host.id), &(&1.environment_id in removing)))
    }
  end

  @doc "The tunnel the environments of `host` are reached through, nil before it has one."
  @spec tunnel(map()) :: map() | nil
  def tunnel(%{tunnel: %{"id" => _id} = tunnel}), do: tunnel
  def tunnel(_none_or_being_made), do: nil

  @doc "The application secret that holds the token of the host's tunnel."
  @spec tunnel_secret(String.t()) :: String.t()
  def tunnel_secret(host_id), do: "@symphony/tunnel:#{host_id}"

  defp networks([]), do: []
  defp networks(_run_there), do: [Compose.edge_network()]

  # The replaced deploys an old address may still reach, as the one that replaced them is yet to remove it.
  defp addressed(deploys) do
    for %{state: state, cleanup: [_one | _more] = left} when state in ["live", "replaced"] <- deploys,
        address <- left,
        do: address["deploy_id"]
  end

  # A deploy whose tunnel is not there yet starts nothing on the host.
  defp up?(%{state: "live"}), do: true
  defp up?(%{state: "running", stage: stage}), do: stage != "tunnel"
  # It failed past the address, which may still reach it.
  defp up?(%{state: "failed", stage: "undo"}), do: true
  defp up?(_ended), do: false

  # The last deploy of each environment: the one whose data project holds.
  defp newest(deploys), do: deploys |> Enum.group_by(& &1.environment_id) |> Enum.map(fn {_id, own} -> List.last(own) end)

  # Only one its host is still to start is `running` there: the address may reach any other.
  defp deploy(%{id: id, state: state, stage: stage, plan: %{"app" => app, "images" => images}} = deploy, up) do
    %{
      "id" => id,
      "state" => if(state == "running" and stage == "host", do: "running", else: "started"),
      "project" => app["project"] |> manifest_project() |> with_variables(deploy),
      "images" => images |> Enum.map(& &1["digest"]) |> Enum.uniq(),
      # Its undo's container, which is no service of the site whether it runs or not: apart from `undo`, which runs it.
      "undo_service" => app["undo"]
    }
    |> Map.merge(Map.take(app, ["data", "migration" | if(undoes?(deploy, up), do: ["undo"], else: [])]) |> Map.reject(fn {_key, value} -> value == nil end))
    |> Map.reject(fn {key, value} -> key == "undo_service" and value == nil end)
  end

  # Each container that reads secrets a person set says when the newest was: one set again is a container to make anew.
  defp with_variables(project, %{plan: %{"variables" => variables}} = deploy) when variables != %{} do
    environment = Store.get(Environment, deploy.environment_id)

    update_in(project, ["files", "compose.yml"], fn compose ->
      labelled =
        for {service, names} <- variables, service in deploy.plan["services"], reduce: Jason.decode!(compose) do
          compose -> put_in(compose, ["services", Compose.app_service(service, deploy.id), "labels"], EnvironmentVariables.labels(environment, names))
        end

      Jason.encode!(labelled, pretty: true) <> "\n"
    end)
  end

  defp with_variables(project, _deploy), do: project

  # The undo goes to the host only once Symphony found the version before stopped, and no other deploy of the
  # environment is up there: one whose old address is still taken down, or a failed one putting its address back, may
  # be the newer version.
  defp undoes?(%{state: "live", stage: "undo_migrations"} = deploy, up), do: not Enum.any?(up, &(&1.environment_id == deploy.environment_id and &1.id != deploy.id))
  defp undoes?(_deploy, _up), do: false

  @doc "The part of a project its host's agent is given."
  @spec manifest_project(map()) :: map()
  def manifest_project(project), do: Map.take(project, ["name", "files", "secrets", "services", "volumes", "keep_until_healthy"])

  # The environments on the host that were applied before deploys existed, which no deploy has been of.
  defp legacy(host, deployed) do
    for environment <- Store.where(Environment, :host_id, host.id),
        environment.id not in deployed,
        %{services: services} = revision <- [environment.applied_revision_id && Store.get(EnvironmentRevision, environment.applied_revision_id)],
        project <- [Compose.project(environment.repository_id, environment.name, services || %{})],
        project != nil,
        do: {Entity.data(project), revision.id}
  end

  # The app holds the connector a person made: it goes only while Symphony's own is healthy.
  defp adopted(deploys, addressed, connector?) do
    data =
      for environment <- Environment |> Store.all(),
          %{} = data <- [Map.get(environment, :adopted_data)],
          # On the host it was taken over on, whatever other host the site is moving to.
          Enum.any?(deploys, &(&1.environment_id == environment.id and &1.kind == "adopted")),
          do: Map.merge(data, %{"joins" => [], "remove" => false})

    apps =
      for %{id: id, kind: "adopted", plan: %{"adopted" => app}, state: state} when state in ["live", "replaced"] <- deploys,
          do: Map.put(app, "remove", state == "replaced" and id not in addressed)

    apps = if connector?, do: Enum.map(apps, &if(&1["remove"], do: Map.put(&1, "connector", Compose.connector()), else: &1)), else: apps

    Enum.sort_by(data ++ apps, & &1["project"])
  end
end
