defmodule SymphonyElixir.Infrastructure do
  @moduledoc """
  Symphony's infrastructure module: the one module callers use. Its boundary document is
  `lib/symphony_elixir/infrastructure/README.md`; the design is `docs/design/infrastructure.md`.

  Providers and domain providers are data (seeded, `SymphonyElixir.Infrastructure.Seed`). An account
  at one holds its credential in the secret store (`SymphonyElixir.Infrastructure.Secrets.Store`)
  and only the secret's id in its record. A host enrols with a one-hour, single-use token; an
  environment is a repository's place on a host, saved as immutable revisions. A host knows no
  repository: the repositories on it are a query over environments (`repositories_on_host/1`).

  Every write is one transaction that also records its event on the infrastructure stream
  (`events/0`), in the same event store as the tickets' and on none of them; an event names ids and
  names, never a secret's value. The functions of the design that need a driver, OpenTofu, the host
  agent, a plan, an apply, a deploy or a rendered manifest answer `{:error, :not_yet}`.
  """

  alias SymphonyElixir.Infrastructure.{
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    Provider,
    ProviderAccount,
    Secret,
    Store
  }

  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.{RunStore, TicketEvents}
  alias SymphonyElixir.TicketEvents.Event

  @kinds ~w(provider_credential enrolment_token application_secret opentofu_state)
  # The fixed service catalogue (section 3.3 of the design): an environment composes from these.
  @catalogue ~w(site api worker postgres redis)
  @enrolment_token_seconds 3_600

  @typedoc "A record of one of the module's entities (`SymphonyElixir.Infrastructure.Entity`)."
  @type record :: Entity.record()

  @typedoc "Why a call was refused."
  @type error :: {:error, term()}

  @typedoc "A minted enrolment token: the token, answered once, its secret's id and its expiry."
  @type enrolment_token :: %{token: String.t(), secret_id: String.t(), expires_at: String.t()}

  # Providers

  @doc "The host providers (Magalu Cloud, Locaweb Cloud, Owned, ...), oldest first."
  @spec list_providers() :: [record()] | error()
  def list_providers, do: Store.read(fn -> Store.all(Provider) end)

  @doc "The domain providers (Cloudflare, ...), oldest first."
  @spec list_domain_providers() :: [record()] | error()
  def list_domain_providers, do: Store.read(fn -> Store.all(DomainProvider) end)

  # Accounts

  @doc """
  Adds an account at the host provider `provider_id`: `attrs` holds its `name`, its
  `default_region` and its `credentials`, one value for each of the provider's credential fields
  and none other. The credentials go to the secret store as one `provider_credential` secret; the
  account keeps its id. No credential check yet.
  """
  @spec add_provider_account(String.t(), map()) :: {:ok, record()} | error()
  def add_provider_account(provider_id, attrs) when is_binary(provider_id) and is_map(attrs) do
    add_account(Provider, ProviderAccount, :provider_id, provider_id, attrs, "infrastructure.provider_account_added")
  end

  @doc "Removes a host provider account and its credential. Refused while a host lives under it."
  @spec remove_provider_account(String.t()) :: {:ok, record()} | error()
  def remove_provider_account(account_id) when is_binary(account_id) do
    remove_account(ProviderAccount, :provider_id, account_id, "infrastructure.provider_account_removed", fn ->
      Store.where(Host, :provider_account_id, account_id)
    end)
  end

  @doc """
  Adds an account at the domain provider `domain_provider_id`: `attrs` holds its `name`, its
  `credentials` (as `add_provider_account/2` takes them) and the `zones` it sees.
  """
  @spec add_domain_provider_account(String.t(), map()) :: {:ok, record()} | error()
  def add_domain_provider_account(domain_provider_id, attrs) when is_binary(domain_provider_id) and is_map(attrs) do
    attrs = Map.put(attrs, :zones, attr(attrs, :zones) || [])
    add_account(DomainProvider, DomainProviderAccount, :domain_provider_id, domain_provider_id, attrs, "infrastructure.domain_provider_account_added")
  end

  @doc "Removes a domain provider account and its credential. Refused while an environment's current revision names it."
  @spec remove_domain_provider_account(String.t()) :: {:ok, record()} | error()
  def remove_domain_provider_account(account_id) when is_binary(account_id) do
    remove_account(DomainProviderAccount, :domain_provider_id, account_id, "infrastructure.domain_provider_account_removed", fn ->
      Environment
      |> Store.all()
      |> Enum.filter(fn environment ->
        revision = environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)
        get_in(revision || %{}, [:domain, "domain_provider_account_id"]) == account_id
      end)
    end)
  end

  @doc "Checks an account's credential with its driver: not yet."
  @spec check_provider_account(String.t()) :: error()
  def check_provider_account(_account_id), do: {:error, :not_yet}

  @doc "Checks a domain account's credential with its driver: not yet."
  @spec check_domain_provider_account(String.t()) :: error()
  def check_domain_provider_account(_account_id), do: {:error, :not_yet}

  # Hosts

  @doc "Every host, oldest first."
  @spec list_hosts() :: [record()] | error()
  def list_hosts, do: Store.read(fn -> Store.all(Host) end)

  @doc "The repositories with an environment on `host_id`, sorted: a host itself knows none."
  @spec repositories_on_host(String.t()) :: [String.t()] | error()
  def repositories_on_host(host_id) when is_binary(host_id), do: Store.read(fn -> host_repositories(host_id) end)

  @doc "Creates a host at a provider through its driver: not yet."
  @spec create_host(String.t(), map()) :: error()
  def create_host(_account_id, _attrs), do: {:error, :not_yet}

  @doc "Records what a host's agent reported: not yet."
  @spec report_host(String.t(), map()) :: error()
  def report_host(_host_id, _report), do: {:error, :not_yet}

  @doc """
  Mints an enrolment token for `owner_id`: a provider account (the host that enrols is new, under
  it) or a host (the host that enrols is that one). The token is single use and expires in an hour;
  its value is kept in the secret store and answered here once, with its expiry.
  """
  @spec mint_enrolment_token(String.t()) :: {:ok, enrolment_token()} | error()
  def mint_enrolment_token(owner_id) when is_binary(owner_id) do
    now = now()
    expires_at = now |> DateTime.add(@enrolment_token_seconds) |> DateTime.to_iso8601()
    secret_id = Entity.new_id("sec", now)
    value = random()

    secret = Entity.new(Secret, %{id: secret_id, kind: "enrolment_token", owner_id: owner_id, expires_at: expires_at}, now)
    minted = event("infrastructure.enrolment_token_minted", %{secret_id: secret_id, owner_id: owner_id, expires_at: expires_at}, now)

    with :ok <- Store.read(fn -> token_owner(owner_id) end),
         {:ok, :ok} <- with_value(secret_id, value, fn -> insert_with_events(Secret, secret, :ok, [minted]) end) do
      {:ok, %{token: secret_id <> "." <> value, secret_id: secret_id, expires_at: expires_at}}
    end
  end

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
  Saves the environment `name` of the repository `repository_id` as a new revision, creating the
  environment the first time, and answers the revision. `attrs` holds its `host_id`, its `services`
  (from the catalogue: #{Enum.join(@catalogue, ", ")}; a service that is absent is off), its
  `domain` (with its `domain_provider_account_id`), its `rollout`, who saved it (`saved_by`) and,
  optionally, the environment's `status`. The revision is the environment's current one; nothing is
  applied.
  """
  @spec save_environment(String.t(), String.t(), map()) :: {:ok, record()} | error()
  def save_environment(repository_id, name, attrs) when is_binary(repository_id) and is_binary(name) and is_map(attrs) do
    now = now()

    fn ->
      with :ok <- known(Host, attr(attrs, :host_id), :unknown_host),
           :ok <- catalogue(attr(attrs, :services) || %{}),
           :ok <- domain_account(attr(attrs, :domain)) do
        save_revision(repository_id, name, attrs, now)
      end
    end
    |> Store.write()
    |> drop_events()
  end

  @doc "The steps that bring an environment to its current revision: not yet."
  @spec plan_environment(String.t()) :: error()
  def plan_environment(_environment_id), do: {:error, :not_yet}

  @doc "Applies an environment's current revision: not yet."
  @spec apply_environment(String.t()) :: error()
  def apply_environment(_environment_id), do: {:error, :not_yet}

  @doc "Publishes a repository's tree to its environments: not yet."
  @spec publish_deploy(String.t(), String.t()) :: error()
  def publish_deploy(_repository_id, _tree), do: {:error, :not_yet}

  @doc "The manifest a host's agent fetches: not yet."
  @spec manifest_for_host(String.t()) :: error()
  def manifest_for_host(_host_id), do: {:error, :not_yet}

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

  # Accounts, shared by host and domain providers.

  defp add_account(provider_entity, account_entity, provider_field, provider_id, attrs, type) do
    now = now()
    account_id = Entity.new_id(account_entity.prefix(), now)

    with %{} = provider <- Store.read(fn -> Store.get(provider_entity, provider_id) end) || {:error, {:unknown_provider, provider_id}},
         {:ok, name} <- name(attrs),
         {:ok, credentials} <- credentials(provider, attr(attrs, :credentials) || %{}) do
      secret = credentials && Entity.new(Secret, %{id: Entity.new_id("sec", now), kind: "provider_credential", owner_id: account_id}, now)
      secret_id = secret && secret.id

      account =
        Entity.new(account_entity, Map.merge(Map.drop(attrs, [:credentials, "credentials"]), %{id: account_id, name: name, credential_secret_id: secret_id}), now)
        |> Map.put(provider_field, provider_id)

      payload = %{account_id: account_id, name: name, secret_id: secret_id} |> Map.put(provider_field, provider_id)

      # The credential's index row and the account are one write; the credential's value is taken
      # back out of the secret store when that write fails.
      write = fn -> write_account(secret, account_entity, account, event(type, payload, now), now) end

      if secret, do: with_value(secret_id, credentials, write), else: write |> Store.write() |> drop_events()
    end
  end

  defp write_account(secret, account_entity, account, added, now) do
    with {:ok, secret_events} <- index_credential(secret, now) do
      insert_with_events(account_entity, account, account, secret_events ++ [added])
    end
  end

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
         [] <- Enum.map(users.(), & &1.id) do
      :ok = Store.delete(removal.entity, account_id)
      if account.credential_secret_id, do: :ok = Store.delete(Secret, account.credential_secret_id)
      payload = %{account_id: account_id, name: account.name, secret_id: account.credential_secret_id}
      {:ok, account, [event(removal.type, Map.put(payload, removal.provider_field, Map.get(account, removal.provider_field)), removal.now)]}
    else
      {:error, reason} -> {:error, reason}
      in_use -> {:error, {:account_in_use, in_use}}
    end
  end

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

    case {Store.get(Host, owner_id), Store.get(ProviderAccount, owner_id)} do
      {%{} = host, _account} ->
        Store.update(Host, host.id, agent, now)

      {nil, %{} = account} ->
        with {:ok, name} <- name(attrs) do
          fields = Map.merge(agent, %{name: name, provider_account_id: account.id, created_by: "person", ingress_mode: attr(attrs, :ingress_mode) || "tunnel"})
          host = Entity.new(Host, fields, now)
          :ok = Store.insert(Host, host)
          {:ok, host}
        end

      {nil, nil} ->
        {:error, {:unknown_owner, owner_id}}
    end
  end

  defp host_repositories(host_id), do: Environment |> Store.where(:host_id, host_id) |> Enum.map(& &1.repository_id) |> Enum.uniq() |> Enum.sort()

  # Environments

  defp save_revision(repository_id, name, attrs, now) do
    environment = Environment |> Store.where(:repository_id, repository_id) |> Enum.find(&(&1.name == name))
    environment_id = (environment && environment.id) || Entity.new_id(Environment.prefix(), now)
    number = EnvironmentRevision |> Store.where(:environment_id, environment_id) |> Enum.map(& &1.number) |> Enum.max(fn -> 0 end)

    revision =
      Entity.new(
        EnvironmentRevision,
        %{
          environment_id: environment_id,
          number: number + 1,
          saved_by: attr(attrs, :saved_by),
          services: attr(attrs, :services) || %{},
          domain: attr(attrs, :domain),
          rollout: attr(attrs, :rollout)
        },
        now
      )

    :ok = Store.insert(EnvironmentRevision, revision)
    changes = %{host_id: attr(attrs, :host_id), current_revision_id: revision.id, status: attr(attrs, :status) || (environment && environment.status) || "draft"}
    {:ok, _environment} = put_environment(environment, environment_id, repository_id, name, changes, now)

    payload = %{environment_id: environment_id, repository_id: repository_id, name: name, revision_id: revision.id, number: revision.number, host_id: changes.host_id}
    {:ok, revision, [event("infrastructure.environment_saved", payload, now)]}
  end

  defp put_environment(nil, id, repository_id, name, changes, now) do
    environment = Entity.new(Environment, Map.merge(changes, %{id: id, repository_id: repository_id, name: name}), now)
    with :ok <- Store.insert(Environment, environment), do: {:ok, environment}
  end

  defp put_environment(_environment, id, _repository_id, _name, changes, now), do: Store.update(Environment, id, changes, now)

  defp catalogue(services) when is_map(services) do
    case services |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in @catalogue)) do
      [] -> :ok
      unknown -> {:error, {:unknown_services, Enum.sort(unknown)}}
    end
  end

  defp catalogue(_services), do: {:error, :invalid_services}

  defp domain_account(nil), do: :ok

  defp domain_account(domain) when is_map(domain) do
    domain |> Entity.data() |> Map.get("domain_provider_account_id") |> then(&known(DomainProviderAccount, &1, :unknown_domain_provider_account))
  end

  defp domain_account(_domain), do: {:error, :invalid_domain}

  defp known(entity, id, reason) do
    if is_binary(id) and Store.get(entity, id), do: :ok, else: {:error, {reason, id}}
  end

  # Secrets

  defp putable(kind, _owner_or_name) when kind not in @kinds, do: {:error, {:unknown_secret_kind, kind}}
  defp putable("enrolment_token", _owner_or_name), do: {:error, {:minted_only, "enrolment_token"}}

  defp putable("application_secret", name) do
    case String.split(name, "/", parts: 2) do
      [repository, secret] when repository != "" and secret != "" -> :ok
      _other -> {:error, {:invalid_secret_name, name}}
    end
  end

  defp putable(_kind, owner_id), do: if(filled?(owner_id), do: :ok, else: {:error, :missing_owner})

  defp store_secret(kind, {field, value_of_key} = key, value, now) do
    existing = Store.read(fn -> Enum.find(Store.where(Secret, :kind, kind), &(Map.get(&1, field) == value_of_key)) end)
    secret_id = (existing && existing.id) || Entity.new_id("sec", now)
    secret = Entity.new(Secret, %{id: secret_id, kind: kind, owner_id: owner(key), name: name_of(key)}, now)
    payload = %{secret_id: secret_id, kind: kind, owner_id: secret.owner_id, name: secret.name}

    with_value(secret_id, value, fn -> index_secret(existing, secret, event("infrastructure.secret_put", payload, now), now) end)
  end

  defp index_secret(nil, secret, event, _now) do
    with :ok <- Store.insert(Secret, secret), do: {:ok, secret.id, [event]}
  end

  defp index_secret(_existing, secret, event, now) do
    with {:ok, _updated} <- Store.update(Secret, secret.id, %{}, now), do: {:ok, secret.id, [event]}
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
