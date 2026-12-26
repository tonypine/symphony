defmodule SymphonyElixir.Infrastructure.DeployPlan do
  @moduledoc """
  What a deploy of an environment would do, found without changing anything (`build/2`): the commit, each
  service's image by digest, the data services and the migration, the addresses, and what differs from the
  version that is live. `SymphonyElixir.Infrastructure.Deploys` freezes it in the deploy it starts.

  Every app service the manifest has runs, but for a web app that is switched off, and the data services they need. A
  commit older than the live one is a rollback: to a version that ran here before, with exactly the images it ran with,
  by digest. It leaves the database as it is, unless a person asks for its newer migrations to be undone, which can be
  when each has an undo script (`SymphonyElixir.Infrastructure.DatabaseMigrations`).

  Everything that can be known to fail is refused here, each with a sentence that says what to do and, where
  Symphony has the place to do it, that place (`t:problem/0`), before anything changes: no
  deploy block in the repository's manifest, no web app switched on or one that is needed switched off, an image the registry does not hold for the commit or for the host's platform, a
  credential that is missing or refused, a secret of the version nobody has set, a DNS record someone else made, a host that is not there, has too little
  memory, can't hold the site's file storage (`file_storage_problem/2`) or whose agent is too old to carry deploys out.
  """

  alias SymphonyElixir.{Config, Infrastructure, RepoManifest}

  alias SymphonyElixir.Infrastructure.{
    Compose,
    DatabaseMigrations,
    EnvironmentVariables,
    HostMemory,
    HostProjects,
    HostVm,
    Registry,
    RepositoryHistory,
    Store,
    VersionBuilds,
    Versions,
    VersionStatus,
    VmCheck
  }

  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.RemoteRuns.{Placement, RepoClone}

  @data_services Compose.rendered_services()
  @health_path "/health"

  @typedoc "What a plan is made from: the environment's records, its deploys, oldest first, and the one that is live, nil before the first."
  @type subject :: %{environment: map(), revision: map() | nil, host: map() | nil, live: map() | nil, deploys: [map()]}

  @typedoc """
  What is asked: the commit (nil: the newest of the repository's base branch whose images are published) and, of a rollback, whether migrations are
  undone too. One that is `moving?` starts the version that is live on another host, beside a copy of its data, which is
  migrated already.
  """
  @type asked :: %{
          required(:id) => String.t(),
          required(:commit) => String.t() | nil,
          optional(:undo_migrations) => boolean(),
          optional(:moving?) => boolean()
        }

  @typedoc "A plan: what a deploy freezes, with `changes`, what differs from the live version."
  @type t :: %{String.t() => term()}

  @typedoc """
  What stands in the way: the sentence a person reads, and where they put it right (`fix`): the environment's own
  form (`environment`), its variables (`variables`, with the one that is missing), Symphony's infrastructure settings
  (`settings`), or nil for a place that is not Symphony's.
  """
  @type problem :: %{
          required(:message) => String.t(),
          required(:fix) => String.t() | nil,
          optional(:variable) => String.t()
        }

  @doc "The path of a web service that says it is well, unless the environment's `rollout` names another."
  @spec health_path() :: String.t()
  def health_path, do: @health_path

  @doc "The plan of the deploy `id` of `subject` as `asked`, or `{:error, {:cannot_deploy, problems}}`."
  @spec build(subject(), asked()) :: {:ok, t()} | {:error, {:cannot_deploy, [problem()]}}
  def build(%{revision: nil}, _asked), do: refuse("Save the environment first.", "environment")

  def build(subject, %{id: id, commit: commit} = asked) do
    with {:ok, platform} <- host_platform(subject.host),
         {:ok, clone, newest} <- fetched(subject.environment.repository_id),
         {:ok, version} <- commit(clone, subject, commit),
         {:ok, before} <- version_before(clone, subject, version["commit"]),
         {:ok, deploy} <- deploy_block(clone, version["commit"], subject.environment.repository_id),
         deploy = if(asked[:moving?], do: %{deploy | migrate: nil}, else: deploy),
         {:ok, services, data} <- services(deploy, subject),
         :ok <- taken_over(subject.environment, data) do
      found = %{id: id, version: version, before: before, deploy: deploy, services: services, data: data}
      {images, image_problems} = images(found, subject.environment.repository_id, platform)
      {addresses, address_problems} = addresses(subject, deploy, services)
      found = Map.merge(found, %{images: images, addresses: addresses, wanted: hostnames_of(subject.revision, services)})
      database = database(clone, subject, found)
      {undo, undo_problems} = chosen_undo(database, asked[:undo_migrations] == true)

      room_problems = room(subject, services ++ data, asked[:moving?] == true) ++ file_storage_problems(subject, data)

      variable_problems = addresses_off(found) ++ secret_problems(subject, found, undo)

      case image_problems ++ address_problems ++ variable_problems ++ room_problems ++ undo_problems do
        [] -> {:ok, subject |> plan(Map.put(found, :undo, undo)) |> Map.merge(compared_with_live(clone, subject, found, database)) |> Map.put("unread", unread(newest, commit))}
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
      HostVm.being_deleted?(host) -> refuse("#{host.name} is being deleted: choose another.", "environment")
      Map.get(host, :stopped_by) != nil -> refuse("#{host.name} is stopped: start it first.")
      silent?(host) -> refuse(silence(host))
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

  @doc "Since when a host that is `silent?/1` has not answered, as a person reads it: \"pc has not answered since 14:02 UTC\"."
  @spec silence(map()) :: String.t()
  def silence(%{name: name, last_reported_at: at}) when is_binary(at), do: "#{name} has not answered since #{VersionStatus.clock(at)}"
  def silence(%{name: name}), do: "#{name} has not answered"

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

  # The deploy of this commit that a rollback goes back to, nil for a deploy of a newer commit or of the live one again.
  defp version_before(_clone, %{live: live}, _commit) when live == nil or live.commit == nil, do: {:ok, nil}

  defp version_before(clone, %{live: live, deploys: deploys, environment: environment}, commit) do
    if RepositoryHistory.before?(clone, commit, live.commit) do
      case deploys |> Enum.filter(&(&1.commit == commit and &1.state in ["live", "replaced"])) |> List.last() do
        nil -> refuse("#{short(commit)} never ran on #{environment.name}: only a version that ran there can be rolled back to.")
        before -> {:ok, before}
      end
    else
      {:ok, nil}
    end
  end

  # With none asked for it is the newest that can be deployed. While none can, it is the newest, whose refusal says why.
  defp commit(clone, %{environment: %{repository_id: repository_id}, revision: revision, live: live}, nil),
    do: resolve(clone, Versions.newest_deployable(clone, repository_id, revision, live) || "origin/#{Config.base_branch(repository_id)}", nil)

  defp commit(clone, _subject, asked), do: resolve(clone, asked, asked)

  # A commit is asked for by its hash only: a branch's name, or an option of git's, is no commit.
  defp resolve(clone, revision, asked) do
    with true <- asked == nil or asked =~ ~r/\A[0-9a-f]{7,40}\z/,
         %{} = version <- RepositoryHistory.commit(clone, revision) do
      {:ok, version}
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

  # The services that run

  defp services(deploy, %{revision: revision, live: live}) do
    off = deploy.public -- Map.keys(revision.services || %{})
    app = Enum.sort(Map.keys(deploy.services) -- off)
    needing_off = for name <- app, need <- deploy.services[name].needs, need in off, do: problem("#{name} needs #{need}, which is off: turn it on.", "environment")

    cond do
      deploy.public != [] and deploy.public -- off == [] -> refuse("No web app is on: turn one on.", "environment")
      needing_off != [] -> refuse(needing_off)
      true -> {:ok, app, data_services(deploy, app, live)}
    end
  end

  @doc """
  The data services the app services `app` of `deploy`, the manifest's block, run with: those any of them or the migration
  needs, and those the `live` version's data has already, which nothing takes away.
  """
  @spec data_services(RepoManifest.Deploy.t(), [String.t()], map() | nil) :: [String.t()]
  def data_services(deploy, app, live) do
    needed = for name <- app ++ List.wrap(deploy.migrate && deploy.migrate.service), need <- deploy.services[name].needs, do: need
    there = if live, do: live.plan["data_services"] || [], else: []
    Enum.filter(@data_services, &(&1 in needed or &1 in there))
  end

  # The data a person started is that of its adoption: nothing starts another service beside it.
  defp taken_over(environment, data) do
    with %{"project" => project, "services" => there} <- Map.get(environment, :adopted_data),
         [_one | _more] = absent <- data -- there do
      refuse(for name <- absent, do: problem("The app needs #{name}, and #{project}, the data that was taken over, has none."))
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

  defp images(found, repository_id, platform) do
    case Infrastructure.stored_image_pull_credential() do
      {:ok, credential} -> found |> resolve_images(&Registry.digest(&1, &2, platform, credential), platform) |> with_builds(repository_id, found)
      {:error, :pull_credential_refused} -> {[], [problem("#{Registry.host()} refused Symphony's image pull credential: put another in Settings.", "settings")]}
      {:error, :no_pull_credential} -> {[], [problem("Symphony has no image pull credential: add one in Settings.", "settings")]}
      {:error, unreadable} -> {[], [problem(Infrastructure.refusal_message(unreadable))]}
    end
  end

  # The images a version that ran before ran with are asked for by their digests, so that one gone since is said now.
  defp resolve_images(%{deploy: deploy, version: %{"commit" => commit}, before: before} = found, digest, platform) do
    names = image_services(found)
    ran = if before, do: Map.new(before.plan["images"], &{&1["service"], &1["digest"]}), else: %{}
    asked = Map.new(names, &{&1, asked_image(ran[&1], deploy.services[&1].image, commit)})
    answers = asked |> Map.values() |> Enum.uniq() |> Map.new(fn {image, reference} = asked -> {asked, digest.(image, reference)} end)

    problems =
      for {asked, {:error, reason}} <- Enum.sort(answers) do
        services = for name <- names, asked(name, deploy, ran, commit) == asked, do: name
        # The tag of a version that never ran: what built the version, or did not, says why it is not there.
        if reason == :not_published and before == nil,
          do: {:not_published, services},
          else: image_problem(reason, %{services: services, commit: commit, platform: platform, ran?: before != nil})
      end

    images = for name <- names, {:ok, digest} <- [answers[asked[name]]], do: %{"service" => name, "digest" => "#{elem(asked[name], 0)}@#{digest}"}
    {images, Enum.uniq(problems)}
  end

  defp image_problem({:refused, _status} = reason, image), do: reason |> Registry.reason_message(image) |> problem("settings")
  defp image_problem(reason, image), do: reason |> Registry.reason_message(image) |> problem()

  # GitHub is asked now how the version's builds went, as a person reads the refusal.
  defp with_builds({images, problems}, repository_id, %{version: %{"commit" => commit}, deploy: %{workflow: workflow}}) do
    case for({:not_published, services} <- problems, do: services) do
      [] ->
        {images, problems}

      missing ->
        unanswered = with({:error, why} <- VersionBuilds.read(repository_id, commit), do: why)
        unanswered = if unanswered != :ok, do: unanswered
        now = DateTime.to_iso8601(DateTime.utc_now())
        runs = VersionBuilds.by_commit(repository_id)[commit] || []

        facts = %{
          deploys?: true,
          images: "none",
          images_checked_at: now,
          runs: runs,
          runs_read?: unanswered == nil,
          workflow: workflow,
          unanswered?: unanswered != nil
        }

        decided = VersionStatus.decide(facts)
        sentences = missing |> Enum.map(&VersionStatus.refusal(decided, commit, &1, %{unanswered: unanswered, workflow: workflow})) |> Enum.uniq()
        {images, Enum.map(sentences, &problem/1) ++ Enum.reject(problems, &match?({:not_published, _services}, &1))}
    end
  end

  defp asked(name, deploy, ran, commit), do: asked_image(ran[name], deploy.services[name].image, commit)

  defp asked_image(nil, image, commit), do: {image, commit}
  defp asked_image(ran, _image, _commit), do: ran |> String.split("@", parts: 2) |> List.to_tuple()

  # A migration runs the image of its service. A rollback runs none.
  defp image_services(%{before: nil, deploy: %{migrate: %{service: service}}, services: services}), do: Enum.uniq(services ++ [service])
  defp image_services(%{services: services}), do: services

  # The addresses

  # One for each web app that has one, in the manifest's order. A web app with no address would take the live one's
  # away.
  defp addresses(%{revision: revision} = subject, deploy, services) do
    saved = revision.addresses || %{}
    wanted = for name <- deploy.public, name in services, %{"name" => _hostname} = address <- [saved[name]], do: {name, address}

    case for(name <- deploy.public, name in services, not is_map_key(saved, name), do: problem("#{name} has no address: set one.", "environment")) do
      [] when wanted == [] and saved != %{} and deploy.public == [] ->
        {[], [problem("The manifest's deploy block names no public service for the address to reach: add it and merge it.")]}

      [] ->
        {found, problems} = wanted |> Enum.map(fn {name, address} -> reachable(subject, name, address) end) |> Enum.split_with(&match?({_service, %{}}, &1))
        {found, Enum.uniq(problems ++ accounts_apart(found))}

      unaddressed ->
        {[], unaddressed}
    end
  end

  defp hostnames_of(revision, services), do: for({name, %{"name" => hostname}} <- revision.addresses || %{}, name in services, into: %{}, do: {name, hostname})

  defp accounts_apart(found) do
    case found |> Enum.uniq_by(fn {_service, address} -> address["account_id"] end) do
      [{_one, one}, {_other, other} | _more] -> [problem("#{one["hostname"]} and #{other["hostname"]} are in two Cloudflare accounts: choose domains of one.", "environment")]
      _one_account -> []
    end
  end

  defp reachable(%{environment: environment, host: host}, service, %{"name" => hostname, "domain_provider_account_id" => account_id}) do
    with {:ok, input} <- Infrastructure.domain_account_access(account_id),
         {:ok, zone} <- Cloudflare.zone_of(input, hostname),
         :ok <- tunnel_account(HostProjects.tunnel(host), host, zone),
         {:ok, _record} <- Cloudflare.own_record(input, zone.zone_id, hostname, record_comment(environment)) do
      {service, %{"hostname" => hostname, "zone_id" => zone.zone_id, "account_id" => zone.account_id, "domain_provider_account_id" => account_id}}
    else
      {kind, sentence} when kind in [:refused, :unanswered] -> problem(sentence)
      {:another_account, sentence} -> problem(sentence, "environment")
      {:error, _none} -> problem("The environment's domain account has no credential: add it again in Settings.", "settings")
    end
  end

  # The variables

  defp secret_problems(%{environment: environment, revision: revision}, %{deploy: deploy} = found, undo) do
    services = for {name, _secrets} <- variables(found), do: deploy.services[name]
    services = if undo, do: [undo.service | services], else: services
    asked = for %{secrets: secrets} <- services, {name, %{min_length: least}} <- secrets, do: {name, least}
    least = asked |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.new(fn {name, all} -> {name, Enum.max(all)} end)

    problems = EnvironmentVariables.problems(environment, revision, least)

    for %{name: name, problem: problem, settable: settable?} <- problems do
      if settable?,
        do: Map.put(problem(problem, "variables"), :variable, name),
        else: problem("#{problem} The newest version no longer reads it: deploy that one.")
    end
  end

  # The secrets a person set that each service with a container reads, by service.
  defp variables(%{deploy: deploy, services: services, before: before}) do
    once = if before == nil and deploy.migrate, do: [deploy.migrate.service], else: []
    for name <- Enum.uniq(services ++ once), secrets = Map.keys(deploy.services[name].secrets), secrets != [], into: %{}, do: {name, Enum.sort(secrets)}
  end

  # A web app that is off leaves nothing to make the variable from. One that is on with no address is said already.
  defp addresses_off(%{deploy: deploy, services: services}) do
    for name <- services,
        {variable, %{service: web_app}} <- Enum.sort(deploy.services[name].address_env),
        web_app not in services,
        do: problem("#{name}'s #{variable} is the address of #{web_app}, which is off: turn it on.", "environment")
  end

  # A host is reached through one tunnel, and so through the Cloudflare account that holds it.
  defp tunnel_account(%{"account_id" => held}, host, %{account_id: account_id, zone: zone}) when held != account_id,
    do: {:another_account, "#{zone} is in another Cloudflare account than the tunnel of #{host.name}: choose another domain or host."}

  defp tunnel_account(_tunnel, _host, _zone), do: :ok

  @doc "What the DNS record Symphony makes for `environment` says of itself: only such a record is its to change."
  @spec record_comment(map()) :: String.t()
  def record_comment(environment), do: "Symphony: #{environment.repository_id}/#{environment.name}"

  # The room

  # What is live already goes on: only a version that may use more than it has to find room for that, and one that moves
  # to another host has none there yet.
  defp room(%{environment: environment, revision: revision, host: host, live: live}, services, moving?) do
    needed_mb = HostMemory.saved_mb(environment, Map.new(services, &{&1, %{"memory_mb" => Compose.memory_mb(&1, revision.services)}}))
    others = Store.read(fn -> HostMemory.promises(host.id) end) |> Enum.reject(&(&1.environment_id == environment.id))
    fit = if HostMemory.reported_mb(host), do: HostMemory.fit(host, others, needed_mb), else: %{missing_mb: 0}

    if fit.missing_mb > 0 and (moving? or live == nil or needed_mb > HostMemory.deployed_mb(live.plan, environment)),
      do: [problem("#{host.name} is #{gigabytes(fit.missing_mb)} short of memory for it.", "environment")],
      else: []
  end

  defp file_storage_problems(%{host: host, revision: revision} = subject, data) do
    if "file-storage" in data do
      growth_mb = Compose.storage_limit_mb("file-storage", revision.services) - applied_file_storage_mb(subject)
      List.wrap(file_storage_problem(host, max(growth_mb, 0)))
    else
      []
    end
  end

  # What the host already holds for the site's file storage: the live version's, and that of a deploy since which failed
  # with its data started, as the volume stays.
  defp applied_file_storage_mb(%{host: host, live: live, deploys: deploys}) do
    since = if live, do: Enum.drop_while(deploys, &(&1.id != live.id)), else: deploys
    applied = for deploy <- since, deploy.host_id == host.id, (live != nil and deploy.id == live.id) or data_started?(deploy), do: applied_storage_limit_mb(deploy, "file-storage") || 0
    Enum.max(applied, fn -> 0 end)
  end

  defp data_started?(%{steps: steps}), do: Enum.any?(steps || [], &(&1["name"] == "data" and &1["state"] == "done"))

  @doc "What keeps `host` from holding a site's file storage with `needed_mb` more of its disk; nil for nothing."
  @spec file_storage_problem(map(), non_neg_integer()) :: problem() | nil
  def file_storage_problem(%{name: name} = host, needed_mb) do
    case (Map.get(host, :last_report) || %{})["file_storage"] do
      nil ->
        problem("The agent on #{name} is too old to run file storage: it updates itself within minutes, so check again then.")

      %{"ready" => false, "reason" => reason} ->
        problem("#{name} can't run file storage: #{String.trim_trailing(reason, ".")}.")

      %{"room_gb" => room_gb} when needed_mb > room_gb * 1024 ->
        problem("#{name} has #{room_gb} GB of disk to give, and the file storage needs #{whole_gigabytes(needed_mb)}: lower its size limit or choose another host.", "environment")

      _ready ->
        nil
    end
  end

  @doc "The most the volume of `service` may hold as `deploy` was planned, in MB; nil for no deploy or no such limit."
  @spec applied_storage_limit_mb(map() | nil, String.t()) :: pos_integer() | nil
  def applied_storage_limit_mb(nil, _service), do: nil

  def applied_storage_limit_mb(%{plan: plan}, service) do
    Enum.find_value(get_in(plan, ["data_project", "volumes"]) || [], &(&1["service"] == service && &1["size_limit_mb"]))
  end

  @doc "Megabytes that make whole gigabytes, as a person reads them: `20 GB`."
  @spec whole_gigabytes(non_neg_integer()) :: String.t()
  def whole_gigabytes(megabytes), do: "#{div(megabytes, 1024)} GB"

  @doc "Megabytes as a person reads them, in gigabytes: `1.1 GB`."
  @spec gigabytes(non_neg_integer()) :: String.t()
  def gigabytes(megabytes), do: :erlang.float_to_binary(megabytes / 1024, decimals: 1) <> " GB"

  # The database

  # Which migrations a deploy runs, or a rollback leaves in the database, and how those are undone. Nil where the
  # manifest does not say where they are, or what the database has is not known.
  defp database(clone, %{deploys: deploys, host: host}, %{before: before, version: %{"commit" => commit}}) do
    case {DatabaseMigrations.applied(clone, deploys), DatabaseMigrations.files(clone, commit), before} do
      {applied, files, _before} when applied == nil or files == nil ->
        %{migrations: nil, undo: before && {:impossible, nil}}

      {applied, files, nil} ->
        %{migrations: Enum.reject(files, &(&1 in applied)), undo: nil}

      {applied, files, _before} ->
        applied |> MapSet.difference(MapSet.new(files)) |> Enum.sort() |> newer_migrations(clone, deploys, host)
    end
  end

  defp newer_migrations([], _clone, _deploys, _host), do: %{migrations: [], undo: {:impossible, nil}}

  defp newer_migrations(files, clone, deploys, host) do
    undo = DatabaseMigrations.undo(clone, deploys, files)
    old_agent? = is_map(undo) and host.last_report["carries_undo"] != true
    %{migrations: files, undo: if(old_agent?, do: {:impossible, "The agent on #{host.name} is too old to undo migrations"}, else: undo)}
  end

  defp chosen_undo(_database, false), do: {nil, []}
  defp chosen_undo(%{migrations: files, undo: %{} = undo}, true), do: {Map.put(undo, :files, files), []}
  defp chosen_undo(%{undo: {:impossible, reason}}, true) when is_binary(reason), do: {nil, [problem("#{reason}.")]}
  defp chosen_undo(_database, true), do: {nil, [problem("There is no migration to undo.")]}

  # The plan

  defp plan(%{environment: environment, revision: revision, host: host, live: live}, found) do
    adopted = Map.get(environment, :adopted_data)
    # A rollback goes back to a version the database was made ready for already.
    deploy = if found.before, do: %{found.deploy | migrate: nil}, else: found.deploy

    app = %{
      id: found.id,
      repository_id: environment.repository_id,
      name: environment.name,
      deploy: deploy,
      services: found.services,
      images: Map.new(found.images, &{&1["service"], &1["digest"]}),
      data: found.data,
      data_project: adopted["project"] || Compose.project_name(environment.repository_id, environment.name),
      limits: revision.services,
      hostnames: found.wanted,
      undo: found.undo && Map.delete(found.undo, :files)
    }

    rendered = Compose.app(app)
    {data, data_memory_mb} = data_project(environment, revision, found.data)

    plan = %{
      "kind" => if(found.before, do: "rollback", else: "deploy"),
      "commit" => found.version["commit"],
      "title" => found.version["title"],
      "committed_at" => found.version["committed_at"],
      "revision_id" => revision.id,
      "host_id" => host.id,
      "services" => found.services,
      "data_services" => found.data,
      "images" => found.images,
      "migration" => deploy.migrate && Enum.join(deploy.migrate.command, " "),
      "undo" => found.undo && %{"files" => found.undo.files},
      "variables" => variables(found),
      "app" => rendered,
      "data_project" => data,
      "memory_mb" => rendered.project.memory_mb + data_memory_mb,
      "background" => background_services(found.deploy, found.services)
    }

    plan = Map.merge(plan, found |> web_apps(revision) |> planned_addresses())
    Map.put(plan, "changes", changes(plan, live && live.plan) ++ storage_growth(found.data, revision, live))
  end

  # The project of the environment's data with its memory. Data a person put up has none that Symphony renders.
  defp data_project(%{adopted_data: %{} = adopted}, _revision, _data), do: {nil, adopted["memory_mb"] || 0}

  defp data_project(environment, revision, data) do
    limits = Map.new(data, &{&1, revision.services[&1] || %{}})
    project = Compose.project(environment.repository_id, environment.name, limits)
    {project, if(project, do: project.memory_mb, else: 0)}
  end

  defp planned_addresses([]), do: %{"public" => nil, "address" => nil, "more_addresses" => []}
  defp planned_addresses([first | more]), do: Map.put(first, "more_addresses", more)

  defp web_apps(%{deploy: deploy, id: id, addresses: addresses}, revision) do
    path = (revision.rollout || %{})["health_path"] || @health_path

    for {name, address} <- addresses, service = deploy.services[name] do
      %{"public" => %{"service" => name, "upstream" => "http://#{Compose.app_service(name, id)}:#{service.port}", "health_path" => path}, "address" => address}
    end
  end

  # What a person reads before they press Deploy, `from` nil for what was not there.
  defp changes(plan, live) do
    before = Map.merge(%{"services" => [], "images" => [], "data_services" => []}, live || %{})
    {was, now} = {versions(before), versions(plan)}

    services = for name <- Enum.sort(Enum.uniq(plan["services"] ++ before["services"])), do: change(name, was[name], now[name])
    data = for name <- plan["data_services"] -- before["data_services"], do: change(name, nil, "started")
    migration = if plan["migration"], do: [change("migration", nil, plan["migration"])], else: []
    address = [change("address", hostnames(before), hostnames(plan))]
    Enum.reject(services ++ data ++ migration ++ address, &(&1["from"] == &1["to"]))
  end

  defp storage_growth(data, revision, live) do
    for service <- data,
        was_mb = applied_storage_limit_mb(live, service),
        now_mb = Compose.storage_limit_mb(service, revision.services),
        now_mb > was_mb do
      change("#{service} size limit", whole_gigabytes(was_mb), whole_gigabytes(now_mb))
    end
  end

  @doc "The addresses of a deploy's `plan`, as a person reads them; nil for none."
  @spec hostnames(map()) :: String.t() | nil
  def hostnames(plan) do
    case for(%{"hostname" => hostname} <- [plan["address"] | Enum.map(plan["more_addresses"] || [], & &1["address"])], do: hostname) do
      [] -> nil
      hostnames -> Enum.join(hostnames, " and ")
    end
  end

  # What a person reads of the version that is live: how the new one differs from it, by the repository's own history.

  # `live` is the deploy that is live, with no commit when a person started it. `commits` are those a deploy adds, or a
  # rollback takes off, newest first, and `migrations` those it runs, or leaves in the database.
  defp compared_with_live(clone, %{live: live, environment: environment}, %{version: version, before: before}, database) do
    from = live && live.commit

    %{
      "live" =>
        live &&
          Map.merge(
            %{"id" => live.id, "commit" => from, "title" => live.plan["title"], "committed_at" => nil, "memory_mb" => HostMemory.deployed_mb(live.plan, environment)},
            live_version(clone, from)
          ),
      "commits" => commits(clone, from, version["commit"], before != nil),
      "migrations" => database.migrations,
      "undo_choice" => undo_choice(database.undo)
    }
  end

  defp live_version(_clone, nil), do: %{}
  defp live_version(clone, commit), do: RepositoryHistory.commit(clone, commit) || %{}

  defp commits(_clone, nil, _commit, _back?), do: []
  defp commits(clone, live, commit, true), do: RepositoryHistory.commits(clone, ["#{commit}..#{live}"])
  defp commits(clone, live, commit, false), do: RepositoryHistory.commits(clone, ["#{live}..#{commit}"])

  defp undo_choice(nil), do: nil
  defp undo_choice({:impossible, reason}), do: %{"available" => false, "reason" => reason}
  defp undo_choice(_possible), do: %{"available" => true, "reason" => nil}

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
