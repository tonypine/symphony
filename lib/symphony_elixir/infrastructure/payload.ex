defmodule SymphonyElixir.Infrastructure.Payload do
  @moduledoc """
  The JSON of the infrastructure module's records, as the read API (`SymphonyElixirWeb.InfrastructureController`)
  and the agent tools (`SymphonyElixir.AgentTools.Infrastructure`) answer them.

  Each record is shown from an explicit list of its fields, never as a whole map: a record holds a
  secret's id (`*_secret_id`), never its value, and a field that is not listed is not shown. A host's
  agent-credential hash is not listed. The Mac app's fixtures
  (`macos/Tests/Fixtures/director-app/_base/api/v1/infrastructure/`) have this shape, kept true by a test.
  """

  alias SymphonyElixir.Infrastructure.{AddressKeeper, DeployPlan, Deploys}

  @provider ~w(id name driver role api_url credential_fields regions sizes prices_as_of created_at updated_at)a
  @provider_account ~w(id provider_id name default_region credential_secret_id credential_check credential_check_reason credential_checked_at created_at updated_at)a
  @domain_provider ~w(id name driver credential_fields created_at updated_at)a
  @domain_provider_account ~w(id domain_provider_id name credential_secret_id credential_check credential_check_reason credential_checked_at zones created_at updated_at)a
  @host ~w(id name provider_account_id created_by region size_id ingress_mode public_ip provider_resource_ids opentofu_state_secret_id
           enrolled_at agent_credential_id agent_version last_reported_at last_report kind machine_id recovery vm_settings vm_settings_change
           vm_name vm_size vm_size_change vm_address vm_limits stopped_by vm_replace
           created_at updated_at)a
  @environment ~w(id repository_id name host_id current_revision_id applied_revision_id status steps cause created_at updated_at)a
  @deploy ~w(id environment_id revision_id host_id from_host_id kind commit started_by state cause output migration_output trouble created_at finished_at)a
  @revision ~w(id environment_id number saved_by services domain rollout created_at)a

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
  host" or nil): the read API's hosts. A host's `kind` is `host` (nil on a row from before machines)
  or `machine`; a host VM's `machine_id` names its machine.
  """
  @spec host(map(), [String.t()], String.t() | nil) :: json()
  def host(host, repositories, status), do: host |> pick(@host) |> Map.merge(%{"repositories" => repositories, "status" => status})

  @doc """
  An environment with its current revision (`SymphonyElixir.Infrastructure.environments/1`), the `health` of its
  services as its host last said it, the version that is `live`, the last `deploy` a person started, and the
  `adoption` its status is about: `running` or `failed`, else nil.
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
      "host_silent" => live != nil and DeployPlan.silent?(view[:host] || %{}),
      "address_unanswered" => live != nil and AddressKeeper.unanswered?(live)
    })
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
      "address" => get_in(plan, ["address", "hostname"]),
      "images" => plan["images"],
      "migration" => plan["migration"],
      "changes" => plan["changes"] || []
    })
  end

  @doc "A plan, as a person reads it before they deploy."
  @spec deploy_plan(map()) :: json()
  def deploy_plan(plan) do
    plan
    |> Map.take(~w(commit title live commits migrations memory_mb unread revision_id host_id services data_services images migration changes))
    |> Map.put("address", get_in(plan, ["address", "hostname"]))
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
