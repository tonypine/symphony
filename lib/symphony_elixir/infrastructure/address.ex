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
    (`symphony.tp.dev.br`). Symphony keeps one tunnel per Symphony (`symphony-<instance id>`) on the zone's account, its
    ingress kept by Cloudflare, sets a proxied CNAME from the name to it, and runs its connector
    (`SymphonyElixir.Infrastructure.Tunnels`), the tunnel's token kept in the secret store. The
    connector is the `cloudflared` Symphony pins and gets itself
    (`SymphonyElixir.Infrastructure.Cloudflared`): while it downloads, the address's `cloudflared`
    check is false, and the app reads "Getting cloudflared".

  Only the public paths go out (`public_paths/0`): the two webhook paths, the health path, and the
  paths hosts use (`/agent`, `/join`, `/run-api`). The read and control APIs stay on the loopback.

  ## Switching

  `switch/2` is the one write: it checks the choice, keeps the address as `bringing_up` and answers
  at once; the switch then runs in a task, one at a time, each step written with its event on the
  infrastructure stream, so every view reads it again at once:

  1. bring the new address up (Funnel on; or `cloudflared`, got when Symphony lacks it, the tunnel,
     its ingress, the DNS record and the connector);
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
  address is adopted at start as the active address, so a switch takes it down: the first Funnel
  port (443, 8443, 10000) that serves the webhook paths to Symphony, the address carrying that port
  when it isn't 443 (`machine.tailnet.ts.net:8443`), and Symphony's other public paths are added to
  it as it comes up again. A connector that
  stops is written on its address at once, and the address is checked again.

  Each failure is a short cause, one line in the app: `No DNS record yet`, `DNS points elsewhere`,
  `TLS refused`, `Health answered 502`, `Funnel off`, `Tunnel not connected`. While a switch brings
  an address up, its `step` names what it does ("Getting cloudflared", "Creating the tunnel",
  "Setting the DNS record", "Waiting for the tunnel to connect", "Waiting for DNS", "Checking from
  outside").

  ## A failed switch cleans up after itself

  A Cloudflare switch gets `cloudflared` first, before anything changes at Cloudflare, then keeps
  each id as Cloudflare answers it (`created` says what this switch made: the tunnel, the DNS record,
  or what a CNAME it changed pointed at). When it fails, it deletes what it made (stopping the
  connector, clearing the tunnel's connections, deleting it, deleting the DNS record or pointing it
  back) and keeps what it couldn't delete in `left_behind`, which the address's row names with
  Cloudflare's answer (`cleanup_error`). What is already gone (a 404, a zone or account deleted)
  counts as deleted. After 5 tries Symphony stops (`cleanup_stopped`) and the row says to delete it
  in Cloudflare. The
  tunnel is `symphony-<instance>`, one per Symphony (`instance_id/0`, kept in its state folder), so
  two Symphonys on one Cloudflare account never change each other's tunnel.

  ## Coming back, and staying up

  At start, and whenever something didn't come back, Symphony tries again on its own: after 1 s,
  the wait doubling up to 5 minutes, until every live address is up and every failed switch's
  leftovers are deleted (a switch from before Symphony kept ids is found by the comment on its DNS
  record). A change of this machine's network (`network_changed/1`) has Symphony look at once rather
  than at the end of the wait, at most once every 30 s, and bring back only an address that isn't
  up. A Cloudflare address's
  connector runs from the token in the secret store first, then its ingress is pointed at the port
  Symphony listens on. The `Tunnels` process is watched: when it restarts, each connector it ran is
  run again, and its addresses say so.

  ## Hosts and runs

  Only a host whose command stream reached Symphony through one of its public names (name and port)
  is moved: a host on the same network keeps Symphony's own listener there
  (`SymphonyElixir.Infrastructure.HostsListener`), and so does this Mac's own host VM. The old
  address stays up for every host still waiting: one offline reconnects at the old name and is sent
  the address again (`tell_again/3`); one whose agent declines `agent.address` (too old to know it)
  has its agent brought up to date (`AgentUpdate`), then reconnects and is sent it again. Only a host
  silent for 7 days no longer holds it up: it is named (`skipped`, `gone`). A remote run reports to Symphony at the address its host reaches it at
  (`run_api_base/2`), so a run on a host on the same network never goes out through Cloudflare.

  Linear's webhooks move only when they are Symphony's: those at one of its addresses, or those it
  moved before (their ids kept on the address's `linear` consumer).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Config, HttpServer, Linear, RunStore}
  alias SymphonyElixir.GitHub.WebhookSetup
  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    AgentUpdate,
    Cloudflared,
    CommandStream,
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Funnel,
    Host,
    HostsListener,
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

  @webhook_paths ["/api/v1/github/webhook", "/api/v1/linear/webhook"]
  @public_paths @webhook_paths ++ [Reachability.health_path(), "/agent", "/join", "/run-api"]
  @live ~w(bringing_up active retiring)
  @vias ~w(tailscale cloudflare)
  @consumers ~w(github linear hosts)
  @subdomain ~r/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/
  @attempts 36
  @wait_ms 5_000
  @host_wait_ms 180_000
  # How long a host may be silent before it no longer holds an old address up: it is gone.
  @gone_ms 7 * 24 * 3_600_000
  @retry_ms 1_000
  @network_settle_ms 2_000
  # The longest a switch waits for DNS caches to drop a name's old record: Cloudflare's "auto" TTL.
  @resolvers_wait_s 300
  @network_interval_ms 30_000
  @max_retry_ms 300_000
  @delete_attempts 5
  # How many times the tunnel's rules are sent while Cloudflare gives no answer.
  @ingress_attempts 3
  # How many times Symphony tries to delete what a failed switch left, before it says so and stops.
  @cleanup_tries 5

  @typedoc "An address as the read API shows it."
  @type view :: %{required(atom()) => term()}

  @typedoc """
  What a switch reaches the world through, each replaceable in tests: `port` (Symphony's loopback
  port), `tailscale` (the CLI runner `Funnel` uses), `reachable` (`fn hostname -> :ok | {:error,
  sentence} end`), `tunnels` (the `Tunnels` server), `install` (`fn getting -> {:ok, path} |
  {:error, sentence} end`, which gets `cloudflared`, calling `getting` before a download), `github`
  (`fn url -> :ok | :none | {:error, sentence} end`), `linear` (`fn url, opts -> {:ok, ids} | :none |
  {:error, sentence} end`, `opts` naming Symphony's `own` addresses and the `ids` it moved before),
  `command` (`fn host_id, command -> _ end`, which sends a host's agent a command), `reached` (`fn ->
  %{host_id => address} end`, the name and port each host's command stream last connected at),
  `instance` (`fn -> id end`, this Symphony's, which names its tunnel), `host_wait_ms` (how long the
  hosts have to connect at the new name before they are named, and how often they are looked at
  again), `gone_ms` (how long a host is silent before it no longer holds the old address up),
  `update` (`fn host_id -> _ end`, which brings a host's agent up to date), `network_settle_ms` and
  `network_interval_ms` (how network changes are grouped and spaced), `hosts_port` (`fn -> port | nil
  end`, Symphony's listener for hosts on its network), `retry_ms` (the first wait before coming back again), `attempts`, `wait_ms` and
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

  @doc "The agent channel at the active address (`/agent`, on the Funnel port that serves it), or nil."
  @spec agent_url() :: String.t() | nil
  def agent_url do
    case active() do
      %{} = active -> url_for(active, "/agent")
      nil -> nil
    end
  end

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

  @doc """
  Whether Symphony answers at its active address as someone outside would find it, asked now
  (`SymphonyElixir.Infrastructure.Reachability.check/1`): `:ok`, or the cause it does not. `:ok` too
  with no active address, as the hosts then reach Symphony another way.
  """
  @spec answers_from_outside() :: :ok | {:error, String.t()}
  def answers_from_outside do
    case active() do
      %{hostname: hostname} -> Reachability.check(hostname)
      nil -> :ok
    end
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
      step: Map.get(record, :step),
      left_behind: Map.get(record, :left_behind) || [],
      cleanup_error: Map.get(record, :cleanup_error),
      cleanup_stopped: (Map.get(record, :left_behind) || []) != [] and (Map.get(record, :cleanup_tries) || 0) >= @cleanup_tries,
      checks: record.checks || %{},
      consumers: named_as_now(record.consumers || %{}),
      updated_at: record.updated_at
    }
  end

  # The hosts it waits for or skipped, by the names they have now: a person may have changed one since.
  defp named_as_now(%{"hosts" => entry} = consumers) do
    names = Store.read(fn -> Map.new(Store.all(Host), &{&1.id, &1.name}) end)
    renamed = fn hosts -> Enum.map(hosts, &Map.put(&1, "name", names[&1["id"]] || &1["name"])) end
    entry = Enum.reduce(["waiting", "skipped"], entry, fn key, entry -> if entry[key], do: Map.update!(entry, key, renamed), else: entry end)
    %{consumers | "hosts" => if(entry["waiting"], do: still_waiting(entry, entry["waiting"]), else: entry)}
  end

  defp named_as_now(consumers), do: consumers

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
      %{id: "tailscale:" <> account.id, via: "tailscale", account_id: account.id, label: label(provider, account), hostname: hostname, reason: reason, zones: []}
    end) ++
      Enum.map(domains, fn {account, provider} ->
        %{id: "cloudflare:" <> account.id, via: "cloudflare", account_id: account.id, label: label(provider, account), hostname: nil, reason: nil, zones: account.zones || []}
      end)
  end

  # The account's own name, which the app makes as "Tailscale · main": the provider is named before
  # it only when it doesn't already start with it.
  defp label(provider, account) do
    if String.starts_with?(account.name, provider.name), do: account.name, else: "#{provider.name} · #{account.name}"
  end

  defp tailnet([], _deps), do: {nil, nil}

  defp tailnet(_networks, deps) do
    case tailnet_address(deps) do
      {:ok, hostname} -> {hostname, nil}
      {:error, sentence} -> {nil, sentence}
    end
  end

  # This Mac's tailnet name, with the port of the Tailscale address Symphony keeps on it, if any (an
  # adopted Funnel on 8443), so choosing Tailscale again checks that address, never makes another.
  # Else the first Funnel port where Serve has no route of its own Funnel would make public.
  defp tailnet_address(deps) do
    with {:ok, dns} <- Funnel.hostname(deps.tailscale) do
      case Enum.find(Enum.reverse(records()), &(&1.via == "tailscale" and &1.state in @live and name(&1.hostname) == dns)) do
        %{hostname: hostname} -> {:ok, hostname}
        nil -> free_address(dns, deps)
      end
    end
  end

  # With Symphony not listening yet, the name: the choice is refused for that (`choose/2`).
  defp free_address(dns, deps) do
    with {:ok, port} <- port(deps),
         {:ok, https_port} <- Funnel.free_port(port, @public_paths, deps.tailscale) do
      {:ok, Funnel.address(dns, https_port)}
    else
      {:error, {:address_refused, _not_listening}} -> {:ok, dns}
      {:error, sentence} -> {:error, sentence}
    end
  end

  # The name of an address without its port: what a host's command stream connects at.
  defp name(hostname), do: hostname |> Funnel.split() |> elem(0)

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

  @doc """
  This machine's network changed (`SymphonyElixir.Infrastructure.NetworkWatch`, and the Mac app's
  network monitor through the control API, the same change twice): after 2 s, and no sooner than
  30 s after the last look, each live address that isn't up is brought back (`network_back/1`), and
  the wait before a retry starts over.
  """
  @spec network_changed(GenServer.server()) :: :ok
  def network_changed(server \\ __MODULE__), do: GenServer.cast(server, :network_changed)

  @doc """
  Host `host_id` enrolled at `hostname` (kept on the host as its `reached_at`): known at once, not
  only after a restart, as where it reaches Symphony until its command stream says otherwise.
  """
  @spec host_enrolled(String.t(), String.t(), GenServer.server()) :: :ok
  def host_enrolled(host_id, hostname, server \\ __MODULE__) when is_binary(host_id) and is_binary(hostname),
    do: GenServer.cast(server, {:host_enrolled, host_id, hostname})

  @doc "Host `host_id` was deleted: an old address no longer waits for it."
  @spec host_removed(String.t(), GenServer.server()) :: :ok
  def host_removed(host_id, server \\ __MODULE__) when is_binary(host_id), do: GenServer.cast(server, {:host_removed, host_id})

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
  The address a remote run on `host_id` reports to Symphony at (its Run API's base): the one the
  host's command stream reached Symphony at when it isn't one of Symphony's public names (Symphony's
  own listener on the host's network, or the tailnet, even at the name Funnel publishes), else
  `default`, the agent channel's. The agent of the machine Symphony runs on reaches it at the loopback, which in a run's VM
  is the VM itself: its runs report at `default`.
  """
  @spec run_api_base(String.t(), String.t(), GenServer.server()) :: String.t()
  def run_api_base(host_id, default, server \\ __MODULE__) do
    publics = for %{state: state} = record <- records(), state in ["active", "retiring"], name <- names(record), do: name

    case reached(server)[host_id] do
      nil -> default
      reached -> if reached in publics or loopback?(reached), do: default, else: "https://" <> without_tailnet(reached)
    end
  end

  @doc """
  Starts the address's owner. `opts`: `:name`, and each of `deps/0`'s keys to replace it; `:boot`
  false skips bringing the addresses up at start.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    tunnels_ref = watch(deps(opts).tunnels)
    state = %{opts: opts, task: nil, reached: last_reached(), retire_after_task: false, tunnels_ref: tunnels_ref}
    state = Map.put(state, :waiting, nil)
    state = Map.merge(state, %{retries: 0, again: nil, network: nil, network_at: nil})
    if Keyword.get(opts, :boot, true), do: {:ok, state, {:continue, :boot}}, else: {:ok, state}
  end

  # The `Tunnels` process, watched: its restart runs the connectors again.
  defp watch(tunnels) do
    case GenServer.whereis(tunnels) do
      pid when is_pid(pid) -> Process.monitor(pid)
      _not_running -> nil
    end
  end

  @impl true
  def handle_continue(:boot, state), do: {:noreply, start_task(state, fn deps -> boot(deps) end)}

  @impl true
  def handle_call({:switch, _params}, _from, %{task: %Task{}} = state), do: {:reply, {:error, :switch_running}, state}
  def handle_call({:switch, _params}, _from, %{waiting: {_id, _timer}} = state), do: {:reply, {:error, :switch_running}, state}

  def handle_call({:switch, params}, _from, state) do
    deps = deps(state.opts)

    case choose(params, deps) do
      {:ok, record} -> {:reply, {:ok, view(state.opts)}, start_task(state, fn deps -> run(record.id, deps) end)}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:reached, _from, state), do: {:reply, state.reached, state}

  @impl true
  def handle_cast({:host_enrolled, host_id, hostname}, state), do: {:noreply, put_in(state.reached[host_id], hostname)}

  def handle_cast({:host_reached, host_id, hostname}, state) do
    if state.reached[host_id] != hostname, do: keep_reached(host_id, hostname)
    state = put_in(state.reached[host_id], hostname)

    cond do
      host_moved(host_id, hostname) -> {:noreply, retire_when_free(state)}
      # One waited for that came through Symphony's listener for hosts on its network stays there, and
      # so does one whose address Symphony didn't know that comes back at no public name (the
      # tailnet's, the listener's).
      stays?(host_id, hostname, state) and waited_for_left?("hosts", host_id, nil) -> {:noreply, retire_when_free(state)}
      true -> {:noreply, tell_again(state, host_id, hostname)}
    end
  end

  # Changes close together are one (`network_settle_ms`), and one look follows another no sooner than
  # `network_interval_ms`: a busy network (containers, VPNs) never becomes a stream of API calls.
  def handle_cast(:network_changed, %{network: nil} = state) do
    deps = deps(state.opts)
    now = System.monotonic_time(:millisecond)
    next = if state.network_at, do: state.network_at + deps.network_interval_ms - now, else: 0
    {:noreply, %{state | network: Process.send_after(self(), :network_check, max(deps.network_settle_ms, next))}}
  end

  def handle_cast(:network_changed, state), do: {:noreply, state}

  def handle_cast({:run_ended, run_id}, state) do
    if waited_for_left?("runs", run_id, nil), do: {:noreply, retire_when_free(state)}, else: {:noreply, state}
  end

  def handle_cast({:host_removed, host_id}, state) do
    state = %{state | reached: Map.delete(state.reached, host_id)}
    if waited_for_left?("hosts", host_id, nil), do: {:noreply, retire_when_free(state)}, else: {:noreply, state}
  end

  def handle_cast({:host_declined, host_id, why}, state) do
    host_refused(host_id, why, deps(state.opts))
    {:noreply, state}
  end

  def handle_cast({:tunnel_stopped, tunnel_id, sentence}, state) do
    stopped = record_stopped(tunnel_id, sentence)
    # A switch under way checks the address itself.
    if stopped != [] and state.task == nil, do: {:noreply, start_task(state, fn deps -> recheck(stopped, deps) end)}, else: {:noreply, state}
  end

  @impl true
  # A switch waiting for DNS caches: on a timer, the owner free meanwhile (a connector that stops is
  # brought back), then finished in a task of its own.
  def handle_info({ref, {:wait, address_id, ms}}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    timer = Process.send_after(self(), {:resolvers_forgot, address_id}, ms)
    {:noreply, %{after_task(state) | waiting: {address_id, timer}}}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> after_task() |> again(result)}
  end

  def handle_info({:resolvers_forgot, address_id}, %{task: %Task{}} = state) do
    timer = Process.send_after(self(), {:resolvers_forgot, address_id}, deps(state.opts).retry_ms)
    {:noreply, %{state | waiting: {address_id, timer}}}
  end

  def handle_info({:resolvers_forgot, address_id}, state),
    do: {:noreply, start_task(%{state | waiting: nil}, fn deps -> finish(address_id, deps) end)}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.error("address.switch_crashed reason=#{inspect(reason)}")
    fail_unfinished("Switch stopped: choose it again", deps(state.opts))
    {:noreply, after_task(state)}
  end

  def handle_info({:hosts_deadline, address_id}, state) do
    if hosts_late(address_id, deps(state.opts)), do: {:noreply, retire_when_free(state)}, else: {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{tunnels_ref: ref} = state) do
    Process.send_after(self(), :tunnels_back, 200)
    {:noreply, %{state | tunnels_ref: nil}}
  end

  def handle_info(:tunnels_back, state) do
    case watch(deps(state.opts).tunnels) do
      nil ->
        Process.send_after(self(), :tunnels_back, 200)
        {:noreply, state}

      ref ->
        stopped = for %{tunnel_id: id} <- records(), is_binary(id), do: record_stopped(id, "Symphony's connector process restarted.")
        state = %{state | tunnels_ref: ref}
        if List.flatten(stopped) != [], do: {:noreply, come_back_now(state)}, else: {:noreply, state}
    end
  end

  def handle_info(:come_back, state), do: {:noreply, come_back_now(%{state | again: nil})}

  def handle_info(:network_check, %{task: %Task{}} = state),
    do: {:noreply, %{state | network: Process.send_after(self(), :network_check, deps(state.opts).network_settle_ms)}}

  def handle_info(:network_check, state) do
    if state.again, do: Process.cancel_timer(state.again)
    state = %{state | network: nil, network_at: System.monotonic_time(:millisecond), retries: 0, again: nil}
    {:noreply, start_task(state, fn deps -> network_back(deps) end)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Something didn't come back: tried again after a wait that doubles, from `retry_ms` up to 5 minutes.
  defp again(state, :again) do
    retry_ms = deps(state.opts).retry_ms
    wait = min(retry_ms * Integer.pow(2, min(state.retries, 20)), @max_retry_ms)
    Logger.info("address.come_back_again in_ms=#{wait}")
    if state.again, do: Process.cancel_timer(state.again)
    %{state | retries: state.retries + 1, again: Process.send_after(self(), :come_back, wait)}
  end

  defp again(state, :ok), do: %{state | retries: 0}
  defp again(state, _other), do: state

  defp come_back_now(%{task: %Task{}} = state) do
    if state.again, do: state, else: %{state | again: Process.send_after(self(), :come_back, deps(state.opts).retry_ms)}
  end

  defp come_back_now(state), do: start_task(state, fn deps -> bring_back(deps) end)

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
      install: Keyword.get(opts, :install, &Cloudflared.install/1),
      github: Keyword.get(opts, :github, &WebhookSetup.move_to/1),
      linear: Keyword.get(opts, :linear, &Linear.WebhookAddress.move_to/2),
      command: Keyword.get(opts, :command, &CommandStream.send/2),
      reached: Keyword.get(opts, :reached, fn -> reached(server) end),
      instance: Keyword.get(opts, :instance, &instance_id/0),
      host_wait_ms: Keyword.get(opts, :host_wait_ms, @host_wait_ms),
      gone_ms: Keyword.get(opts, :gone_ms, @gone_ms),
      update: Keyword.get(opts, :update, &AgentUpdate.after_report/1),
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      hosts_port: Keyword.get(opts, :hosts_port, &HostsListener.port/0),
      network_settle_ms: Keyword.get(opts, :network_settle_ms, @network_settle_ms),
      network_interval_ms: Keyword.get(opts, :network_interval_ms, @network_interval_ms),
      attempts: Keyword.get(opts, :attempts, @attempts),
      wait_ms: Keyword.get(opts, :wait_ms, @wait_ms),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
      server: server
    }
  end

  # The name each host's command stream last connected at, kept on the host across restarts.
  defp last_reached do
    Store.read(fn -> for %{reached_at: reached} = host <- Store.all(Host), is_binary(reached), into: %{}, do: {host.id, reached} end)
  end

  defp keep_reached(host_id, hostname) do
    {:ok, _host, []} =
      Store.write(fn ->
        case Store.update(Host, host_id, %{reached_at: hostname}, DateTime.utc_now()) do
          {:ok, host} -> {:ok, host, []}
          {:error, _not_found} -> {:ok, nil, []}
        end
      end)
  end

  defp reached(server) do
    GenServer.call(server, :reached)
  catch
    :exit, _not_running -> %{}
  end

  @doc """
  This Symphony's id, which names its Cloudflare tunnel (`symphony-<id>`): kept in its state folder
  (`instance_id`), made the first time it is asked for.
  """
  @spec instance_id(Path.t()) :: String.t()
  def instance_id(root \\ SymphonyElixir.Paths.state_root()) do
    path = Path.join(root, "instance_id")

    case File.read(path) do
      {:ok, id} when byte_size(id) > 0 ->
        String.trim(id)

      _none ->
        id = 6 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
        File.mkdir_p!(root)
        File.write!(path, id)
        id
    end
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
    changes = Map.merge(choice, %{state: "bringing_up", reason: nil, port: port, step: nil})

    record =
      case same do
        nil ->
          record = Entity.new(PublicAddress, Map.merge(changes, %{checks: %{}, consumers: %{}, created: %{}, left_behind: []}), now)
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
      case tailnet_address(deps) do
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

  @doc """
  Brings the address `address_id` up and checks it from outside, then activates it and moves its
  consumers (`finish/2`), or answers `{:wait, address_id, ms}` when DNS caches must drop the name's
  old record first: the owner waits `ms` on a timer, not in this task, then calls `finish/2`.
  """
  @spec run(String.t(), deps()) :: :ok | {:error, String.t()} | {:wait, String.t(), pos_integer()}
  def run(address_id, deps) do
    with {:ok, record} <- fetch(address_id),
         {:ok, record} <- record |> bring_up(deps) |> failed(record, deps),
         {:ok, record} <- record |> check(deps) |> failed(record, deps) do
      case resolvers_wait_s(record) do
        nil ->
          move_in(record, deps)

        seconds ->
          step(record, "Waiting #{seconds} s for DNS caches to drop the old record")
          {:wait, record.id, seconds * 1_000}
      end
    end
  end

  @doc """
  The switch to `address_id`, once DNS caches dropped the old record: checked from outside again
  (the connector or DNS may have changed during the wait), then active and its consumers moved; a
  check that fails fails the switch, as before the wait.
  """
  @spec finish(String.t(), deps()) :: :ok | {:error, term()}
  def finish(address_id, deps) do
    with {:ok, record} <- fetch(address_id),
         {:ok, record} <- record |> check(deps) |> failed(record, deps),
         do: move_in(record, deps)
  end

  defp move_in(record, deps) do
    record = activate(record)
    record |> move_consumers(deps) |> retire_when_moved(record, deps)
  end

  # A name whose CNAME pointed elsewhere unproxied may still be answered so by a resolver that cached
  # it (GitHub's, a host's): consumers move only once its TTL ran out (Cloudflare's "auto" is 300 s),
  # at most `@resolvers_wait_s`. A proxied one was already Cloudflare's addresses, which route by
  # name, and a name new to DNS was cached by no one.
  defp resolvers_wait_s(record) do
    case (Map.get(record, :created) || %{})["dns_previous"] do
      %{"proxied" => false} = previous ->
        ttl = previous["ttl"]
        if is_integer(ttl) and ttl > 1, do: min(ttl, @resolvers_wait_s), else: @resolvers_wait_s

      _proxied_or_new ->
        nil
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
    record = step(record, "Turning Funnel on")
    {dns, _https_port} = Funnel.split(record.hostname)

    case funnel_up(record, record.port, deps) do
      {:ok, ^dns} -> {:ok, record}
      {:ok, hostname} -> {:error, "T#{String.slice(Funnel.this_machine(), 1..-1//1)}'s tailnet name is #{hostname} now: choose Tailscale again."}
      {:error, sentence} -> {:error, sentence}
    end
  end

  # `cloudflared` first, before anything changes at Cloudflare; then each id is kept as it is made,
  # with what this switch made (`created`), so a failure deletes it.
  defp bring_up(%{via: "cloudflare"} = record, deps) do
    with {:ok, path} <- deps.install.(fn -> step(record, "Getting cloudflared") end),
         {:ok, input} <- cloudflare_input(record.account_id),
         {:ok, %{zone_id: zone_id, account_id: account_id}} <- refused(Cloudflare.zone(input, record.zone)),
         record = save(record, %{zone_id: zone_id, cloudflare_account_id: account_id, step: "Creating the tunnel"}),
         {:ok, tunnel} <- refused(Cloudflare.ensure_tunnel(input, account_id, tunnel_name(deps))),
         record = save(record, %{tunnel_id: tunnel.id, created: made(record, "tunnel", tunnel.created)}),
         {:ok, token} <- refused(Cloudflare.tunnel_token(input, account_id, tunnel.id)),
         {:ok, secret_id} = Infrastructure.put_secret("provider_credential", record.id, %{"token" => token}),
         record = save(record, %{tunnel_secret_id: secret_id, step: "Starting the connector"}),
         :ok <- Tunnels.run(deps.tunnels, tunnel.id, token, path),
         :ok <- put_ingress(input, account_id, tunnel.id, ingress(record, tunnel.id, record.port), deps),
         record = step(record, "Setting the DNS record"),
         {:ok, cname} <- refused(Cloudflare.ensure_cname(input, zone_id, record.hostname, target(tunnel.id))) do
      created = record |> made("dns_record", cname.created) |> Map.merge(previous_cname(record, cname))
      {:ok, save(record, %{dns_record_id: cname.id, created: created, checks: Map.put(record.checks || %{}, "dns", true)})}
    end
  end

  # Asked again while Cloudflare gives no answer: the rules are the same, done before or not. One done late does no
  # harm: every rule of this tunnel reaches Symphony itself.
  defp put_ingress(input, account_id, tunnel_id, rules, deps, attempt \\ 1) do
    case Cloudflare.put_ingress(input, account_id, tunnel_id, rules) do
      {:unanswered, _sentence} when attempt < @ingress_attempts ->
        deps.sleep.(deps.wait_ms)
        put_ingress(input, account_id, tunnel_id, rules, deps, attempt + 1)

      answer ->
        refused(answer)
    end
  end

  # What this switch made, kept across attempts until a failure deletes it.
  defp made(record, what, created) do
    so_far = Map.get(record, :created) || %{}
    Map.put(so_far, what, created or so_far[what] == true)
  end

  # A CNAME this switch changed, as it was first found: a failure puts it back so.
  defp previous_cname(record, %{created: false, previous: %{"content" => content} = previous}) do
    created = Map.get(record, :created) || %{}
    if content == target(record.tunnel_id) or Map.has_key?(created, "dns_previous"), do: %{}, else: %{"dns_previous" => previous}
  end

  defp previous_cname(_record, _cname), do: %{}

  defp tunnel_name(deps), do: "symphony-" <> deps.instance.()

  # A new step among `changes` is written with its event, as `step/2` writes it.
  defp save(record, changes) do
    {:ok, record} = update(record.id, changes, step_event(record, changes[:step]))
    record
  end

  defp step_event(record, step) do
    if step == nil or Map.get(record, :step) == step,
      do: [],
      else: [{"infrastructure.address_step", %{address_id: record.id, hostname: record.hostname, step: step}}]
  end

  # The step a switch is at, written with an event, so the app reads it at once.
  defp step(record, step), do: save(record, %{step: step})

  # Funnel on every port of the address's paths.
  defp funnel_up(record, port, deps) do
    record
    |> funnel_ports()
    |> Enum.reduce_while({:ok, nil}, fn {https_port, paths}, _result ->
      case Funnel.up(port, paths, deps.tailscale, https_port) do
        {:ok, _dns} = ok -> {:cont, ok}
        {:error, _sentence} = error -> {:halt, error}
      end
    end)
  end

  # The address's public paths by the Funnel port each is on: all on the hostname's port, unless
  # the address was adopted over several.
  defp funnel_ports(record) do
    {_dns, https_port} = Funnel.split(record.hostname)
    on = Map.get(record, :paths) || %{}

    @public_paths
    |> Enum.group_by(&(on[&1] || https_port))
    |> Enum.sort()
  end

  # Every name and port the address is reached at: its own, and a Funnel port of its paths.
  defp names(record) do
    {dns, _https_port} = Funnel.split(record.hostname)
    Enum.uniq([record.hostname | for({https_port, _paths} <- funnel_ports(record), do: Funnel.address(dns, https_port))])
  end

  # Where `path` is at the address: `https://name[:port]<path>`.
  defp url_for(record, path) do
    {dns, https_port} = Funnel.split(record.hostname)
    on = Map.get(record, :paths) || %{}
    "https://" <> Funnel.address(dns, on[path] || https_port) <> path
  end

  defp refused({kind, sentence}) when kind in [:refused, :unanswered], do: {:error, sentence}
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
      true -> record |> waiting_step(failure) |> check_again(deps, attempt)
    end
  end

  # What a check that didn't pass yet waits for, on the row of an address a switch brings up.
  defp waiting_step(%{state: "bringing_up"} = record, failure) do
    step =
      case failure do
        "Tunnel not connected" -> "Waiting for the tunnel to connect"
        "No DNS record yet" -> "Waiting for DNS"
        _other -> "Checking from outside"
      end

    step(record, step)
  end

  defp waiting_step(record, _failure), do: record

  defp check_again(record, deps, attempt) do
    deps.sleep.(deps.wait_ms)
    check(record, deps, attempt + 1)
  end

  defp checks(%{via: "tailscale"} = record, deps) do
    funnel = Enum.all?(funnel_ports(record), fn {https_port, paths} -> Funnel.on?(record.port, paths, deps.tailscale, https_port) end)
    reachable = if funnel, do: deps.reachable.(record.hostname), else: {:error, "Funnel off"}
    {%{"funnel" => funnel, "reachable" => reachable == :ok}, first_failure([{funnel, "Funnel off"}, reachable])}
  end

  defp checks(%{via: "cloudflare"} = record, deps) do
    connected =
      with {:ok, input} <- cloudflare_input(record.account_id),
           {:ok, status} <- Cloudflare.tunnel_status(input, record.cloudflare_account_id, record.tunnel_id) do
        connected(status)
      else
        {_refused, sentence} -> {:error, sentence}
      end

    reachable = if connected == :ok, do: deps.reachable.(record.hostname), else: {:error, "Tunnel not connected"}
    dns = record.dns_record_id != nil
    checks = %{"tunnel" => connected == :ok, "dns" => dns, "reachable" => reachable == :ok}
    {checks, first_failure([connected, {dns, "No DNS record yet"}, reachable])}
  end

  # A degraded connector (some connections down) passes when the check from outside does.
  defp connected(status) when status in ["healthy", "degraded"], do: :ok
  defp connected(_status), do: {:error, "Tunnel not connected"}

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
        {:ok, active} = Store.update(PublicAddress, record.id, %{state: "active", reason: nil, step: nil}, now)
        payload = %{address_id: record.id, hostname: record.hostname, previous_address_ids: Enum.map(previous, & &1.id)}
        {:ok, active, [event("infrastructure.address_activated", payload, now)]}
      end)

    hand_to_hosts(url_for(active, "/agent"))
    active
  end

  # Step 4: the consumers.

  defp move_consumers(record, deps) do
    url = "https://" <> record.hostname

    consumers = %{
      "github" => consumer_result(deps.github.(url)),
      "linear" => record |> linear_moved(url, deps) |> consumer_result(),
      # New hosts get the address at enrolment from step 3 (`hand_to_hosts/1`); enrolled ones move here.
      "hosts" => move_hosts(record, deps),
      "runs" => runs_on_others(record)
    }

    {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
    consumers
  end

  # Linear's webhooks that are Symphony's: those at one of its addresses, and those it moved before.
  defp linear_moved(record, url, deps) do
    live = for %{state: state} = other <- records(), state in ["active", "retiring"], do: other
    own = for other <- [record | live], name <- names(other), uniq: true, do: "https://" <> name
    ids = for other <- [record | live], id <- get_in(other.consumers || %{}, ["linear", "ids"]) || [], uniq: true, do: id
    deps.linear.(url, own: own, ids: ids)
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
    others = for %{state: state} = other <- records(), state in ["active", "retiring"], other.id != record.id, name <- names(other), do: name
    others = others -- names(record)

    waiting =
      for %{run_id: run_id, api_url: api_url} = spec <- RunStore.list_run_specs(),
          is_binary(api_url),
          api_address(URI.parse(api_url)) in others,
          do: %{"id" => run_id, "name" => get_in(spec, [:ticket, :identifier]) || run_id}

    if waiting == [], do: %{"result" => "none"}, else: %{"result" => "moving", "waiting" => waiting}
  end

  defp api_address(%URI{host: host, port: port}), do: if(port in [nil, 443], do: host, else: Funnel.address(host, port))

  # The enrolled hosts that reached Symphony through another of its public names are sent the new
  # agent channel, and are `moving` until each connects at the new address; the old address stays up
  # for them meanwhile. A host on Symphony's own listener on its network stays there. A host offline
  # now is waited for too: it comes back at the old address and is sent the new one then
  # (`tell_again/3`), and so is one Symphony has no address of (none kept since it enrolled), but this
  # Mac's own machine. Only a host silent for `gone_ms` (7 days) isn't: it is named in `skipped`.
  defp move_hosts(record, deps) do
    hosts = Store.read(fn -> Enum.filter(Store.all(Host), & &1.agent_credential_hash) end)
    reached = deps.reached.()
    others = old_names(record)
    unknown = MapSet.new(for host <- hosts, unknown_address?(host, reached), do: host.id)
    on_others = Enum.filter(hosts, &(reached[&1.id] in others or MapSet.member?(unknown, &1.id)))
    {gone, waiting} = Enum.split_with(on_others, &gone?(&1, deps))
    skipped = for host <- gone, do: %{"id" => host.id, "name" => host.name, "why" => "gone"}
    waiting = for host <- waiting, do: waiting_entry(host, MapSet.member?(unknown, host.id))

    cond do
      operator_url?() or hosts == [] ->
        %{"result" => "none"}

      waiting != [] ->
        send_address(Enum.reject(waiting, & &1["unknown"]), record, deps)
        with_skipped(%{"result" => "moving", "waiting" => waiting}, skipped)

      true ->
        with_skipped(%{"result" => "moved"}, skipped)
    end
  end

  # A host Symphony keeps no address of (enrolled before addresses were kept, and not heard from
  # since) is waited for but told nothing yet: where it comes back says whether it moves.
  defp unknown_address?(host, reached), do: reached[host.id] == nil and host.machine_identity == nil

  defp waiting_entry(host, false), do: %{"id" => host.id, "name" => host.name}
  defp waiting_entry(host, true), do: %{"id" => host.id, "name" => host.name, "unknown" => true}

  defp with_skipped(entry, []), do: entry
  defp with_skipped(entry, skipped), do: Map.put(entry, "skipped", skipped)

  defp stays?(host_id, hostname, state) do
    port = deps(state.opts).hosts_port.()
    (is_integer(port) and String.ends_with?(hostname, ":#{port}")) or (unknown_waited?(host_id) and not public_name?(hostname))
  end

  defp unknown_waited?(host_id) do
    case active() do
      %{consumers: %{"hosts" => %{"waiting" => waiting}}} -> Enum.any?(waiting, &(&1["id"] == host_id and &1["unknown"] == true))
      _none -> false
    end
  end

  defp public_name?(hostname), do: Enum.any?(records(), &(&1.state in ["active", "retiring"] and hostname in names(&1)))

  # The names of the other live addresses, the ones a host is moved off.
  defp old_names(record) do
    others = for %{state: state} = other <- records(), state in ["active", "retiring"], other.id != record.id, name <- names(other), do: name
    others -- names(record)
  end

  defp gone?(host, deps) do
    case host.last_reported_at && DateTime.from_iso8601(host.last_reported_at) do
      {:ok, at, _offset} -> DateTime.diff(DateTime.utc_now(), at, :millisecond) > deps.gone_ms
      _never -> false
    end
  end

  defp send_address(waiting, record, deps) do
    tell(waiting, record, deps)
    Process.send_after(deps.server, {:hosts_deadline, record.id}, deps.host_wait_ms)
  end

  defp tell(waiting, record, deps) do
    command = %{type: "agent.address", url: url_for(record, "/agent")}
    Enum.each(waiting, &deps.command.(&1["id"], Map.put(command, :host_id, &1["id"])))
  end

  # A host the active address waits for connected at an old name: it was offline, or its agent was
  # updated to one that knows `agent.address`. It is sent the address again.
  defp tell_again(state, host_id, hostname) do
    with %{consumers: %{"hosts" => %{"waiting" => waiting}}} = record <- active(),
         %{} = host <- Enum.find(waiting, &(&1["id"] == host_id)),
         true <- hostname in old_names(record) do
      tell([host], record, deps(state.opts))
    end

    state
  end

  defp operator_url? do
    config = Application.get_env(:symphony_elixir, :host_agent, [])
    is_binary(config[:url]) and config[:url] != "" and not Keyword.get(config, :url_from_address, false)
  end

  # A host the active address waits for connected at one of its names: true once nothing is left to
  # wait for.
  # A host reaching the active address's name over the tailnet (`tailnet:<name>`, its Serve) reaches
  # it too.
  defp host_moved(host_id, reached), do: waited_for_left?("hosts", host_id, without_tailnet(reached))

  defp loopback?(reached), do: URI.parse("https://" <> reached).host in ["127.0.0.1", "localhost", "::1"]

  defp without_tailnet(reached), do: String.replace_prefix(reached, "tailnet:", "")

  # `id` (a host, or a run) of `consumer` no longer holds the old address up: true once the active
  # address waits for nothing more, every consumer moved. A host counts only at one of the active
  # address's names (`reached`); a run, whenever it ends (nil).
  defp waited_for_left?(consumer, id, reached) do
    with %{consumers: %{^consumer => %{"waiting" => waiting} = entry} = consumers} = record <- active(),
         true <- reached == nil or reached in names(record),
         true <- Enum.any?(waiting, &(&1["id"] == id)) do
      left = Enum.reject(waiting, &(&1["id"] == id))
      entry = if left == [], do: entry |> Map.delete("waiting") |> Map.delete("reason") |> Map.put("result", "moved"), else: still_waiting(entry, left)
      consumers = %{consumers | consumer => entry}
      {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
      Enum.all?(consumers, fn {_consumer, %{"result" => result}} -> result in ["moved", "none"] end)
    else
      _not_waited_for -> false
    end
  end

  # A late host's reason names only those still waited for.
  defp still_waiting(%{"reason" => _reason} = entry, left), do: %{entry | "waiting" => left, "reason" => not_moved(Enum.map(left, & &1["name"]))}
  defp still_waiting(entry, left), do: %{entry | "waiting" => left}

  # A host whose agent declined `agent.address` (one too old to know it) is still waited for, with
  # the old address up: its agent is brought up to date (`AgentUpdate`, at once rather than at its
  # next report), and the updated agent, connecting at the old name, is sent the address again.
  defp host_refused(host_id, why, deps) do
    with %{consumers: %{"hosts" => %{"waiting" => waiting} = entry} = consumers} = record <- active(),
         true <- Enum.any?(waiting, &(&1["id"] == host_id)) do
      waiting = Enum.map(waiting, &if(&1["id"] == host_id, do: Map.put(&1, "why", "declined: " <> why), else: &1))
      consumers = %{consumers | "hosts" => %{entry | "waiting" => waiting}}
      {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
      deps.update.(host_id)
    end

    :ok
  end

  # The hosts still waited for are named, and checked again each `host_wait_ms`: one gone (silent
  # for `gone_ms`) no longer holds the old address up. True once nothing is waited for.
  defp hosts_late(address_id, deps) do
    case Store.read(fn -> Store.get(PublicAddress, address_id) end) do
      %{state: "active", consumers: %{"hosts" => %{"waiting" => waiting}}} = record ->
        hosts = Store.read(fn -> Store.all(Host) end)
        gone = for %{"id" => id} = host <- waiting, Enum.any?(hosts, &(&1.id == id and gone?(&1, deps))), do: host
        left = waiting -- gone
        if left != [], do: Process.send_after(deps.server, {:hosts_deadline, address_id}, deps.host_wait_ms)
        hosts_failed(record, left, gone)

      _moved_or_gone ->
        false
    end
  end

  defp not_moved([name]), do: "#{name} hasn't moved"
  defp not_moved(names), do: "#{Enum.join(names, ", ")} haven't moved"

  defp hosts_failed(record, left, gone) do
    entry = record.consumers["hosts"]
    skipped = Map.get(entry, "skipped", []) ++ Enum.map(gone, &Map.put(Map.delete(&1, "why"), "why", "gone"))
    entry = if left == [], do: %{"result" => "moved"}, else: Map.merge(entry, %{"result" => "failed", "reason" => not_moved(Enum.map(left, & &1["name"])), "waiting" => left})
    entry = with_skipped(entry, skipped)

    if entry != record.consumers["hosts"] do
      consumers = %{record.consumers | "hosts" => entry}
      {:ok, _record} = update(record.id, %{consumers: consumers}, [{"infrastructure.address_consumers_moved", consumers_payload(record, consumers)}])
    end

    left == [] and Enum.all?(record.consumers, fn {consumer, %{"result" => result}} -> consumer == "hosts" or result in ["moved", "none"] end)
  end

  defp consumer_result(:ok), do: %{"result" => "moved"}
  defp consumer_result({:ok, ids}) when is_list(ids), do: %{"result" => "moved", "ids" => ids}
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

  # Every Funnel port of the address, each taken down.
  defp take_down(%{via: "tailscale"} = old, deps) do
    old
    |> funnel_ports()
    |> Enum.reduce_while(:ok, fn {https_port, paths}, :ok ->
      case Funnel.down(old.port, paths, deps.tailscale, https_port) do
        :ok -> {:cont, :ok}
        {:error, _sentence} = error -> {:halt, error}
      end
    end)
  end

  defp take_down(%{via: "cloudflare"} = old, deps) do
    others = Enum.filter(records(), &(&1.tunnel_id == old.tunnel_id and &1.state in ["bringing_up", "active"]))

    with {:ok, input} <- cloudflare_input(old.account_id), do: take_down_name(others, old, input, deps)
  end

  # The last name on the tunnel takes the tunnel down with it; else the tunnel keeps the other names.
  defp take_down_name([], old, input, deps) do
    with :ok <- delete_cname(old, input), do: delete_tunnel(old, input, deps)
  end

  defp take_down_name([kept | _rest], old, input, deps) do
    rules = ingress_without(old, kept)

    with :ok <- put_ingress(input, old.cloudflare_account_id, old.tunnel_id, rules, deps),
         do: delete_cname(old, input)
  end

  defp delete_cname(old, input), do: refused(Cloudflare.delete_cname(input, old.zone_id, old.dns_record_id, target(old.tunnel_id)))

  # The connector stops, then the tunnel's connections are cleared and it is deleted, tried again
  # while Cloudflare still counts a connection that is closing.
  defp delete_tunnel(old, input, deps) do
    Tunnels.stop(deps.tunnels, old.tunnel_id)
    delete_tunnel(old, input, deps, 1)
  end

  defp delete_tunnel(old, input, deps, attempt) do
    case Cloudflare.delete_tunnel(input, old.cloudflare_account_id, old.tunnel_id) do
      :ok ->
        :ok

      {_refused, sentence} ->
        if attempt >= @delete_attempts do
          {:error, sentence}
        else
          deps.sleep.(deps.wait_ms)
          delete_tunnel(old, input, deps, attempt + 1)
        end
    end
  end

  defp ingress_without(old, kept) do
    kept
    |> ingress(old.tunnel_id, kept.port)
    |> Enum.reject(&(&1["hostname"] == old.hostname))
  end

  # A failure: the address says why, and what the switch made is deleted; what couldn't be is kept
  # in `left_behind`, which Symphony deletes later (`bring_back/1`).

  defp fail(record, sentence, deps) do
    # The address that is active stays active when a check of it again fails: it says why.
    record = Store.read(fn -> Store.get(PublicAddress, record.id) end) || record

    if record.state == "active" do
      update(record.id, %{reason: sentence, step: nil}, [{"infrastructure.address_failed", %{address_id: record.id, hostname: record.hostname, reason: sentence}}])
    else
      failed = [{"infrastructure.address_failed", %{address_id: record.id, hostname: record.hostname, reason: sentence}}]
      update(record.id, %{state: "failed", reason: sentence, step: "Cleaning up"}, failed ++ step_event(record, "Cleaning up"))
      clean_up(record, deps)
    end

    :ok
  end

  # What a failed switch made, deleted: answers whether all of it is gone.
  defp clean_up(%{via: "tailscale"} = record, deps) do
    in_use = Enum.any?(records(), &(&1.id != record.id and &1.via == "tailscale" and &1.state in @live and &1.hostname == record.hostname))
    left = if in_use or take_down(record, deps) == :ok, do: [], else: ["Funnel on #{record.hostname}"]
    cleaned(record, left)
  end

  # The domain account removed from Symphony: what it held is out of reach, so nothing is left to
  # delete. A token Symphony can't read is a failure like any other.
  defp clean_up(%{via: "cloudflare"} = record, deps) do
    case cloudflare_input(record.account_id) do
      {:ok, input} -> record |> found_leftovers(input) |> clean_found(input, deps)
      {:error, sentence} -> if account_gone?(record.account_id), do: cleaned(record, []), else: cleaned(record, Enum.map(left_names(record), &{&1, sentence}))
    end
  end

  defp account_gone?(account_id), do: Store.read(fn -> Store.get(DomainProviderAccount, account_id) end) == nil

  defp clean_found({:ok, record}, input, deps), do: cleaned(record, clean_dns(record, input) ++ clean_tunnel(record, input, deps))
  defp clean_found({:error, record, sentence}, _input, _deps), do: cleaned(record, Enum.map(left_names(record), &{&1, sentence}))

  # `left`: what is still there, each with Cloudflare's answer. Each try that leaves something counts;
  # after `@cleanup_tries` Symphony stops and the row says so.
  defp cleaned(record, left) do
    names = Enum.map(left, &elem(&1, 0))

    if record.tunnel_secret_id && "the tunnel" not in names do
      Vault.delete(record.tunnel_secret_id)
      {:ok, _none, _events} = Store.write(fn -> {:ok, nil, removed_token(record, DateTime.utc_now())} end)
    end

    created = if left == [], do: %{}, else: Map.get(record, :created)
    secret = if "the tunnel" in names, do: record.tunnel_secret_id
    tries = if left == [], do: 0, else: (Map.get(record, :cleanup_tries) || 0) + 1
    error = Enum.find_value(left, &elem(&1, 1))
    step = cleanup_step(names, error, tries)
    changes = %{step: nil, left_behind: names, created: created, tunnel_secret_id: secret}
    changes = Map.merge(changes, %{cleanup_tries: tries, cleanup_error: error})
    {:ok, _record} = update(record.id, changes, [{"infrastructure.address_step", %{address_id: record.id, hostname: record.hostname, step: step}}])
    left == []
  end

  defp cleanup_step([], _error, _tries), do: "Cleaned up"
  defp cleanup_step(names, error, tries) when tries >= @cleanup_tries, do: "Gave up deleting #{Enum.join(names, ", ")}: #{error}"
  defp cleanup_step(names, error, _tries), do: "Left behind: #{Enum.join(names, ", ")} (#{error})"

  # What a switch made, as it kept it; a switch from before Symphony kept `created` made what it
  # kept the ids of.
  defp presumed(record) do
    case Map.get(record, :created) do
      %{} = created -> created
      nil -> %{"dns_record" => is_binary(record.dns_record_id), "tunnel" => is_binary(record.tunnel_id)}
    end
  end

  # A switch from before Symphony kept ids as it made them: the ids it kept are what it made; with
  # none, its DNS record is found by the comment Symphony writes on it, and the tunnel by what that
  # record points at. A zone or record gone means nothing is left.
  defp found_leftovers(record, input) do
    cond do
      is_map(Map.get(record, :created)) ->
        {:ok, record}

      is_binary(record.dns_record_id) or is_binary(record.tunnel_id) ->
        {:ok, save(record, %{created: presumed(record)})}

      true ->
        legacy_leftovers(record, input)
    end
  end

  defp legacy_leftovers(record, input) do
    with {:ok, %{zone_id: zone_id, account_id: account_id}} <- Cloudflare.find_zone(input, record.zone),
         {:ok, %{id: id, tunnel_id: tunnel_id}} <- Cloudflare.symphony_cname(input, zone_id, record.hostname) do
      created = %{"dns_record" => true, "tunnel" => true}
      found = %{zone_id: zone_id, cloudflare_account_id: account_id, dns_record_id: id, tunnel_id: tunnel_id}
      {:ok, save(record, Map.put(found, :created, created))}
    else
      {:ok, nil} -> {:ok, save(record, %{created: %{}})}
      {_refused, sentence} -> {:error, record, sentence}
    end
  end

  defp clean_dns(record, input) do
    created = Map.get(record, :created) || %{}

    result =
      cond do
        created["dns_record"] == true -> delete_cname(record, input)
        created["dns_previous"] != nil -> restore_cname(record, input, created["dns_previous"])
        true -> :ok
      end

    case result do
      :ok -> []
      {:error, sentence} -> [{"the DNS record of #{record.hostname}", sentence}]
    end
  end

  defp restore_cname(record, input, previous),
    do: refused(Cloudflare.restore_cname(input, record.zone_id, record.dns_record_id, record.hostname, previous))

  defp clean_tunnel(record, input, deps) do
    created = Map.get(record, :created) || %{}

    cond do
      record.tunnel_id == nil or tunnel_in_use?(record) ->
        []

      created["tunnel"] != true ->
        Tunnels.stop(deps.tunnels, record.tunnel_id)
        []

      true ->
        case delete_tunnel(record, input, deps) do
          :ok -> []
          {:error, sentence} -> [{"the tunnel", sentence}]
        end
    end
  end

  # What a switch that kept no ids made is not known until Cloudflare is read.
  defp left_names(record) do
    created = presumed(record)
    dns = if created["dns_record"] == true or created["dns_previous"] != nil, do: ["the DNS record of #{record.hostname}"], else: []
    tunnel = if created["tunnel"] == true, do: ["the tunnel"], else: []
    if dns ++ tunnel == [] and Map.get(record, :created) == nil, do: ["what the switch made"], else: dns ++ tunnel
  end

  defp tunnel_in_use?(record), do: Enum.any?(records(), &(&1.id != record.id and &1.tunnel_id == record.tunnel_id and &1.state in @live))

  defp fail_unfinished(sentence, deps) do
    for %{state: "bringing_up"} = record <- records(), do: fail(record, sentence, deps)
    :ok
  end

  # At start, and when a connector stopped.

  @doc false
  @spec boot(deps()) :: :ok | :again
  def boot(deps) do
    fail_unfinished("Restarted mid-switch: choose it again", deps)
    adopt_funnel(deps)

    if active = active(), do: hand_to_hosts(url_for(active, "/agent"))

    result = bring_back(deps)
    resend_to_waiting_hosts(deps)
    forget_ended_runs()
    result
  end

  @doc """
  After a network change: each live address that said nothing was wrong and still answers from
  outside is left as it is; any other is brought up again, and a failed switch's leftovers are
  deleted, as the retry the change cancelled would have. `:again` when one didn't come back.
  """
  @spec network_back(deps()) :: :ok | :again
  def network_back(deps) do
    # A connector that stopped while the network was gone starts now, not at the end of its backoff.
    :ok = Tunnels.network_changed(deps.tunnels)

    up =
      for %{state: state} = record <- records(), state in ["active", "retiring"] do
        if record.reason == nil and deps.reachable.(record.hostname) == :ok,
          do: true,
          else: record |> come_back(deps) |> came_back(record, deps)
      end

    # The look takes the place of the retry it cancelled: a failed switch's leftovers are deleted too.
    cleaned = for %{state: "failed", via: "cloudflare"} = record <- records(), leftovers?(record), do: clean_up(record, deps)
    if Enum.all?(up ++ cleaned), do: :ok, else: :again
  end

  @doc """
  Brings every live address up again and deletes what failed switches left behind; `:again` when
  something didn't come back or couldn't be deleted, so the owner tries again after a wait.
  """
  @spec bring_back(deps()) :: :ok | :again
  def bring_back(deps) do
    up =
      for %{state: state} = record <- records(), state in ["active", "retiring"] do
        record |> come_back(deps) |> came_back(record, deps)
      end

    cleaned = for %{state: "failed", via: "cloudflare"} = record <- records(), leftovers?(record), do: clean_up(record, deps)
    if Enum.all?(up ++ cleaned), do: :ok, else: :again
  end

  defp leftovers?(record) do
    left? = (Map.get(record, :left_behind) || []) != [] or Map.get(record, :created) == nil
    left? and (Map.get(record, :cleanup_tries) || 0) < @cleanup_tries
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
  # one, every Funnel port it is on included, so a switch takes them all down.
  defp adopt_funnel(deps) do
    with [] <- for(%{state: state} = record <- records(), state in @live, do: record),
         {:ok, port} <- port(deps),
         {:ok, %{address: hostname, paths: paths}} <-
           Funnel.public_layout(deps.tailscale, port, @public_paths, @webhook_paths) do
      now = DateTime.utc_now()
      {_dns, https_port} = Funnel.split(hostname)
      paths = Map.reject(paths, fn {_path, on} -> on == https_port end)

      {:ok, _record, _events} =
        Store.write(fn ->
          account = network_account_id()
          attrs = %{via: "tailscale", account_id: account, hostname: hostname, state: "active", port: port, paths: paths}
          attrs = Map.merge(attrs, %{checks: %{"funnel" => true}, consumers: %{}, created: %{}})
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
      %{consumers: %{"hosts" => %{"waiting" => [_ | _] = waiting}}} = active -> send_address(Enum.reject(waiting, & &1["unknown"]), active, deps)
      _none -> :ok
    end

    :ok
  end

  # Back up: an address that said why it wasn't is checked again, which clears it.
  defp came_back(:ok, %{reason: nil}, _deps), do: true

  defp came_back(:ok, record, deps) do
    recheck([record], deps)
    true
  end

  defp came_back({:error, sentence}, record, _deps) do
    update(record.id, %{reason: sentence}, [{"infrastructure.address_failed", %{address_id: record.id, hostname: record.hostname, reason: sentence}}])
    false
  end

  defp come_back(record, deps) do
    with {:ok, port} <- deps |> port() |> sentence(),
         {:ok, record} <- on_port(record, port) do
      up_again(record, port, deps)
    end
  end

  defp up_again(%{via: "tailscale"} = record, port, deps) do
    with {:ok, _hostname} <- funnel_up(record, port, deps), do: :ok
  end

  defp up_again(%{via: "cloudflare"} = record, port, deps), do: connector_back(record, port, deps)

  defp on_port(%{port: port} = record, port), do: {:ok, record}
  defp on_port(record, port), do: update(record.id, %{port: port}, [])

  # The connector first, from the token in the secret store, then the ingress on the port Symphony
  # listens on now: a Cloudflare API that doesn't answer yet doesn't keep the connector down.
  defp connector_back(record, port, deps) do
    with {:ok, %{"token" => token}} <- record.tunnel_secret_id |> Vault.fetch() |> token_read(),
         {:ok, path} <- deps.install.(fn -> :ok end),
         :ok <- Tunnels.run(deps.tunnels, record.tunnel_id, token, path),
         {:ok, input} <- cloudflare_input(record.account_id) do
      rules = ingress(record, record.tunnel_id, port)
      refused(Cloudflare.put_ingress(input, record.cloudflare_account_id, record.tunnel_id, rules))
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
