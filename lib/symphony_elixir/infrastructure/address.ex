defmodule SymphonyElixir.Infrastructure.Address do
  @moduledoc """
  Symphony's public address: the one name GitHub's and Linear's webhooks and the hosts reach it at
  from outside, chosen in the Mac app's Settings › Symphony › Address and kept as state
  (`SymphonyElixir.Infrastructure.PublicAddress` rows), never in `symphony.yml`.

  It comes `via` one of two networks:

  - **Tailscale**, a network account: the name is this Mac's on the tailnet
    (`machine.tailnet.ts.net`), fixed by Tailscale, and Funnel publishes it
    (`SymphonyElixir.Infrastructure.Funnel`). Tailscale must run on this Mac, and Funnel serves
    ports 443, 8443 and 10000 only.
  - **Cloudflare**, a domain account: the name is a subdomain of a zone the account's token sees
    (`symphony.tp.dev.br`). Symphony keeps one tunnel named `symphony` on the zone's account, its
    ingress kept by Cloudflare, sets a proxied CNAME from the name to it, and runs its connector
    (`SymphonyElixir.Infrastructure.Tunnels`), the tunnel's token kept in the secret store.

  Only the public paths go out (`public_paths/0`): the two webhook paths, the health path, and the
  paths hosts use (`/agent`, `/join`, `/run-api`). The read and control APIs stay on the loopback.

  ## Switching

  `switch/2` is the one write: it checks the choice, keeps the address as `bringing_up` and answers
  at once; the switch then runs in a task, one at a time, each step written with its event on the
  infrastructure stream, so every view reads it again at once:

  1. bring the new address up (Funnel on; or the tunnel, its ingress, the DNS record and the
     connector);
  2. check it from outside (`SymphonyElixir.Infrastructure.Reachability`), with the tunnel
     connected and Funnel on, trying again every few seconds for a few minutes while DNS and the
     connector settle; a check that fails marks it `failed` with why, and nothing moves;
  3. make it the `active` address, the old one `retiring`;
  4. move the consumers to it: GitHub's webhooks (`SymphonyElixir.GitHub.WebhookSetup.move_to/2`),
     Linear's (`SymphonyElixir.Linear.WebhookAddress.move_to/2`), and the hosts. The address's agent
     channel becomes the `:host_agent` `url` that `SymphonyElixir.Infrastructure.AgentUrl` gives a
     host at enrolment (`hand_to_hosts/1`), unless the operator set that address
     (`SYMPHONY_AGENT_URL`: the hosts then stay where the operator put them). Every enrolled host
     that reaches Symphony through another of its addresses, or that hasn't connected since
     Symphony started (this Mac's own machine aside, which uses the loopback), is sent
     `agent.address` with the new agent channel on its command stream
     (`SymphonyElixir.Infrastructure.CommandStream`); the hosts wait until each one's command
     stream connects at the new name (`host_reached/3`, from the `Host` its stream came with).
     A host that declines it, or that hasn't connected there within a few minutes, is named, and
     still moves when it connects later. The runs going that were sent another of Symphony's names
     as their Run API address (`api_url`) keep the old address up too: they are `moving` until each
     one ends (`run_ended/2`, from `SymphonyElixir.RemoteRuns.Dispatcher.finish/1`), never on a timer;
  5. take the old address down, once every consumer moved, every host included: a consumer that
     didn't keeps it up, and choosing the address again retries.

  Choosing the address that is active again runs the same steps on it: it is checked, the consumers
  move, and any address still retiring goes down.

  At start the active and retiring addresses come up again: Funnel's paths and the tunnel's ingress
  point at the port Symphony listens on now, each connector runs, and the hosts the active address
  still waits for are sent `agent.address` again (the command stream keeps commands in memory). A
  switch a restart cut short is `failed`. A Funnel someone turned on by hand while Symphony had no
  address is adopted at start as the active address, so a switch takes it down. A connector that
  stops is written on its address at once, and the address is checked again.

  Each failure is a short cause, one line in the app: `No DNS record yet`, `DNS points elsewhere`,
  `TLS refused`, `Health answered 502`, `Funnel off`, `Tunnel not connected`.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Config, HttpServer, Linear, RunStore}
  alias SymphonyElixir.GitHub.WebhookSetup
  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    CommandStream,
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Funnel,
    Host,
    Provider,
    ProviderAccount,
    PublicAddress,
    Reachability,
    Secret,
    Store,
    Tunnels
  }

  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.TicketEvents

  @public_paths ["/api/v1/github/webhook", "/api/v1/linear/webhook", Reachability.health_path(), "/agent", "/join", "/run-api"]
  @tunnel_name "symphony"
  @live ~w(bringing_up active retiring)
  @vias ~w(tailscale cloudflare)
  @consumers ~w(github linear hosts)
  @subdomain ~r/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/
  @attempts 36
  @wait_ms 5_000
  @host_wait_ms 180_000

  @typedoc "An address as the read API shows it."
  @type view :: %{required(atom()) => term()}

  @typedoc """
  What a switch reaches the world through, each replaceable in tests: `port` (Symphony's loopback
  port), `tailscale` (the CLI runner `Funnel` uses), `reachable` (`fn hostname -> :ok | {:error,
  sentence} end`), `tunnels` (the `Tunnels` server), `install` (`fn -> {:ok, path} | {:error,
  sentence} end`), `github` and `linear` (`fn url -> :ok | :none | {:error, sentence} end`),
  `command` (`fn host_id, command -> _ end`, which sends a host's agent a command), `reached` (`fn ->
  %{host_id => hostname} end`, the name each host's command stream last connected at),
  `host_wait_ms` (how long the hosts have to connect at the new name), `attempts`, `wait_ms` and
  `sleep`.
  """
  @type deps :: %{required(atom()) => term()}

  # Reads

  @doc "The paths the public address serves; every other path answers 404 there."
  @spec public_paths() :: [String.t()]
  def public_paths, do: @public_paths

  @doc "The active address's `https://` URL, or nil when Symphony has none."
  @spec public_url() :: String.t() | nil
  def public_url do
    case active() do
      %{hostname: hostname} -> "https://" <> hostname
      nil -> nil
    end
  end

  @doc "The agent channel at the active address (`<public_url>/agent`), or nil."
  @spec agent_url() :: String.t() | nil
  def agent_url, do: public_url() && public_url() <> "/agent"

  @doc """
  Makes `agent_url` (or nil) the address hosts enrol at: the `:host_agent` `url` key
  `SymphonyElixir.Infrastructure.AgentUrl.resolve/0` reads first. A `url` the operator set
  (`SYMPHONY_AGENT_URL`, or the configuration) is theirs and stays; one this module set is replaced
  or, with nil, removed.
  """
  @spec hand_to_hosts(String.t() | nil) :: :ok
  def hand_to_hosts(agent_url) do
    config = Application.get_env(:symphony_elixir, :host_agent, [])
    ours = Keyword.get(config, :url_from_address, false)

    config =
      cond do
        is_binary(config[:url]) and config[:url] != "" and not ours -> config
        is_binary(agent_url) -> config |> Keyword.put(:url, agent_url) |> Keyword.put(:url_from_address, true)
        true -> Keyword.drop(config, [:url, :url_from_address])
      end

    Application.put_env(:symphony_elixir, :host_agent, config)
  end

  @doc "The active address's record, or nil."
  @spec active() :: map() | nil
  def active do
    case Store.read(fn -> PublicAddress |> Store.where(:state, "active") |> List.last() end) do
      %{} = record -> record
      _none -> nil
    end
  end

  @doc """
  What Settings › Symphony › Address shows: the `active` address, the `pending` one (the last
  chosen, while it comes up or after it failed), the `retiring` ones, the `choices` (each network
  and domain account it can come through), and Funnel's `funnel_ports`.
  """
  @spec view(keyword()) :: view()
  def view(opts \\ []) do
    deps = deps(opts)
    records = records()
    active = records |> Enum.filter(&(&1.state == "active")) |> List.last()

    %{
      active: address_view(active),
      pending: records |> pending(active) |> address_view(),
      retiring: for(%{state: "retiring"} = record <- records, do: address_view(record)),
      choices: choices(deps),
      funnel_ports: Funnel.ports()
    }
  end

  # The address a switch brings up, else the last one that failed since the active one last changed.
  defp pending(records, active) do
    Enum.find(records, &(&1.state == "bringing_up")) ||
      records
      |> Enum.filter(&(&1.state == "failed" and (active == nil or &1.updated_at > active.updated_at)))
      |> Enum.max_by(& &1.updated_at, fn -> nil end)
  end

  # A store that can't be read raises, as the other reads do.
  defp records, do: Store.read(fn -> Store.all(PublicAddress) end)

  defp address_view(nil), do: nil

  defp address_view(record) do
    %{
      id: record.id,
      via: record.via,
      account_id: record.account_id,
      hostname: record.hostname,
      url: "https://" <> record.hostname,
      zone: record.zone,
      subdomain: record.subdomain,
      state: record.state,
      reason: record.reason,
      checks: record.checks || %{},
      consumers: record.consumers || %{},
      updated_at: record.updated_at
    }
  end

  @doc "The networks and domains the address can come through: each Tailscale network account and each Cloudflare domain account."
  @spec choices(deps()) :: [map()]
  def choices(deps) do
    {networks, domains} =
      fn ->
        providers = Map.new(Store.all(Provider), &{&1.id, &1})
        domain_providers = Map.new(Store.all(DomainProvider), &{&1.id, &1})

        networks = for account <- Store.all(ProviderAccount), match?(%{role: "network", driver: "tailscale"}, providers[account.provider_id]), do: {account, providers[account.provider_id]}

        domains =
          for account <- Store.all(DomainProviderAccount), match?(%{driver: "cloudflare"}, domain_providers[account.domain_provider_id]), do: {account, domain_providers[account.domain_provider_id]}

        {networks, domains}
      end
      |> Store.read()

    {hostname, reason} = tailnet(networks, deps)

    Enum.map(networks, fn {account, provider} ->
      %{id: "tailscale:" <> account.id, via: "tailscale", account_id: account.id, label: "#{provider.name} · #{account.name}", hostname: hostname, reason: reason, zones: []}
    end) ++
      Enum.map(domains, fn {account, provider} ->
        %{id: "cloudflare:" <> account.id, via: "cloudflare", account_id: account.id, label: "#{provider.name} · #{account.name}", hostname: nil, reason: nil, zones: account.zones || []}
      end)
  end

  defp tailnet([], _deps), do: {nil, nil}

  defp tailnet(_networks, deps) do
    case Funnel.hostname(deps.tailscale) do
      {:ok, hostname} -> {hostname, nil}
      {:error, sentence} -> {nil, sentence}
    end
  end

  # The switch

  @doc """
  Switches the public address to `params`' choice: `via` (`tailscale` or `cloudflare`), `account_id`
  and, for Cloudflare, `zone` and `subdomain`. Answers the view with the address `bringing_up`, or
  why the choice is refused; the switch goes on in a task, as the moduledoc says.
  """
  @spec switch(map(), GenServer.server()) :: {:ok, view()} | {:error, term()}
  def switch(params, server \\ __MODULE__) when is_map(params), do: GenServer.call(server, {:switch, params}, 30_000)

  @doc """
  A host's command stream connected at `hostname` (the `Host` it came with): a host the active
  address waits for has moved once it connects at that address's name.
  """
  @spec host_reached(String.t(), String.t(), GenServer.server()) :: :ok
  def host_reached(host_id, hostname, server \\ __MODULE__) when is_binary(host_id) and is_binary(hostname),
    do: GenServer.cast(server, {:host_reached, host_id, hostname})

  @doc "A host's agent declined `agent.address`, saying `why`: the active address names it."
  @spec host_declined(String.t(), String.t(), GenServer.server()) :: :ok
  def host_declined(host_id, why, server \\ __MODULE__) when is_binary(host_id) and is_binary(why),
    do: GenServer.cast(server, {:host_declined, host_id, why})

  @doc "Remote run `run_id` ended: a run the active address waits for no longer holds the old address up."
  @spec run_ended(String.t(), GenServer.server()) :: :ok
  def run_ended(run_id, server \\ __MODULE__) when is_binary(run_id), do: GenServer.cast(server, {:run_ended, run_id})

  @doc "A connector stopped (`Tunnels`' `on_stop`): its addresses say so, and are checked again."
  @spec tunnel_stopped(GenServer.server(), String.t(), String.t()) :: :ok
  def tunnel_stopped(server \\ __MODULE__, tunnel_id, sentence), do: GenServer.cast(server, {:tunnel_stopped, tunnel_id, sentence})

  @doc """
  Starts the address's owner. `opts`: `:name`, and each of `deps/0`'s keys to replace it; `:boot`
  false skips bringing the addresses up at start.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    state = %{opts: opts, task: nil, reached: %{}, retire_after_task: false}
    if Keyword.get(opts, :boot, true), do: {:ok, state, {:continue, :boot}}, else: {:ok, state}
  end

  @impl true
  def handle_continue(:boot, state), do: {:noreply, start_task(state, fn deps -> boot(deps) end)}

  @impl true
  def handle_call({:switch, _params}, _from, %{task: %Task{}} = state), do: {:reply, {:error, :switch_running}, state}

  def handle_call({:switch, params}, _from, state) do
    deps = deps(state.opts)

    case choose(params, deps) do
      {:ok, record} -> {:reply, {:ok, view(state.opts)}, start_task(state, fn deps -> run(record.id, deps) end)}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:reached, _from, state), do: {:reply, state.reached, state}

  @impl true
  def handle_cast({:host_reached, host_id, hostname}, state) do
    state = put_in(state.reached[host_id], hostname)
    if host_moved(host_id, hostname), do: {:noreply, retire_when_free(state)}, else: {:noreply, state}
  end

  def handle_cast({:run_ended, run_id}, state) do
    if waited_for_left?("runs", run_id, nil), do: {:noreply, retire_when_free(state)}, else: {:noreply, state}
  end

  def handle_cast({:host_declined, host_id, why}, state) do
    :ok = host_refused(host_id, why)
    {:noreply, state}
  end

  def handle_cast({:tunnel_stopped, tunnel_id, sentence}, state) do
    stopped = record_stopped(tunnel_id, sentence)
    # A switch under way checks the address itself.
    if stopped != [] and state.task == nil, do: {:noreply, start_task(state, fn deps -> recheck(stopped, deps) end)}, else: {:noreply, state}
  end

  @impl true
  def handle_info({ref, _result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, after_task(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.error("address.switch_crashed reason=#{inspect(reason)}")
    fail_unfinished("Switch stopped: choose it again", deps(state.opts))
    {:noreply, after_task(state)}
  end

  def handle_info({:hosts_deadline, address_id}, state) do
    :ok = hosts_late(address_id)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The last host moved while a task ran: the old addresses go down once it ends.
  defp after_task(%{retire_after_task: true} = state), do: retire_when_free(%{state | task: nil, retire_after_task: false})
  defp after_task(state), do: %{state | task: nil}

  defp retire_when_free(%{task: %Task{}} = state), do: %{state | retire_after_task: true}

  # Only a host the active address waits for gets here: there is an active address.
  defp retire_when_free(state) do
    active = active()
    start_task(state, fn deps -> retire_when_moved(active.consumers, active, deps) end)
  end

  defp start_task(state, fun) do
    deps = deps(state.opts)
    %{state | task: Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> fun.(deps) end)}
  end

  @doc false
  @spec deps(keyword()) :: deps()
  def deps(opts) do
    server = Keyword.get(opts, :name, __MODULE__)

    %{
      port: Keyword.get(opts, :port, &listening_port/0),
      tailscale: Keyword.get_lazy(opts, :tailscale, &Funnel.cli_runner/0),
      reachable: Keyword.get(opts, :reachable, &Reachability.check/1),
      tunnels: Keyword.get(opts, :tunnels, Tunnels),
      install: Keyword.get(opts, :install, &Tunnels.install/0),
      github: Keyword.get(opts, :github, &WebhookSetup.move_to/1),
      linear: Keyword.get(opts, :linear, &Linear.WebhookAddress.move_to/1),
      command: Keyword.get(opts, :command, &CommandStream.send/2),
      reached: Keyword.get(opts, :reached, fn -> reached(server) end),
      host_wait_ms: Keyword.get(opts, :host_wait_ms, @host_wait_ms),
      attempts: Keyword.get(opts, :attempts, @attempts),
      wait_ms: Keyword.get(opts, :wait_ms, @wait_ms),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
      server: server
    }
  end

  # The name each host's command stream last connected at, since the owner started.
  defp reached(server) do
    GenServer.call(server, :reached)
  catch
    :exit, _not_running -> %{}
  end

  # The port Symphony listens on, else the one symphony.yml pins.
  defp listening_port, do: HttpServer.bound_port() || Config.settings!().server.port

  # Step 0: the choice, checked and kept as `bringing_up`.

  @doc false
  @spec choose(map(), deps()) :: {:ok, map()} | {:error, term()}
  def choose(params, deps) do
    with :ok <- no_switch_running(),
         {:ok, choice} <- parse(params, deps),
         {:ok, port} <- port(deps) do
      now = DateTime.utc_now()

      {:ok, record, _events} = Store.write(fn -> keep_choice(choice, port, now) end)
      {:ok, record}
    end
  end

  defp no_switch_running do
    if Enum.any?(records(), &(&1.state == "bringing_up")), do: {:error, :switch_running}, else: :ok
  end

  defp keep_choice(choice, port, now) do
    same = PublicAddress |> Store.all() |> Enum.find(&(&1.state in ["active", "retiring", "failed"] and same?(&1, choice)))
    changes = Map.merge(choice, %{state: "bringing_up", reason: nil, port: port})

    record =
      case same do
        nil ->
          record = Entity.new(PublicAddress, Map.merge(changes, %{checks: %{}, consumers: %{}}), now)
          :ok = Store.insert(PublicAddress, record)
          record

        same ->
          # The address that is active stays active while it is checked again.
          changes = if same.state == "active", do: Map.delete(changes, :state), else: changes
          {:ok, record} = Store.update(PublicAddress, same.id, changes, now)
          record
      end

    payload = %{address_id: record.id, via: record.via, hostname: record.hostname, account_id: record.account_id}
    {:ok, record, [event("infrastructure.address_chosen", payload, now)]}
  end

  defp same?(record, choice), do: record.via == choice.via and record.account_id == choice.account_id and record.hostname == choice.hostname

  defp parse(params, deps) do
    via = attr(params, "via")
    account_id = attr(params, "account_id")

    cond do
      via not in @vias -> {:error, {:invalid_field, "via"}}
      not (is_binary(account_id) and account_id != "") -> {:error, {:missing_field, "account_id"}}
      true -> choice(via, account_id, params, deps)
    end
  end

  defp choice("tailscale", account_id, _params, deps) do
    with {:ok, _account} <- network_account(account_id) do
      case Funnel.hostname(deps.tailscale) do
        {:ok, hostname} -> {:ok, %{via: "tailscale", account_id: account_id, hostname: hostname, zone: nil, subdomain: nil}}
        {:error, sentence} -> {:error, {:address_refused, sentence}}
      end
    end
  end

  defp choice("cloudflare", account_id, params, _deps) do
    zone = attr(params, "zone")
    subdomain = params |> attr("subdomain") |> to_string() |> String.trim() |> String.downcase()

    with {:ok, account} <- domain_account(account_id) do
      cond do
        zone not in (account.zones || []) -> {:error, {:invalid_field, "zone"}}
        not Regex.match?(@subdomain, subdomain) -> {:error, {:invalid_field, "subdomain"}}
        true -> {:ok, %{via: "cloudflare", account_id: account_id, hostname: "#{subdomain}.#{zone}", zone: zone, subdomain: subdomain}}
      end
    end
  end

  defp network_account(account_id) do
    Store.read(fn ->
      with %{} = account <- Store.get(ProviderAccount, account_id),
           %{role: "network", driver: "tailscale"} <- Store.get(Provider, account.provider_id) do
        {:ok, account}
      else
        _none -> {:error, {:not_found, account_id}}
      end
    end)
  end

  defp domain_account(account_id) do
    Store.read(fn ->
      with %{} = account <- Store.get(DomainProviderAccount, account_id),
           %{driver: "cloudflare"} <- Store.get(DomainProvider, account.domain_provider_id) do
        {:ok, account}
      else
        _none -> {:error, {:not_found, account_id}}
      end
    end)
  end

  defp port(deps) do
    case deps.port.() do
      port when is_integer(port) and port > 0 -> {:ok, port}
      _none -> {:error, {:address_refused, "Symphony's web server isn't listening yet."}}
    end
  end

  @doc false
  @spec run(String.t(), deps()) :: :ok | {:error, String.t()}
  def run(address_id, deps) do
    with {:ok, record} <- fetch(address_id),
         {:ok, record} <- record |> bring_up(deps) |> failed(record, deps),
         {:ok, record} <- record |> check(deps) |> failed(record, deps) do
      record = activate(record)
      record |> move_consumers(deps) |> retire_when_moved(record, deps)
    end
  end

  # The old addresses go down only once every consumer moved off them, every host included.
  defp retire_when_moved(consumers, record, deps) do
    if Enum.all?(consumers || %{}, fn {_consumer, %{"result" => result}} -> result in ["moved", "none"] end), do: retire_others(record, deps)
    :ok
  end

  defp failed({:ok, _record} = ok, _original, _deps), do: ok

  defp failed({:error, sentence}, record, deps) do
    fail(record, sentence, deps)
    {:error, sentence}
  end

  # Step 1: up.

  defp bring_up(%{via: "tailscale"} = record, deps) do
    case Funnel.up(record.port, @public_paths, deps.tailscale) do
      {:ok, hostname} when hostname == record.hostname -> {:ok, record}
      {:ok, hostname} -> {:error, "This Mac's tailnet name is #{hostname} now: choose Tailscale again."}
      {:error, sentence} -> {:error, sentence}
    end
  end

  defp bring_up(%{via: "cloudflare"} = record, deps) do
    with {:ok, input} <- cloudflare_input(record.account_id),
         {:ok, %{zone_id: zone_id, account_id: cloudflare_account_id}} <- refused(Cloudflare.zone(input, record.zone)),
         {:ok, tunnel_id} <- refused(Cloudflare.ensure_tunnel(input, cloudflare_account_id, @tunnel_name)),
         {:ok, token} <- refused(Cloudflare.tunnel_token(input, cloudflare_account_id, tunnel_id)),
         record = %{record | zone_id: zone_id, cloudflare_account_id: cloudflare_account_id, tunnel_id: tunnel_id},
         :ok <- refused(Cloudflare.put_ingress(input, cloudflare_account_id, tunnel_id, ingress(record, tunnel_id, record.port))),
         {:ok, dns_record_id} <- refused(Cloudflare.ensure_cname(input, zone_id, record.hostname, target(tunnel_id))),
         {:ok, secret_id} = Infrastructure.put_secret("provider_credential", record.id, %{"token" => token}),
         {:ok, _path} <- deps.install.(),
         :ok <- Tunnels.run(deps.tunnels, tunnel_id, token) do
      changes = %{
        zone_id: zone_id,
        cloudflare_account_id: cloudflare_account_id,
        tunnel_id: tunnel_id,
        dns_record_id: dns_record_id,
        tunnel_secret_id: secret_id
      }

      update(record.id, Map.put(changes, :checks, Map.put(record.checks || %{}, "dns", true)), [])
    end
  end

  defp refused({:refused, sentence}), do: {:error, sentence}
  defp refused(other), do: other

  defp cloudflare_input(account_id) do
    with {:ok, %{account: account, provider: provider}} <- Store.read(fn -> domain_account_with_provider(account_id) end),
         {:ok, credentials} <- Vault.fetch(account.credential_secret_id) do
      {:ok, %{credentials: credentials, provider: provider}}
    else
      _none -> {:error, "Symphony can't read the Cloudflare account's API token."}
    end
  end

  defp domain_account_with_provider(account_id) do
    with %{} = account <- Store.get(DomainProviderAccount, account_id),
         %{} = provider <- Store.get(DomainProvider, account.domain_provider_id) do
      {:ok, %{account: account, provider: provider}}
    else
      _none -> {:error, :not_found}
    end
  end

  # The tunnel's ingress: every live address it carries, `record` among them, each on the public
  # paths to the loopback port, and 404 for everything else.
  defp ingress(record, tunnel_id, port) do
    hostnames =
      Store.read(fn -> for %{state: state, tunnel_id: ^tunnel_id} = other <- Store.all(PublicAddress), state in @live, other.id != record.id, do: other.hostname end)

    rules = for hostname <- Enum.uniq(List.wrap(hostnames) ++ [record.hostname]), do: %{"hostname" => hostname, "path" => path_pattern(), "service" => "http://127.0.0.1:#{port}"}
    rules ++ [%{"service" => "http_status:404"}]
  end

  @doc "The pattern of the paths the tunnel forwards: the public paths and what lies under them."
  @spec path_pattern() :: String.t()
  def path_pattern, do: "^(" <> Enum.map_join(@public_paths, "|", &Regex.escape/1) <> ")(/.*)?$"

  defp target(tunnel_id), do: tunnel_id <> ".cfargotunnel.com"

  # Step 2: the check from outside, tried again while DNS and the connector settle.

  defp check(record, deps), do: check(record, deps, 1)

  defp check(record, deps, attempt) do
    {checks, failure} = checks(record, deps)
    record = if checks != (record.checks || %{}), do: record_checks(record, checks), else: record

    cond do
      failure == nil -> {:ok, record}
      attempt >= deps.attempts -> {:error, failure}
      true -> again(record, deps, attempt)
    end
  end

  defp again(record, deps, attempt) do
    deps.sleep.(deps.wait_ms)
    check(record, deps, attempt + 1)
  end

  defp checks(%{via: "tailscale"} = record, deps) do
    funnel = Funnel.on?(record.port, @public_paths, deps.tailscale)
    reachable = if funnel, do: deps.reachable.(record.hostname), else: {:error, "Funnel off"}
    {%{"funnel" => funnel, "reachable" => reachable == :ok}, first_failure([{funnel, "Funnel off"}, reachable])}
  end

  defp checks(%{via: "cloudflare"} = record, deps) do
    connected =
      with {:ok, input} <- cloudflare_input(record.account_id),
           {:ok, "healthy"} <- Cloudflare.tunnel_status(input, record.cloudflare_account_id, record.tunnel_id) do
        :ok
      else
        {:ok, _status} -> {:error, "Tunnel not connected"}
        {:refused, sentence} -> {:error, sentence}
        {:error, sentence} -> {:error, sentence}
      end

    reachable = if connected == :ok, do: deps.reachable.(record.hostname), else: {:error, "Tunnel not connected"}
    dns = record.dns_record_id != nil
    checks = %{"tunnel" => connected == :ok, "dns" => dns, "reachable" => reachable == :ok}
    {checks, first_failure([connected, {dns, "No DNS record yet"}, reachable])}
  end

  defp first_failure(results) do
    Enum.find_value(results, fn
      {:error, sentence} -> sentence
      {false, sentence} -> sentence
      _passed -> nil
    end)
  end

  defp record_checks(record, checks) do
    reachable = checks["reachable"] == true
    payload = %{address_id: record.id, hostname: record.hostname, result: if(reachable, do: "ok", else: "failed"), checks: checks}
    {:ok, updated} = update(record.id, %{checks: checks}, [{"infrastructure.address_checked", payload}])
    updated
  end

  # Step 3: active.

  defp activate(record) do
    now = DateTime.utc_now()

    {:ok, active, _events} =
      Store.write(fn ->
        previous = for %{state: "active"} = other <- Store.all(PublicAddress), other.id != record.id, do: other
        Enum.each(previous, &({:ok, _retiring} = Store.update(PublicAddress, &1.id, %{state: "retiring", reason: nil}, now)))
        {:ok, active} = Store.update(PublicAddress, record.id, %{state: "active", reason: nil}, now)
        payload = %{address_id: record.id, hostname: record.hostname, previous_address_ids: Enum.map(previous, & &1.id)}
        {:ok, active, [event("infrastructure.address_activated", payload, now)]}
      end)

    hand_to_hosts("https://" <> active.hostname <> "/agent")
    active
  end

  # Step 4: the consumers.

  defp move_consumers(record, deps) do
    url = "https://" <> record.hostname

    consumers = %{
      "github" => consumer_result(deps.github.(url)),
      "linear" => consumer_result(deps.linear.(url)),
      # New hosts get the address at enrolment from step 3 (`hand_to_hosts/1`); enrolled ones move here.
      "hosts" => move_hosts(record, deps),
      "runs" => runs_on_others(record)
    }

    {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
    consumers
  end

  defp consumers_payload(record, consumers) do
    put_reason(
      %{
        address_id: record.id,
        hostname: record.hostname,
        github: consumers["github"]["result"],
        linear: consumers["linear"]["result"],
        hosts: consumers["hosts"]["result"],
        runs: consumers["runs"]["result"]
      }
      |> Map.reject(fn {_key, value} -> value == nil end),
      consumers
    )
  end

  # The remote runs going whose Run API address is another of Symphony's names: each holds that
  # address up until it ends.
  defp runs_on_others(record) do
    others = for %{state: state, hostname: hostname} <- records(), state in ["active", "retiring"], do: hostname
    others = others -- [record.hostname]

    waiting =
      for %{run_id: run_id, api_url: api_url} = spec <- RunStore.list_run_specs(),
          is_binary(api_url),
          URI.parse(api_url).host in others,
          do: %{"id" => run_id, "name" => get_in(spec, [:ticket, :identifier]) || run_id}

    if waiting == [], do: %{"result" => "none"}, else: %{"result" => "moving", "waiting" => waiting}
  end

  # The enrolled hosts on another of Symphony's addresses (or not heard from since start) are sent
  # the new agent channel; the hosts are `moving` until each connects at the new name.
  defp move_hosts(record, deps) do
    hosts = Store.read(fn -> Enum.filter(Store.all(Host), & &1.agent_credential_hash) end)

    cond do
      operator_url?() or hosts == [] ->
        %{"result" => "none"}

      waiting = hosts_to_move(hosts, record, deps) ->
        send_address(waiting, record, deps)
        %{"result" => "moving", "waiting" => waiting}

      true ->
        %{"result" => "moved"}
    end
  end

  defp hosts_to_move(hosts, record, deps) do
    reached = deps.reached.()
    others = for %{state: state, hostname: hostname} <- records(), state in ["active", "retiring"], do: hostname
    waiting = for host <- hosts, moves?(host, reached[host.id], record.hostname, others), do: %{"id" => host.id, "name" => host.name}
    if waiting != [], do: waiting
  end

  defp moves?(_host, hostname, hostname, _others), do: false
  defp moves?(host, nil, _hostname, _others), do: host.machine_identity == nil
  defp moves?(_host, reached, _hostname, others), do: reached in others

  defp send_address(waiting, record, deps) do
    command = %{type: "agent.address", url: "https://" <> record.hostname <> "/agent"}
    Enum.each(waiting, &deps.command.(&1["id"], Map.put(command, :host_id, &1["id"])))
    Process.send_after(deps.server, {:hosts_deadline, record.id}, deps.host_wait_ms)
  end

  defp operator_url? do
    config = Application.get_env(:symphony_elixir, :host_agent, [])
    is_binary(config[:url]) and config[:url] != "" and not Keyword.get(config, :url_from_address, false)
  end

  # A host the active address waits for connected at its name: true once nothing is left to wait for.
  defp host_moved(host_id, hostname), do: waited_for_left?("hosts", host_id, hostname)

  # `id` (a host, or a run) of `consumer` no longer holds the old address up: true once the active
  # address waits for nothing more, every consumer moved. A host counts only at the active address's
  # name (`hostname`); a run, whenever it ends (nil).
  defp waited_for_left?(consumer, id, hostname) do
    with %{consumers: %{^consumer => %{"waiting" => waiting} = entry} = consumers} = record <- active(),
         true <- hostname in [nil, record.hostname],
         true <- Enum.any?(waiting, &(&1["id"] == id)) do
      left = Enum.reject(waiting, &(&1["id"] == id))
      entry = if left == [], do: %{"result" => "moved"}, else: %{entry | "waiting" => left}
      consumers = %{consumers | consumer => entry}
      {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
      Enum.all?(consumers, fn {_consumer, %{"result" => result}} -> result in ["moved", "none"] end)
    else
      _not_waited_for -> false
    end
  end

  defp host_refused(host_id, why) do
    with %{consumers: %{"hosts" => %{"waiting" => waiting}}} = record <- active(),
         %{"name" => name} <- Enum.find(waiting, &(&1["id"] == host_id)) do
      hosts_failed(record, "#{name} declined: #{why}")
    else
      _not_waited_for -> :ok
    end
  end

  defp hosts_late(address_id) do
    case Store.read(fn -> Store.get(PublicAddress, address_id) end) do
      %{state: "active", consumers: %{"hosts" => %{"result" => "moving", "waiting" => waiting}}} = record ->
        hosts_failed(record, not_moved(Enum.map(waiting, & &1["name"])))

      _moved_or_gone ->
        :ok
    end
  end

  defp not_moved([name]), do: "#{name} hasn't moved"
  defp not_moved(names), do: "#{Enum.join(names, ", ")} haven't moved"

  defp hosts_failed(record, reason) do
    consumers = Map.update!(record.consumers, "hosts", &Map.merge(&1, %{"result" => "failed", "reason" => reason}))
    {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
    :ok
  end

  defp consumer_result(:ok), do: %{"result" => "moved"}
  defp consumer_result(:none), do: %{"result" => "none"}
  defp consumer_result({:error, sentence}) when is_binary(sentence), do: %{"result" => "failed", "reason" => sentence}

  defp put_reason(payload, consumers) do
    case Enum.find_value(@consumers, &consumers[&1]["reason"]) do
      nil -> payload
      reason -> Map.put(payload, :reason, reason)
    end
  end

  # Step 5: the old addresses down.

  defp retire_others(record, deps) do
    for %{state: "retiring"} = old <- records(), old.id != record.id do
      old |> take_down(deps) |> retired(old)
    end

    :ok
  end

  defp retired(:ok, old) do
    now = DateTime.utc_now()

    {:ok, _retired, _events} =
      Store.write(fn ->
        {:ok, retired} = Store.update(PublicAddress, old.id, %{state: "retired", reason: nil, tunnel_secret_id: nil}, now)
        retired_event = event("infrastructure.address_retired", %{address_id: old.id, hostname: old.hostname}, now)
        {:ok, retired, removed_token(old, now) ++ [retired_event]}
      end)

    if old.tunnel_secret_id, do: Vault.delete(old.tunnel_secret_id)
  end

  defp retired({:error, sentence}, old) do
    payload = %{address_id: old.id, hostname: old.hostname, result: "failed", reason: sentence}
    update(old.id, %{reason: "Not taken down: " <> sentence}, [{"infrastructure.address_checked", payload}])
  end

  # Inside the write: the tunnel's token goes from the secret store's index with its event.
  defp removed_token(%{tunnel_secret_id: nil}, _now), do: []

  defp removed_token(old, now) do
    :ok = Store.delete(Secret, old.tunnel_secret_id)
    [event("infrastructure.secret_removed", %{secret_id: old.tunnel_secret_id, name: "tunnel token of #{old.hostname}"}, now)]
  end

  defp take_down(%{via: "tailscale"} = old, deps), do: Funnel.down(old.port, @public_paths, deps.tailscale)

  defp take_down(%{via: "cloudflare"} = old, deps) do
    others = Enum.filter(records(), &(&1.tunnel_id == old.tunnel_id and &1.state in ["bringing_up", "active"]))

    with {:ok, input} <- cloudflare_input(old.account_id), do: take_down_name(others, old, input, deps)
  end

  # The last name on the tunnel takes the tunnel down with it; else the tunnel keeps the other names.
  defp take_down_name([], old, input, deps) do
    Tunnels.stop(deps.tunnels, old.tunnel_id)

    with :ok <- delete_cname(old, input),
         do: refused(Cloudflare.delete_tunnel(input, old.cloudflare_account_id, old.tunnel_id))
  end

  defp take_down_name([kept | _rest], old, input, _deps) do
    rules = ingress_without(old, kept)

    with :ok <- refused(Cloudflare.put_ingress(input, old.cloudflare_account_id, old.tunnel_id, rules)),
         do: delete_cname(old, input)
  end

  defp delete_cname(old, input), do: refused(Cloudflare.delete_cname(input, old.zone_id, old.dns_record_id, target(old.tunnel_id)))

  defp ingress_without(old, kept) do
    kept
    |> ingress(old.tunnel_id, kept.port)
    |> Enum.reject(&(&1["hostname"] == old.hostname))
  end

  # A failure: the address says why; a connector no live address uses stops.

  defp fail(record, sentence, deps) do
    # The address that is active stays active when a check of it again fails: it says why.
    still_active = match?(%{state: "active"}, Store.read(fn -> Store.get(PublicAddress, record.id) end))
    changes = if still_active, do: %{reason: sentence}, else: %{state: "failed", reason: sentence}
    update(record.id, changes, [{"infrastructure.address_failed", %{address_id: record.id, hostname: record.hostname, reason: sentence}}])

    if record.via == "cloudflare" and record.tunnel_id != nil and not still_active and not tunnel_in_use?(record) do
      Tunnels.stop(deps.tunnels, record.tunnel_id)
    end

    :ok
  end

  defp tunnel_in_use?(record), do: Enum.any?(records(), &(&1.id != record.id and &1.tunnel_id == record.tunnel_id and &1.state in ["active", "retiring"]))

  defp fail_unfinished(sentence, deps) do
    for %{state: "bringing_up"} = record <- records(), do: fail(record, sentence, deps)
    :ok
  end

  # At start, and when a connector stopped.

  @doc false
  @spec boot(deps()) :: :ok
  def boot(deps) do
    fail_unfinished("Restarted mid-switch: choose it again", deps)
    adopt_funnel(deps)

    if active = active(), do: hand_to_hosts("https://" <> active.hostname <> "/agent")

    for %{state: state} = record <- records(), state in ["active", "retiring"] do
      record |> come_back(deps) |> came_back(record)
    end

    resend_to_waiting_hosts(deps)
    forget_ended_runs()
  end

  # A run that ended while Symphony was down no longer holds the old address up.
  defp forget_ended_runs do
    case active() do
      %{consumers: %{"runs" => %{"waiting" => waiting}}} ->
        going = MapSet.new(RunStore.list_run_specs(), & &1.run_id)
        for %{"id" => run_id} <- waiting, not MapSet.member?(going, run_id), do: waited_for_left?("runs", run_id, nil)
        :ok

      _none ->
        :ok
    end
  end

  # A Funnel turned on by hand before Symphony had an address is the address: kept as the active
  # one, so a switch takes it down.
  defp adopt_funnel(deps) do
    with [] <- for(%{state: state} = record <- records(), state in @live, do: record),
         {:ok, hostname} <- Funnel.public_name(deps.tailscale),
         {:ok, port} <- port(deps) do
      now = DateTime.utc_now()

      {:ok, _record, _events} =
        Store.write(fn ->
          account = network_account_id()
          attrs = %{via: "tailscale", account_id: account, hostname: hostname, state: "active", port: port}
          attrs = Map.merge(attrs, %{checks: %{"funnel" => true}, consumers: %{}})
          record = Entity.new(PublicAddress, attrs, now)
          :ok = Store.insert(PublicAddress, record)
          payload = %{address_id: record.id, hostname: hostname, previous_address_ids: [], adopted: true}
          {:ok, record, [event("infrastructure.address_activated", payload, now)]}
        end)

      Logger.info("address.funnel_adopted hostname=#{hostname}")
    end

    :ok
  end

  # Inside a transaction: the first Tailscale network account, which the adopted Funnel comes through.
  defp network_account_id do
    providers = for %{role: "network", driver: "tailscale"} = provider <- Store.all(Provider), into: MapSet.new(), do: provider.id
    Enum.find_value(Store.all(ProviderAccount), &(MapSet.member?(providers, &1.provider_id) && &1.id))
  end

  # The command stream keeps commands in memory: the hosts the active address still waits for get
  # theirs again.
  defp resend_to_waiting_hosts(deps) do
    case active() do
      %{consumers: %{"hosts" => %{"waiting" => [_ | _] = waiting}}} = active -> send_address(waiting, active, deps)
      _none -> :ok
    end

    :ok
  end

  defp came_back(:ok, _record), do: :ok

  defp came_back({:error, sentence}, record) do
    update(record.id, %{reason: sentence}, [{"infrastructure.address_failed", %{address_id: record.id, hostname: record.hostname, reason: sentence}}])
  end

  defp come_back(record, deps) do
    with {:ok, port} <- deps |> port() |> sentence(),
         {:ok, record} <- on_port(record, port) do
      up_again(record, port, deps)
    end
  end

  defp up_again(%{via: "tailscale"}, port, deps) do
    with {:ok, _hostname} <- Funnel.up(port, @public_paths, deps.tailscale), do: :ok
  end

  defp up_again(%{via: "cloudflare"} = record, port, deps), do: connector_back(record, port, deps)

  defp on_port(%{port: port} = record, port), do: {:ok, record}
  defp on_port(record, port), do: update(record.id, %{port: port}, [])

  defp connector_back(record, port, deps) do
    with {:ok, input} <- cloudflare_input(record.account_id),
         rules = ingress(record, record.tunnel_id, port),
         :ok <- refused(Cloudflare.put_ingress(input, record.cloudflare_account_id, record.tunnel_id, rules)),
         {:ok, %{"token" => token}} <- Vault.fetch(record.tunnel_secret_id) |> token_read(),
         {:ok, _path} <- deps.install.() do
      Tunnels.run(deps.tunnels, record.tunnel_id, token)
    end
  end

  defp token_read({:ok, %{"token" => _token}} = ok), do: ok
  defp token_read(_none), do: {:error, "Symphony can't read the tunnel's token: choose the address again."}

  defp sentence({:error, {:address_refused, sentence}}), do: {:error, sentence}
  defp sentence(other), do: other

  defp record_stopped(tunnel_id, sentence) do
    for %{tunnel_id: ^tunnel_id, state: state} = record <- records(), state in ["active", "retiring"] do
      checks = Map.merge(record.checks || %{}, %{"tunnel" => false, "reachable" => false})
      payload = %{address_id: record.id, hostname: record.hostname, result: "failed", checks: checks, reason: sentence}
      {:ok, updated} = update(record.id, %{checks: checks, reason: sentence}, [{"infrastructure.address_checked", payload}])
      updated
    end
  end

  @doc false
  @spec recheck([map()], deps()) :: :ok
  def recheck(records, deps) do
    for record <- records do
      case check(record, deps) do
        {:ok, checked} -> update(checked.id, %{reason: nil}, [])
        {:error, sentence} -> update(record.id, %{reason: sentence}, [])
      end
    end

    :ok
  end

  # Writes

  defp fetch(address_id) do
    case Store.read(fn -> Store.get(PublicAddress, address_id) end) do
      %{} = record -> {:ok, record}
      _none -> {:error, "Symphony has no such address."}
    end
  end

  defp update(address_id, changes, events, now \\ DateTime.utc_now()) do
    {:ok, updated, _events} =
      Store.write(fn ->
        {:ok, updated} = Store.update(PublicAddress, address_id, changes, now)
        {:ok, updated, Enum.map(events, fn {type, payload} -> event(type, payload, now) end)}
      end)

    {:ok, updated}
  end

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end

  defp attr(params, key), do: Map.get(params, key, Map.get(params, String.to_atom(key)))
end
