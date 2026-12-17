defmodule SymphonyElixir.Infrastructure.DeployPlan do
  @moduledoc """
  What a deploy of an environment would do, found without changing anything (`build/2`): the commit, each
  service's image by digest, the data services and the migration, the address, and what differs from the
  version that is live. `SymphonyElixir.Infrastructure.Deploys` freezes it in the deploy it starts.

  Everything that can be known to fail is refused here, each with a sentence, before anything changes: no
  deploy block in the repository's manifest, a service switched on that the manifest does not have or that
  needs one switched off, an image the registry does not hold for the commit or for the host's platform, a
  credential that is missing or refused, a DNS record someone else made, a host that is not there or whose
  agent is too old to carry deploys out.
  """

  alias SymphonyElixir.{Config, Infrastructure, RepoManifest, Workspace}
  alias SymphonyElixir.Infrastructure.{Compose, HostProjects, Registry}
  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.RemoteRuns.{Placement, RepoClone}

  @data_services Compose.rendered_services()
  @health_path "/health"

  @typedoc "What a plan is made from: the environment's records and the deploy that is live, nil before the first."
  @type subject :: %{environment: map(), revision: map() | nil, host: map() | nil, live: map() | nil}

  @typedoc "A plan: what a deploy freezes, with `changes`, what differs from the live version."
  @type t :: %{String.t() => term()}

  @doc "The path of a web service that says it is well, unless the environment's `rollout` names another."
  @spec health_path() :: String.t()
  def health_path, do: @health_path

  @doc """
  The plan of the deploy `id` of `subject` at `commit` (nil: the newest of the repository's base branch), or
  `{:error, {:cannot_deploy, sentences}}`.
  """
  @spec build(subject(), %{id: String.t(), commit: String.t() | nil}) ::
          {:ok, t()} | {:error, {:cannot_deploy, [String.t()]}}
  def build(%{revision: nil}, _asked), do: refuse(["Save the environment first."])

  def build(subject, %{id: id, commit: commit}) do
    with {:ok, platform} <- host_platform(subject.host),
         {:ok, clone, sha, title} <- commit(subject.environment.repository_id, commit),
         {:ok, deploy} <- deploy_block(clone, sha, subject.environment.repository_id),
         {:ok, services, data} <- services(deploy, subject.revision),
         :ok <- taken_over(subject.environment, data) do
      {images, image_problems} = images(deploy, services, sha, platform)
      {address, address_problems} = address(subject, deploy, services)
      version = %{id: id, commit: sha, title: title, deploy: deploy}
      found = Map.merge(version, %{services: services, data: data, images: images, address: address})

      case image_problems ++ address_problems do
        [] -> {:ok, plan(subject, found)}
        problems -> refuse(problems)
      end
    end
  end

  defp refuse(sentences), do: {:error, {:cannot_deploy, sentences}}

  # The host

  defp host_platform(nil), do: refuse(["The environment's host is gone: choose another."])

  defp host_platform(host) do
    report = Map.get(host, :last_report) || %{}

    cond do
      Map.get(host, :stopped_by) != nil -> refuse(["#{host.name} is stopped: start it first."])
      silent?(host) -> refuse(["#{host.name} is offline."])
      report["carries_deploys"] != true -> refuse(["The agent on #{host.name} is too old to deploy: it updates itself within minutes."])
      platform = platform(host, report) -> {:ok, platform}
      true -> refuse(["#{host.name} has not said which platform it runs."])
    end
  end

  defp silent?(%{last_reported_at: at}) when is_binary(at) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(DateTime.utc_now(), at) > Placement.silent_after_seconds()
  end

  defp silent?(_host), do: true

  defp platform(_host, %{"capacity" => %{"platform" => "linux-" <> _arch = platform}}), do: platform
  defp platform(%{agent_arch: arch}, _report) when arch in ["amd64", "arm64"], do: "linux-" <> arch
  defp platform(_host, _report), do: nil

  # The commit and what its manifest says

  defp commit(repository_id, asked) do
    case RepoClone.path(repository_id) do
      {:ok, clone} ->
        base = Config.base_branch(repository_id)
        :ok = RepoClone.fetch_base(clone, base)
        resolve(clone, asked || "origin/#{base}", asked)

      {:error, _no_clone} ->
        refuse(["Symphony has no clone of #{repository_id}."])
    end
  end

  # A commit is asked for by its hash only: a branch's name, or an option of git's, is no commit.
  defp resolve(clone, revision, asked) do
    with true <- asked == nil or asked =~ ~r/\A[0-9a-f]{7,40}\z/,
         {found, 0} <- Workspace.safe_git(["-C", clone, "log", "-1", "--format=%H%n%s", revision, "--"]),
         [sha, title | _rest] <- String.split(found, "\n") do
      {:ok, clone, sha, title}
    else
      _none -> refuse(["There is no commit #{asked || revision}."])
    end
  end

  defp deploy_block(clone, sha, repository_id) do
    case RepoManifest.read(clone, sha) do
      {:ok, %{deploy: %RepoManifest.Deploy{} = deploy}} -> {:ok, deploy}
      {:ok, _manifest} -> refuse(["#{repository_id}'s .symphony/manifest.yml has no deploy block at #{short(sha)}."])
      {:error, :no_manifest} -> refuse(["#{repository_id} has no .symphony/manifest.yml at #{short(sha)}."])
      {:error, {_kind, detail}} -> refuse(["#{repository_id}'s .symphony/manifest.yml is refused: #{detail |> List.wrap() |> Enum.join("; ")}."])
    end
  end

  # The services switched on

  defp services(deploy, revision) do
    on = (revision.services || %{}) |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    data = Enum.filter(on, &(&1 in @data_services))
    app = on -- data
    missing = for name <- app, not is_map_key(deploy.services, name), do: "#{name} is on, and the manifest's deploy block has no such service."
    migrates = if deploy.migrate, do: [deploy.services[deploy.migrate.service]], else: []
    asking = Enum.reject(Enum.map(app, &deploy.services[&1]), &is_nil/1)

    off =
      for(service <- asking, need <- service.needs, need not in on, do: "#{service.name} needs #{need}, which is off.") ++
        for service <- migrates, need <- service.needs, need in @data_services, need not in on, do: "The migration needs #{need}, which is off."

    case {app, Enum.uniq(missing ++ off)} do
      {[], _problems} -> refuse(["No app service is on."])
      {app, []} -> {:ok, app, data}
      {_app, problems} -> refuse(problems)
    end
  end

  # The data a person started is that of its adoption: nothing starts another service beside it.
  defp taken_over(environment, data) do
    with %{"project" => project, "services" => there} <- Map.get(environment, :adopted_data),
         [_one | _more] = absent <- data -- there do
      refuse(for name <- absent, do: "#{name} is on, and #{project}, the data that was taken over, has none: turn it off.")
    else
      _runs_it -> :ok
    end
  end

  # The images

  defp images(deploy, services, sha, platform) do
    case Infrastructure.stored_image_pull_credential() do
      {:ok, credential} -> resolve_images(deploy, services, sha, platform, credential)
      {:error, :pull_credential_refused} -> {[], ["#{Registry.host()} refused Symphony's image pull credential: put another."]}
      {:error, :no_pull_credential} -> {[], ["Symphony has no image pull credential."]}
      {:error, unreadable} -> {[], [Infrastructure.refusal_message(unreadable)]}
    end
  end

  # The migration runs the image of its service, whether that service is on or not.
  defp resolve_images(deploy, services, sha, platform, credential) do
    named = if deploy.migrate, do: Enum.uniq(services ++ [deploy.migrate.service]), else: services
    asked = named |> Enum.map(&deploy.services[&1].image) |> Enum.uniq()
    answers = Map.new(asked, &{&1, Registry.digest(&1, sha, platform, credential)})

    problems =
      for image <- asked, {:error, reason} <- [answers[image]] do
        Registry.reason_message(reason, %{image: image, commit: sha, platform: platform})
      end

    images =
      for name <- named, image = deploy.services[name].image, {:ok, digest} <- [answers[image]] do
        %{"service" => name, "digest" => "#{image}@#{digest}"}
      end

    {images, Enum.uniq(problems)}
  end

  # The address

  defp address(%{revision: %{domain: domain}} = subject, deploy, services) do
    case hostname(domain) do
      nil -> {nil, []}
      _hostname when deploy.public == nil -> {nil, ["The manifest's deploy block names no public service for the address to reach."]}
      hostname -> if deploy.public in services, do: reachable(subject, hostname), else: {nil, ["#{deploy.public}, which the address reaches, is off."]}
    end
  end

  defp hostname(%{"name" => name}) when is_binary(name) and name != "", do: name |> String.trim() |> String.downcase()
  defp hostname(_domain), do: nil

  defp reachable(%{environment: environment, revision: revision, host: host}, hostname) do
    account_id = revision.domain["domain_provider_account_id"]

    with {:ok, input} <- Infrastructure.domain_account_access(account_id),
         {:ok, zone} <- Cloudflare.zone_of(input, hostname),
         :ok <- tunnel_account(HostProjects.tunnel(host), host, zone),
         {:ok, _record} <- Cloudflare.own_record(input, zone.zone_id, hostname, record_comment(environment)) do
      {%{"hostname" => hostname, "zone_id" => zone.zone_id, "account_id" => zone.account_id, "domain_provider_account_id" => account_id}, []}
    else
      {kind, sentence} when kind in [:refused, :unanswered] -> {nil, [sentence]}
      {:error, _none} -> {nil, ["The environment's domain account has no credential."]}
    end
  end

  # A host is reached through one tunnel, and so through the Cloudflare account that holds it.
  defp tunnel_account(%{"account_id" => held}, host, %{account_id: account_id, zone: zone}) when held != account_id,
    do: {:refused, "#{zone} is in another Cloudflare account than the tunnel of #{host.name}."}

  defp tunnel_account(_tunnel, _host, _zone), do: :ok

  @doc "What the DNS record Symphony makes for `environment` says of itself: only such a record is its to change."
  @spec record_comment(map()) :: String.t()
  def record_comment(environment), do: "Symphony: #{environment.repository_id}/#{environment.name}"

  # The plan

  defp plan(%{environment: environment, revision: revision, host: host, live: live}, found) do
    digests = Map.new(found.images, &{&1["service"], &1["digest"]})
    adopted = Map.get(environment, :adopted_data)
    data_project = adopted["project"] || Compose.project_name(environment.repository_id, environment.name)

    app = %{
      id: found.id,
      repository_id: environment.repository_id,
      name: environment.name,
      deploy: found.deploy,
      services: found.services,
      images: digests,
      data: found.data,
      data_project: data_project
    }

    plan = %{
      "commit" => found.commit,
      "title" => found.title,
      "revision_id" => revision.id,
      "host_id" => host.id,
      "services" => found.services,
      "data_services" => found.data,
      "images" => found.images,
      "migration" => found.deploy.migrate && Enum.join(found.deploy.migrate.command, " "),
      "app" => Compose.app(app),
      "data_project" => if(adopted, do: nil, else: Compose.project(environment.repository_id, environment.name, revision.services || %{})),
      "public" => public(found, revision),
      "address" => found.address
    }

    Map.put(plan, "changes", changes(plan, live && live.plan))
  end

  defp public(%{address: nil}, _revision), do: nil

  defp public(%{deploy: deploy, id: id}, revision) do
    service = deploy.services[deploy.public]
    path = (revision.rollout || %{})["health_path"] || @health_path
    %{"service" => service.name, "upstream" => "http://#{Compose.app_service(service.name, id)}:#{service.port}", "health_path" => path}
  end

  # What a person reads before they press Deploy, `from` nil for what was not there.
  defp changes(plan, live) do
    before = Map.merge(%{"services" => [], "images" => [], "data_services" => []}, live || %{})
    {was, now} = {versions(before), versions(plan)}

    services = for name <- Enum.sort(Enum.uniq(plan["services"] ++ before["services"])), do: change(name, was[name], now[name])
    data = for name <- plan["data_services"] -- before["data_services"], do: change(name, nil, "started")
    migration = if plan["migration"], do: [change("migration", nil, plan["migration"])], else: []
    address = [change("address", get_in(before, ["address", "hostname"]), get_in(plan, ["address", "hostname"]))]
    Enum.reject(services ++ data ++ migration ++ address, &(&1["from"] == &1["to"]))
  end

  # The version each service that runs is at.
  defp versions(plan), do: for(%{"service" => name, "digest" => digest} <- plan["images"], name in plan["services"], into: %{}, do: {name, digest(digest)})

  defp change(what, from, to), do: %{"what" => what, "from" => from, "to" => to}

  # Enough of a digest to tell two apart.
  defp digest(image) do
    case String.split(image, "@sha256:") do
      [_name, digest] -> String.slice(digest, 0, 12)
      [name] -> name
    end
  end

  defp short(sha), do: String.slice(sha, 0, 7)
end
