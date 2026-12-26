defmodule SymphonyElixir.Infrastructure.Payload do
  @moduledoc """
  The JSON of the infrastructure module's records, as the read API (`SymphonyElixirWeb.InfrastructureController`)
  and the agent tools (`SymphonyElixir.AgentTools.Infrastructure`) answer them.

  Each record is shown from an explicit list of its fields, never as a whole map: a record holds a
  secret's id (`*_secret_id`), never its value, and a field that is not listed is not shown. A host's
  agent-credential hash is not listed. The Mac app's fixtures
  (`macos/Tests/Fixtures/director-app/_base/api/v1/infrastructure/`) have this shape, kept true by a test.
  """

  alias SymphonyElixir.Infrastructure.{
    AddressKeeper,
    Compose,
    DeployAddresses,
    DeployPlan,
    Deploys,
    EnvironmentRemoval,
    EnvironmentServices,
    EnvironmentVariables,
    ServiceUsage
  }

  @provider ~w(id name driver role api_url credential_fields regions sizes prices_as_of created_at updated_at)a
  @provider_account ~w(id provider_id name default_region credential_secret_id credential_check credential_check_reason credential_checked_at created_at updated_at)a
  @domain_provider ~w(id name driver credential_fields created_at updated_at)a
  @domain_provider_account ~w(id domain_provider_id name credential_secret_id credential_check credential_check_reason credential_checked_at zones created_at updated_at)a
  @host ~w(id name provider_account_id created_by region size_id ingress_mode public_ip provider_resource_ids opentofu_state_secret_id
           enrolled_at agent_credential_id agent_version last_reported_at last_report kind machine_id recovery vm_settings vm_settings_change
           vm_name vm_size vm_size_change vm_address vm_limits job_vm ticket_vm stopped_by vm_replace first_vm_deleted_at
           created_at updated_at)a
  @environment ~w(id repository_id name host_id current_revision_id applied_revision_id status steps cause created_at updated_at)a
  @deploy ~w(id environment_id revision_id host_id from_host_id kind commit started_by state cause output migration_output trouble created_at finished_at)a
  @revision ~w(id environment_id number saved_by services addresses rollout created_at)a

  @typedoc "A record's JSON: string keys."
  @type json :: %{String.t() => term()}

  @doc "The read API's providers answer: each host provider and domain provider with its accounts."
  @spec providers([map()], [map()], [map()], [map()]) :: json()
  def providers(providers, accounts, domain_providers, domain_accounts) do
    %{
      "providers" => Enum.map(providers, &with_accounts(&1, @provider, accounts, :provider_id, @provider_account)),
      "domain_providers" => Enum.map(domain_providers, &with_accounts(&1, @domain_provider, domain_accounts, :domain_provider_id, @domain_provider_account))
    }
  end

  @doc "A host provider's account."
  @spec provider_account(map()) :: json()
  def provider_account(account), do: pick(account, @provider_account)

  @doc "A domain provider's account."
  @spec domain_provider_account(map()) :: json()
  def domain_provider_account(account), do: pick(account, @domain_provider_account)

  @doc "A host."
  @spec host(map()) :: json()
  def host(host), do: pick(host, @host)

  @doc """
  A host, with the repositories that have an environment on it and its status beside its heartbeat
  (`SymphonyElixir.Infrastructure.host_status/1`: "Machine offline", "Restarting host", "Recreating
  host", "Takes no work: " and what to do about it, "Takes no macOS job: " and why, or nil): the read API's hosts. A host's `kind` is `host` (nil on a row from before machines)
  or `machine`; a host VM's `machine_id` names its machine.
  """
  @spec host(map(), [String.t()], String.t() | nil) :: json()
  def host(host, repositories, status), do: host |> pick(@host) |> Map.merge(%{"repositories" => repositories, "status" => status})

  @doc """
  An environment with its current revision (`SymphonyElixir.Infrastructure.environments/1`), the `health` of its
  services as its host last said it, the version that is `live`, the last `deploy` a person started, and the
  `adoption` its status is about: `running` or `failed`, else nil. `addresses` are those it is served at, `memory_mb` what
  it is promised of its host, `changes_waiting` whether it was saved since its live version, and `removal` how far its
  removal is. `host_silence` is the sentence a deploy on its silent host is refused with. `undo_late` says its host is late with an undo of migrations, which a person may end. With its `standing` (`SymphonyElixir.Infrastructure.Versions.standing/3`) it has the newest version
  (`latest_commit`), the newest that can be deployed (`deployable_commit`) and how many the live one is `behind`, and `missing_variables` names the secrets that version needs and nobody has
  set, nil while they are not known.
  """
  @spec environment(%{
          required(:environment) => map(),
          required(:revision) => map() | nil,
          optional(atom()) => term()
        }) :: json()
  def environment(%{environment: environment, revision: revision} = view) do
    live = view[:live]

    environment
    |> pick(@environment)
    |> Map.merge(%{
      "current_revision" => revision && revision(revision),
      "health" => Deploys.health(environment, live, view[:host]),
      "live" => live && deploy(live),
      "deploy" => view[:deploy] && deploy(view[:deploy]),
      "adoption" => view[:adoption],
      "move" => view[:move],
      "host_silent" => if(view[:host], do: DeployPlan.silent?(view[:host]), else: live != nil),
      "host_silence" => silence(view[:host]),
      "address_unanswered" => live != nil and AddressKeeper.unanswered?(live),
      "undo_late" => live != nil and Deploys.undo_late?(live),
      "addresses" => if(live, do: DeployAddresses.hostnames(live), else: []),
      "memory_mb" => view[:memory_mb],
      "changes_waiting" => live != nil and environment.current_revision_id != live.revision_id,
      "removal" => EnvironmentRemoval.view(environment),
      "latest_commit" => view[:standing][:latest_commit],
      "deployable_commit" => view[:standing][:deployable_commit],
      "behind" => view[:standing][:behind],
      "missing_variables" => view[:missing_variables]
    })
  end

  # What a deploy is refused with on a silent host, which the page says in the same words.
  defp silence(host), do: if(host && DeployPlan.silent?(host), do: DeployPlan.silence(host))

  @doc "An environment in the list of them: the environment, and its services as its page has them."
  @spec listed_environment(map(), SymphonyElixir.RepoManifest.t() | nil) :: json()
  def listed_environment(view, manifest) do
    shown = environment(view)
    Map.put(shown, "services", services(view, shown, manifest))
  end

  @doc """
  An environment's page: the environment, the `versions` it can be taken to (`SymphonyElixir.Infrastructure.Versions`), its
  services, each with its kind, its health, what it used in the last day and the most its volume may hold as the live version has it (`storage_limit_mb`, nil when that has no such limit), and its `variables`
  (`SymphonyElixir.Infrastructure.EnvironmentVariables.list/3`). `manifest` is the repository's, or nil.
  """
  @spec environment_page(map(), %{problem: String.t() | nil, list: [map()]}, SymphonyElixir.RepoManifest.t() | nil) ::
          json()
  def environment_page(view, versions, manifest) do
    shown = environment(view)
    variables = EnvironmentVariables.list(view, manifest, if(shown["host_silent"], do: %{}, else: shown["health"]))
    %{"environment" => shown, "versions" => versions, "services" => services(view, shown, manifest), "variables" => variables}
  end

  defp services(%{environment: environment, revision: revision, live: live, host: host} = view, shown, manifest) do
    used = ServiceUsage.of_services(view.usage, environment, live, host)
    limits = (revision && revision.services) || %{}
    names = if live, do: live.plan["services"] ++ live.plan["data_services"], else: Map.keys(limits)
    # In the order of the page that sets it up.
    order = if manifest, do: Enum.map(EnvironmentServices.list(manifest), & &1.name), else: []

    for name <- Enum.sort_by(names, &{Enum.find_index(order, fn known -> known == &1 end), &1}) do
      used = used[name] || ServiceUsage.none()
      limit_mb = used.memory.limit_mb || Compose.memory_mb(name, limits)
      health = if shown["host_silent"], do: nil, else: shown["health"][name]

      %{
        name: name,
        kind: EnvironmentServices.kind(name, manifest),
        health: health,
        cpu: used.cpu,
        memory: %{used.memory | limit_mb: limit_mb},
        storage_mb: used.storage_mb,
        storage_limit_mb: DeployPlan.applied_storage_limit_mb(live, name)
      }
    end
  end

  @doc "A deploy: its record, its steps as a page shows them, its address and its images. Its projects and what Cloudflare calls things are not shown."
  @spec deploy(map()) :: json()
  def deploy(%{plan: plan} = deploy) do
    deploy
    |> pick(@deploy)
    |> Map.merge(%{
      "steps" => if(deploy.kind == "deploy", do: Deploys.steps(deploy), else: []),
      "title" => plan["title"],
      "services" => plan["services"] ++ plan["data_services"],
      "address" => DeployPlan.hostnames(plan),
      "images" => plan["images"],
      "migration" => plan["migration"],
      "undo_migrations" => plan["undo"] != nil,
      "changes" => plan["changes"] || []
    })
  end

  @doc "A plan, as a person reads it before they deploy."
  @spec deploy_plan(map()) :: json()
  def deploy_plan(plan) do
    plan
    |> Map.take(~w(kind commit title committed_at live commits migrations memory_mb unread revision_id host_id services data_services images migration changes))
    |> Map.merge(%{"address" => DeployPlan.hostnames(plan), "undo" => plan["undo_choice"]})
  end

  @doc "An environment revision."
  @spec revision(map()) :: json()
  def revision(revision), do: pick(revision, @revision)

  defp with_accounts(provider, fields, accounts, key, account_fields) do
    own = for account <- accounts, Map.get(account, key) == provider.id, do: pick(account, account_fields)
    provider |> pick(fields) |> Map.put("accounts", own)
  end

  defp pick(record, fields), do: Map.new(fields, &{Atom.to_string(&1), Map.get(record, &1)})
end
