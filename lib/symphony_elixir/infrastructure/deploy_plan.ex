defmodule SymphonyElixir.Infrastructure.DeployPlan do
  @moduledoc """
  What a deploy of an environment would do, found without changing anything (`build/2`): the commit, each
  service's image by digest, the data services and the migration, the address, and what differs from the
  version that is live. `SymphonyElixir.Infrastructure.Deploys` freezes it in the deploy it starts.

  Everything that can be known to fail is refused here, each with a sentence that says what to do and, where
  Symphony has the place to do it, that place (`t:problem/0`), before anything changes: no
  deploy block in the repository's manifest, a service switched on that the manifest does not have or that
  needs one switched off, an image the registry does not hold for the commit or for the host's platform, a
  credential that is missing or refused, a DNS record someone else made, a host that is not there or whose
  agent is too old to carry deploys out.
  """

  alias SymphonyElixir.{Config, Infrastructure, RepoManifest, Workspace}
  alias SymphonyElixir.Infrastructure.{Compose, HostProjects, Registry, VmCheck}
  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.RemoteRuns.{Placement, RepoClone}

  @data_services Compose.rendered_services()
  @health_path "/health"

  @typedoc "What a plan is made from: the environment's records and the deploy that is live, nil before the first."
  @type subject :: %{environment: map(), revision: map() | nil, host: map() | nil, live: map() | nil}

  @typedoc "A plan: what a deploy freezes, with `changes`, what differs from the live version."
  @type t :: %{String.t() => term()}

  @typedoc """
  What stands in the way: the sentence a person reads, and where they put it right (`fix`): the environment's own
  form (`environment`), Symphony's infrastructure settings (`settings`), or nil for a place that is not Symphony's.
  """
  @type problem :: %{message: String.t(), fix: String.t() | nil}

  # The titles a plan names of the commits between two versions.
  @named_commits 5
  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  @doc "The path of a web service that says it is well, unless the environment's `rollout` names another."
  @spec health_path() :: String.t()
  def health_path, do: @health_path

  @doc """
  The plan of the deploy `id` of `subject` at `commit` (nil: the newest of the repository's base branch), or
  `{:error, {:cannot_deploy, problems}}`. One that is `moving?` starts the version that is live on another host, beside
  a copy of its data, which is migrated already.
  """
  @spec build(subject(), %{
          required(:id) => String.t(),
          required(:commit) => String.t() | nil,
          optional(:moving?) => boolean()
        }) ::
          {:ok, t()} | {:error, {:cannot_deploy, [problem()]}}
  def build(%{revision: nil}, _asked), do: refuse("Save the environment first.", "environment")

  def build(subject, %{id: id, commit: commit} = asked) do
    with {:ok, platform} <- host_platform(subject.host),
         {:ok, clone, newest} <- fetched(subject.environment.repository_id),
         {:ok, sha, title} <- commit(clone, subject.environment.repository_id, commit),
         {:ok, deploy} <- deploy_block(clone, sha, subject.environment.repository_id),
         deploy = if(asked[:moving?], do: %{deploy | migrate: nil}, else: deploy),
         {:ok, services, data} <- services(deploy, subject.revision),
         :ok <- taken_over(subject.environment, data) do
      {images, image_problems} = images(deploy, services, sha, platform)
      {address, address_problems} = address(subject, deploy, services)
      version = %{id: id, commit: sha, title: title, deploy: deploy}
      found = Map.merge(version, %{services: services, data: data, images: images, address: address})

      case image_problems ++ address_problems do
        [] -> {:ok, subject |> plan(found) |> Map.merge(compared_with_live(clone, subject, found)) |> Map.put("unread", unread(newest, commit))}
        problems -> refuse(problems)
      end
    end
  end

  defp refuse(sentence, fix \\ nil)
  defp refuse(problems, _fix) when is_list(problems), do: {:error, {:cannot_deploy, problems}}
  defp refuse(sentence, fix), do: refuse([problem(sentence, fix)])

  @doc "A sentence that stands in the way of a deploy, and where it is put right."
  @spec problem(String.t(), String.t() | nil) :: problem()
  def problem(sentence, fix \\ nil), do: %{message: sentence, fix: fix}

  # The host

  defp host_platform(nil), do: refuse("The environment's host is gone: choose another.", "environment")

  defp host_platform(host) do
    report = Map.get(host, :last_report) || %{}

    cond do
      Map.get(host, :stopped_by) != nil -> refuse("#{host.name} is stopped: start it first.")
      silent?(host) -> refuse("#{host.name} is offline: turn it on, or check its connection.")
      why = VmCheck.refusal(host) -> refuse(why)
      report["carries_deploys"] != true -> refuse("The agent on #{host.name} is too old to deploy: it updates itself within minutes, so check again then.")
      platform = platform(host, report) -> {:ok, platform}
      true -> refuse("#{host.name} has not said which platform it runs: check again in a minute.")
    end
  end

  @doc "Whether the host has not been heard for longer than a working agent stays quiet."
  @spec silent?(map()) :: boolean()
  def silent?(%{last_reported_at: at}) when is_binary(at) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(DateTime.utc_now(), at) > Placement.silent_after_seconds()
  end

  def silent?(_host), do: true

  defp platform(_host, %{"capacity" => %{"platform" => "linux-" <> _arch = platform}}), do: platform
  defp platform(%{agent_arch: arch}, _report) when arch in ["amd64", "arm64"], do: "linux-" <> arch
  defp platform(_host, _report), do: nil

  # The commit and what its manifest says

  defp fetched(repository_id) do
    case RepoClone.path(repository_id) do
      {:ok, clone} -> {:ok, clone, RepoClone.fetch_newest(clone, Config.base_branch(repository_id))}
      {:error, _no_clone} -> refuse("Symphony has no clone of #{repository_id}: check its Source.")
    end
  end

  # What kept the newest commit from being read, when the plan is of the newest: nil when it was read.
  defp unread({:error, %{error: error, fetched_at: fetched_at}}, nil), do: %{"error" => error, "fetched_at" => fetched_at}
  defp unread(_read, _asked), do: nil

  defp commit(clone, repository_id, asked), do: resolve(clone, asked || "origin/#{Config.base_branch(repository_id)}", asked)

  # A commit is asked for by its hash only: a branch's name, or an option of git's, is no commit.
  defp resolve(clone, revision, asked) do
    with true <- asked == nil or asked =~ ~r/\A[0-9a-f]{7,40}\z/,
         {found, 0} <- Workspace.safe_git(["-C", clone, "log", "-1", "--format=%H%n%s", revision, "--"]),
         [sha, title | _rest] <- String.split(found, "\n") do
      {:ok, sha, title}
    else
      _none -> refuse("There is no commit #{asked || revision}.")
    end
  end

  defp deploy_block(clone, sha, repository_id) do
    case RepoManifest.read(clone, sha) do
      {:ok, %{deploy: %RepoManifest.Deploy{} = deploy}} -> {:ok, deploy}
      {:ok, _manifest} -> refuse("#{repository_id}'s .symphony/manifest.yml has no deploy block at #{short(sha)}: add one and merge it.")
      {:error, :no_manifest} -> refuse("#{repository_id} has no .symphony/manifest.yml at #{short(sha)}: add one and merge it.")
      {:error, {_kind, detail}} -> refuse("#{repository_id}'s .symphony/manifest.yml is refused: #{detail |> List.wrap() |> Enum.join("; ")}.")
    end
  end

  # The services switched on

  defp services(deploy, revision) do
    on = (revision.services || %{}) |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    data = Enum.filter(on, &(&1 in @data_services))
    app = on -- data
    missing = for name <- app, not is_map_key(deploy.services, name), do: "#{name} is on, and the manifest's deploy block has no such service: turn it off."
    migrates = if deploy.migrate, do: [deploy.services[deploy.migrate.service]], else: []
    asking = Enum.reject(Enum.map(app, &deploy.services[&1]), &is_nil/1)

    off =
      for(service <- asking, need <- service.needs, need not in on, do: "#{service.name} needs #{need}, which is off: turn it on.") ++
        for service <- migrates, need <- service.needs, need in @data_services, need not in on, do: "The migration needs #{need}, which is off: turn it on."

    case {app, Enum.uniq(missing ++ off)} do
      {[], _problems} -> refuse("No app service is on: turn one on.", "environment")
      {app, []} -> {:ok, app, data}
      {_app, sentences} -> refuse(Enum.map(sentences, &problem(&1, "environment")))
    end
  end

  # The data a person started is that of its adoption: nothing starts another service beside it.
  defp taken_over(environment, data) do
    with %{"project" => project, "services" => there} <- Map.get(environment, :adopted_data),
         [_one | _more] = absent <- data -- there do
      refuse(for name <- absent, do: problem("#{name} is on, and #{project}, the data that was taken over, has none: turn it off.", "environment"))
    else
      _runs_it -> :ok
    end
  end

  @doc "The services of `services` that no visitor waits for: neither the one the address reaches nor any it needs."
  @spec background_services(RepoManifest.Deploy.t(), [String.t()]) :: [String.t()]
  def background_services(deploy, services), do: services -- reached(deploy, List.wrap(deploy.public), [])

  defp reached(_deploy, [], reached), do: reached

  defp reached(deploy, [name | rest], reached) do
    needs = if service = deploy.services[name], do: service.needs, else: []
    reached(deploy, rest ++ (needs -- [name | reached]), Enum.uniq([name | reached]))
  end

  # The images

  defp images(deploy, services, sha, platform) do
    case Infrastructure.stored_image_pull_credential() do
      {:ok, credential} -> resolve_images(deploy, services, sha, platform, credential)
      {:error, :pull_credential_refused} -> {[], [problem("#{Registry.host()} refused Symphony's image pull credential: put another in Settings.", "settings")]}
      {:error, :no_pull_credential} -> {[], [problem("Symphony has no image pull credential: add one in Settings.", "settings")]}
      {:error, unreadable} -> {[], [problem(Infrastructure.refusal_message(unreadable))]}
    end
  end

  # The migration runs the image of its service, whether that service is on or not.
  defp resolve_images(deploy, services, sha, platform, credential) do
    named = if deploy.migrate, do: Enum.uniq(services ++ [deploy.migrate.service]), else: services
    asked = named |> Enum.map(&deploy.services[&1].image) |> Enum.uniq()
    answers = Map.new(asked, &{&1, Registry.digest(&1, sha, platform, credential)})

    problems =
      for image <- asked, {:error, reason} <- [answers[image]] do
        services = for name <- named, deploy.services[name].image == image, do: name
        sentence = Registry.reason_message(reason, %{services: services, commit: sha, platform: platform})
        problem(sentence, if(match?({:refused, _status}, reason), do: "settings"))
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
      _hostname when deploy.public == nil -> {nil, [problem("The manifest's deploy block names no public service for the address to reach: add it and merge it.")]}
      hostname -> if deploy.public in services, do: reachable(subject, hostname), else: {nil, [problem("#{deploy.public}, which the address reaches, is off: turn it on.", "environment")]}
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
      {kind, sentence} when kind in [:refused, :unanswered] -> {nil, [problem(sentence)]}
      {:another_account, sentence} -> {nil, [problem(sentence, "environment")]}
      {:error, _none} -> {nil, [problem("The environment's domain account has no credential: add it again in Settings.", "settings")]}
    end
  end

  # A host is reached through one tunnel, and so through the Cloudflare account that holds it.
  defp tunnel_account(%{"account_id" => held}, host, %{account_id: account_id, zone: zone}) when held != account_id,
    do: {:another_account, "#{zone} is in another Cloudflare account than the tunnel of #{host.name}: choose another domain or host."}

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

    rendered = Compose.app(app)
    data = if(adopted, do: nil, else: Compose.project(environment.repository_id, environment.name, revision.services || %{}))

    plan = %{
      "commit" => found.commit,
      "title" => found.title,
      "revision_id" => revision.id,
      "host_id" => host.id,
      "services" => found.services,
      "data_services" => found.data,
      "images" => found.images,
      "migration" => found.deploy.migrate && Enum.join(found.deploy.migrate.command, " "),
      "app" => rendered,
      "data_project" => data,
      "memory_mb" => rendered.project.memory_mb + if(data, do: data.memory_mb, else: adopted["memory_mb"] || 0),
      "public" => public(found, revision),
      "background" => background_services(found.deploy, found.services),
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

  # What a person reads of the version that is live: how the new one differs from it, by the repository's own history.

  # `live` is the deploy that is live, with no commit when a person started it; `commits` are those between the two,
  # and `migrations` the files the new version adds, nil where the manifest does not say where they are or what ran
  # can't be known.
  defp compared_with_live(clone, %{live: live, environment: environment}, found) do
    from = live && Map.get(live, :commit)

    %{
      "live" => live && %{"id" => live.id, "commit" => from, "title" => live.plan["title"], "memory_mb" => memory_mb(live.plan, environment)},
      "commits" => commits(clone, from, found.commit),
      "migrations" => if(live == nil or from, do: migrations(clone, from || @empty_tree, found))
    }
  end

  @doc "The memory the version of `plan` is given, with its data's."
  @spec memory_mb(map(), map()) :: non_neg_integer()
  def memory_mb(%{"memory_mb" => memory_mb}, _environment), do: memory_mb

  # A deploy saved before plans said their memory says each project's.
  def memory_mb(plan, environment) do
    app = plan["adopted"] || plan["app"]["project"]
    data = get_in(plan, ["adopts", "data"]) || plan["data_project"] || Map.get(environment, :adopted_data) || %{}
    (app["memory_mb"] || 0) + (data["memory_mb"] || 0)
  end

  # The new version's own commit is the first, and is named apart.
  defp commits(_clone, nil, _commit), do: nil

  defp commits(clone, from, commit) do
    with titles when is_list(titles) <- git_lines(clone, ["log", "--first-parent", "--format=%s", "#{from}..#{commit}", "--"]) do
      between = Enum.drop(titles, 1)
      %{"titles" => Enum.take(between, @named_commits), "count" => length(between)}
    end
  end

  defp migrations(clone, from, %{deploy: %{migrate: %{files: files}}, commit: commit}) when is_binary(files),
    do: with(names when is_list(names) <- git_lines(clone, ["diff", "--name-only", "--no-renames", "--diff-filter=A", from, commit, "--", ":(glob)" <> files]), do: Enum.map(names, &Path.basename/1))

  defp migrations(_clone, _from, _found), do: nil

  # Nil when git can't say, as of a live version the clone no longer holds: not known, which is not "none".
  defp git_lines(clone, arguments) do
    case Workspace.safe_git(["-C", clone | arguments]) do
      {said, 0} -> String.split(said, "\n", trim: true)
      _unknown -> nil
    end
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
