defmodule SymphonyElixir.Infrastructure.EnvironmentDraft do
  @moduledoc """
  An environment as a person sets it up, before it is saved: what the page starts with (`setup/2`), what is wrong with it
  and what it would take on each host (`check/1`), and saving it (`save/2`), which goes by the same check. Saving one
  without an `environment_id` creates it; with one it is a new revision of that environment. Nothing is deployed by it.

  Its services are the repository's, as its manifest on the base branch names them
  (`SymphonyElixir.Infrastructure.EnvironmentServices`). Only a web app can be left out, and not the last one: every other app
  service runs, with the data services they need. Each has a memory limit, and each web app an address, which must be free:
  of no other environment, and with no DNS record Symphony did not make. File storage also has a size limit
  (`storage_limit_mb`), which is kept when a draft says none and never goes below what the live version has.

  The name of an environment never changes, nor does its host once it was deployed. The limits of data a person put up by
  hand are its containers' own.
  """

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare

  alias SymphonyElixir.Infrastructure.{
    Compose,
    Deploy,
    DeployAddresses,
    DeployPlan,
    DomainProviderAccount,
    Entity,
    Environment,
    EnvironmentMove,
    EnvironmentRemoval,
    EnvironmentRevision,
    EnvironmentServices,
    Host,
    HostMemory,
    HostVm,
    Store
  }

  alias SymphonyElixir.Config
  alias SymphonyElixir.RemoteRuns.RepoClone
  alias SymphonyElixir.TicketEvents

  @memory_steps_mb [128, 256, 384, 512, 1024, 2048, 4096]
  @storage_limit_steps_mb [1024, 2048, 5120, 10_240, 20_480, 51_200, 102_400]

  @typedoc """
  What a person set: the `repository_id`, the `environment_id` of one that exists, its `name`, its `host_id`, its
  `services` (`%{name => %{"memory_mb" => megabytes}}`, and for file storage `"storage_limit_mb"`; a web app that is absent is off) and the `addresses` of its web apps
  (`%{name => %{"subdomain", "domain", "account_id"}}`; no subdomain is the domain itself). `takes_over` says that a site a
  person put up by hand has its address, which is then not free and need not be
  (`SymphonyElixir.Infrastructure.Adoption`).
  """
  @type t :: %{
          required(:repository_id) => String.t(),
          required(:name) => String.t(),
          optional(:environment_id) => String.t() | nil,
          optional(:host_id) => String.t() | nil,
          optional(:services) => map(),
          optional(:addresses) => map(),
          optional(:takes_over) => boolean()
        }

  @typedoc "What a draft comes to: why its name or an address can't be used, its services and memory, the hosts, and whether it can be saved."
  @type check :: %{
          name: String.t() | nil,
          addresses: %{String.t() => String.t() | nil},
          service_count: non_neg_integer(),
          running: [String.t()],
          memory_mb: non_neg_integer(),
          hosts: [map()],
          fits: boolean(),
          can_save: boolean()
        }

  # What the page starts with

  @doc """
  What a new environment of the repository starts with, or the one with `environment_id` as it is saved, with the services
  of the manifest on the base branch's newest commit (the origin is asked first). `memory_steps` and
  `storage_limit_steps` are the limits a person can choose, in MB: of a size limit, none below what the live version has.
  """
  @spec setup(String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def setup(repository_id, environment_id) do
    fetch_base(repository_id)

    with {:ok, manifest} <- manifest(repository_id),
         {:ok, saved} <- saved(repository_id, environment_id) do
      domains = domains()
      services = setup_services(manifest, saved)

      {:ok,
       %{
         name: if(saved.environment, do: saved.environment.name, else: ""),
         name_fixed: saved.environment != nil,
         host_id: saved.environment && saved.environment.host_id,
         host_fixed: saved.deploys != [],
         domains: domains,
         memory_steps: @memory_steps_mb,
         storage_limit_steps: Enum.filter(@storage_limit_steps_mb, &(&1 >= (DeployPlan.applied_storage_limit_mb(saved.live, "file-storage") || 0))),
         services: services,
         addresses: for(%{kind: "web", name: name} <- services, into: %{}, do: {name, setup_address(saved, name, domains)})
       }}
    end
  end

  defp manifest(repository_id) do
    with {:error, sentence} <- EnvironmentServices.read_manifest(repository_id) do
      {:error, {:cannot_save, [sentence]}}
    end
  end

  # Asks the origin for the base branch's newest commit, as a deploy's plan does, so the form a person opens and
  # the draft that is saved read the manifest as it was merged, not as the clone last had it. A fetch that fails
  # leaves what the clone has: the plan says the newest commit could not be read. `check/1` asks nothing: the
  # page calls it while a person types.
  defp fetch_base(repository_id) do
    with {:ok, clone} <- RepoClone.path(repository_id), do: RepoClone.fetch_base(clone, Config.base_branch(repository_id))
  end

  defp saved(repository_id, environment_id), do: Store.read(fn -> read_saved(repository_id, environment_id) end)

  defp read_saved(_repository_id, nil), do: {:ok, %{environment: nil, revision: nil, deploys: [], live: nil, host: nil}}

  defp read_saved(repository_id, environment_id) do
    case Store.get(Environment, environment_id) do
      %{repository_id: ^repository_id} = environment ->
        deploys = Store.where(Deploy, :environment_id, environment_id)
        revision = environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)
        {:ok, %{environment: environment, revision: revision, deploys: deploys, live: Enum.find(deploys, &(&1.state == "live")), host: Store.get(Host, environment.host_id)}}

      _none ->
        {:error, {:not_found, environment_id}}
    end
  end

  # Whether each one is on is Symphony's word, as the check says it of a draft (`running`): a web app as it was saved,
  # data
  # while something that runs needs it, the migration does or the live version has it.
  defp setup_services(manifest, %{revision: revision} = saved) do
    services = if revision, do: revision.services, else: %{}
    off = if revision, do: manifest.deploy.public -- Map.keys(services), else: []
    app = Map.keys(manifest.deploy.services) -- off
    data = DeployPlan.data_services(manifest.deploy, app, saved.live)

    for service <- EnvironmentServices.list(manifest, saved.live) do
      by_hand? = by_hand?(saved.environment, service.name)

      Map.merge(service, %{
        memory_mb: (by_hand? && limit_by_hand(saved, service.name)) || Compose.memory_mb(service.name, services),
        memory_fixed_reason: if(by_hand?, do: "Put up by hand: it keeps the limit it has"),
        storage_limit_mb: Compose.storage_limit_mb(service.name, services),
        on: service.name in app or service.name in data
      })
    end
  end

  defp by_hand?(%{adopted_data: %{"services" => services}}, name), do: name in services
  defp by_hand?(_environment, _name), do: false

  # What its container really may use, as its host says it.
  defp limit_by_hand(%{environment: environment, host: host}, name), do: get_in(host.last_report || %{}, ["usage", "now", "#{environment.adopted_data["project"]}/#{name}", "limit_mb"])

  defp setup_address(%{revision: %{addresses: addresses}}, name, domains) when is_map_key(addresses, name) do
    %{"name" => hostname, "domain_provider_account_id" => account_id} = addresses[name]
    of_account = Enum.filter(domains, &(&1.account_id == account_id and (hostname == &1.name or String.ends_with?(hostname, "." <> &1.name))))
    domain = of_account |> Enum.map(& &1.name) |> Enum.max_by(&String.length/1, fn -> hostname end)
    subdomain = hostname |> String.trim_trailing(domain) |> String.trim_trailing(".")
    %{subdomain: subdomain, domain: domain, account_id: account_id}
  end

  defp setup_address(_new, _name, domains) do
    first = List.first(domains) || %{name: "", account_id: nil}
    %{subdomain: "", domain: first.name, account_id: first.account_id}
  end

  # Every domain an account sees.
  defp domains do
    accounts = Store.read(fn -> Store.all(DomainProviderAccount) end)
    for account <- accounts, zone <- account.zones || [], do: %{name: zone_name(zone), account_id: account.id}
  end

  defp zone_name(%{"name" => name}), do: name
  defp zone_name(name), do: name

  # What it comes to

  @doc "What `draft` comes to. It changes nothing, and asks Cloudflare whether an address has a DNS record."
  @spec check(t()) :: {:ok, check()} | {:error, term()}
  def check(draft) do
    with {:ok, resolved} <- resolve(draft),
         do: {:ok, checked(resolved, records_by_others(resolved))}
  end

  # The draft with what is saved and what its manifest makes of it: every service that runs, with its limit.
  defp resolve(draft) do
    with {:ok, manifest} <- manifest(draft.repository_id),
         {:ok, saved} <- saved(draft.repository_id, draft[:environment_id]),
         {:ok, limits} <- limits(draft[:services] || %{}, manifest, saved),
         {:ok, services} <- services(manifest.deploy, limits, saved) do
      name = if saved.environment, do: saved.environment.name, else: draft.name
      hostnames = for web_app <- manifest.deploy.public, is_map_key(services, web_app), into: %{}, do: {web_app, address((draft[:addresses] || %{})[web_app])}
      resolved = %{draft: draft, name: name, saved: saved, services: services, hostnames: hostnames}
      {:ok, Map.put(resolved, :host_id, draft[:host_id])}
    end
  end

  defp limits(given, manifest, saved) when is_map(given) do
    # What the page lists: the live version's data too, which the manifest may no longer need.
    known = Enum.map(EnvironmentServices.list(manifest, saved.live), & &1.name)
    # One put up by hand keeps the limit it has: what is sent for it is not read.
    given = given |> Entity.data() |> Map.reject(fn {name, _service} -> by_hand?(saved.environment, name) end)
    unknown = Enum.sort(Map.keys(given) -- known)
    current = if saved.revision, do: saved.revision.services, else: %{}
    wrong = for {name, service} <- Enum.sort(given), not limit?(service, Compose.memory_mb(name, current)), do: name

    cond do
      unknown != [] -> {:error, {:cannot_save, ["The manifest has no service #{Enum.join(unknown, ", ")}."]}}
      wrong != [] -> {:error, {:cannot_save, ["The memory limit of #{Enum.join(wrong, ", ")} must be one of #{Enum.map_join(@memory_steps_mb, ", ", &"#{&1} MB")}."]}}
      true -> storage_limits(given, current, saved.live)
    end
  end

  defp limits(_given, _manifest, _saved), do: {:error, :invalid_services}

  # `given` when each size limit in it is one that can be chosen, and none is less than the live version has.
  defp storage_limits(given, current, live) do
    sizes =
      for {name, %{"storage_limit_mb" => size_mb}} when size_mb != nil <- Enum.sort(given),
          saved_mb = Compose.storage_limit_mb(name, current),
          do: {name, size_mb, saved_mb}

    wrong = for {name, size_mb, saved_mb} <- sizes, size_mb not in [saved_mb | @storage_limit_steps_mb], do: name

    smaller =
      for {name, size_mb, _saved_mb} <- sizes,
          live_mb = DeployPlan.applied_storage_limit_mb(live, name),
          size_mb < live_mb,
          do: live_mb

    cond do
      wrong != [] ->
        steps = Enum.map_join(@storage_limit_steps_mb, ", ", &DeployPlan.whole_gigabytes/1)
        {:error, {:cannot_save, ["The size limit of #{Enum.join(wrong, ", ")} must be one of #{steps}."]}}

      smaller != [] ->
        {:error, {:cannot_save, ["File storage has #{DeployPlan.whole_gigabytes(hd(smaller))} now, and its size limit can only go up."]}}

      true ->
        {:ok, given}
    end
  end

  # One given without a limit has the usual one.
  defp limit?(%{} = service, current), do: service["memory_mb"] in [nil, current | @memory_steps_mb]
  defp limit?(_service, _current), do: false

  defp services(deploy, limits, saved) do
    off = deploy.public -- Map.keys(limits)
    app = Map.keys(deploy.services) -- off
    needing = for name <- Enum.sort(app), need <- deploy.services[name].needs, need in off, do: "#{name} needs #{need}, which is off."

    cond do
      deploy.public != [] and off == deploy.public -> {:error, {:cannot_save, ["No web app is on."]}}
      needing != [] -> {:error, {:cannot_save, needing}}
      true -> {:ok, Map.new(app ++ DeployPlan.data_services(deploy, app, saved.live), &{&1, service_limits(&1, limits, saved)})}
    end
  end

  defp service_limits(name, limits, saved) do
    current = if saved.revision, do: saved.revision.services, else: %{}
    memory_mb = Compose.memory_mb(name, if(by_hand?(saved.environment, name), do: current, else: limits))

    # One given without a size limit keeps the one it has.
    case Compose.storage_limit_mb(name, current) do
      nil -> %{"memory_mb" => memory_mb}
      saved_mb -> %{"memory_mb" => memory_mb, "storage_limit_mb" => get_in(limits, [name, "storage_limit_mb"]) || saved_mb}
    end
  end

  defp address(%{} = address) do
    address = Entity.data(address)
    parts = for part <- [address["subdomain"], address["domain"]], is_binary(part), part = part |> String.trim() |> String.downcase(), part != "", do: part
    %{hostname: Enum.join(parts, "."), domain: address["domain"], account_id: address["account_id"]}
  end

  defp address(_none), do: %{hostname: "", domain: nil, account_id: nil}

  defp checked(resolved, by_others) do
    Store.read(fn -> check_stored(resolved, by_others) end)
  end

  # Runs inside a transaction, so that what a save is let through by is what is there as it is written.
  defp check_stored(%{services: services, saved: saved} = resolved, by_others) do
    hosts = host_cards(resolved)
    name = name_problem(resolved)
    addresses = Map.new(resolved.hostnames, fn {web_app, address} -> {web_app, address_problem(resolved, web_app, address) || by_others[web_app]} end)
    fits = Enum.any?(hosts, &(&1.id == resolved.host_id and &1.selectable))

    %{
      name: name,
      addresses: addresses,
      service_count: map_size(services),
      running: services |> Map.keys() |> Enum.sort(),
      memory_mb: HostMemory.saved_mb(saved.environment || %{}, services),
      hosts: hosts,
      fits: fits,
      can_save: name == nil and fits and Enum.all?(Map.values(addresses), &is_nil/1)
    }
  end

  # Its name

  defp name_problem(%{saved: %{environment: %{}}}), do: nil

  defp name_problem(%{name: name, draft: %{repository_id: repository_id} = draft} = resolved) do
    project = Compose.project_name(repository_id, name)
    host = resolved.host_id && Store.get(Host, resolved.host_id)

    cond do
      name == "" -> "Enter a name"
      not (name =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/) or String.length(name) > 40 -> "Lowercase letters, numbers and hyphens, 40 at most"
      # One a person started there; a draft that takes it over is about that one.
      true -> taken(project) || if(draft[:takes_over] != true and host != nil, do: on_host(host, project))
    end
  end

  defp taken(project) do
    cond do
      # A moving site's maintenance page takes such a project's name, of any repository.
      Compose.maintenance_project_name?(project) -> "Can't be maintenance or end in -maintenance"
      used?(project) -> "Already used"
      true -> nil
    end
  end

  # Two names of two repositories may come to one Compose project: "shop" "api-x" and "shop-api" "x". Another
  # environment's project taken over is its own.
  defp used?(project),
    do: Enum.any?(Store.all(Environment), &(Compose.project_name(&1.repository_id, &1.name) == project)) or project in EnvironmentRemoval.taken_over(Store.all(Deploy))

  # One a person started there, by what its host last said lives on it; when that is not known, it is not guessed.
  defp on_host(host, project) do
    contents = (host.last_report || %{})["contents"] || %{}

    case {contents["projects"] || get_in(contents, ["last_known", "projects"]), contents["error"]} do
      {projects, _error} when is_list(projects) -> if Enum.any?(projects, &(&1["name"] == project)), do: "#{project} is on #{host.name} already"
      {nil, error} when is_binary(error) -> "What is on #{host.name} can't be read: #{String.trim_trailing(error, ".")}"
      {nil, nil} -> "#{host.name} has not said what is on it yet"
    end
  end

  # Its addresses

  defp address_problem(_resolved, _web_app, %{hostname: "", domain: _none}), do: "Choose a domain"

  defp address_problem(%{saved: saved, draft: draft, hostnames: hostnames}, web_app, %{hostname: hostname} = address) do
    cond do
      not hostname?(hostname) -> "Not a valid address"
      Store.get(DomainProviderAccount, address.account_id || "") == nil -> "Choose a domain"
      twin = twin_of(web_app, hostname, hostnames) -> "Used by #{twin}"
      user = user_of(hostname, saved.environment) -> "Used by #{user_label(user, draft.repository_id)}"
      true -> nil
    end
  end

  defp hostname?(text), do: text =~ ~r/\A([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}\z/

  # The web app of this environment, before `web_app` by name, that has the same address.
  defp twin_of(web_app, hostname, hostnames) do
    Enum.find_value(hostnames, fn {name, other} -> if name < web_app and other.hostname == hostname, do: name end)
  end

  defp user_label(%{repository_id: repository_id, name: name}, repository_id), do: name
  defp user_label(%{repository_id: repository_id, name: name}, _another), do: "#{repository_id}, #{name}"

  # The other environment that is saved with the address, or still served at it.
  defp user_of(hostname, environment) do
    Enum.find(Store.all(Environment), fn other ->
      own? = environment != nil and environment.id == other.id
      not own? and hostname in hostnames_of(other)
    end)
  end

  defp hostnames_of(environment) do
    revision = environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)
    served = Deploy |> Store.where(:environment_id, environment.id) |> Enum.filter(&(&1.state in ["running", "live"])) |> Enum.flat_map(&DeployAddresses.hostnames/1)
    served ++ for {_web_app, %{"name" => name}} <- (revision && revision.addresses) || %{}, do: name
  end

  # Why Cloudflare keeps a web app from its address: a record Symphony did not make, or no answer.
  defp records_by_others(%{draft: %{takes_over: true}}), do: %{}

  defp records_by_others(%{saved: saved, hostnames: hostnames} = resolved) do
    own = if saved.live, do: DeployAddresses.hostnames(saved.live), else: []
    comment = DeployPlan.record_comment(%{repository_id: resolved.draft.repository_id, name: resolved.name})

    for {web_app, %{hostname: hostname} = address} <- hostnames,
        hostname not in own,
        problem = record_problem(address, comment),
        into: %{},
        do: {web_app, problem}
  end

  defp record_problem(%{hostname: "" <> _rest = hostname} = address, comment) do
    with {:ok, input} <- Infrastructure.domain_account_access(address.account_id),
         {:ok, zone} <- Cloudflare.zone_of(input, hostname),
         {:ok, records} <- Cloudflare.records(input, zone.zone_id, hostname) do
      case Enum.find(records, &(&1["comment"] != comment)) do
        nil -> nil
        %{"type" => type} -> "Has a DNS record (#{type}) Symphony did not make"
      end
    else
      {kind, sentence} when kind in [:refused, :unanswered] -> String.trim_trailing(sentence, ".")
      {:error, reason} -> reason |> Infrastructure.refusal_message() |> String.trim_trailing(".")
    end
  end

  # The hosts

  # Every host an environment can be on, with what it already promised and what this one would leave.
  defp host_cards(%{services: services, saved: %{environment: environment, live: live}}) do
    live_mb = if live, do: HostMemory.deployed_mb(live.plan, environment), else: 0
    adds_mb = max(HostMemory.saved_mb(environment || %{}, services), live_mb)
    own_id = environment && environment.id

    hosts = Store.all(Host)

    for host <- hosts, takes_environments?(host) do
      promises = HostMemory.promises(host.id)
      own = Enum.find(promises, &(&1.environment_id == own_id))
      others = Enum.reject(promises, &(&1.environment_id == own_id))
      fit = HostMemory.fit(host, others, adds_mb)

      host
      |> named_host(hosts)
      |> Map.merge(%{
        total_mb: fit.total_mb,
        environments: Enum.map(others, &Map.take(&1, [:label, :memory_mb])),
        adds_mb: adds_mb,
        tickets: fit.tickets,
        tickets_now: HostMemory.tickets_at_once(host, promises),
        ticket_memory_mb: HostMemory.ticket_memory_mb(host),
        left_mb: fit.left_mb,
        missing_mb: fit.missing_mb,
        # One that is there already may stay, as long as it takes no more than it has.
        selectable: fit.missing_mb == 0 or (own != nil and adds_mb <= own.memory_mb)
      })
    end
  end

  # What a card says the host is: its name and system, and those of the machine it is a VM on.
  defp named_host(host, hosts) do
    machine = host[:machine_id] && Enum.find(hosts, &(&1.id == host.machine_id))

    %{
      id: host.id,
      name: host.name,
      machine: machine && machine.name,
      system: Infrastructure.host_system(host, hosts),
      machine_system: machine && Infrastructure.host_system(machine, hosts),
      spec: spec(host, machine)
    }
  end

  # A machine runs its host VM, a Mac's VM runs no Linux containers, a VM that is being deleted takes nothing more, and
  # one that never said its memory can't be counted
  # on.
  defp takes_environments?(host),
    do: host.kind != "machine" and not HostVm.being_deleted?(host) and get_in(host, [:last_report, "capacity", "host_kind"]) != "macos" and HostMemory.reported_mb(host) != nil

  defp spec(host, machine) do
    cores = if is_number(host.last_report["vcpu"]), do: ", #{trunc(host.last_report["vcpu"])} cores", else: ""
    if(machine, do: "Linux VM", else: "Linux server") <> cores
  end

  # Saving it

  @doc """
  Saves `draft`, which `by` made, when nothing stands in its way, and answers the environment with its revision. Its services
  are checked against the manifest on the base branch's newest commit (the origin is asked first). A new one
  is created, not deployed: its memory counts as taken on its host from then on. One saved as it is already stays as it is.
  """
  @spec save(t(), String.t() | nil) :: {:ok, %{environment: map(), revision: map()}} | {:error, term()}
  def save(draft, by) do
    now = DateTime.utc_now()
    fetch_base(draft.repository_id)

    with {:ok, resolved} <- resolve(draft),
         by_others = records_by_others(resolved),
         {:ok, saved, _events} <- Store.write(fn -> write(resolved, by_others, by, now) end) do
      {:ok, saved}
    end
  end

  defp write(%{saved: %{environment: environment}} = resolved, by_others, by, now) do
    with {:ok, current} <- read_saved(resolved.draft.repository_id, environment && environment.id),
         :ok <- can_change(current, resolved),
         %{can_save: true} <- check_stored(%{resolved | saved: current}, by_others) do
      put(%{resolved | saved: current}, by, now)
    else
      %{} = check -> {:error, {:cannot_save, problems(resolved, check)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp can_change(%{environment: nil}, _resolved), do: :ok
  defp can_change(%{environment: %{removal: %{}} = environment}, _resolved), do: {:error, {:environment_removing, "#{environment.name} is being removed."}}

  defp can_change(%{environment: %{id: id}} = current, resolved) do
    case EnvironmentMove.find_unfinished(id) do
      nil -> can_be_on_host(current, resolved)
      move -> {:error, {:environment_deployed, EnvironmentMove.busy_message(move)}}
    end
  end

  defp can_be_on_host(%{environment: %{host_id: host_id}}, %{host_id: host_id}), do: :ok
  defp can_be_on_host(%{deploys: []}, _resolved), do: :ok
  defp can_be_on_host(%{environment: environment, host: host}, _resolved), do: {:error, {:environment_deployed, "#{environment.name} runs on #{host.name}."}}

  defp problems(resolved, check) do
    addresses = for {web_app, problem} when is_binary(problem) <- Enum.sort(check.addresses), do: "#{presence(resolved.hostnames[web_app].hostname, web_app)}: #{problem}."
    name = if check.name, do: ["#{presence(resolved.name, "Name")}: #{check.name}."], else: []
    name ++ addresses ++ if(check.fits, do: [], else: [host_problem(Enum.find(check.hosts, &(&1.id == resolved.host_id)))])
  end

  defp presence("", other), do: other
  defp presence(text, _other), do: text

  defp host_problem(nil), do: "Choose a host."
  defp host_problem(card), do: "#{card.name} is #{DeployPlan.gigabytes(card.missing_mb)} short of memory for it."

  defp put(%{saved: %{environment: environment, revision: revision}} = resolved, by, now) do
    fields = %{
      saved_by: by,
      services: resolved.services,
      addresses: Map.new(resolved.hostnames, fn {web_app, address} -> {web_app, stored_address(address)} end)
    }

    if same?(environment, revision, resolved.host_id, fields) do
      {:ok, %{environment: environment, revision: revision}, []}
    else
      environment_id = if environment, do: environment.id, else: Entity.new_id(Environment.prefix(), now)
      new = Entity.new(EnvironmentRevision, fields |> Map.merge(following(revision)) |> Map.put(:environment_id, environment_id), now)
      :ok = Store.insert(EnvironmentRevision, new)
      environment = put_environment(environment, environment_id, resolved, new, now)
      {:ok, %{environment: environment, revision: new}, [event(environment, new, now)]}
    end
  end

  defp stored_address(address), do: %{"name" => address.hostname, "domain_provider_account_id" => address.account_id}

  defp same?(_environment, nil, _host_id, _fields), do: false

  defp same?(environment, revision, host_id, fields),
    do: Map.take(revision, [:services, :addresses]) == Map.take(fields, [:services, :addresses]) and environment.host_id == host_id

  # What a revision after `revision` has from it.
  defp following(nil), do: %{number: 1, rollout: %{}}
  defp following(revision), do: %{number: revision.number + 1, rollout: revision.rollout || %{}}

  defp put_environment(nil, id, resolved, revision, now) do
    fields = %{id: id, repository_id: resolved.draft.repository_id, name: resolved.name, host_id: resolved.host_id, current_revision_id: revision.id, status: "draft"}
    environment = Entity.new(Environment, fields, now)
    :ok = Store.insert(Environment, environment)
    environment
  end

  defp put_environment(_environment, id, resolved, revision, now) do
    {:ok, environment} = Store.update(Environment, id, %{host_id: resolved.host_id, current_revision_id: revision.id}, now)
    environment
  end

  defp event(environment, revision, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)

    payload = %{
      environment_id: environment.id,
      repository_id: environment.repository_id,
      name: environment.name,
      revision_id: revision.id,
      number: revision.number,
      host_id: environment.host_id
    }

    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.environment_saved", payload, at: now)
    event
  end
end
