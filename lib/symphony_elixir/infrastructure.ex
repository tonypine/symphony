defmodule SymphonyElixir.Infrastructure do
  @moduledoc """
  Symphony's infrastructure module: the one module callers use. Its boundary document is
  `lib/symphony_elixir/infrastructure/README.md`; the design is `docs/design/infrastructure.md`.

  Providers and domain providers are data (seeded, `SymphonyElixir.Infrastructure.Seed`). An account
  at one holds its credential in the secret store (`SymphonyElixir.Infrastructure.Secrets.Store`)
  and only the secret's id in its record. A host enrols with a one-hour, single-use token; an
  environment is a repository's place on a host, saved as immutable revisions
  (`SymphonyElixir.Infrastructure.EnvironmentDraft`). A host knows no
  repository: the repositories on it are a query over environments (`repositories_on_host/1`).

  Every write is one transaction that also records its event on the infrastructure stream
  (`events/0`), in the same event store as the tickets' and on none of them; an event names ids and
  names, never a secret's value.

  An account's credential is checked by its provider's driver
  (`SymphonyElixir.Infrastructure.Drivers.Driver`) when the account is added and again on
  `check_provider_account/1` or `check_domain_provider_account/1`; the account keeps the result,
  never the credential.

  A host's agent talks to Symphony over the agent channel (`SymphonyElixir.Infrastructure.AgentUrl`):
  it authenticates with its credential (`authenticate_agent/1`), fetches the manifest of what it must
  run (`manifest_for_host/1`, one Compose project per environment), reads the application secrets
  those projects name (`agent_secret/2`) and reports what runs (`report_host/2`). A machine reaches
  the channel over the tailnet when a network account (Tailscale) exists: minting its enrolment
  token mints the single-use key it joins with. The functions of the design that need OpenTofu, a
  plan, an apply or a deploy answer `{:error, :not_yet}`.
  """

  require Logger

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.ClaudeCode.Release

  alias SymphonyElixir.GitHubRunners
  alias SymphonyElixir.GitHubRunners.Runners

  alias SymphonyElixir.Infrastructure.{
    AgentBinary,
    AgentUpdate,
    AgentUrl,
    ClaudeLogin,
    Compose,
    Deploys,
    DesktopTurns,
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Environment,
    EnvironmentMove,
    EnvironmentRemoval,
    EnvironmentRevision,
    EnvironmentVariables,
    Host,
    HostCommand,
    HostContents,
    HostManifest,
    HostMemory,
    HostProjects,
    HostReport,
    HostsListener,
    HostVm,
    HostVmReplace,
    HostVmReports,
    JobVmSettings,
    MacosVms,
    OperatorKey,
    OperatorSession,
    Pairing,
    Provider,
    ProviderAccount,
    RunnerTarball,
    Secret,
    Seed,
    ServiceUsage,
    Store,
    TicketVmSettings,
    UsageFiles,
    UsageMinute,
    VmCheck,
    VmLimits,
    VmSetUp,
    VmUsage
  }

  alias SymphonyElixir.Infrastructure.Drivers.{Driver, Tailscale}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.Orchestrator
  alias SymphonyElixir.RemoteRuns.{HostRun, Placement, Places, RunnerLoss, RunSpec, SandboxRemoval}
  alias SymphonyElixir.RemoteRuns.{SetupSteps, UnclosedPasses}
  alias SymphonyElixir.{RepoManifest, RunStore, TicketEvents}
  alias SymphonyElixir.TicketEvents.Event

  @kinds ~w(provider_credential enrolment_token application_secret opentofu_state)
  # The scope of Symphony's own application secrets, which every repository's run credentials fall
  # back to: no repository key starts with "@" (`SymphonyElixir.Config.SystemSchema`).
  @symphony_scope "@symphony"
  # Symphony's own secret that reads the private run image (`image_pull_credential/2`): its name is
  # no variable name, so no run's credential names it.
  @image_pull_credential "#{@symphony_scope}/image-pull:ghcr.io"
  # Symphony's own secret every run on a host gets as Claude Code's token (`put_claude_token/1`).
  @claude_credential "CLAUDE_CODE_OAUTH_TOKEN"
  @claude_token "#{@symphony_scope}/#{@claude_credential}"
  @claude_token_life_days 365
  # The ends of a Claude login `ClaudeLogin.reason_message/1` words.
  @claude_login_reasons ~w(claude_code_not_found no_pseudo_terminal no_authorization_url no_code finish_timeout replaced
                           code_already_sent)a
  # The sentence of each refusal that needs no detail to be read, whether it comes bare or tagged.
  @refusal_sentences %{
    not_found: "Symphony has no such record.",
    unknown_provider: "Symphony knows no such provider.",
    github_runners_unreadable: "Symphony could not read its GitHub runners.",
    unknown_owner: "Symphony knows no such account or host.",
    unknown_host: "Symphony knows no such host.",
    unknown_driver: "Symphony has no driver for that provider.",
    unknown_domain_provider_account: "Symphony knows no such domain account.",
    invalid_kind: "An account is a host account or a domain account.",
    invalid_credentials: "The credentials must be named fields.",
    invalid_enrolment_token: "That enrolment token isn't valid.",
    enrolment_token_used: "That enrolment token was already used: mint another in Symphony.",
    enrolment_token_expired: "That enrolment token has expired: mint another in Symphony.",
    invalid_agent_url: "Symphony's address for hosts isn't a valid address.",
    invalid_secret_name: "That secret name isn't valid.",
    unknown_secret_kind: "Symphony keeps no such kind of secret.",
    minted_only: "Only Symphony makes enrolment tokens.",
    invalid_services: "The services aren't valid.",
    missing_owner: "Choose what it belongs to.",
    missing_name: "Enter a name.",
    exists: "That already exists.",
    append_only: "That record can't be changed once written.",
    not_yet: "Symphony can't do that yet.",
    unreachable: "The provider could not be reached.",
    unauthorized: "That isn't allowed.",
    no_domain_credential: "The domain's account has no credential.",
    no_pull_credential: "Symphony has no credential to pull the run image.",
    pull_credential_refused: "The registry refused Symphony's credential to pull the run image.",
    not_built: "That build isn't available.",
    unknown_arch: "Symphony has no build for that machine.",
    unknown_platform: "Symphony has no build for that machine.",
    unknown_tree: "Symphony has no build of that version.",
    no_machine: "That host runs on no machine.",
    two_macos_vms: "macOS runs two VMs at once.",
    vm_being_made: "The host VM is being made again: wait for it to report.",
    not_a_machine: "That host isn't a machine.",
    not_a_mac: "Only a Mac has a job VM.",
    makes_no_ticket_vms: "Only a Mac makes ticket VMs.",
    unknown_vm: "This Mac has no such VM.",
    invalid_report: "The host's report isn't valid.",
    invalid_command: "That command isn't valid.",
    invalid_key: "Symphony's key for its saved secrets isn't valid.",
    key_source_crashed: "Symphony couldn't read the key its saved secrets are kept with."
  }
  @enrolment_token_seconds 3_600
  # The longest reason a refusal of a host's runs keeps.
  @start_refusal_max 1_000
  # The most of an ended runner's output a host's report keeps: the agent sends its last lines.
  @runner_output_max 4_000
  # The host agent's systemd unit: it starts after Docker and the network, and again when it stops.
  @agent_unit """
  [Unit]
  Description=Symphony host agent
  After=network-online.target docker.service
  Wants=network-online.target docker.service

  [Service]
  ExecStart=/usr/local/bin/symphony-agent
  Restart=always
  RestartSec=10

  [Install]
  WantedBy=multi-user.target
  """
  # The host agent of a Mac's host VM: a launchd daemon, kept alive, so an update's exit starts it
  # again on the new build.
  @macos_agent_label "com.tonypine.symphony.agent"
  @macos_agent_job """
  <?xml version="1.0" encoding="UTF-8"?>
  <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
  <plist version="1.0">
  <dict>
  \t<key>Label</key>
  \t<string>com.tonypine.symphony.agent</string>
  \t<key>ProgramArguments</key>
  \t<array>
  \t\t<string>/opt/symphony/symphony-agent</string>
  \t</array>
  \t<key>RunAtLoad</key>
  \t<true/>
  \t<key>KeepAlive</key>
  \t<true/>
  \t<key>StandardErrorPath</key>
  \t<string>/var/log/symphony-agent.log</string>
  </dict>
  </plist>
  """
  # Joins the tailnet with the single-use key, then forgets it.
  @tailnet_commands [
    "curl -fsSL https://tailscale.com/install.sh | sh",
    "tailscale up --auth-key=\"$(cat /etc/symphony-agent/tailnet-auth-key)\" && rm -f /etc/symphony-agent/tailnet-auth-key"
  ]
  @report_statuses ~w(live applying failed)
  @machine_fields ~w(vcpu ram_gb disk_gb cpu_percent ram_used_mb disk_used_gb disk_free_gb)
  @vm_platforms ~w(hyperv orbstack none)
  # The kinds of runs a host's agent takes (`capacity.host_kind`), as a repository manifest names them.
  @host_kinds ~w(linux macos)
  # The most characters in the name a person gives a host.
  @host_name_max 40

  # What the host and the domain accounts differ by: their entities, the field naming their provider
  # and the types of their events.
  @host_accounts %{
    account: ProviderAccount,
    provider: Provider,
    field: :provider_id,
    added: "infrastructure.provider_account_added",
    checked: "infrastructure.provider_account_checked"
  }
  @domain_accounts %{
    account: DomainProviderAccount,
    provider: DomainProvider,
    field: :domain_provider_id,
    added: "infrastructure.domain_provider_account_added",
    checked: "infrastructure.domain_provider_account_checked"
  }

  @typedoc "Why no pull credential is handed out: none is set, ghcr refused it, or the secret store can't be read."
  @type pull_refusal :: :no_pull_credential | :pull_credential_refused | {:pull_credential_unreadable, term()}

  @typedoc "A record of one of the module's entities (`SymphonyElixir.Infrastructure.Entity`)."
  @type record :: Entity.record()

  @typedoc "Why a call was refused."
  @type error :: {:error, term()}

  @typedoc """
  A minted enrolment token: the token, answered once, its secret's id, its expiry and the cloud-init
  user-data that carries it to a Linux machine (`enrolment_user_data/2`). A Windows machine pairs
  with a code instead (`mint_pairing_code/1`).
  """
  @type enrolment_token :: %{
          token: String.t(),
          secret_id: String.t(),
          expires_at: String.t(),
          user_data: String.t(),
          agent_url: String.t(),
          ca_pem: String.t() | nil
        }

  @typedoc """
  What cloud-init, or a macOS guest's script, carries besides the token: the agent channel's address,
  when a network account exists, the single-use key the machine joins the tailnet with, for a
  macOS guest, the public half of the key a person's SSH sessions open with
  (`SymphonyElixir.Infrastructure.OperatorKey`), and the name the guest takes (`computer_name`).
  """
  @type enrolment :: %{
          :agent_url => String.t(),
          :tailnet_auth_key => String.t() | nil,
          optional(:ca_pem) => String.t() | nil,
          optional(:operator_public_key) => String.t() | nil,
          optional(:computer_name) => String.t() | nil
        }

  @typedoc """
  An environment with its current revision (nil before its first save), its host, its deploys, oldest first, the one that is live (an
  adopted app too) and the last one a person started, each nil for none.
  """
  @type environment_view :: %{
          environment: record(),
          revision: record() | nil,
          host: record() | nil,
          deploys: [record()],
          live: record() | nil,
          deploy: record() | nil,
          adoption: String.t() | nil,
          move: EnvironmentMove.view() | nil,
          memory_mb: non_neg_integer()
        }

  # Providers

  @doc "The host providers (Magalu Cloud, Locaweb Cloud, Owned, ...), oldest first."
  @spec list_providers() :: [record()] | error()
  def list_providers, do: Store.read(fn -> Store.all(Provider) end)

  @doc "The domain providers (Cloudflare, ...), oldest first."
  @spec list_domain_providers() :: [record()] | error()
  def list_domain_providers, do: Store.read(fn -> Store.all(DomainProvider) end)

  # Accounts

  @doc "The accounts at host providers, oldest first."
  @spec list_provider_accounts() :: [record()] | error()
  def list_provider_accounts, do: Store.read(fn -> Store.all(ProviderAccount) end)

  @doc "The accounts at domain providers, oldest first."
  @spec list_domain_provider_accounts() :: [record()] | error()
  def list_domain_provider_accounts, do: Store.read(fn -> Store.all(DomainProviderAccount) end)

  @doc """
  Adds an account at the host provider `provider_id`: `attrs` holds its `name`, its
  `default_region` and its `credentials`, one value for each of the provider's credential fields
  and none other. The provider's driver checks the credentials first; the account is kept either
  way, with the result (`credential_check`: `ok` or `refused`), the reason of a refusal and when
  it was checked, unless `attrs` holds `require_accepted_check: true`: then a refused check answers
  `{:error, {:credential_refused, reason}}` and nothing is written. The credentials go to the
  secret store as one `provider_credential` secret; the account keeps its id.
  """
  @spec add_provider_account(String.t(), map()) :: {:ok, record()} | error()
  def add_provider_account(provider_id, attrs) when is_binary(provider_id) and is_map(attrs) do
    add_account(@host_accounts, provider_id, attrs)
  end

  @doc """
  Removes a host provider account and its credential. Refused while a host lives under it, as
  `{:account_in_use, names}` naming the hosts (`refusal_message/1` says it in a sentence).
  """
  @spec remove_provider_account(String.t()) :: {:ok, record()} | error()
  def remove_provider_account(account_id) when is_binary(account_id) do
    remove_account(ProviderAccount, :provider_id, account_id, "infrastructure.provider_account_removed", fn ->
      Store.where(Host, :provider_account_id, account_id)
    end)
  end

  @doc """
  Adds an account at the domain provider `domain_provider_id`: `attrs` holds its `name`, its
  `credentials` (checked and kept as `add_provider_account/2` does) and the `zones` it sees, which
  give way to the zones the check sees when it passes.
  """
  @spec add_domain_provider_account(String.t(), map()) :: {:ok, record()} | error()
  def add_domain_provider_account(domain_provider_id, attrs) when is_binary(domain_provider_id) and is_map(attrs) do
    attrs = Map.put(attrs, :zones, attr(attrs, :zones) || [])
    add_account(@domain_accounts, domain_provider_id, attrs)
  end

  @doc """
  Removes a domain provider account and its credential. Refused while an environment's current
  revision names it, as `{:account_in_use, names}` naming each environment by its repository and name.
  """
  @spec remove_domain_provider_account(String.t()) :: {:ok, record()} | error()
  def remove_domain_provider_account(account_id) when is_binary(account_id) do
    remove_account(DomainProviderAccount, :domain_provider_id, account_id, "infrastructure.domain_provider_account_removed", fn ->
      Environment |> Store.all() |> Enum.filter(&addressed_through?(&1, account_id))
    end)
  end

  # Whether the environment is saved with an address in a domain of the account.
  defp addressed_through?(environment, account_id) do
    revision = environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)
    addresses = (revision && revision.addresses) || %{}
    Enum.any?(addresses, fn {_web_app, address} -> address["domain_provider_account_id"] == account_id end)
  end

  @doc """
  Checks a host provider account's credential again with its provider's driver, and answers the
  account with the result (`credential_check`: `ok` or `refused`), the reason of a refusal
  (`credential_check_reason`, "The API key was refused (401).") and when it was checked
  (`credential_checked_at`). A provider that cannot be reached is a refusal, never a crash.
  """
  @spec check_provider_account(String.t()) :: {:ok, record()} | error()
  def check_provider_account(account_id) when is_binary(account_id), do: check_account(@host_accounts, account_id)

  @doc """
  Checks a domain provider account's credential again, as `check_provider_account/1` does; an
  account whose check passes also gets the `zones` it sees.
  """
  @spec check_domain_provider_account(String.t()) :: {:ok, record()} | error()
  def check_domain_provider_account(account_id) when is_binary(account_id), do: check_account(@domain_accounts, account_id)

  # Hosts

  @doc "Every host, oldest first."
  @spec list_hosts() :: [record()] | error()
  def list_hosts, do: Store.read(fn -> Store.all(Host) end)

  @doc "The sites live on `host`: each one's `name`, the memory it is given and how much its data held when its host last measured it."
  @spec sites_on_host(map()) :: [%{String.t() => String.t() | non_neg_integer() | nil}] | error()
  def sites_on_host(%{id: host_id} = host) do
    Store.read(fn ->
      for environment <- Store.where(Environment, :host_id, host_id), deploy = Deploys.live(environment.id), deploy != nil do
        data = (Map.get(environment, :adopted_data) || %{})["project"] || Compose.project_name(environment.repository_id, environment.name)

        %{
          "name" => "#{environment.repository_id} #{environment.name}",
          "memory_mb" => HostMemory.deployed_mb(deploy.plan, environment),
          "data_bytes" => get_in(Map.get(host, :last_report) || %{}, ["data_bytes", data])
        }
      end
    end)
  end

  @doc "The repositories with an environment on `host_id`, sorted: a host itself knows none."
  @spec repositories_on_host(String.t()) :: [String.t()] | error()
  def repositories_on_host(host_id) when is_binary(host_id), do: Store.read(fn -> host_repositories(host_id) end)

  @doc "The hosts the environments of `repository_id` run on, oldest first: no other host."
  @spec hosts_for_repository(String.t()) :: [record()] | error()
  def hosts_for_repository(repository_id) when is_binary(repository_id) do
    Store.read(fn ->
      used = Environment |> Store.where(:repository_id, repository_id) |> MapSet.new(& &1.host_id)
      Host |> Store.all() |> Enum.filter(&MapSet.member?(used, &1.id))
    end)
  end

  @doc """
  The host VM of machine `machine_id` (`SymphonyElixir.Infrastructure.HostVm`), made the first time,
  with the cloud-init user-data its disk boots with to enrol as it. `opts`: `agent_url`, as
  `mint_enrolment_token/2` takes it; `making` and `step_id`, what the machine's agent is about to do, for
  Symphony's yes to it (`HostVm.enrol/2`): `{:keep_host_vm, sentence}` when the VM it has must stay.
  """
  @spec enrol_host_vm(String.t(), keyword()) ::
          {:ok, %{host: record(), user_data: String.t(), set_up: String.t()}} | error()
  def enrol_host_vm(machine_id, opts \\ []) when is_binary(machine_id), do: HostVm.enrol(machine_id, opts)

  @doc """
  Restarts or recreates host VM `host_id` (`step`, `:restart` or `:recreate`) through its machine,
  as `by` (`symphony` or `director`) asks: recorded on the host and its ledger with `events` (the
  Director's `person.action`, `SymphonyElixir.DirectorMoves.recover_host/3`), then sent to the
  machine's command stream. A recreate of a VM that holds something, or may, is refused with what it
  erases (`{:recreate_erases, erasure}`), unless `confirmed` is that erasure's digest.
  """
  @spec recover_host_vm(String.t(), HostVm.step(), String.t(), [Event.t()], String.t() | nil) :: {:ok, record()} | error()
  def recover_host_vm(host_id, step, by, events \\ [], confirmed \\ nil) when is_binary(host_id),
    do: HostVm.recover(host_id, step, by, now(), events, confirmed)

  @doc """
  Gives machine `machine_id` the host of the VM its earlier pairing made, as a person says it is
  (`SymphonyElixir.Infrastructure.HostVm.attach/3`), with `events` in the same transaction.
  """
  @spec attach_host_vm(String.t(), [Event.t()]) :: {:ok, record()} | error()
  def attach_host_vm(machine_id, events \\ []) when is_binary(machine_id), do: HostVm.attach(machine_id, now(), events)

  @doc """
  Starts replacing host VM `host_id` as `by` asks (`SymphonyElixir.Infrastructure.HostVmReplace.start/5`), with `events` in
  the same transaction, once `confirmed` is the digest of what they were shown.
  """
  @spec replace_host_vm(String.t(), String.t(), [Event.t()], String.t() | nil) :: {:ok, record()} | error()
  def replace_host_vm(host_id, by, events, confirmed) when is_binary(host_id), do: HostVmReplace.start(host_id, by, confirmed, now(), events)

  @doc "What Replace… of `host` asks a person (`SymphonyElixir.Infrastructure.HostVmReplace.offer/1`); nil for none."
  @spec replace_offer(record()) :: HostVmReplace.offer() | nil
  def replace_offer(host) when is_map(host), do: HostVmReplace.offer(host)

  @doc "What a recreate of `host` erases, as a person confirms it; nil for a host nothing recreates (`HostVm.erasure/1`)."
  @spec recreate_erasure(record()) :: HostContents.erasure() | nil
  def recreate_erasure(host) when is_map(host), do: HostVm.erasure(host)

  @doc "What stopping `host` takes offline, as a person confirms it; nil for a host nobody can stop (`HostVm.outage/1`)."
  @spec stop_outage(record()) :: HostContents.erasure() | nil
  def stop_outage(host) when is_map(host), do: HostVm.outage(host)

  @doc """
  Stops host VM `host_id` as `by` (a person's name) asks, for `why`, through its machine: it stays stopped until
  `start_host_vm/3` (`HostVm.stop/6`). `events` go in the same transaction. Refused while a run or a deploy is on it, and
  with `{:stop_takes_offline, outage}` for one that holds more than runs, unless `confirmed` is that outage's digest.
  """
  @spec stop_host_vm(String.t(), String.t(), String.t() | nil, [Event.t()], String.t() | nil) ::
          {:ok, record()} | error()
  def stop_host_vm(host_id, by, why, events \\ [], confirmed \\ nil) when is_binary(host_id) and is_binary(by),
    do: HostVm.stop(host_id, by, why, now(), events, confirmed)

  @doc "What deleting host VM `host` asks a person, or why it can't be deleted now (`HostVm.deletion/1`); nil for a host that is no machine's VM."
  @spec delete_offer(record()) :: HostContents.deletion() | nil
  def delete_offer(host) when is_map(host), do: HostVm.deletion(host)

  @doc """
  Deletes host VM `host_id` for good as `by` (a person's name) asks, through its machine (`HostVm.delete/5`), with `events`
  in the same transaction, once `confirmed` is the digest of what they were shown.
  """
  @spec delete_host_vm(String.t(), String.t(), [Event.t()], String.t() | nil) :: {:ok, record()} | error()
  def delete_host_vm(host_id, by, events, confirmed) when is_binary(host_id) and is_binary(by), do: HostVm.delete(host_id, by, now(), events, confirmed)

  @doc """
  Deletes the VM `name` the Mac `machine_id` made on demand, a ticket's or a repository's job VM, as `by` asks
  (`SymphonyElixir.Infrastructure.MacosVms.delete/6`), with `events` in the same transaction, once `confirmed` is the
  digest of what they were shown.
  """
  @spec delete_macos_vm(String.t(), String.t(), String.t(), [Event.t()], String.t() | nil) :: {:ok, record()} | error()
  def delete_macos_vm(machine_id, name, by, events, confirmed) when is_binary(machine_id) and is_binary(name) and is_binary(by),
    do: MacosVms.delete(machine_id, name, by, now(), events, confirmed)

  @doc "Starts host VM `host_id`, which a person stopped, as `by` asks (`HostVm.start/4`), with `events` in the same transaction."
  @spec start_host_vm(String.t(), String.t(), [Event.t()]) :: {:ok, record()} | error()
  def start_host_vm(host_id, by, events \\ []) when is_binary(host_id) and is_binary(by), do: HostVm.start(host_id, by, now(), events)

  @doc """
  The status a person reads for `host` beside its heartbeat: "Machine offline", "Restart failed",
  "Recreate failed", "Silent after restart", "Restarting host", "Recreating host", "Stopped by " and who,
  "Takes no work: " and what to do about it for a Mac's VM that keeps its Mac from making a job VM,
  "Takes no macOS job: " and why for a Mac that can make no job VM (`SymphonyElixir.Infrastructure.HostVm.status/1`),
  "Agent update failed: " and until when it takes runs on its old build (`AgentUpdate.status/2`), or nil.
  """
  @spec host_status(record()) :: String.t() | nil
  def host_status(host) when is_map(host), do: HostVm.status(host) || AgentUpdate.status(host)

  @doc """
  The system `host` runs: `macos`, `windows` or `linux`, nil while nothing says it. `hosts` is every host there is. Its
  agent's word stands first (`capacity`, then the build it is), then what its VMs say of it: a machine whose VMs are
  Hyper-V's is Windows. A VM that has not reported runs what its machine makes: macOS on a Mac, else Linux.
  """
  @spec host_system(record(), [record()]) :: String.t() | nil
  def host_system(host, hosts) when is_map(host) and is_list(hosts) do
    capacity = (Map.get(host, :last_report) || %{})["capacity"] || %{}

    capacity["host_kind"] || platform_system(capacity["platform"]) || platform_system(Map.get(host, :agent_arch)) ||
      system_beside(host, hosts)
  end

  @doc """
  The system of the VM a run placed on `host` is in (`host_system/2`): on a machine, which gives a run a VM of its own,
  the one its VMs run.
  """
  @spec run_system(record(), [record()]) :: String.t() | nil
  def run_system(%{kind: "machine"} = machine, hosts), do: machine |> host_system(hosts) |> guest_system()
  def run_system(host, hosts), do: host_system(host, hosts)

  defp platform_system("darwin-" <> _processor), do: "macos"
  defp platform_system("windows-" <> _processor), do: "windows"
  defp platform_system("linux-" <> _processor), do: "linux"
  # The agent's builds for Linux are named by their processor alone.
  defp platform_system(processor) when processor in ~w(amd64 arm64), do: "linux"
  defp platform_system(_unsaid), do: nil

  defp system_beside(%{kind: "machine", id: id} = machine, hosts) do
    Enum.find_value([machine | Enum.filter(hosts, &(Map.get(&1, :machine_id) == id))], &hypervisor_system((Map.get(&1, :last_report) || %{})["vm_platform"]))
  end

  defp system_beside(host, hosts) do
    machine = Enum.find(hosts, &(&1.id == Map.get(host, :machine_id)))
    machine && machine |> host_system(hosts) |> guest_system()
  end

  defp hypervisor_system("hyperv"), do: "windows"
  defp hypervisor_system("orbstack"), do: "macos"
  defp hypervisor_system(_none), do: nil

  defp guest_system("windows"), do: "linux"
  defp guest_system(system), do: system

  @doc """
  Gives host `host_id` the name a person chose, as `by` asks, with `events` in the same transaction. The name is what
  people read, and nothing finds a host by it but a person who types it: a VM keeps its own on its machine (`vm_name`).
  Refused, in words (`{:host_name_refused, sentence}`): an empty name, one of more than #{@host_name_max} characters, one
  with a control character, and one another host has, in capitals or not. The name it has already changes nothing.
  """
  @spec rename_host(String.t(), String.t(), String.t(), [Event.t()]) :: {:ok, record()} | error()
  def rename_host(host_id, name, by, events \\ []) when is_binary(host_id) and is_binary(name) and is_binary(by) do
    now = now()
    name = String.trim(name)

    with {:ok, host, _events} <- Store.write(fn -> record_name(Store.get(Host, host_id), host_id, name, by, now, events) end), do: {:ok, host}
  end

  defp record_name(nil, host_id, _name, _by, _now, _events), do: {:error, {:unknown_host, host_id}}
  defp record_name(%{name: name} = host, _host_id, name, _by, _now, _events), do: {:ok, host, []}

  defp record_name(%{name: previous} = host, _host_id, name, by, now, events) do
    with :ok <- usable_host_name(name, host.id) do
      {:ok, host} = Store.update(Host, host.id, %{name: name}, now)
      {:ok, host, events ++ [event("infrastructure.host_renamed", %{host_id: host.id, name: name, previous_name: previous, by: by}, now)]}
    end
  end

  defp usable_host_name(name, host_id) do
    taken = Host |> Store.all() |> Enum.find(&(&1.id != host_id and String.downcase(&1.name) == String.downcase(name)))

    cond do
      name == "" -> {:error, {:host_name_refused, "Enter a name."}}
      String.length(name) > @host_name_max -> {:error, {:host_name_refused, "A name has #{@host_name_max} characters at most."}}
      name =~ ~r/\p{Cc}/u -> {:error, {:host_name_refused, "A name is one line of text."}}
      taken != nil -> {:error, {:host_name_refused, "Another host is called #{taken.name}."}}
      true -> :ok
    end
  end

  @doc "What machine `machine_id` reads of its host VM with each report: nil before it has one."
  @spec host_vm_summary(String.t()) :: map() | nil
  def host_vm_summary(machine_id) when is_binary(machine_id), do: HostVm.summary(machine_id)

  @doc "What machine `machine_id`'s agent reads of every host VM it holds, with each report (`HostVm.views/1`)."
  @spec host_vm_views(String.t()) :: [map()]
  def host_vm_views(machine_id) when is_binary(machine_id), do: HostVm.views(machine_id)

  @doc """
  Host `host_id`'s name as a person reads it: its own, then its machine's in parentheses for a host
  VM (`symphony-host (tonypine-m2)`); nil for a host Symphony does not know.
  """
  @spec host_name(String.t()) :: String.t() | nil
  def host_name(host_id) when is_binary(host_id) do
    Store.read(fn -> host_name_with_machine(Store.get(Host, host_id)) end)
  end

  defp host_name_with_machine(%{name: name, machine_id: machine_id}) when is_binary(name) and is_binary(machine_id) do
    case Store.get(Host, machine_id) do
      %{name: machine} when is_binary(machine) -> "#{name} (#{machine})"
      _machine -> name
    end
  end

  defp host_name_with_machine(%{name: name}) when is_binary(name), do: name
  defp host_name_with_machine(_host), do: nil

  @doc """
  Records that `person` opens a session on the host named `host` to run `command` (nil: an interactive
  one). On a macOS host VM it answers how to reach it over SSH; on a Linux host the command starts, for
  `time_limit_seconds` at most (nil: the usual limit), and its streams go through Symphony
  (`SymphonyElixir.Infrastructure.OperatorSession`). `{:operator_session_refused, sentence}` when it can't be.
  """
  @spec start_operator_session(String.t(), String.t() | nil, String.t(), pos_integer() | nil) ::
          {:ok, OperatorSession.connection() | OperatorSession.carried()} | error()
  def start_operator_session(host, command, person, time_limit_seconds \\ nil),
    do: OperatorSession.start(host, command, person, now(), time_limit_seconds)

  @doc """
  Says the person's end of a session ended, with the exit status it saw: recorded as the session's end,
  unless Symphony carries the command, whose own end is recorded (a command still going is stopped).
  """
  @spec finish_operator_session(String.t(), non_neg_integer()) :: :ok | error()
  def finish_operator_session(session_id, exit_status) do
    case HostCommand.interrupt(session_id) do
      :not_found -> OperatorSession.finish(session_id, exit_status, now())
      # Busy: taken as soon as it can be.
      _carried -> :ok
    end
  end

  @doc "Every SSH session a person opened on a host VM, the latest first."
  @spec list_operator_sessions() :: [OperatorSession.session()]
  def list_operator_sessions, do: OperatorSession.list()

  @doc "Creates a host at a provider through its driver: not yet."
  @spec create_host(String.t(), map()) :: error()
  def create_host(_account_id, _attrs), do: {:error, :not_yet}

  @doc """
  The host whose agent holds `credential` (`agc_<id>.<random>`, answered once by `enrol_host/2`):
  found by the credential's id, matched by its SHA-256. Anything else is `:unauthorized`.
  """
  @spec authenticate_agent(String.t()) :: {:ok, record()} | {:error, :unauthorized}
  def authenticate_agent(credential) when is_binary(credential) do
    with [credential_id, _random] <- String.split(credential, ".", parts: 2),
         %{agent_credential_hash: stored} = host when is_binary(stored) <- Store.read(fn -> credential_host(credential_id) end),
         true <- Plug.Crypto.secure_compare(stored, hash(credential)) do
      {:ok, host}
    else
      _refused -> {:error, :unauthorized}
    end
  end

  @doc """
  Records what a host's agent reported on one loop: its `status` (`live`, `applying`, `failed`),
  the `host_manifest_id` it applied, each service's state (`services`, `<project>/<service>` to
  `healthy`, `running`, `unhealthy`, `finished` for a one-shot that ended with 0...), the `machine` (#{Enum.join(@machine_fields, ", ")}, and `vm_platform`: #{Enum.join(@vm_platforms, ", ")}), the
  run slots it has (`capacity`: `host_kind` `linux` or `macos`, `slots_total`, `slots_used`, the
  `capabilities` it offers runs, such as `node` with its version, the `platform` its sandboxes run,
  which picks the runner a run on it gets, and the `run_images` it holds, whose runs need no image
  pull), the
  `error` when it failed, its `agent_version`, the SHA-256 of its agent's program (`agent_digest`)
  and the architecture it was built for (`agent_arch`, as `GET /agent/binary/:arch` names them),
  and when its agent started (`agent_started_at`). A
  machine's report also carries its host VMs (`host_vms`, or the one `host_vm` of an agent from before several:
  `SymphonyElixir.Infrastructure.HostVmReports`). A host with sandboxes reports the runs it holds (`runs`: each one's `run_id`, whether
  its run.start is still `starting`, and for each sandbox's latest started run whether its
  `runner_gone`, with how the runner ended when the host saw it end: `runner_end`, its exit
  `status` and the end of its `output`, `host_restarted` when the host's own restart ended it, or `out_of_memory_mb`, what it used
  when it was stopped for memory, with the `guaranteed_memory_mb` it had), which ends a run whose runner is gone, or that the host
  does not have, as lost, with that end as why (`SymphonyElixir.RemoteRuns.RunnerLoss`). Each sandbox it lists
  (`capacity.sandboxes`) is decided again: one of a ticket that ended, or whose removal was decided, is removed
  (`SymphonyElixir.RemoteRuns.SandboxRemoval`). It also
  reports the QA passes it ended for a runner that is gone and whose app still runs, was not checked or is
  gone since (`unclosed_passes`), told on their tickets and in the host's status
  (`SymphonyElixir.RemoteRuns.UnclosedPasses`). After reports that got no answer it says how many, since when and why
  (`missed_reports`), which is logged and, when Symphony found the host silent meanwhile, kept with its hearing it again.

  Every report is a heartbeat: the host's `last_reported_at` and `last_report` (the machine, the
  services and the status, what Settings › Infrastructure shows, the capacity a valid one
  reported, which places remote runs: `SymphonyElixir.RemoteRuns.Placement`, the runs it
  reported, which Symphony's startup reads again, and when its agent started, which ends a refusal
  of its runs: `run_start_refusal/1`). A report that changes the status,
  the services, the manifest or the error is also a `host_reports` row and an
  `infrastructure.host_reported` event, and settles the environments of its manifest: `live` sets
  each one's `applied_revision_id` to the revision the manifest carries, `failed` marks it failed
  with the error as its `cause`.

  An agent on another build than the one Symphony serves is updated once its host has no run going
  (`SymphonyElixir.Infrastructure.AgentUpdate`).

  A host VM's report from an agent started after its recovery step ends the recovery; a machine's
  report records a step its agent could not carry out (a VM's `last_command`) and decides each of its host
  VMs' recovery (`SymphonyElixir.Infrastructure.HostVm`).

  `credential_id` is the id of the agent credential the report came with: a host that enrolled again
  since holds another, and the old agent's report is refused (`:unauthorized`).
  """
  @spec report_host(String.t(), map(), String.t() | nil) :: {:ok, record()} | error()
  def report_host(host_id, report, credential_id \\ nil) when is_binary(host_id) and is_map(report) do
    now = now()

    with {:ok, report} <- read_report(report, now),
         before = Store.read(fn -> Store.get(Host, host_id) end),
         {:ok, host} <- fn -> record_report(host_id, report, credential_id, now) end |> Store.write() |> drop_events() do
      if Map.get(host, :kind) == "machine", do: HostVm.after_machine_report(host.id, report.host_vm_entries, now)
      UnclosedPasses.tell(host)
      RunnerLoss.after_host_report(host, report.runs, now)
      :ok = SandboxRemoval.after_host_report(host, now)
      :ok = notify_setup_steps(report.runs)
      :ok = GitHubRunners.after_report(host.id, report.github_runners)
      :ok = AgentUpdate.after_report(host.id, now)
      :ok = Deploys.after_report(host.id, report.deploys)
      :ok = EnvironmentMove.after_report(host.id)
      :ok = HostVmReplace.after_report(host, now)
      if Places.freed?(before, host), do: Orchestrator.place_freed()
      :ok = VmUsage.after_report(host, report.usage_minutes, report.vm_diagnostics, now)
      {:ok, host}
    end
  end

  @doc """
  Records each host (a machine included) silent past Placement's window at `now`
  (`SymphonyElixir.RemoteRuns.Placement.silent_after_seconds/0`) that was not yet: its `silent_at`
  and an `infrastructure.host_silent` event, once per silence, with which of a machine's host VMs still report; its next report clears it. Its usage warnings end
  with it (`VmUsage.host_silent/2`): no minute comes that would end one. A host
  that never reported is not silent: it has not started. Runs at each poll
  (`SymphonyElixir.RemoteRuns.RunnerLoss.start_poll_check/0`).
  """
  @spec record_silent_hosts(DateTime.t()) :: :ok | error()
  def record_silent_hosts(%DateTime{} = now) do
    write_silences = fn ->
      events =
        for %{last_reported_at: reported_at} = host <- Store.all(Host),
            is_binary(reported_at),
            Map.get(host, :silent_at) == nil,
            silent_past_window?(reported_at, now) do
          {:ok, _host} = Store.update(Host, host.id, %{silent_at: DateTime.to_iso8601(now)}, now)
          [silent_event(host, now) | VmUsage.host_silent(host.id, now)]
        end

      {:ok, :ok, List.flatten(events)}
    end

    with {:ok, :ok} <- write_silences |> Store.write() |> drop_events(), do: :ok
  end

  defp silent_event(%{id: host_id, last_reported_at: reported_at} = host, now) do
    reporting_vms = reporting_vms(host, now)
    Logger.warning("host_silent host_id=#{host_id} last_reported_at=#{reported_at} reporting_vms=#{inspect(reporting_vms)}")
    payload = %{host_id: host_id, last_reported_at: reported_at}
    event("infrastructure.host_silent", if(reporting_vms == [], do: payload, else: Map.put(payload, :reporting_vms, reporting_vms)), now)
  end

  # The names of a silent machine's host VMs that report: with one, the machine is on and reaches Symphony, and only its
  # agent does not.
  defp reporting_vms(%{kind: "machine", id: machine_id}, now) do
    for %{machine_id: ^machine_id, name: name, last_reported_at: reported_at} when is_binary(reported_at) <- Store.all(Host), not silent_past_window?(reported_at, now), do: name
  end

  defp reporting_vms(_host, _now), do: []

  # A host's last_reported_at is the time Symphony itself wrote, as Placement reads it.
  defp silent_past_window?(reported_at, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(reported_at)
    DateTime.diff(now, at) > Placement.silent_after_seconds()
  end

  @doc """
  Mints an enrolment token for `owner_id`: a provider account (the host that enrols is new, under
  it) or a host (the host that enrols is that one). The token is single use and expires in an hour;
  its value is kept in the secret store and answered here once, with its expiry and the user-data a
  machine boots with to enrol (`enrolment_user_data/2`).

  `opts`' `platform` `macos` answers a macOS host VM's provisioning script
  (`macos_enrolment_script/2`) in place of cloud-init's user-data: a Mac's host VM has no cloud-init. `valid_seconds` is
  how long the token is valid in place of an hour.

  The user-data names the agent channel's address: `opts`' `agent_url` (a home-network address, say),
  else the tailnet's (`SymphonyElixir.Infrastructure.AgentUrl.resolve/1`); with neither, the mint is
  refused (`:no_agent_url`). When the address is Symphony's own HTTPS listener's
  (`SymphonyElixir.Infrastructure.HostsListener`), the answer carries its authority's certificate
  (`ca_pem`, nil for any other address), which the user-data writes beside the address. The answer
  names the address too (`agent_url`), for an installer that writes the agent's files itself. When a network account exists, its driver mints the key the machine
  joins the tailnet with, valid as long as the token; a refused key refuses the mint.
  """
  @spec mint_enrolment_token(String.t(), keyword()) :: {:ok, enrolment_token()} | error()
  def mint_enrolment_token(owner_id, opts \\ []) when is_binary(owner_id) and is_list(opts) do
    now = now()
    valid_seconds = Keyword.get(opts, :valid_seconds, @enrolment_token_seconds)
    expires_at = now |> DateTime.add(valid_seconds) |> DateTime.to_iso8601()
    secret_id = Entity.new_id("sec", now)
    value = random()

    secret = Entity.new(Secret, %{id: secret_id, kind: "enrolment_token", owner_id: owner_id, expires_at: expires_at}, now)
    minted = event("infrastructure.enrolment_token_minted", %{secret_id: secret_id, owner_id: owner_id, expires_at: expires_at}, now)

    with :ok <- Store.read(fn -> token_owner(owner_id) end),
         {:ok, agent_url} <- agent_url(Keyword.get(opts, :agent_url)),
         {:ok, operator_public_key} <- operator_public_key(Keyword.get(opts, :platform)),
         {:ok, tailnet_auth_key} <- tailnet_auth_key(valid_seconds),
         {:ok, :ok} <- with_value(secret_id, value, fn -> insert_with_events(Secret, secret, :ok, [minted]) end) do
      token = secret_id <> "." <> value
      ca_pem = HostsListener.ca_pem_for(agent_url)
      enrolment = %{agent_url: agent_url, tailnet_auth_key: tailnet_auth_key, ca_pem: ca_pem}
      enrolment = Map.merge(enrolment, %{operator_public_key: operator_public_key, computer_name: Store.read(fn -> computer_name(owner_id) end)})

      user_data =
        if Keyword.get(opts, :platform) == "macos",
          do: macos_enrolment_script(token, enrolment),
          else: enrolment_user_data(token, enrolment)

      minted = %{token: token, secret_id: secret_id, expires_at: expires_at, user_data: user_data}
      {:ok, Map.merge(minted, %{agent_url: agent_url, ca_pem: ca_pem})}
    end
  end

  # The name the guest takes: its VM's on the machine, never the one a person gave the host; nil for a new host under an
  # account.
  defp computer_name(owner_id) do
    host = Store.get(Host, owner_id)
    host && HostVmReports.name_of(host)
  end

  # Made the first time a macOS host VM is provisioned; a Linux one has no such access.
  defp operator_public_key("macos"), do: OperatorKey.ensure_public_key()
  defp operator_public_key(_platform), do: {:ok, nil}

  @doc """
  Mints a pairing code under `owner_id` (Owned's account), for a machine that joins from the
  onboarding page (`/join`): `XXXX-XXXX`, valid 10 minutes and once
  (`SymphonyElixir.Infrastructure.Pairing`), answered here once with its expiry.
  """
  @spec mint_pairing_code(String.t()) :: {:ok, %{code: String.t(), expires_at: String.t()}} | error()
  def mint_pairing_code(owner_id) when is_binary(owner_id), do: Pairing.mint(owner_id)

  @doc """
  Trades a pairing code a machine's agent posted from `address` for the machine's enrolment: the
  machine (named and described by `machine_facts`) and its agent's credential, answered once
  (`SymphonyElixir.Infrastructure.Pairing.redeem/4`).
  """
  @spec pair_machine(String.t(), map(), String.t()) ::
          {:ok, %{credential: String.t(), machine_id: String.t()}} | error()
  def pair_machine(code, machine_facts, address) when is_binary(code) and is_map(machine_facts) and is_binary(address),
    do: Pairing.redeem(code, machine_facts, address)

  @doc """
  Enrols a machine under `owner_id` (a provider account) without a token, once its pairing code was
  spent (`SymphonyElixir.Infrastructure.Pairing`): a host of kind `machine` named `attrs`' `name`,
  holding the `cpu_cores`, `memory_gb` and `disk_free_gb` it paired with as its first figures (its
  host VM's settings are chosen from them), and its agent's credential, answered here once.
  `attrs`' `created_by` `symphony` marks a machine Symphony enrolled itself (the Mac it runs on:
  `SymphonyElixir.Infrastructure.ThisMac`); a paired one is a person's. Such a machine names its
  hardware (`machine_identity`, the Mac's hardware UUID): when Symphony already enrolled a machine of
  that identity, that machine gets a new credential (the old one stops authenticating), keeps the name it has,
  which is a person's to change (`rename_host/4`), and no second machine is made
  (`infrastructure.machine_credential_reissued`).
  """
  @spec enrol_machine(String.t(), map()) :: {:ok, %{host: record(), agent_credential: String.t()}} | error()
  def enrol_machine(owner_id, attrs) when is_binary(owner_id) and is_map(attrs) do
    now = now()
    credential_id = Entity.new_id("agc", now)
    credential = credential_id <> "." <> random()
    enrolment = %{credential_id: credential_id, hash: hash(credential)}

    with {:ok, host, _events} <- Store.write(fn -> enrolled_machine(owner_id, enrolment, attrs, now) end) do
      {:ok, %{host: host, agent_credential: credential}}
    end
  end

  defp enrolled_machine(owner_id, enrolment, attrs, now) do
    case symphonys_machine(attr(attrs, :created_by), attr(attrs, :machine_identity)) do
      nil -> paired_machine(owner_id, enrolment, attrs, now)
      machine -> reissued_credential(machine, enrolment, now)
    end
  end

  # The machine Symphony enrolled for the hardware `identity`, if any.
  defp symphonys_machine("symphony", identity) when is_binary(identity) and identity != "" do
    Host
    |> Store.where(:machine_identity, identity)
    |> Enum.find(&(&1.kind == "machine" and &1.created_by == "symphony"))
  end

  defp symphonys_machine(_created_by, _identity), do: nil

  defp reissued_credential(machine, enrolment, now) do
    {:ok, host} = Store.update(Host, machine.id, %{agent_credential_id: enrolment.credential_id, agent_credential_hash: enrolment.hash}, now)
    {:ok, host, [event("infrastructure.machine_credential_reissued", %{host_id: host.id, name: host.name}, now)]}
  end

  defp paired_machine(owner_id, enrolment, attrs, now) do
    figures = %{"vcpu" => attr(attrs, :cpu_cores), "ram_gb" => attr(attrs, :memory_gb), "disk_free_gb" => attr(attrs, :disk_free_gb)}

    with %{} = account <- Store.get(ProviderAccount, owner_id) || {:error, {:unknown_owner, owner_id}},
         {:ok, name} <- name(attrs) do
      fields = %{
        name: name,
        kind: "machine",
        provider_account_id: account.id,
        created_by: if(attr(attrs, :created_by) == "symphony", do: "symphony", else: "person"),
        machine_identity: if(attr(attrs, :created_by) == "symphony", do: attr(attrs, :machine_identity)),
        ingress_mode: "tunnel",
        enrolled_at: DateTime.to_iso8601(now),
        agent_credential_id: enrolment.credential_id,
        agent_credential_hash: enrolment.hash,
        agent_version: attr(attrs, :agent_version),
        last_report: machine_figures(figures)
      }

      host = Entity.new(Host, fields, now)
      :ok = Store.insert(Host, host)
      {:ok, host, [event("infrastructure.machine_paired", %{host_id: host.id, provider_account_id: account.id, name: name}, now)]}
    end
  end

  @doc """
  Changes the settings of a host VM (`host_id`: the VM, or a machine for its only one) to `settings`
  (`cpu_cores`, `memory_gb`, `disk_gb`), as `by` asks: `mac_app` (Settings › Infrastructure) or
  `machine_page` (the agent's page on the machine). The one write path for both: the wanted settings
  and a `person.action` (`change_host_vm_settings`, with `by`) in one transaction, then the VM drains
  and they are applied once it holds no run (`SymphonyElixir.Infrastructure.HostVm.change_size/5`).
  """
  @spec change_host_vm_settings(String.t(), map(), String.t()) :: {:ok, record()} | error()
  def change_host_vm_settings(host_id, settings, by) when is_binary(host_id) and is_map(settings) and by in ["mac_app", "machine_page"] do
    {repo_key, stream_id} = TicketEvents.stream(:infrastructure)
    payload = Map.merge(%{action: "change_host_vm_settings", host_id: host_id, by: by}, settings_fields(settings))
    {:ok, action} = TicketEvents.build(repo_key, stream_id, "person.action", payload, actor: {:person, "the Director"})
    HostVm.change_size(host_id, settings, by, now(), [action])
  end

  @doc """
  Adds a VM to machine `machine_id` (`SymphonyElixir.Infrastructure.HostVm.create/4`): `wanted`'s `name`, `size` and
  `limits`, with `events` in the same transaction.
  """
  @spec create_vm(String.t(), HostVm.wanted_vm(), [Event.t()]) :: {:ok, record()} | error()
  def create_vm(machine_id, %{name: _name, size: _size, limits: _limits} = wanted, events \\ []) when is_binary(machine_id),
    do: HostVm.create(machine_id, wanted, now(), events)

  @doc "What a person is offered for one more VM on `machine` (`SymphonyElixir.Infrastructure.HostVm.new_vm/1`)."
  @spec new_vm(record()) :: map() | nil
  def new_vm(machine) when is_map(machine), do: HostVm.new_vm(machine)

  @doc """
  Changes how much work host `host_id` takes at once to `limits` (`SymphonyElixir.Infrastructure.VmLimits`'s names; any
  left out stays), with a `person.action` (`change_host_limits`) in the same transaction. It holds at once
  (`SymphonyElixir.Infrastructure.HostVm.change_limits/4`).
  """
  @spec change_host_limits(String.t(), map()) :: {:ok, record()} | error()
  def change_host_limits(host_id, limits) when is_binary(host_id) and is_map(limits) do
    {repo_key, stream_id} = TicketEvents.stream(:infrastructure)
    {:ok, action} = TicketEvents.build(repo_key, stream_id, "person.action", %{action: "change_host_limits", host_id: host_id}, actor: {:person, "the Director"})
    HostVm.change_limits(host_id, limits, now(), [action])
  end

  @doc """
  Changes what the Mac `host_id`'s job VM is made with to `settings` (`SymphonyElixir.Infrastructure.JobVmSettings`'s names; any
  left out stays), with a `person.action` (`change_job_vm`) in the same transaction. `slots` holds at once; cores and memory hold
  from the next job VM the Mac makes.
  Refused: a host that is no Mac (`:not_a_mac`), and settings that do not fit (`{:invalid_settings, reasons}`).
  """
  @spec change_job_vm(String.t(), map()) :: {:ok, record()} | error()
  def change_job_vm(host_id, settings) when is_binary(host_id) and is_map(settings) do
    now = now()
    with {:ok, host, _events} <- Store.write(fn -> record_job_vm(Store.get(Host, host_id), host_id, settings, now) end), do: {:ok, host}
  end

  defp record_job_vm(nil, host_id, _settings, _now), do: {:error, {:unknown_host, host_id}}

  defp record_job_vm(%{kind: "machine", agent_arch: "darwin-" <> _processor} = host, _host_id, settings, now) do
    case JobVmSettings.change(JobVmSettings.of(host), settings) do
      {:ok, wanted} ->
        fields = JobVmSettings.to_map(wanted)
        {:ok, host} = Store.update(Host, host.id, %{job_vm: fields}, now)
        {repo_key, stream_id} = TicketEvents.stream(:infrastructure)
        {:ok, action} = TicketEvents.build(repo_key, stream_id, "person.action", %{action: "change_job_vm", host_id: host.id}, actor: {:person, "the Director"}, at: now)
        payload = %{host_id: host.id, cpu: wanted.cpu, memory_mb: wanted.memory_mb, slots: wanted.slots}
        {:ok, changed} = TicketEvents.build(repo_key, stream_id, "infrastructure.job_vm_changed", payload, at: now)
        {:ok, host, [action, changed]}

      {:error, reasons} ->
        {:error, {:invalid_settings, reasons}}
    end
  end

  defp record_job_vm(_no_mac, _host_id, _settings, _now), do: {:error, :not_a_mac}

  @doc """
  Changes what the Mac `host_id`'s ticket VMs are made with to `settings` (`SymphonyElixir.Infrastructure.TicketVmSettings`'s
  names; any left out stays), with a `person.action` (`change_ticket_vm`) in the same transaction: from the next ticket VM the
  Mac makes. Refused: a host that is no Mac (`:makes_no_ticket_vms`), a Mac that has not said what it has
  (`:no_machine_facts`), one whose agent is from before these settings (`{:agent_updating, name}`), and settings that do not
  fit it (`{:invalid_settings, reasons}`).
  """
  @spec change_ticket_vm(String.t(), map()) :: {:ok, record()} | error()
  def change_ticket_vm(host_id, settings) when is_binary(host_id) and is_map(settings) do
    now = now()
    with {:ok, host, _events} <- Store.write(fn -> record_ticket_vm(Store.get(Host, host_id), host_id, settings, now) end), do: {:ok, host}
  end

  defp record_ticket_vm(nil, host_id, _settings, _now), do: {:error, {:unknown_host, host_id}}

  defp record_ticket_vm(%{kind: "machine", agent_arch: "darwin-" <> _processor} = host, _host_id, settings, now) do
    with %{} = mac <- TicketVmSettings.mac(host) || {:error, :no_machine_facts},
         true <- HostVmReports.deletes_vms?(host) || {:error, {:agent_updating, host.name}},
         {:ok, wanted} <- TicketVmSettings.change(TicketVmSettings.of(host), settings, mac, most_tickets_at_once(host)) do
      {:ok, host} = Store.update(Host, host.id, %{ticket_vm: TicketVmSettings.to_map(wanted)}, now)
      {repo_key, stream_id} = TicketEvents.stream(:infrastructure)
      {:ok, action} = TicketEvents.build(repo_key, stream_id, "person.action", %{action: "change_ticket_vm", host_id: host.id}, actor: {:person, "the Director"}, at: now)
      {:ok, host, [action, event("infrastructure.ticket_vm_changed", %{host_id: host.id, cpu: wanted.cpu, memory_mb: wanted.memory_mb}, now)]}
    else
      {:error, reasons} when is_list(reasons) -> {:error, {:invalid_settings, reasons}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_ticket_vm(_no_mac, _host_id, _settings, _now), do: {:error, :makes_no_ticket_vms}

  # A Mac that has not said yet that it takes runs has no limits: it may take as many as a Mac can.
  defp most_tickets_at_once(host), do: with(nil <- VmLimits.of(host), do: %{tickets: TicketVmSettings.most_at_once()}).tickets

  @doc """
  What the Mac `host_id`'s ticket VMs are made with (`SymphonyElixir.Infrastructure.TicketVmSettings.of/1`); nil for a host that
  is no Mac, one that has not said what it has, and one whose agent is from before these settings and makes them as it
  sees fit: the agent that takes them is the first that deletes VMs (`HostVmReports.deletes_vms?/1`).
  """
  @spec ticket_vm_settings(String.t()) :: %{String.t() => pos_integer()} | nil
  def ticket_vm_settings(host_id) when is_binary(host_id) do
    with %{kind: "machine", agent_arch: "darwin-" <> _processor} = host <- Store.read(fn -> Store.get(Host, host_id) end),
         true <- HostVmReports.deletes_vms?(host),
         %TicketVmSettings{} = settings <- TicketVmSettings.of(host) do
      TicketVmSettings.to_map(settings)
    else
      _no_mac_or_an_earlier_agent -> nil
    end
  end

  @doc "What the Mac `host_id`'s job VM is made with (`SymphonyElixir.Infrastructure.JobVmSettings.of/1`); nil for a host that is no Mac."
  @spec job_vm_settings(String.t()) :: %{String.t() => pos_integer()} | nil
  def job_vm_settings(host_id) when is_binary(host_id) do
    case Store.read(fn -> Store.get(Host, host_id) end) do
      %{kind: "machine", agent_arch: "darwin-" <> _processor} = host -> host |> JobVmSettings.of() |> JobVmSettings.to_map()
      _no_mac -> nil
    end
  end

  @doc "The limits a person set on host `host_id`'s work (`SymphonyElixir.Infrastructure.VmLimits.read/1`); nil for none."
  @spec host_vm_limits(String.t()) :: VmLimits.t() | nil
  def host_vm_limits(host_id) when is_binary(host_id), do: VmLimits.read(Store.read(fn -> Store.get(Host, host_id) end))

  @doc "The limits host `host_id` works by, as its agent is sent them (`SymphonyElixir.Infrastructure.HostMemory.limits_for_agent/1`); nil for none."
  @spec host_limits_for_agent(String.t()) :: %{String.t() => non_neg_integer()} | nil
  def host_limits_for_agent(host_id) when is_binary(host_id), do: Store.read(fn -> HostMemory.limits_for_agent(Store.get(Host, host_id)) end)

  @doc """
  What a ticket's sandbox on host `host_id` may use: `cpus`, every core the host's agent reported, and `memory_mb`, the
  room the host has for its tickets' sandboxes (`SymphonyElixir.Infrastructure.HostMemory.sandboxes_room_mb/3`). Each
  is nil while it is not known: before the agent's report, and for the memory on a host no person set limits on.
  """
  @spec host_sandbox_room(String.t()) :: %{cpus: pos_integer() | nil, memory_mb: non_neg_integer() | nil}
  def host_sandbox_room(host_id) when is_binary(host_id) do
    Store.read(fn ->
      host = Store.get(Host, host_id)
      limits = VmLimits.read(host)
      memory_mb = limits && HostMemory.sandboxes_room_mb(host, limits, HostMemory.promises(host_id))
      %{cpus: reported_cpus(host), memory_mb: memory_mb}
    end)
  end

  defp reported_cpus(%{last_report: %{"vcpu" => cpus}}) when is_number(cpus) and cpus >= 1, do: trunc(cpus)
  defp reported_cpus(_host), do: nil

  defp settings_fields(settings) do
    for field <- ~w(cpu_cores memory_gb disk_gb)a, value = attr(settings, field), is_integer(value) and value >= 0, into: %{}, do: {field, value}
  end

  @doc """
  What a person reads of the settings of host VM `host_id` (a machine's: its first VM's): `current`, `wanted`, `failed`,
  `limits` and `suggested` (`SymphonyElixir.Infrastructure.HostVm.settings_view/1`); nil for a host
  of no machine, or while the machine has not said what it has.
  """
  @spec host_vm_settings(String.t()) :: map() | nil
  def host_vm_settings(host_id) when is_binary(host_id) do
    with %{} = host <- Store.read(fn -> Store.get(Host, host_id) end), do: HostVm.settings_view(host)
  end

  @doc """
  Whether placement puts no new run on `host`: a host VM whose size changes or that a person stopped, any host while an
  update of its agent is in flight or its agent is behind the build Symphony serves (`AgentUpdate.updating?/2`).
  """
  @spec host_draining?(record()) :: boolean()
  def host_draining?(host) when is_map(host), do: HostVm.draining?(host) or AgentUpdate.updating?(host)

  @doc """
  Whether `host` takes no new run only for its agent: it is updating, or behind the served build, and nothing else
  drains it. A run waits for such a host ("Host updating") rather than be refused.
  """
  @spec held_for_agent?(record()) :: boolean()
  def held_for_agent?(host) when is_map(host), do: not HostVm.draining?(host) and AgentUpdate.updating?(host)

  @doc """
  Whether `host` takes no new run for its VM's new size, from the change until it is settled, and nothing else keeps it
  from coming back (`HostVm.resizing?/1`). A run waits for such a host ("Host resizing") rather than be refused.
  """
  @spec held_for_size?(record()) :: boolean()
  def held_for_size?(host) when is_map(host), do: HostVm.resizing?(host)

  @doc """
  After a run on host `host_id` finished (its spec forgotten): a settings change its machine waits
  to apply is sent when that was its last run, and so is an update of its agent
  (`SymphonyElixir.Infrastructure.AgentUpdate`).
  """
  @spec after_run_finished(String.t()) :: :ok
  def after_run_finished(host_id) when is_binary(host_id) do
    :ok = HostVm.apply_size_when_drained(host_id)
    _advanced_or_gone = HostVmReplace.advance(host_id, now())
    AgentUpdate.after_report(host_id)
  end

  @doc """
  The cloud-init user-data a machine (Ubuntu 24.04) boots with to enrol under an enrolment token
  (Owned's Add a machine…). It installs Docker with Compose, writes the token (root only), the
  agent channel's address and, when the enrolment carries one (`ca_pem`), Symphony's own authority
  (`/etc/symphony-agent/ca.pem`, which the download and the agent trust) where the host agent reads them, joins the tailnet when it carries a key
  (the key file is removed once used), downloads the agent from the channel
  (`<agent_url>/binary/<arch>`) and starts it as the `symphony-agent` service. The token and the
  tailnet key are the only secrets it carries, both single use.
  """
  @spec enrolment_user_data(String.t(), enrolment()) :: String.t()
  def enrolment_user_data(token, %{agent_url: agent_url} = enrolment) when is_binary(token) and is_binary(agent_url) do
    tailnet_auth_key = Map.get(enrolment, :tailnet_auth_key)
    ca_pem = Map.get(enrolment, :ca_pem)

    files = [
      {"/etc/symphony-agent/enrolment-token", "0600", token},
      {"/etc/symphony-agent/url", "0644", agent_url},
      {"/etc/systemd/system/symphony-agent.service", "0644", @agent_unit}
    ]

    files = if ca_pem, do: files ++ [{"/etc/symphony-agent/ca.pem", "0644", ca_pem}], else: files
    files = if tailnet_auth_key, do: files ++ [{"/etc/symphony-agent/tailnet-auth-key", "0600", tailnet_auth_key}], else: files

    commands =
      if(tailnet_auth_key, do: @tailnet_commands, else: []) ++
        [
          VmSetUp.download(ca_pem, "/usr/local/bin/symphony-agent", "$(dpkg --print-architecture)"),
          "chmod 0755 /usr/local/bin/symphony-agent",
          "systemctl enable --now docker",
          "systemctl daemon-reload",
          "systemctl enable --now symphony-agent"
        ]

    Enum.join(
      [
        "#cloud-config",
        "package_update: true",
        "packages: [docker.io, docker-compose-v2, curl]",
        "write_files:",
        Enum.map_join(files, "\n", fn {path, permissions, content} ->
          "  - path: #{path}\n    permissions: \"#{permissions}\"\n    content: #{Jason.encode!(content)}"
        end),
        "runcmd:",
        Enum.map_join(commands, "\n", &"  - [sh, -c, #{Jason.encode!(&1)}]")
      ],
      "\n"
    ) <> "\n"
  end

  @doc """
  The script a Mac's host VM (a macOS guest of tart, which has no cloud-init) is provisioned with,
  run as root in the guest by the Mac's machine agent (`tart exec`, on its standard input, so the
  token is on no command line). It writes the token (root only), the agent channel's address and
  Symphony's own authority when the enrolment carries one (`ca.pem`) where the host agent reads them, gives the guest's file system a disk the machine grew, installs mise
  at `/opt/homebrew/bin/mise` when the guest has none (the runners and the runtime cache run it),
  joins the tailnet when it carries a key (the key file is removed once used), gives the guest the host's name when the
  enrolment carries one (`computer_name`, as macOS takes it: lowercase letters, digits and hyphens), in place of the
  name of the image every VM of one copy has, downloads the agent
  from the channel (`<agent_url>/binary/darwin-arm64`) to `/opt/symphony/symphony-agent`, has it
  give a person's SSH sessions their way in (`symphony-agent provision-operator`, with the public half of
  `SymphonyElixir.Infrastructure.OperatorKey`'s key, never the private one), has it
  make the desktop user desktop jobs run as and macOS's auto-login of it (`symphony-agent
  desktop-user`), has it give the VM, once, what the macOS UI adapter's sessions and the desktop jobs
  need beyond that user (`symphony-agent provision-desktop`: Node 22 in mise's shared installs,
  Automation Mode without authentication, WebDriverAgentMac built and signed with the VM's own
  certificate, its Accessibility and Screen Recording grants and the grants file the agent offers as
  capabilities, the desktop user's pf anchor; a failed step fails the script with the step, the command,
  its exit status and its output), and installs it as the `#{@macos_agent_label}` launchd daemon, kept alive, which
  starts it again after an update (`SymphonyElixir.Infrastructure.AgentUpdate`). The script does not
  start the daemon: the machine restarts the VM once the script ends, so the desktop user logs in at
  that boot and the daemon starts with it, and no restart cuts the agent's enrolment short. Homebrew runs as the user who owns it, never
  as root. The token and the tailnet key are the only secrets it carries, both single use.
  """
  @spec macos_enrolment_script(String.t(), enrolment()) :: String.t()
  def macos_enrolment_script(token, %{agent_url: agent_url, operator_public_key: operator_public_key} = enrolment)
      when is_binary(token) and is_binary(agent_url) and is_binary(operator_public_key) do
    tailnet_auth_key = Map.get(enrolment, :tailnet_auth_key)
    ca_pem = Map.get(enrolment, :ca_pem)

    named =
      case Map.get(enrolment, :computer_name) do
        nil ->
          []

        name ->
          quoted = VmSetUp.shell_quote(macos_host_name(name))
          ["# The host's name, not the image's: in the VM's prompt, its logs and on the local network."] ++ for key <- ~w(ComputerName LocalHostName HostName), do: "scutil --set #{key} #{quoted}"
      end

    authority =
      if ca_pem,
        do: ["cat > /etc/symphony-agent/ca.pem <<'PEM'", String.trim_trailing(ca_pem), "PEM"],
        else: []

    tailnet =
      if tailnet_auth_key,
        do: [
          "(umask 077 && printf '%s' #{VmSetUp.shell_quote(tailnet_auth_key)} > /etc/symphony-agent/tailnet-auth-key)",
          "[ -x /opt/homebrew/bin/tailscale ] || brew install --quiet tailscale",
          "/opt/homebrew/bin/tailscaled install-system-daemon",
          "tries=0",
          "until /opt/homebrew/bin/tailscale up --auth-key=\"$(cat /etc/symphony-agent/tailnet-auth-key)\"; do",
          "  tries=$((tries + 1)); [ \"$tries\" -lt 30 ] || exit 1; sleep 2",
          "done",
          "rm -f /etc/symphony-agent/tailnet-auth-key"
        ],
        else: []

    Enum.join(
      [
        "#!/bin/sh",
        "# Symphony's host VM on a Mac: the host agent, enrolled with a single-use token.",
        "set -eu",
        "umask 022",
        "mkdir -p /etc/symphony-agent /opt/symphony",
        "printf '%s' #{VmSetUp.shell_quote(agent_url)} > /etc/symphony-agent/url",
        "(umask 077 && printf '%s' #{VmSetUp.shell_quote(token)} > /etc/symphony-agent/enrolment-token)"
      ] ++
        authority ++
        named ++
        [
          "# The disk the machine grew, given to the guest's file system.",
          "diskutil apfs resizeContainer disk0s2 0 >/dev/null 2>&1 || true",
          "# Homebrew refuses root: it runs as the user who owns it.",
          "brew_owner=$(stat -f %Su /opt/homebrew)",
          "brew() { sudo -u \"$brew_owner\" -H env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1 /opt/homebrew/bin/brew \"$@\"; }",
          "[ -x /opt/homebrew/bin/mise ] || brew install --quiet mise"
        ] ++
        tailnet ++
        [
          VmSetUp.download(ca_pem, "/opt/symphony/symphony-agent.new", "darwin-arm64"),
          "chmod 0755 /opt/symphony/symphony-agent.new",
          "mv -f /opt/symphony/symphony-agent.new /opt/symphony/symphony-agent",
          "# A person's SSH sessions (symphony host ssh): a user only Symphony's key opens.",
          "/opt/symphony/symphony-agent provision-operator -authorized-key #{VmSetUp.shell_quote(operator_public_key)}",
          "# The desktop user desktop jobs run as, logged in by macOS from the next boot.",
          "/opt/symphony/symphony-agent desktop-user",
          "# Once: what UI sessions and desktop jobs need beyond that user.",
          "/opt/symphony/symphony-agent provision-desktop",
          "# Started at boot: the machine restarts the VM once this script ends.",
          "cat > /Library/LaunchDaemons/#{@macos_agent_label}.plist <<'PLIST'",
          String.trim_trailing(@macos_agent_job),
          "PLIST"
        ],
      "\n"
    ) <> "\n"
  end

  # A name as macOS's local host name takes it: lowercase letters, digits and hyphens, at most 63.
  defp macos_host_name(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9-]+/, "-") |> String.trim("-") |> String.slice(0, 63)
  end

  @doc """
  The sentence a person reads for a refusal: the driver's reason for a credential refused on an add
  that required an accepted check, what still uses an account a Remove refuses, a mint with no
  address for the agent channel, the secret store's state, a Claude login's end
  (`ClaudeLogin.reason_message/1`). Any other refusal gets one plain sentence followed by its cause,
  the reason term cut to 300 characters: no failure reaches a person without why.
  """
  @spec refusal_message(term()) :: String.t()
  def refusal_message({:credential_refused, reason}) when is_binary(reason), do: reason
  def refusal_message({:address_refused, reason}) when is_binary(reason), do: reason
  def refusal_message({:operator_session_refused, sentence}) when is_binary(sentence), do: sentence
  def refusal_message({:operator_key_failed, why}) when is_binary(why), do: "Symphony has no usable SSH key for its host VMs: #{why}"
  def refusal_message({:recreate_erases, %{title: _title} = erasure}), do: HostContents.text(erasure)
  def refusal_message({:keep_host_vm, sentence}) when is_binary(sentence), do: sentence
  def refusal_message({:replace_refused, sentence}) when is_binary(sentence), do: sentence
  def refusal_message({:replace_changed, %{title: title, message: message}}), do: "What Replace does changed: #{title}\n#{message}"

  def refusal_message(:no_vm_to_attach),
    do: "Symphony has no host to give this machine: it holds no VM of one Symphony knows, its earlier machine still reports, or it has a host VM of its own."

  def refusal_message(:switch_running), do: "Symphony is still switching its address: wait for it to finish."
  def refusal_message({:account_in_use, [user]}), do: "#{user} still uses this account."
  def refusal_message({:account_in_use, [_ | _] = users}), do: "#{Enum.join(users, ", ")} still use this account."
  def refusal_message(:no_agent_url), do: "Symphony has no address a machine can reach it at: start Tailscale on this Mac, or set SYMPHONY_AGENT_URL."
  def refusal_message({:invalid_settings, reasons}) when is_list(reasons), do: Enum.join(reasons, " ")
  def refusal_message(:takes_no_runs), do: "This host takes no runs, or its agent has not said so yet."
  def refusal_message(:name_the_vm), do: "This machine has several host VMs: say which one."
  def refusal_message({:one_vm_agent, machine}), do: "The agent on #{machine} is too old for a second VM: it updates itself within minutes."
  def refusal_message({:agent_updating, machine}), do: "The agent on #{machine} is being updated: try again in a few minutes."
  def refusal_message({:agent_too_old, machine}), do: "The agent on #{machine} is too old to stop a VM: it updates itself within minutes."
  def refusal_message({:no_first_vm, machine}), do: "#{machine} has not made its first VM yet."
  def refusal_message({:host_name_refused, sentence}), do: sentence
  def refusal_message(:vm_name_invalid), do: "A VM's name has lowercase letters, digits and hyphens, 40 at most."
  def refusal_message({:vm_name_taken, name}), do: "This machine has a VM called #{name}."
  def refusal_message({:no_free_address, machine}), do: "#{machine} has no address left for another VM."
  def refusal_message({:vm_not_made, name}), do: "#{name} isn't made yet."
  def refusal_message({:vm_stopped, name}), do: "#{name} is stopped: start it first."
  def refusal_message({:vm_not_stopped, name}), do: "#{name} isn't stopped."
  def refusal_message({:vm_being_replaced, name}), do: "#{name} is being replaced: stop it once the replace ended."
  def refusal_message({:runs_on_vm, sentence}), do: sentence
  def refusal_message({:vm_being_deleted, name}), do: "#{name} is being deleted."
  def refusal_message({tag, sentence}) when tag in [:delete_refused, :first_vm_deleted, :nothing_to_rerun, :rerun_refused], do: sentence
  def refusal_message({:delete_changed, %{title: title, message: message}}), do: String.trim_trailing("What Delete does changed: #{title}\n#{message}")
  def refusal_message({:registration, sentence}), do: sentence
  def refusal_message({:stop_takes_offline, %{title: _title} = outage}), do: HostContents.text(outage)
  def refusal_message(:settings_being_applied), do: "The host VM is applying its settings; change them once it has."
  def refusal_message(:no_machine_facts), do: "The machine has not said what it has yet."
  def refusal_message(:expired), do: "This code has expired: mint another in Symphony."
  def refusal_message(:used), do: "This code was already used: mint another in Symphony."
  def refusal_message(:unknown), do: "Symphony knows no such code."
  def refusal_message(:too_many_attempts), do: "Too many wrong codes: try again in 10 minutes."

  def refusal_message({:pull_credential_unreadable, reason}), do: refusal_message(reason)

  def refusal_message({:secret_store_unreadable, :decrypt_failed}),
    do: "Symphony can't read its saved secrets: the key it keeps them with has changed."

  def refusal_message({:secret_store_unreadable, _reason}), do: "Symphony can't read its saved secrets."
  def refusal_message(:key_missing), do: "Symphony's saved secrets were locked with a key it can no longer find."
  def refusal_message({:secret_store_unavailable, _reason}), do: "Symphony can't open its saved secrets: the key they are kept with could not be read."
  def refusal_message(:secret_store_not_started), do: "Symphony's secret store isn't running."
  def refusal_message({:missing_field, "code"} = reason), do: ClaudeLogin.reason_message(reason)
  def refusal_message({:missing_field, field}) when is_binary(field), do: "Enter the #{words(field)}."
  def refusal_message({:invalid_field, field}) when is_binary(field), do: "The #{words(field)} isn't valid."
  def refusal_message(reason) when reason in @claude_login_reasons, do: ClaudeLogin.reason_message(reason)

  def refusal_message({tag, _detail} = reason) when tag in [:claude_login_failed, :claude_code_exited, :unknown_login],
    do: ClaudeLogin.reason_message(reason)

  def refusal_message({:missing_credential_fields, [_ | _] = fields}), do: "Enter the #{listed(fields)}."
  def refusal_message({:unknown_credential_fields, [_ | _] = fields}), do: "This provider takes no #{listed(fields)}."
  def refusal_message({:cannot_deploy, problems}), do: Enum.map_join(problems, "\n", & &1.message)
  def refusal_message({tag, sentences}) when tag in [:cannot_adopt, :cannot_move, :cannot_save], do: Enum.join(sentences, "\n")
  def refusal_message({tag, sentence}) when tag in [:deploy_running, :move_running, :plan_outdated, :no_undo_to_end], do: sentence
  def refusal_message({tag, sentence}) when tag in [:environment_deployed, :environment_removing, :cannot_remove, :cannot_set_variable], do: sentence
  def refusal_message({tag, _detail}) when is_map_key(@refusal_sentences, tag), do: Map.fetch!(@refusal_sentences, tag)
  def refusal_message(tag) when is_map_key(@refusal_sentences, tag), do: Map.fetch!(@refusal_sentences, tag)
  def refusal_message(reason), do: "Symphony couldn't do that: " <> cause(reason)

  # A refusal Symphony has no sentence for still says its cause: the term, cut short.
  @cause_max 300
  defp cause(reason), do: reason |> inspect(limit: 20, printable_limit: @cause_max) |> String.slice(0, @cause_max)

  defp listed(fields), do: Enum.map_join(fields, ", ", &words(to_string(&1)))

  defp words(field), do: String.replace(field, "_", " ")

  @doc """
  Trades an enrolment token for a host: a new host under the token's provider account (`attrs`
  holds its `name`, and its `ingress_mode` and `agent_version`), or the token's host. The host gets
  an agent credential, answered here once; Symphony keeps its SHA-256 only. The token is spent.
  """
  @spec enrol_host(String.t(), map()) :: {:ok, %{host: record(), agent_credential: String.t()}} | error()
  def enrol_host(token, attrs) when is_binary(token) and is_map(attrs) do
    now = now()
    credential_id = Entity.new_id("agc", now)
    credential = credential_id <> "." <> random()

    with [secret_id, presented] <- String.split(token, ".", parts: 2),
         {:ok, _secret} <- Store.read(fn -> usable_token(Store.get(Secret, secret_id), now) end),
         {:ok, value} <- Vault.fetch(secret_id),
         true <- Plug.Crypto.secure_compare(value, presented),
         enrolment = %{credential_id: credential_id, hash: hash(credential), secret_id: secret_id},
         {:ok, host, _events} <- Store.write(fn -> enrol(enrolment, attrs, now) end) do
      _deleted = Vault.delete(secret_id)
      {:ok, %{host: host, agent_credential: credential}}
    else
      {:error, reason} -> {:error, reason}
      _malformed -> {:error, :invalid_enrolment_token}
    end
  end

  # Environments

  @doc "The environments of the repository `repository_id`, oldest first."
  @spec list_environments(String.t()) :: [record()] | error()
  def list_environments(repository_id) when is_binary(repository_id), do: Store.read(fn -> Store.where(Environment, :repository_id, repository_id) end)

  @doc """
  Every environment (`:all`) or those of the repository `repository_id`, oldest first, each with its
  current revision, its host, its deploys and what it used in the last day (`usage`).
  """
  @spec environments(:all | String.t()) :: [environment_view()] | error()
  def environments(:all), do: Store.read(fn -> Environment |> Store.all() |> Enum.map(&used_environment_view/1) end)

  def environments(repository_id) when is_binary(repository_id),
    do: Store.read(fn -> Environment |> Store.where(:repository_id, repository_id) |> Enum.map(&used_environment_view/1) end)

  @doc "The environment `environment_id`, with its current revision, its host, its deploys (`deploys`, oldest first) and what it used in the last day (`usage`)."
  @spec environment(String.t()) :: {:ok, map()} | error()
  def environment(environment_id) when is_binary(environment_id) do
    Store.read(fn ->
      case Store.get(Environment, environment_id) do
        nil -> {:error, {:not_found, environment_id}}
        environment -> {:ok, used_environment_view(environment)}
      end
    end)
  end

  @doc "The environment `name` of the repository `repository_id`, with its current revision and its host."
  @spec get_environment(String.t(), String.t()) :: {:ok, environment_view()} | error()
  def get_environment(repository_id, name) when is_binary(repository_id) and is_binary(name) do
    Store.read(fn ->
      case Environment |> Store.where(:repository_id, repository_id) |> Enum.find(&(&1.name == name)) do
        nil -> {:error, {:not_found, name}}
        environment -> {:ok, environment_view(environment)}
      end
    end)
  end

  @doc """
  What deploying `commit` (nil: the newest) to an environment would do, or rolling it back:
  `SymphonyElixir.Infrastructure.Deploys.plan/3`.
  """
  @spec plan_deploy(String.t(), String.t() | nil, boolean()) :: {:ok, map()} | error()
  defdelegate plan_deploy(environment_id, commit \\ nil, undo_migrations \\ false), to: Deploys, as: :plan

  @doc "Deploys to an environment, which only a person asks for: `SymphonyElixir.Infrastructure.Deploys.start/2`."
  @spec start_deploy(String.t(), map()) :: {:ok, record()} | error()
  defdelegate start_deploy(environment_id, asked), to: Deploys, as: :start

  @doc "Ends as not undone the undo of migrations the environment's host is late with (`SymphonyElixir.Infrastructure.Deploys.end_undo/2`)."
  @spec end_undo(String.t(), String.t() | nil) :: {:ok, record()} | error()
  defdelegate end_undo(environment_id, by), to: Deploys

  @doc "Sets a variable of an environment that a person sets, for the first time or again: `SymphonyElixir.Infrastructure.EnvironmentVariables.put/3`."
  @spec set_environment_variable(String.t(), String.t(), String.t()) :: :ok | error()
  defdelegate set_environment_variable(environment_id, name, value), to: EnvironmentVariables, as: :put

  @doc """
  What the host `host_id` must run, as its agent fetches it: what the deploys placed on it need
  (`SymphonyElixir.Infrastructure.HostProjects`). Saving an environment changes none of it. A new `host_manifests` row (and an `infrastructure.host_manifest_rendered` event) is
  written only when what the host must run changed; otherwise the last one is answered.
  """
  @spec manifest_for_host(String.t()) :: {:ok, record()} | error()
  def manifest_for_host(host_id) when is_binary(host_id) do
    with %{} = rendered <- Store.read(fn -> HostProjects.render(host_id) end) do
      now = now()

      fn -> put_manifest(host_id, rendered, now) end
      |> Store.write()
      |> drop_events()
    end
  end

  @doc """
  The value of the application secret `name` for the agent of `host_id`: only one that what the host
  must run names (its last manifest); any other name is `:not_found`. The address the app reaches its
  database or Redis at is a secret too, made from the password when it is asked for
  (`SymphonyElixir.Infrastructure.Compose.derived_secret/1`).
  """
  @spec agent_secret(String.t(), String.t()) :: {:ok, term()} | {:error, :not_found}
  def agent_secret(host_id, name) when is_binary(host_id) and is_binary(name) do
    {stored, value_of} = Compose.derived_secret(name) || {name, & &1}

    with %{secret_names: names} <- Store.read(fn -> HostManifest |> Store.where(:host_id, host_id) |> List.last() end),
         true <- name in names,
         {:ok, value} <- application_secret_value(stored) do
      {:ok, value_of.(value)}
    else
      _none -> {:error, :not_found}
    end
  end

  @doc "Whether Symphony holds the application secret `name`."
  @spec application_secret?(String.t()) :: boolean()
  def application_secret?(name) when is_binary(name), do: Store.read(fn -> application_secret(name) end) != nil

  @doc "The value of the application secret `name`."
  @spec application_secret_value(String.t()) :: {:ok, term()} | {:error, term()}
  def application_secret_value(name) when is_binary(name) do
    case Store.read(fn -> application_secret(name) end) do
      %{id: secret_id} -> Vault.fetch(secret_id)
      nil -> {:error, :not_found}
    end
  end

  @doc "Makes a password, or a key, for each application secret of `names` Symphony has none of."
  @spec generate_passwords([String.t()]) :: :ok | error()
  def generate_passwords(names) when is_list(names) do
    names
    |> Enum.reject(&application_secret?/1)
    |> Enum.reduce_while(:ok, fn name, :ok ->
      case put_secret("application_secret", name, generated(name)) do
        {:ok, _secret_id} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # An access key ID is a name, which the file storage's server also keeps on disk: letters and digits only.
  defp generated(name) do
    if String.ends_with?(name, "/FILE_STORAGE_ACCESS_KEY_ID"), do: Base.encode32(:crypto.strong_rand_bytes(20)), else: random()
  end

  @doc "What a driver is called with for the domain account `account_id`: its credentials and its provider."
  @spec domain_account_access(String.t() | nil) :: {:ok, Driver.check_input()} | {:error, term()}
  def domain_account_access(account_id) do
    found =
      Store.read(fn ->
        with %{} = account <- is_binary(account_id) && Store.get(DomainProviderAccount, account_id), do: {account, Store.get(DomainProvider, account.domain_provider_id)}
      end)

    with {account, %{} = provider} <- found,
         {:ok, credentials} <- stored_credentials(account.credential_secret_id) do
      {:ok, %{credentials: credentials, provider: provider}}
    else
      {:error, :not_found} -> {:error, :no_domain_credential}
      {:error, reason} -> {:error, reason}
      _none -> {:error, {:unknown_domain_provider_account, account_id}}
    end
  end

  @doc """
  The value a remote run asks its host's agent for (`GET /agent/secrets?name=&run_id=`): the run
  `run_id` must be placed on `host_id` (its spec's `host_id`) and `name` one the spec names, as a
  credential (`credentials`) or a secret its repository's manifest lists (`secrets`, the
  toolchain's or a check's). The value is the application secret `<repository>/<name>` a person
  put; a credential the repository has none of falls back to Symphony's own, `@symphony/<name>`, so
  a credential every run uses (the Claude token Connect Claude stores, `put_claude_token/1`) is
  put once. An environment's secret (`production/POSTGRES_PASSWORD`) is never a run's, whatever the
  repository's manifest names: a name holds no `/`. Any other run, host or name is `:not_found`.
  """
  @spec run_secret(String.t(), String.t(), String.t()) :: {:ok, term()} | {:error, :not_found}
  def run_secret(host_id, run_id, name) when is_binary(host_id) and is_binary(run_id) and is_binary(name) do
    with {:ok, %{host_id: ^host_id, ticket: %{repo_key: repo_key}} = spec} <- RunSpec.stored(run_id),
         true <- name in run_secret_names(spec) and not String.contains?(name, "/"),
         %{id: secret_id} <- Store.read(fn -> run_application_secret(repo_key, name, spec) end),
         {:ok, value} <- Vault.fetch(secret_id) do
      {:ok, value}
    else
      _none -> {:error, :not_found}
    end
  end

  @doc """
  The values of the secrets a run of the repository `repo_key` may be given (`run_secret/3`), its own and Claude's token, by
  name: what is taken out of a file of such a run that Symphony keeps. The reason when one can't be read.
  """
  @spec run_secret_values(String.t()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def run_secret_values(repo_key) when is_binary(repo_key) do
    prefix = repo_key <> "/"
    all = Store.read(fn -> for %{kind: "application_secret", name: name} = secret <- Store.all(Secret), do: {name, secret.id} end)

    with secrets when is_list(secrets) <- all do
      named = for {name, id} <- secrets, name == @claude_token or String.starts_with?(name, prefix), do: {name, id}
      Enum.reduce(named, {:ok, %{}}, &add_secret_value/2)
    end
  end

  defp add_secret_value(_secret, {:error, _reason} = error), do: error

  defp add_secret_value({name, id}, {:ok, values}) do
    case Vault.fetch(id) do
      {:ok, value} when is_binary(value) -> {:ok, Map.put(values, name, value)}
      {:ok, _no_text} -> {:ok, values}
      {:error, reason} -> {:error, {:secret_unreadable, name, reason}}
    end
  end

  @doc """
  The name of the credential every run on a host names for Claude Code's token, the variable Claude
  Code reads it from: its value is Symphony's own secret `@symphony/CLAUDE_CODE_OAUTH_TOKEN`, which
  Connect Claude stores (`put_claude_token/1`).
  """
  @spec claude_credential_name() :: String.t()
  def claude_credential_name, do: @claude_credential

  @doc """
  Starts Connect Claude: Claude Code's own login in a pseudo-terminal Symphony owns
  (`SymphonyElixir.Infrastructure.ClaudeLogin`), answering the login's id and the address the
  person opens to sign in. A login under way ends.
  """
  @spec start_claude_login() :: {:ok, %{login_id: String.t(), url: String.t()}} | error()
  def start_claude_login, do: ClaudeLogin.start()

  @doc """
  Sends `code`, the one the sign-in page showed, to login `login_id` and answers the Claude
  connection once its token is stored (`claude_connection/0`), or why the login ended, nothing
  stored.
  """
  @spec submit_claude_login_code(String.t(), String.t()) :: {:ok, map()} | error()
  def submit_claude_login_code(login_id, code) when is_binary(login_id) and is_binary(code), do: ClaudeLogin.submit_code(login_id, code)

  @doc """
  Keeps the long-lived token `claude setup-token` printed as Symphony's own application secret
  `@symphony/CLAUDE_CODE_OAUTH_TOKEN`, the token every run on a host gets (`run_secret/3`), and
  answers the connection (`claude_connection/0`). A second put replaces it. It expires a year after
  it is put, as such tokens do. It is never read back to a person.
  """
  @spec put_claude_token(String.t()) :: {:ok, map()} | error()
  def put_claude_token(token) when is_binary(token) do
    now = now()
    expires_at = now |> DateTime.add(@claude_token_life_days, :day) |> DateTime.to_iso8601()

    with {:ok, _secret_id} <- store_secret("application_secret", {:name, @claude_token}, token, now, %{expires_at: expires_at}) do
      :ok = Orchestrator.claude_signed_in()
      {:ok, claude_connection()}
    end
  end

  @doc """
  The token Connect Claude stored (`put_claude_token/1`), the one every run signs in to Claude with,
  on a host and on this machine; `:error` while Claude is not connected.
  """
  @spec claude_token() :: {:ok, String.t()} | :error
  def claude_token do
    case Store.read(fn -> application_secret(@claude_token) end) do
      %{id: secret_id} -> Vault.fetch(secret_id)
      nil -> :error
    end
  end

  @doc """
  Where Symphony's Claude connection stands, never the token: `connected` (a token is stored),
  `expired` (its `expires_at` is past), `set_at` and `expires_at` (ISO 8601, nil when not
  connected; `expires_at` also nil for a token put without one).
  """
  @type claude_connection :: %{
          connected: boolean(),
          expired: boolean(),
          set_at: String.t() | nil,
          expires_at: String.t() | nil
        }

  @spec claude_connection(DateTime.t()) :: claude_connection()
  def claude_connection(now \\ now()) do
    case Store.read(fn -> application_secret(@claude_token) end) do
      nil ->
        %{connected: false, expired: false, set_at: nil, expires_at: nil}

      secret ->
        expires_at = Map.get(secret, :expires_at)
        expired = is_binary(expires_at) and DateTime.compare(parse!(expires_at), now) != :gt
        %{connected: true, expired: expired, set_at: secret.updated_at, expires_at: expires_at}
    end
  end

  @doc """
  Disconnects Claude: the stored token is deleted from the secret store and its index, recorded as
  `infrastructure.secret_removed`. Runs on hosts are then held until Claude is connected again.
  Disconnecting with no token stored changes nothing.
  """
  @spec disconnect_claude() :: :ok | error()
  def disconnect_claude do
    now = now()

    result =
      Store.write(fn ->
        case application_secret(@claude_token) do
          nil ->
            {:ok, nil, []}

          secret ->
            :ok = Store.delete(Secret, secret.id)
            {:ok, secret.id, [event("infrastructure.secret_removed", %{secret_id: secret.id, name: secret.name}, now)]}
        end
      end)

    with {:ok, secret_id, _events} <- result do
      if secret_id, do: Vault.delete(secret_id)
      :ok
    end
  end

  @doc """
  Keeps the image pull credential: a GitHub user and a token that reads the private run image
  (`read:packages`), Symphony's own application secret. A second put replaces it. It is never read
  back to a person (`image_pull_credential_state/0` says whether there is one, and whether ghcr
  refused it); a host gets it for a
  pull only (`image_pull_credential/2`).
  """
  @spec put_image_pull_credential(String.t(), String.t()) :: :ok | error()
  def put_image_pull_credential(username, token) when is_binary(username) and is_binary(token) do
    username = String.trim(username)
    token = String.trim(token)

    cond do
      username == "" or String.starts_with?(username, "-") -> {:error, {:invalid_field, "username"}}
      token == "" -> {:error, {:missing_field, "token"}}
      true -> with {:ok, _secret_id} <- put_secret("application_secret", @image_pull_credential, %{"username" => username, "token" => token}), do: :ok
    end
  end

  @doc """
  Records that `host_id`'s agent, started at `agent_started_at` (as it said with its decline),
  declined the start of run `run_id` permanently, saying `why`
  (`SymphonyElixir.RemoteRuns.Control.decline/4`): a start that cannot succeed on the host until a
  person acts. The refusal names this build's runner tree, the start of the agent that declined and
  the run it declined, and holds while the runner tree and the agent's
  start both stand (`run_start_refusal/1`).
  """
  @spec refuse_run_starts(String.t(), String.t(), String.t() | nil, String.t()) :: :ok | error()
  def refuse_run_starts(host_id, run_id, agent_started_at, why)
      when is_binary(host_id) and is_binary(run_id) and is_binary(why) and
             (is_binary(agent_started_at) or is_nil(agent_started_at)) do
    now = now()

    Store.write(fn ->
      case Store.get(Host, host_id) do
        nil ->
          {:error, {:unknown_host, host_id}}

        _host ->
          refusal = %{
            "reason" => String.slice(why, 0, @start_refusal_max),
            "runner_tree" => BuildInfo.runner_tree(),
            "agent_started_at" => agent_started_at,
            "run_id" => run_id,
            "at" => DateTime.to_iso8601(now)
          }

          {:ok, _host} = Store.update(Host, host_id, %{start_refusal: refusal}, now)
          {:ok, :ok, []}
      end
    end)
    |> drop_events()
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  @doc """
  Why `host` (a host record, as `list_hosts/0` lists it) refuses runs now: a new VM that has not passed its checks
  (`SymphonyElixir.Infrastructure.VmCheck`), or the last start its agent declined permanently (`refuse_run_starts/4`); nil when it takes them. A refusal ends once
  the host reports from an agent started after the one that declined (a person restarted or
  reinstalled it), or once Symphony runs another build (another runner tree): either may mend what
  the agent declined. A report from the declining agent, or one sent before it, leaves it standing.
  """
  @spec run_start_refusal(map()) :: String.t() | nil
  def run_start_refusal(host), do: VmCheck.refusal(host) || declined_start(host)

  defp declined_start(%{start_refusal: %{"reason" => reason} = refusal} = host) do
    reported = get_in(host, [:last_report, "agent_started_at"])
    if refusal["runner_tree"] == BuildInfo.runner_tree() and not restarted_since?(reported, refusal["agent_started_at"]), do: reason
  end

  defp declined_start(_host), do: nil

  # An agent started after the one that declined. A report that names no start says nothing of a
  # restart; a decline that named none, or a start that is not a time, is another agent when it differs.
  defp restarted_since?(nil, _declined), do: false

  defp restarted_since?(reported, declined) do
    with {:ok, reported_at, _offset} <- DateTime.from_iso8601(reported),
         {:ok, declined_at, _offset} <- DateTime.from_iso8601(declined || "") do
      DateTime.after?(reported_at, declined_at)
    else
      _not_times -> reported != declined
    end
  end

  @doc """
  Reads host `host_id` and gives its name and why it refuses runs now (`run_start_refusal/1`); nil
  when it takes them, or when the host cannot be read.
  """
  @spec get_host_run_start_refusal(String.t()) :: {name :: String.t(), why :: String.t()} | nil
  def get_host_run_start_refusal(host_id) when is_binary(host_id) do
    with %{} = host <- Store.read(fn -> Store.get(Host, host_id) end),
         why when is_binary(why) <- run_start_refusal(host) do
      {host.name, why}
    else
      _takes_runs -> nil
    end
  end

  @doc "What `host_id`'s agent last reported of its capacity (`report_host/2`), nil when nothing."
  @spec host_capacity(String.t()) :: map() | nil
  def host_capacity(host_id) when is_binary(host_id) do
    case Store.read(fn -> Store.get(Host, host_id) end) do
      %{last_report: %{"capacity" => %{} = capacity}} -> capacity
      _none -> nil
    end
  end

  @doc """
  The Claude Code `host_id`'s agent keeps (`SymphonyElixir.ClaudeCode.Release`), for the platform
  it last reported: the report's answer names it, and the agent fetches it ahead of its runs. Nil
  for a host that reported no platform Symphony pins one for.
  """
  @spec claude_code_pin(String.t()) :: %{version: String.t(), platform: String.t(), sha256: String.t()} | nil
  def claude_code_pin(host_id) when is_binary(host_id) do
    with %{"platform" => platform} <- host_capacity(host_id),
         {:ok, pin} <- Release.for_platform(platform) do
      pin
    else
      _none -> nil
    end
  end

  @doc """
  Where the image pull credential stands: `:not_set`, `:set`, or `:refused` once a host said ghcr
  refused it (`refuse_image_pull_credential/3`), until a person puts another
  (`put_image_pull_credential/2`). It reads as a host's ask does (`image_pull_credential/2`): one
  whose value is gone or has another shape is not set, and one the secret store cannot read now is
  `{:unreadable, sentence}`, so the dispatch gate holds a run that needs a pull rather than send it
  to a host whose ask would find none.
  """
  @spec image_pull_credential_state() :: :not_set | :set | :refused | {:unreadable, String.t()}
  def image_pull_credential_state do
    case stored_pull_credential() do
      {:ok, _credential} -> :set
      {:error, :pull_credential_refused} -> :refused
      {:error, :no_pull_credential} -> :not_set
      {:error, {:pull_credential_unreadable, _reason} = unreadable} -> {:unreadable, refusal_message(unreadable)}
    end
  end

  @doc """
  Records that ghcr refused the image pull credential a host pulled run `run_id`'s image with
  (`POST /agent/image_pull_credential/refused`): the run must be placed on `host_id` with a run
  image, as for `image_pull_credential/2`, and `set_at` must name the credential still set (when it
  was put, as `image_pull_credential/2` answered it), so a refusal of one a person has replaced
  since changes nothing. A refused credential is handed out no more and holds the runs that need a
  pull (`:pull_credential_refused`) until a person puts another. `:not_found` for any other run.
  """
  @spec refuse_image_pull_credential(String.t(), String.t(), String.t()) :: :ok | {:error, :not_found} | error()
  def refuse_image_pull_credential(host_id, run_id, set_at) when is_binary(host_id) and is_binary(run_id) and is_binary(set_at) do
    now = now()

    with {:ok, _image} <- run_image_of(host_id, run_id),
         {:ok, :ok, _events} <- Store.write(fn -> refuse_pull_credential(host_id, run_id, set_at, now) end) do
      :ok
    end
  end

  # A secret stored before `refused_at` was a field has none.
  defp refused?(secret), do: is_binary(Map.get(secret, :refused_at))

  # Marks the credential put at `set_at` refused; one put since, or refused already, stays as it is.
  defp refuse_pull_credential(host_id, run_id, set_at, now) do
    case application_secret(@image_pull_credential) do
      %{updated_at: ^set_at} = secret ->
        {:ok, _secret} = Store.update(Secret, secret.id, %{refused_at: DateTime.to_iso8601(now)}, now)
        payload = %{secret_id: secret.id, name: secret.name, host_id: host_id, run_id: run_id}
        {:ok, :ok, [event("infrastructure.secret_refused", payload, now)]}

      _replaced_or_refused ->
        {:ok, :ok, []}
    end
  end

  @doc """
  The image pull credential (`username`, `token`) a host asks for to pull a run's image
  (`GET /agent/image_pull_credential?run_id=`): the run `run_id` must be placed on `host_id` and its
  image be a run image (`BuildInfo.run_image_repository/0`). `:not_found` for any other run or host,
  `:no_pull_credential` when none is set.
  """
  @spec image_pull_credential(String.t(), String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, :not_found | pull_refusal()}
  def image_pull_credential(host_id, run_id) when is_binary(host_id) and is_binary(run_id) do
    with {:ok, _image} <- run_image_of(host_id, run_id), do: stored_pull_credential()
  end

  # The run image of run `run_id`, placed on `host_id`; `:not_found` for any other run.
  defp run_image_of(host_id, run_id) do
    with {:ok, %{host_id: ^host_id, image: image}} when is_binary(image) <- RunSpec.stored(run_id),
         true <- String.starts_with?(image, BuildInfo.run_image_repository() <> ":") do
      {:ok, image}
    else
      _none -> {:error, :not_found}
    end
  end

  @doc "The image pull credential itself, for Symphony's own questions to the registry (`SymphonyElixir.Infrastructure.Registry`)."
  @spec stored_image_pull_credential() ::
          {:ok, %{String.t() => String.t()}} | {:error, pull_refusal()}
  def stored_image_pull_credential, do: stored_pull_credential()

  @doc "`image_pull_credential/2` for the images of the deploy `deploy_id`, while `host_id` carries it out."
  @spec deploy_pull_credential(String.t(), String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, :not_found | pull_refusal()}
  def deploy_pull_credential(host_id, deploy_id) when is_binary(host_id) and is_binary(deploy_id),
    do: if(Deploys.pulling?(host_id, deploy_id), do: stored_pull_credential(), else: {:error, :not_found})

  @doc "`refuse_image_pull_credential/3` for a pull of the deploy `deploy_id`."
  @spec refuse_deploy_pull_credential(String.t(), String.t(), String.t()) :: :ok | {:error, :not_found} | error()
  def refuse_deploy_pull_credential(host_id, deploy_id, set_at) when is_binary(host_id) and is_binary(deploy_id) and is_binary(set_at) do
    now = now()

    with {:pulling, true} <- {:pulling, Deploys.pulling?(host_id, deploy_id)},
         {:ok, :ok, _events} <- Store.write(fn -> refuse_pull_credential(host_id, deploy_id, set_at, now) end) do
      :ok
    else
      {:pulling, false} -> {:error, :not_found}
      refused -> refused
    end
  end

  # The credential and when it was put (`set_at`, which a refusal names it by); one ghcr refused
  # is handed out no more.
  defp stored_pull_credential do
    case Store.read(fn -> application_secret(@image_pull_credential) end) do
      %{id: secret_id, updated_at: set_at} = secret -> if refused?(secret), do: {:error, :pull_credential_refused}, else: pull_credential_value(Vault.fetch(secret_id), set_at)
      nil -> {:error, :no_pull_credential}
    end
  end

  defp pull_credential_value({:ok, %{"username" => username, "token" => token}}, set_at),
    do: {:ok, %{"username" => username, "token" => token, "set_at" => set_at}}

  # A value that is gone or has another shape is none; a store that can't be read says so itself.
  defp pull_credential_value({:error, reason}, _set_at) when reason != :not_found, do: {:error, {:pull_credential_unreadable, reason}}
  defp pull_credential_value(_none, _set_at), do: {:error, :no_pull_credential}

  defp run_application_secret(repo_key, name, spec) do
    fallback = "#{@symphony_scope}/#{name}"
    # The image pull credential is the host's, for a pull: never a run's.
    fallbacks = if name in List.wrap(spec[:credentials]) and fallback != @image_pull_credential, do: [fallback], else: []
    Enum.find_value(["#{repo_key}/#{name}" | fallbacks], &application_secret/1)
  end

  defp run_secret_names(spec), do: List.wrap(spec[:credentials]) ++ RepoManifest.secret_names(spec[:manifest])

  # Secrets

  @doc """
  Keeps `value` in the secret store as a secret of `kind` and answers its id: a
  `provider_credential` or an `opentofu_state` belongs to the owner `owner_or_name` (an account, a
  host, a domain), an `application_secret` is named `owner_or_name` (`<repository>/<NAME>`). A
  second put for the same owner or name replaces the value under the same id. An enrolment token is
  minted, never put (`mint_enrolment_token/1`).
  """
  @spec put_secret(String.t() | atom(), String.t(), term()) :: {:ok, String.t()} | error()
  def put_secret(kind, owner_or_name, value) when is_binary(owner_or_name) do
    kind = to_string(kind)

    with :ok <- putable(kind, owner_or_name) do
      key = if kind == "application_secret", do: {:name, owner_or_name}, else: {:owner_id, owner_or_name}
      store_secret(kind, key, value, now())
    end
  end

  @doc """
  Stores an application secret as `put_secret/3` does, if `check` still answers `:ok` in the transaction that writes it;
  its error is the answer when it does not, and the secret keeps the value it had.
  """
  @spec put_application_secret(String.t(), String.t(), (-> :ok | {:error, term()})) ::
          {:ok, String.t()} | {:error, term()}
  def put_application_secret(name, value, check) when is_binary(name) and is_function(check, 0) do
    with :ok <- putable("application_secret", name), do: store_secret("application_secret", {:name, name}, value, now(), %{}, check)
  end

  @doc "The names of the application secrets of the repositories with an environment on `host_id`, sorted."
  @spec secret_names_for_host(String.t()) :: [String.t()] | error()
  def secret_names_for_host(host_id) when is_binary(host_id) do
    Store.read(fn ->
      prefixes = host_id |> host_repositories() |> Enum.map(&(&1 <> "/"))

      for %{kind: "application_secret", name: name} <- Store.all(Secret), String.starts_with?(name, prefixes), do: name
    end)
    |> Enum.sort()
  end

  @doc "The infrastructure stream's events, oldest first: every write of this module, on no ticket."
  @spec events() :: [Event.t()] | error()
  def events, do: RunStore.list_infrastructure_events()

  @doc """
  Writes the rows a QA server starts with (`SymphonyElixir.QaSeed`): accounts, hosts and environments by table, as
  `Seed.write/2` takes them, each only when its id is absent. No provider is called, no secret is
  stored and no event is recorded: they are a seed, as the providers are.
  """
  @spec seed(%{String.t() => [map()]}) :: :ok | error()
  def seed(rows) when is_map(rows) do
    with {:ok, :ok, []} <- Store.write(fn -> {:ok, Seed.write(rows, now()), []} end), do: :ok
  end

  # Accounts, shared by host and domain providers.

  defp add_account(kinds, provider_id, attrs) do
    now = now()
    account_id = Entity.new_id(kinds.account.prefix(), now)

    with %{} = provider <- Store.read(fn -> Store.get(kinds.provider, provider_id) end) || {:error, {:unknown_provider, provider_id}},
         {:ok, name} <- name(attrs),
         {:ok, credentials} <- credentials(provider, attr(attrs, :credentials) || %{}) do
      # The check talks to the provider, so it runs before the write and outside its transaction.
      check = credential_check(provider, credentials || %{}, now)

      # A refused check is kept on the new account, unless the caller asks for an accepted one
      # (`require_accepted_check`): the Mac app's add sheet adds an account only once its credential passes.
      if attr(attrs, :require_accepted_check) == true and check.credential_check == "refused" do
        {:error, {:credential_refused, check.credential_check_reason}}
      else
        new = %{provider_id: provider_id, account_id: account_id, name: name, credentials: credentials, check: check}
        write_new_account(kinds, new, attrs, now)
      end
    end
  end

  defp write_new_account(kinds, new, attrs, now) do
    %{provider_id: provider_id, account_id: account_id, name: name, credentials: credentials, check: check} = new
    secret = credentials && Entity.new(Secret, %{id: Entity.new_id("sec", now), kind: "provider_credential", owner_id: account_id}, now)
    secret_id = secret && secret.id

    fields = attrs |> Map.drop([:credentials, "credentials"]) |> Map.merge(%{id: account_id, name: name, credential_secret_id: secret_id}) |> Map.merge(check)
    account = kinds.account |> Entity.new(fields, now) |> Map.put(kinds.field, provider_id)

    payload = %{account_id: account_id, name: name, secret_id: secret_id} |> Map.put(kinds.field, provider_id)
    events = [event(kinds.added, payload, now), checked_event(kinds, account, now)]

    # The credential's index row and the account are one write; the credential's value is taken
    # back out of the secret store when that write fails.
    write = fn -> write_account(secret, kinds.account, account, events, now) end

    if secret, do: with_value(secret_id, credentials, write), else: write |> Store.write() |> drop_events()
  end

  defp write_account(secret, account_entity, account, events, now) do
    with {:ok, secret_events} <- index_credential(secret, now) do
      insert_with_events(account_entity, account, account, secret_events ++ events)
    end
  end

  defp check_account(kinds, account_id) do
    now = now()

    with {:ok, account, provider} <- Store.read(fn -> account_and_provider(kinds, account_id) end),
         {:ok, credentials} <- stored_credentials(account.credential_secret_id) do
      changes = credential_check(provider, credentials, now)

      fn -> write_check(kinds, account_id, changes, now) end
      |> Store.write()
      |> drop_events()
    end
  end

  defp write_check(kinds, account_id, changes, now) do
    with {:ok, checked} <- Store.update(kinds.account, account_id, changes, now), do: {:ok, checked, [checked_event(kinds, checked, now)]}
  end

  defp account_and_provider(kinds, account_id) do
    with %{} = account <- Store.get(kinds.account, account_id) || {:error, {:not_found, account_id}},
         provider_id = Map.get(account, kinds.field),
         %{} = provider <- Store.get(kinds.provider, provider_id) || {:error, {:unknown_provider, provider_id}} do
      {:ok, account, provider}
    end
  end

  defp stored_credentials(nil), do: {:ok, %{}}
  defp stored_credentials(secret_id), do: Vault.fetch(secret_id)

  # The fields a credential check writes on an account. The driver's refusal is a sentence built
  # from the provider's answer status; the credentials never reach it, nor any log or event.
  defp credential_check(provider, credentials, now) do
    result =
      with {:ok, driver} <- Driver.module(provider.driver) do
        driver.check(%{credentials: credentials, provider: provider})
      end

    checked = %{credential_checked_at: DateTime.to_iso8601(now)}

    case result do
      {:ok, found} -> checked |> Map.merge(%{credential_check: "ok", credential_check_reason: nil}) |> Map.merge(Map.take(found, [:zones]))
      {:refused, reason} -> Map.merge(checked, %{credential_check: "refused", credential_check_reason: reason})
      {:error, {:unknown_driver, name}} -> Map.merge(checked, %{credential_check: "refused", credential_check_reason: "No driver is named “#{name}”."})
    end
  end

  defp checked_event(kinds, account, now) do
    payload =
      %{account_id: account.id, name: account.name, result: account.credential_check, checked_at: account.credential_checked_at}
      |> Map.put(kinds.field, Map.get(account, kinds.field))
      |> put_present(:reason, account.credential_check_reason)
      |> put_present(:zones, account.credential_check == "ok" && Map.get(account, :zones))

    event(kinds.checked, payload, now)
  end

  defp put_present(map, _key, value) when value in [nil, false], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp index_credential(nil, _now), do: {:ok, []}

  defp index_credential(secret, now) do
    payload = %{secret_id: secret.id, kind: secret.kind, owner_id: secret.owner_id, name: nil}
    with :ok <- Store.insert(Secret, secret), do: {:ok, [event("infrastructure.secret_put", payload, now)]}
  end

  defp remove_account(account_entity, provider_field, account_id, type, users) do
    removal = %{entity: account_entity, provider_field: provider_field, type: type, now: now()}

    fn -> delete_account(removal, account_id, users) end
    |> Store.write()
    |> case do
      {:ok, account, _events} ->
        if account.credential_secret_id, do: Vault.delete(account.credential_secret_id)
        {:ok, account}

      error ->
        error
    end
  end

  defp delete_account(removal, account_id, users) do
    with %{} = account <- Store.get(removal.entity, account_id) || {:error, {:not_found, account_id}},
         [] <- Enum.map(users.(), &user_name/1) do
      :ok = Store.delete(removal.entity, account_id)
      if account.credential_secret_id, do: :ok = Store.delete(Secret, account.credential_secret_id)
      payload = %{account_id: account_id, name: account.name, secret_id: account.credential_secret_id}
      {:ok, account, [event(removal.type, Map.put(payload, removal.provider_field, Map.get(account, removal.provider_field)), removal.now)]}
    else
      {:error, reason} -> {:error, reason}
      in_use -> {:error, {:account_in_use, in_use}}
    end
  end

  # What a refused Remove names: a host by its name, an environment by its repository and its name.
  defp user_name(%{repository_id: repository_id, name: name}), do: "#{repository_id} #{name}"
  defp user_name(%{name: name}), do: name

  defp credentials(provider, given) when is_map(given) do
    fields = for %{"name" => name} <- provider.credential_fields || [], do: name
    given = Entity.data(given)
    missing = for field <- fields, not filled?(Map.get(given, field)), do: field
    unknown = Map.keys(given) -- fields

    cond do
      missing != [] -> {:error, {:missing_credential_fields, missing}}
      unknown != [] -> {:error, {:unknown_credential_fields, Enum.sort(unknown)}}
      fields == [] -> {:ok, nil}
      true -> {:ok, given}
    end
  end

  defp credentials(_provider, _given), do: {:error, :invalid_credentials}

  # Hosts

  defp token_owner(owner_id) do
    if Store.get(ProviderAccount, owner_id) || Store.get(Host, owner_id), do: :ok, else: {:error, {:unknown_owner, owner_id}}
  end

  defp usable_token(%{kind: "enrolment_token"} = secret, now) do
    cond do
      secret.used_at -> {:error, :enrolment_token_used}
      DateTime.compare(now, parse!(secret.expires_at)) != :lt -> {:error, :enrolment_token_expired}
      true -> {:ok, secret}
    end
  end

  defp usable_token(_secret, _now), do: {:error, :invalid_enrolment_token}

  # The token is checked again inside the transaction, so two enrolments with one token make one host.
  defp enrol(enrolment, attrs, now) do
    with {:ok, secret} <- usable_token(Store.get(Secret, enrolment.secret_id), now),
         {:ok, host} <- enrolled_host(secret.owner_id, enrolment, attrs, now) do
      {:ok, _secret} = Store.update(Secret, secret.id, %{used_at: DateTime.to_iso8601(now)}, now)
      payload = %{host_id: host.id, provider_account_id: host.provider_account_id, name: host.name, secret_id: secret.id}
      {:ok, host, [event("infrastructure.host_enrolled", payload, now)]}
    end
  end

  defp enrolled_host(owner_id, enrolment, attrs, now) do
    agent = %{
      enrolled_at: DateTime.to_iso8601(now),
      agent_credential_id: enrolment.credential_id,
      agent_credential_hash: enrolment.hash,
      agent_version: attr(attrs, :agent_version)
    }

    # The name and port it enrolled at: where Symphony's address moves it from, until its command
    # stream says otherwise (`SymphonyElixir.Infrastructure.Address`).
    agent = if reached = attr(attrs, :reached_at), do: Map.put(agent, :reached_at, reached), else: agent

    case {Store.get(Host, owner_id), Store.get(ProviderAccount, owner_id)} do
      {%{} = host, _account} ->
        Store.update(Host, host.id, Map.merge(agent, operator_access(host, enrolment.secret_id)), now)

      {nil, %{} = account} ->
        with {:ok, name} <- name(attrs) do
          fields = Map.merge(agent, %{name: name, kind: host_kind(attrs), provider_account_id: account.id, created_by: "person", ingress_mode: attr(attrs, :ingress_mode) || "tunnel"})
          host = Entity.new(Host, fields, now)
          :ok = Store.insert(Host, host)
          {:ok, host}
        end

      {nil, nil} ->
        {:error, {:unknown_owner, owner_id}}
    end
  end

  # A new agent enrolled: the access on record is an earlier one's, and it has yet to report its own.
  defp operator_access(host, secret_id) do
    changes =
      case Map.get(host, :last_report) do
        %{"operator_access" => _earlier} = last_report -> %{last_report: OperatorSession.forget_access(last_report)}
        _none -> %{}
      end

    if Map.get(host, :operator_access_token_id) == secret_id,
      do: Map.merge(changes, %{operator_access_token_id: nil, operator_access_minted_at: nil}),
      else: changes
  end

  # What an agent enrols as: a machine (a Windows PC that owns a host VM) when it says so, else a host.
  defp host_kind(attrs), do: if(attr(attrs, :kind) == "machine", do: "machine", else: "host")

  # A key starting with "@" names no repository (`@symphony` is Symphony's own scope), so it opens no secret to a host.
  defp host_repositories(host_id) do
    Environment
    |> Store.where(:host_id, host_id)
    |> Enum.map(& &1.repository_id)
    |> Enum.reject(&String.starts_with?(&1, "@"))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp credential_host(credential_id), do: Enum.find(Store.all(Host), &(&1.agent_credential_id == credential_id))

  defp agent_url(nil) do
    case AgentUrl.resolve() do
      nil -> {:error, :no_agent_url}
      url -> agent_url(url)
    end
  end

  defp agent_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, String.trim_trailing(url, "/")}

      _invalid ->
        {:error, {:invalid_agent_url, url}}
    end
  end

  defp agent_url(url), do: {:error, {:invalid_agent_url, url}}

  # The key a new machine joins the tailnet with, from the oldest network account; nil with none.
  defp tailnet_auth_key(valid_seconds) do
    case Store.read(&network_account/0) do
      nil ->
        {:ok, nil}

      {account, provider} ->
        with {:ok, credentials} <- stored_credentials(account.credential_secret_id),
             request = %{credentials: credentials, provider: provider, seconds: valid_seconds},
             {:ok, key} <- Tailscale.auth_key(request) do
          {:ok, key}
        else
          {:refused, reason} -> {:error, {:credential_refused, reason}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp network_account do
    networks = for %{role: "network", driver: "tailscale"} = provider <- Store.all(Provider), into: %{}, do: {provider.id, provider}

    Enum.find_value(Store.all(ProviderAccount), fn account ->
      if provider = networks[account.provider_id], do: {account, provider}
    end)
  end

  defp read_report(report, now) do
    status = attr(report, :status)
    services = attr(report, :services) || %{}
    machine = attr(report, :machine) || %{}
    host_vm_entries = HostVmReports.read(attr(report, :host_vms), attr(report, :host_vm))

    if status in @report_statuses and is_map(services) and is_map(machine) and Enum.all?(services, fn {_name, state} -> is_binary(state) end) do
      {:ok,
       %{
         status: status,
         services: Map.new(services, fn {name, state} -> {to_string(name), state} end),
         services_read_at: services_read_at(attr(report, :services_age_ms), now),
         machine: machine_figures(machine),
         capacity: capacity(attr(report, :capacity)),
         host_manifest_id: text_or_nil(attr(report, :host_manifest_id)),
         error: text_or_nil(attr(report, :error)),
         agent_version: text_or_nil(attr(report, :agent_version)),
         agent_digest: digest_or_nil(attr(report, :agent_digest)),
         agent_arch: if(attr(report, :agent_arch) in AgentBinary.arches(), do: attr(report, :agent_arch)),
         agent_started_at: text_or_nil(attr(report, :agent_started_at)),
         host_vm: HostVmReports.read_vm(attr(report, :host_vm)),
         host_vms: listed_vms(attr(report, :host_vms), host_vm_entries),
         deletes_vms: true_or_nil(attr(report, :deletes_vms)),
         first_vm_deleted: true_or_nil(attr(report, :first_vm_deleted)),
         macos_vms: MacosVms.read_report(attr(report, :macos_vms)),
         macos_image: MacosVms.read_image(attr(report, :macos_image)),
         hardware_id: text_or_nil(attr(report, :hardware_id)),
         operator_access: OperatorSession.read_report(attr(report, :operator_access)),
         contents: HostContents.read_report(attr(report, :contents), now),
         host_commands: true_or_nil(attr(report, :host_commands)),
         vm_sessions: true_or_nil(attr(report, :vm_sessions)),
         host_vm_entries: host_vm_entries,
         runs: runs(attr(report, :runs)),
         github_runner: Runners.read_readiness(attr(report, :github_runner)),
         github_runners: Runners.read_report(attr(report, :github_runners), attr(report, :github_runner)),
         job_vm_fence: job_vm_fence(attr(report, :job_vm_fence)),
         vm_check: VmCheck.read_report(attr(report, :vm_check)),
         unclosed_passes: UnclosedPasses.read(attr(report, :unclosed_passes)),
         desktop: DesktopTurns.read(attr(report, :desktop)),
         carries_deploys: true_or_nil(attr(report, :carries_deploys)),
         moves_sites: true_or_nil(attr(report, :moves_sites)),
         site_data: EnvironmentMove.read_report(attr(report, :site_data)),
         data_bytes: data_bytes(attr(report, :data_bytes)),
         deploys: Deploys.read_report(attr(report, :deploys), attr(report, :adopted)),
         carries_undo: true_or_nil(attr(report, :carries_undo)),
         carries_removals: true_or_nil(attr(report, :carries_removals)),
         removals: EnvironmentRemoval.read_report(attr(report, :removals)),
         stopping: texts_or_nil(attr(report, :stopping)),
         file_storage: file_storage(attr(report, :file_storage)),
         usage: ServiceUsage.read_report(attr(report, :usage)),
         usage_minutes: UsageMinute.read_report(attr(report, :usage_minutes)),
         vm_diagnostics: UsageFiles.read_diagnostics(attr(report, :vm_diagnostics)),
         missed_reports: missed_reports(attr(report, :missed_reports))
       }}
    else
      {:error, :invalid_report}
    end
  end

  # The reports the agent sent before this one and got no answer to, in one sentence; nil for none.
  defp missed_reports(%{"count" => count, "since" => since, "error" => error}) when is_integer(count) and count > 0 and is_binary(since) and is_binary(error),
    do: "Its last #{count} reports since #{since} got no answer: #{String.slice(error, 0, 1000)}"

  defp missed_reports(_none), do: nil

  # Where a Mac's network fence for its job VMs stands, as its agent says: a state the app knows, and its texts.
  defp job_vm_fence(%{"state" => state} = fence) when state in ~w(installed ready_to_install fetching failed) do
    for {key, value} <- Map.take(fence, ~w(state source version sha256 problem)), is_binary(value) and value != "", into: %{} do
      {key, String.slice(value, 0, 1000)}
    end
  end

  defp job_vm_fence(_none), do: nil

  # Whether the host can hold a site's file storage, and the disk it has to give; nil from an agent before it.
  defp file_storage(%{"ready" => true, "room_gb" => room_gb}) when is_integer(room_gb), do: %{"ready" => true, "room_gb" => room_gb}
  defp file_storage(%{"ready" => false} = readiness), do: %{"ready" => false, "reason" => text_or_nil(readiness["reason"]) || "its agent did not say why"}
  defp file_storage(_none), do: nil

  # Kept only when the agent lists its VMs: that is how an agent that tells one from another is known.
  defp listed_vms(host_vms, entries) when is_list(host_vms), do: Enum.map(entries, & &1.vm)
  defp listed_vms(_none, _entries), do: nil

  defp data_bytes(%{} = held), do: for({project, bytes} when is_binary(project) and is_integer(bytes) <- held, into: %{}, do: {project, bytes})
  defp data_bytes(_none), do: %{}

  # By Symphony's clock: a report says how long before it they were read.
  defp services_read_at(age, now) when is_integer(age) and age >= 0, do: now |> DateTime.add(-age, :millisecond) |> DateTime.to_iso8601()
  defp services_read_at(_not_read, _now), do: nil

  # None is an answer; a report without the list, from an agent before it, says nothing.
  defp texts_or_nil(texts) when is_list(texts), do: Enum.filter(texts, &is_binary/1)
  defp texts_or_nil(_none), do: nil

  defp true_or_nil(true), do: true
  defp true_or_nil(_other), do: nil

  defp record_report(host_id, report, credential_id, now) do
    case Store.get(Host, host_id) do
      nil ->
        {:error, {:unknown_host, host_id}}

      %{agent_credential_id: current} when credential_id not in [nil, current] ->
        {:error, :unauthorized}

      host ->
        last_report =
          report.machine
          |> Map.put("services", report.services)
          |> Map.put("status", report.status)
          |> put_present("error", report.error)
          |> put_present("services_read_at", report.services_read_at)
          |> put_capacity(report.capacity)
          |> put_present("host_vm", report.host_vm)
          |> put_present("host_vms", report.host_vms)
          |> put_present("deletes_vms", report.deletes_vms)
          |> put_present("first_vm_deleted", report.first_vm_deleted)
          |> put_present("macos_vms", report.macos_vms)
          |> put_present("macos_image", report.macos_image)
          |> put_present("operator_access", OperatorSession.accept_report(host, report.operator_access, report.agent_started_at))
          |> put_present("contents", HostContents.keep((Map.get(host, :last_report) || %{})["contents"], report.contents))
          |> put_present("host_commands", report.host_commands)
          |> put_present("vm_sessions", report.vm_sessions)
          |> put_present("runs", report.runs)
          |> put_present("github_runner", report.github_runner)
          |> put_present("job_vm_fence", report.job_vm_fence)
          |> put_present("unclosed_passes", report.unclosed_passes)
          |> put_present("desktop", report.desktop)
          |> put_present("vm_check", report.vm_check)
          |> put_present("agent_started_at", report.agent_started_at)
          |> put_present("carries_deploys", report.carries_deploys)
          |> put_present("moves_sites", report.moves_sites)
          |> put_present("data_bytes", if(report.data_bytes != %{}, do: report.data_bytes))
          |> put_present("site_data", if(report.site_data != [], do: report.site_data))
          |> put_present("carries_undo", report.carries_undo)
          |> put_present("carries_removals", report.carries_removals)
          |> put_present("host_manifest_id", report.host_manifest_id)
          |> put_present("stopping", report.stopping)
          |> put_present("file_storage", report.file_storage)
          |> put_present("usage", report.usage && Map.take(report.usage, ["now", "storage_mb"]))
          |> Map.merge(%{"deploys" => report.deploys.deploys, "adopted" => report.deploys.adopted, "removals" => report.removals})

        agent_version = report.agent_version || host.agent_version
        reported_at = DateTime.to_iso8601(now)
        {recovered, recovery_events} = HostVm.end_recovery(host, report.agent_started_at, now)
        build = %{agent_version: agent_version, agent_digest: report.agent_digest, agent_arch: report.agent_arch}
        heartbeat = Map.merge(%{last_reported_at: reported_at, last_report: last_report, silent_at: nil}, build) |> Map.merge(recovered) |> Map.merge(HostVm.heard(host, now))
        heartbeat = put_present(heartbeat, :hardware_id, report.hardware_id)
        heartbeat = Map.put(heartbeat, :macos_vm_deletes, MacosVms.deletes_after(host, last_report))
        changes = [&host_vm_state_events/3, &macos_vm_events/3, &desktop_events/3]
        vm_events = Enum.flat_map(changes, & &1.(host, last_report, now))
        host_silent_at = Map.get(host, :silent_at)
        {:ok, host} = Store.update(Host, host_id, heartbeat, now)
        :ok = ServiceUsage.record(host_id, report.usage, now)
        :ok = log_missed_reports(host_id, report.missed_reports)
        heard_again = heard_again_events(host_id, host_silent_at, report.missed_reports, now)
        {:ok, host, report_events(host_id, report, now) ++ vm_events ++ recovery_events ++ heard_again}
    end
  end

  defp log_missed_reports(_host_id, nil), do: :ok
  defp log_missed_reports(host_id, why), do: Logger.warning("host_reports_missed host_id=#{host_id} reason=#{inspect(why)}")

  # A host recorded silent that reports again: an event, so a client showing it offline reads it again, with why its
  # reports did not come when its agent knows.
  defp heard_again_events(host_id, silent_at, cause, now) when is_binary(silent_at),
    do: [event("infrastructure.host_heard_again", put_present(%{host_id: host_id, silent_at: silent_at}, :cause, cause), now)]

  defp heard_again_events(_host_id, nil, _cause, _now), do: []

  # Each host VM of a machine that changed state (off, running…) since its last report: an event, so a client
  # showing it reads it again.
  defp host_vm_state_events(machine, last_report, now) do
    previous = Map.new(HostVmReports.vms(machine), &{&1["name"], &1["state"]})

    for %{"state" => state, "name" => name} = vm <- HostVmReports.vms_in(last_report), previous[name] != state do
      payload = %{machine_id: machine.id, name: name, state: state} |> put_present(:previous_state, previous[name]) |> put_present(:host_id, vm["host_id"])
      event("infrastructure.host_vm_state_changed", payload, now)
    end
  end

  # A Mac whose ticket VMs, job VMs or saved copy changed since its last report: an event, so a client showing them
  # the host again.
  defp macos_vm_events(machine, last_report, now),
    do: if(MacosVms.changed?(machine, last_report), do: [MacosVms.event(%{host_id: machine.id}, now)], else: [])

  # A host whose desktop is held, held by another program or free again, or has another's turn or others
  # waiting, since its last report: an event, so a client showing the host reads it again. A program that
  # comes back under another pid is no change.
  defp desktop_events(host, last_report, now) do
    previous = Map.get(host, :last_report) || %{}
    same_holders = UnclosedPasses.holding_programs(previous) == UnclosedPasses.holding_programs(last_report)

    if same_holders and previous["desktop"] == last_report["desktop"] do
      []
    else
      turn = get_in(DesktopTurns.get_named_turns(last_report), ["holder", "name"])
      held_by = UnclosedPasses.held_by(last_report)
      payload = %{host_id: host.id} |> put_present(:held_by, held_by) |> put_present(:turn, turn)
      [event("infrastructure.host_desktop_changed", payload, now)]
    end
  end

  # A row and an event only when the report says something the last one did not.
  defp report_events(host_id, report, now) do
    fields = Map.take(report, [:host_manifest_id, :status, :services, :error])
    previous = HostReport |> Store.where(:host_id, host_id) |> List.last()

    if previous && Map.take(previous, Map.keys(fields)) == fields do
      []
    else
      row = Entity.new(HostReport, Map.merge(fields, %{host_id: host_id, machine: report.machine}), now)
      :ok = Store.insert(HostReport, row)
      environment_ids = settle_environments(host_id, report, now)

      payload =
        %{host_report_id: row.id, host_id: host_id, status: report.status, environment_ids: environment_ids}
        |> put_present(:host_manifest_id, report.host_manifest_id)

      [event("infrastructure.host_reported", payload, now)]
    end
  end

  # The environments of the reported manifest that are still on this host, brought to what the report says.
  defp settle_environments(host_id, %{host_manifest_id: manifest_id} = report, now) when is_binary(manifest_id) do
    case Store.get(HostManifest, manifest_id) do
      %{host_id: ^host_id, environment_revision_ids: revision_ids} ->
        for revision_id <- revision_ids,
            %{environment_id: environment_id} <- [Store.get(EnvironmentRevision, revision_id)],
            %{host_id: ^host_id} = environment <- [Store.get(Environment, environment_id)],
            changes <- [settled(report, revision_id)],
            Map.take(environment, Map.keys(changes)) != changes do
          {:ok, _environment} = Store.update(Environment, environment_id, changes, now)
          environment_id
        end

      _other ->
        []
    end
  end

  defp settle_environments(_host_id, _report, _now), do: []

  defp settled(%{status: "live"}, revision_id), do: %{applied_revision_id: revision_id, status: "live", cause: nil}
  defp settled(%{status: "failed", error: error}, _revision_id), do: %{status: "failed", cause: error}
  defp settled(%{status: "applying"}, _revision_id), do: %{status: "applying"}

  # The machine's figures, and the platform its machine runs it on (`vm_platform`: Hyper-V, OrbStack
  # or none), which places the runs that need one (`SymphonyElixir.RemoteRuns.Placement`).
  defp machine_figures(machine) do
    figures =
      for {field, value} <- machine, to_string(field) in @machine_fields, is_number(value), into: %{} do
        {to_string(field), value}
      end

    case attr(machine, :vm_platform) do
      platform when platform in @vm_platforms -> Map.put(figures, "vm_platform", platform)
      _unknown -> figures
    end
  end

  # The slots a host's agent reported for runs of its kind; nil for none or one that doesn't read as
  # slots of a kind, which places no run on the host.
  defp capacity(%{} = capacity) do
    kind = attr(capacity, :host_kind)
    total = attr(capacity, :slots_total)
    used = attr(capacity, :slots_used)

    if kind in @host_kinds and is_integer(total) and total >= 0 and is_integer(used) and used >= 0 do
      %{"host_kind" => kind, "slots_total" => total, "slots_used" => used, "capabilities" => capabilities(attr(capacity, :capabilities))}
      |> Map.merge(runner_facts(String.to_existing_atom(kind), capacity))
      |> Map.merge(place_facts(capacity))
    end
  end

  defp capacity(_capacity), do: nil

  # The sandboxes on the host, whether its agent counts a place as held by a run that is going and never by a sandbox
  # (`places_by_runs`), and the memory it has left (`SymphonyElixir.RemoteRuns.Places`), from an agent that says.
  defp place_facts(capacity) do
    sandboxes = attr(capacity, :sandboxes)
    available = attr(capacity, :memory_available_mb)
    facts = if is_list(sandboxes), do: %{"sandboxes" => Enum.filter(sandboxes, &is_binary/1)}, else: %{}
    facts = if attr(capacity, :places_by_runs) == true, do: Map.put(facts, "places_by_runs", true), else: facts
    if is_integer(available) and available >= 0, do: Map.put(facts, "memory_available_mb", available), else: facts
  end

  # What picks a run's runner and image on the host: the platform its sandboxes run, one of its
  # kind's runner platforms (`RunnerTarball.platforms/1`), the run images it holds, and how it
  # stands with the pinned Claude Code (`claude_code`: `version`, `state`, and `error` and
  # `next_attempt_at` when it reports them). A platform that is not one is left out, and the host's
  # runs wait for one; so is a Claude Code status that does not read as one.
  defp runner_facts(kind, capacity) do
    platform = attr(capacity, :platform)
    images = for image <- List.wrap(attr(capacity, :run_images)), is_binary(image), do: image
    facts = %{"run_images" => images}
    facts = if platform in RunnerTarball.platforms(kind), do: Map.put(facts, "platform", platform), else: facts

    case claude_code_status(attr(capacity, :claude_code)) do
      nil -> facts
      status -> Map.put(facts, "claude_code", status)
    end
  end

  @claude_code_states ~w(fetching ready retrying mismatch)

  defp claude_code_status(%{} = status) do
    version = attr(status, :version)
    state = attr(status, :state)

    if is_binary(version) and state in @claude_code_states do
      reported = [version: version, state: state, error: attr(status, :error)]
      reported = reported ++ [next_attempt_at: attr(status, :next_attempt_at)]

      for {key, value} <- reported,
          is_binary(value),
          into: %{},
          do: {Atom.to_string(key), value}
    end
  end

  defp claude_code_status(_status), do: nil

  # What the host offers runs beyond its kind (`node` => "24", `accessibility-grant` => "true"),
  # which placement checks a run's needs against; a value that is not text is dropped.
  defp capabilities(%{} = capabilities), do: for({name, value} <- capabilities, is_binary(value), into: %{}, do: {to_string(name), value})
  defp capabilities(_capabilities), do: %{}

  # The runs the host holds, each saying whether it is starting and whether its runner is gone, how
  # a runner its host saw end ended (`runner_end/1`), what its sandbox used when the system stopped it for memory
  # (`out_of_memory_mb`) and what was guaranteed to it (`guaranteed_memory_mb`), whether the host
  # restarted since its runner was started (`host_restarted`), which is what ended that
  # runner, and the setup steps of its start
  # (`SetupSteps.read/1`); an entry that is not one is dropped. nil when the report has none: an
  # agent before it says nothing of its runs.
  defp runs(runs) when is_list(runs) do
    for %{} = run <- runs, run_id = attr(run, :run_id), filled?(run_id) do
      reported =
        %{"run_id" => run_id, "starting" => attr(run, :starting) == true, "runner_gone" => attr(run, :runner_gone) == true}
        |> put_present("runner_end", runner_end(attr(run, :runner_end)))
        |> put_present("out_of_memory_mb", megabytes(attr(run, :out_of_memory_mb)))
        |> put_present("guaranteed_memory_mb", megabytes(attr(run, :guaranteed_memory_mb)))
        |> put_present("host_restarted", if(attr(run, :host_restarted) == true, do: true))

      case SetupSteps.read(attr(run, :setup_steps)) do
        [_ | _] = steps -> Map.put(reported, "setup_steps", steps)
        _none -> reported
      end
    end
  end

  defp runs(_runs), do: nil

  defp megabytes(megabytes) when is_integer(megabytes) and megabytes > 0, do: megabytes
  defp megabytes(_none), do: nil

  # How a run's runner process ended, as its host saw it: its exit `status` ("exit status 1") and
  # the end of what it printed (`output`, the agent's last lines of it, kept to
  # `@runner_output_max` characters from its end). Text a sandbox wrote: data, never read as more.
  defp runner_end(%{} = runner_end) do
    case {attr(runner_end, :status), attr(runner_end, :output)} do
      {status, output} when is_binary(status) and status != "" ->
        output = if is_binary(output), do: output, else: ""
        %{"status" => String.slice(status, 0, 100), "output" => String.slice(output, -@runner_output_max, @runner_output_max)}

      _none ->
        nil
    end
  end

  defp runner_end(_none), do: nil

  # Each run's setup steps go to its waiting task, which records what is new (`SetupSteps`).
  defp notify_setup_steps(runs) when is_list(runs) do
    for %{"run_id" => run_id, "setup_steps" => steps} <- runs, do: HostRun.notify_setup_steps(run_id, steps)
    :ok
  end

  defp notify_setup_steps(_runs), do: :ok

  defp put_capacity(last_report, nil), do: last_report
  defp put_capacity(last_report, capacity), do: Map.put(last_report, "capacity", capacity)

  defp text_or_nil(value), do: if(filled?(value), do: value)

  # A SHA-256 as lowercase hex, else nil.
  defp digest_or_nil(value), do: if(is_binary(value) and value =~ ~r/\A[0-9a-f]{64}\z/, do: value)

  defp put_manifest(host_id, rendered, now) do
    projects = Enum.map(rendered.projects, &HostProjects.manifest_project/1)
    content = rendered |> Map.take([:deploys, :adopted, :networks, :removals, :reserved_memory_mb]) |> Map.put(:projects, projects)
    # Only with a move: the manifest of a host without one stays the one it has.
    content = if rendered.site_data == [], do: content, else: Map.put(content, :site_data, rendered.site_data)
    content = if rendered.pull_ahead == [], do: content, else: Map.put(content, :pull_ahead, rendered.pull_ahead)
    # With nothing to remove it is what it was before a manifest could say so: an update of Symphony changes no host.
    digested = if content.removals == [], do: Map.delete(content, :removals), else: content
    digest = hash(:erlang.term_to_binary({digested, rendered.revision_ids}, [:deterministic]))

    case HostManifest |> Store.where(:host_id, host_id) |> List.last() do
      %{digest: ^digest} = manifest ->
        {:ok, manifest, []}

      _changed ->
        fields =
          Map.merge(content, %{
            host_id: host_id,
            environment_revision_ids: rendered.revision_ids,
            images: (Enum.flat_map(rendered.projects, & &1["images"]) ++ Enum.flat_map(rendered.deploys, & &1["images"])) |> Enum.uniq() |> Enum.sort(),
            secret_names: for(project <- projects ++ Enum.map(rendered.deploys, & &1["project"]), secret <- project["secrets"], uniq: true, do: secret["name"]) |> Enum.sort(),
            digest: digest
          })

        manifest = Entity.new(HostManifest, fields, now)
        payload = %{host_manifest_id: manifest.id, host_id: host_id, environment_revision_ids: rendered.revision_ids}
        insert_with_events(HostManifest, manifest, manifest, [event("infrastructure.host_manifest_rendered", payload, now)])
    end
  end

  defp application_secret(name), do: Enum.find(Store.where(Secret, :kind, "application_secret"), &(&1.name == name))

  # Environments

  defp used_environment_view(environment), do: environment |> environment_view() |> Map.put(:usage, Store.where(ServiceUsage, :environment_id, environment.id))

  defp environment_view(environment) do
    deploys = Deploys.of_environment(environment.id)

    %{
      environment: environment,
      deploys: deploys,
      revision: environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id),
      host: environment.host_id && Store.get(Host, environment.host_id),
      live: Enum.find(deploys, &(&1.state == "live")),
      deploy: deploys |> Enum.filter(&(&1.kind == "deploy")) |> List.last(),
      adoption: deploys |> List.last() |> adoption(),
      move: with(%{} = move <- EnvironmentMove.last(environment.id), do: EnvironmentMove.view(move)),
      memory_mb: HostMemory.promised_to(environment)
    }
  end

  # A site being taken over, or that could not be: what the environment's status is then about.
  defp adoption(%{kind: "adopted", state: state}) when state in ["running", "failed"], do: state
  defp adoption(_last), do: nil

  # Secrets

  defp putable(kind, _owner_or_name) when kind not in @kinds, do: {:error, {:unknown_secret_kind, kind}}
  defp putable("enrolment_token", _owner_or_name), do: {:error, {:minted_only, "enrolment_token"}}

  # `<repository>/<NAME>`, or Symphony's own `@symphony/<NAME>`: no repository key starts with "@",
  # so no other scope starting with it names anything.
  defp putable("application_secret", name) do
    case String.split(name, "/", parts: 2) do
      [@symphony_scope, secret] when secret != "" -> :ok
      ["@" <> _scope, _secret] -> {:error, {:invalid_secret_name, name}}
      [repository, secret] when repository != "" and secret != "" -> :ok
      _other -> {:error, {:invalid_secret_name, name}}
    end
  end

  defp putable(_kind, owner_id), do: if(filled?(owner_id), do: :ok, else: {:error, :missing_owner})

  # `fields` are the index row's own (the Claude token's `expires_at`), set again at each put.
  # One at a time for each secret, so that two first puts make one row.
  defp store_secret(kind, key, value, now, fields \\ %{}, check \\ fn -> :ok end) do
    :global.trans({{__MODULE__, :store_secret, kind, key}, self()}, fn -> write_secret(kind, key, value, now, fields, check) end, [node()])
  end

  defp write_secret(kind, {field, value_of_key} = key, value, now, fields, check) do
    existing = Store.read(fn -> Enum.find(Store.where(Secret, :kind, kind), &(Map.get(&1, field) == value_of_key)) end)
    secret_id = (existing && existing.id) || Entity.new_id("sec", now)
    secret = Entity.new(Secret, Map.merge(fields, %{id: secret_id, kind: kind, owner_id: owner(key), name: name_of(key)}), now)
    payload = %{secret_id: secret_id, kind: kind, owner_id: secret.owner_id, name: secret.name}

    event = event("infrastructure.secret_put", payload, now)

    with_value(secret_id, value, fn ->
      with :ok <- check.(), do: index_secret(existing, secret, fields, event, now)
    end)
  end

  defp index_secret(nil, secret, _fields, event, _now) do
    with :ok <- Store.insert(Secret, secret), do: {:ok, secret.id, [event]}
  end

  # A secret put again is a new value: a refusal of the one it replaces no longer holds.
  defp index_secret(_existing, secret, fields, event, now) do
    with {:ok, _updated} <- Store.update(Secret, secret.id, Map.put(fields, :refused_at, nil), now), do: {:ok, secret.id, [event]}
  end

  # Keeps `value` under `secret_id` in the secret store, then runs `write` (`Store.write/1`): the
  # value and the rows that name it are kept together or not at all. The value goes first, so a
  # record never names a value that is not there; when the write fails, the id gets back the value
  # it held before, or none.
  defp with_value(secret_id, value, write) do
    previous = Vault.fetch(secret_id)

    with :ok <- Vault.put(secret_id, value) do
      case Store.write(write) do
        {:ok, result, _events} ->
          {:ok, result}

        {:error, reason} ->
          _restored = restore(secret_id, previous)
          {:error, reason}
      end
    end
  end

  defp restore(secret_id, {:ok, previous}), do: Vault.put(secret_id, previous)
  defp restore(secret_id, _none), do: Vault.delete(secret_id)

  defp owner({:owner_id, owner_id}), do: owner_id
  defp owner(_key), do: nil
  defp name_of({:name, name}), do: name
  defp name_of(_key), do: nil

  # Shared

  # Inside `Store.write/1`: inserts `record` and answers `result` with `events`, or why it could not.
  defp insert_with_events(entity, record, result, events) do
    with :ok <- Store.insert(entity, record), do: {:ok, result, events}
  end

  defp drop_events({:ok, result, _events}), do: {:ok, result}
  defp drop_events(error), do: error

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end

  defp name(attrs) do
    name = attr(attrs, :name)
    if filled?(name), do: {:ok, String.trim(name)}, else: {:error, :missing_name}
  end

  defp attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
  defp filled?(value), do: is_binary(value) and String.trim(value) != ""
  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  defp hash(credential), do: :sha256 |> :crypto.hash(credential) |> Base.encode16(case: :lower)
  defp parse!(iso), do: iso |> DateTime.from_iso8601() |> elem(1)
  defp now, do: DateTime.utc_now()
end
