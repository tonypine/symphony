defmodule SymphonyElixir.Infrastructure.HostTunnel do
  @moduledoc """
  What Cloudflare has of the environments on a host: the rules of the host's tunnel (which version each address
  reaches) and the DNS records that point at it. `SymphonyElixir.Infrastructure.Deploys` moves them as a deploy
  goes, and `SymphonyElixir.Infrastructure.AddressKeeper` keeps them so afterwards.

  Cloudflare can do a write it never answered, and do it after a later one it did answer. So what is there is read,
  never taken from what was sent:

  - each function here that keeps something reads it first, writes only what differs, and reads it again: `:ok` when
    nothing was to be done, `{:changed, changes}` when it was, each change a phrase of what was there instead;
  - a write without an answer (`{:unanswered, sentence}`) is kept on the host (`unanswered_write_at`), and so is one
    that Symphony's end cut short: it is put there before the write and taken away by the answer. For
    two minutes after it, the time given to a late write, `late_write_until/2` says so, and no version
    on the host is taken down.
  """

  require Logger

  alias SymphonyElixir.Infrastructure.{Deploy, DeployPlan, Deploys, Host, Store}
  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare

  # How long after it was last waited for a write without an answer may still be done.
  @late_write_seconds 2 * 60

  @typedoc """
  The moment a deploy is moved on at: its `host`, the `now` it began with and, in `began`, the monotonic second of
  that, since the calls before a write may have taken a minute.
  """
  @type at :: %{
          required(:host) => map(),
          required(:now) => DateTime.t(),
          optional(:began) => integer(),
          optional(atom()) => term()
        }

  @typedoc "What was changed at Cloudflare: the `hostname`, and `was`, what it had instead (`the tunnel sent ...`)."
  @type change :: %{hostname: String.t(), was: String.t()}

  @typedoc "How keeping something went."
  @type kept :: :ok | {:changed, [change()]} | Cloudflare.failure()

  # Writes that may have no answer

  @doc "Runs `write`, one write to Cloudflare for the host, and keeps on the host when it got no answer."
  @spec write_marking_unanswered(at(), (-> answer)) :: answer when answer: term()
  def write_marking_unanswered(%{host: %{id: host_id}} = at, write) when is_function(write, 0) do
    before = mark(host_id, clock(at))

    case write.() do
      {:unanswered, _sentence} = unanswered ->
        _marked = mark(host_id, clock(at))
        unanswered

      answer ->
        _marked = mark(host_id, before)
        answer
    end
  end

  # Answers what was marked before.
  defp mark(host_id, at) do
    {:ok, before, []} =
      Store.write(fn ->
        before = Map.get(Store.get(Host, host_id), :unanswered_write_at)
        {:ok, _host} = Store.update(Host, host_id, %{unanswered_write_at: at}, DateTime.utc_now())
        {:ok, before, []}
      end)

    before
  end

  defp clock(%{now: now} = at) do
    elapsed = System.monotonic_time(:second) - Map.get(at, :began, System.monotonic_time(:second))
    now |> DateTime.add(elapsed) |> DateTime.to_iso8601()
  end

  @doc "Until when a write to Cloudflare for the host that got no answer may still be done, nil for none."
  @spec late_write_until(String.t(), DateTime.t()) :: DateTime.t() | nil
  def late_write_until(host_id, now) do
    with at when is_binary(at) <- Store.read(fn -> Map.get(Store.get(Host, host_id), :unanswered_write_at) end) do
      {:ok, at, _offset} = DateTime.from_iso8601(at)
      until = DateTime.add(at, @late_write_seconds)
      if DateTime.before?(now, until), do: until
    end
  end

  # The rules

  @doc "The name the host's tunnel is pointed at by."
  @spec target(map()) :: String.t()
  def target(host), do: host.tunnel["id"] <> ".cfargotunnel.com"

  @doc """
  Sends the address of `deploy`, which is being switched to, to it: the tunnel's rules first, so that the DNS record
  then points at a tunnel that knows the address. What an earlier try without an answer did already is not done again.
  """
  @spec switch_to(Cloudflare.input(), map(), map(), at()) :: {:ok, %{id: String.t(), created: boolean()}} | Cloudflare.failure()
  def switch_to(input, %{address: address} = deploy, environment, at) do
    case put_rules(input, deploy, at) do
      {kind, _sentence} = failure when kind in [:refused, :unanswered] -> failure
      _there -> claim(input, address, environment, at)
    end
  end

  @doc "Has the host's tunnel send each address to the version that is live, or that it was switched to."
  @spec keep_rules(Cloudflare.input(), at()) :: kept()
  def keep_rules(input, at), do: read_again(fn -> put_rules(input, nil, at) end)

  defp put_rules(input, switching, %{host: %{tunnel: %{"account_id" => account_id, "id" => tunnel_id}} = host} = at) do
    wanted = rules(host, switching)

    with {:ok, configuration} <- Cloudflare.configuration(input, account_id, tunnel_id),
         found when found != wanted <- Enum.map(configuration["ingress"] || [], &plain/1),
         :ok <- write_marking_unanswered(at, fn -> Cloudflare.put_ingress(input, account_id, tunnel_id, wanted) end) do
      {:changed, rule_changes(found, wanted)}
    else
      ^wanted -> :ok
      failure -> failure
    end
  end

  # A rule as it is sent: Cloudflare gives what was not set too, empty.
  defp plain(rule), do: rule |> Map.take(["hostname", "path", "service"]) |> Map.reject(fn {_name, value} -> value in [nil, ""] end)

  defp rule_changes(found, wanted) do
    for hostname <- Enum.uniq(for(%{"hostname" => hostname} <- found ++ wanted, do: hostname)), of(found, hostname) != of(wanted, hostname) do
      %{hostname: hostname, was: rules_were(hostname, service(found, hostname), service(wanted, hostname))}
    end
  end

  defp rules_were(hostname, service, service), do: "the tunnel had other rules for #{hostname}"
  defp rules_were(hostname, nil, _wanted), do: "the tunnel sent #{hostname} nowhere"
  defp rules_were(hostname, service, _wanted), do: "the tunnel sent #{hostname} to #{service}"

  defp of(rules, hostname), do: Enum.filter(rules, &(&1["hostname"] == hostname))
  defp service(rules, hostname), do: Enum.find_value(of(rules, hostname), &(not is_map_key(&1, "path") && &1["service"]))

  # What the host's tunnel sends where: the live versions on the host, with the one the address is being switched to,
  # `switching` or another deploy that did already, in the place of the one it replaces. A site taken over is
  # among them though its address may be on a tunnel of its own: it answers through this one too when a switch fails.
  defp rules(host, switching) do
    own = Store.read(fn -> Store.where(Deploy, :host_id, host.id) end)
    live = Enum.filter(own, &(&1.state == "live"))
    switched = Enum.filter(own, &(&1.state == "running" and &1.address["switched"] == true))

    rules =
      (live ++ switched ++ List.wrap(switching))
      |> Enum.filter(& &1.address)
      |> Map.new(&{&1.address["hostname"], &1})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {hostname, deploy} ->
        [
          %{"hostname" => hostname, "path" => "^#{Regex.escape(Deploys.marker_path(deploy.id))}$", "service" => "http_status:204"},
          %{"hostname" => hostname, "service" => deploy.plan["public"]["upstream"]}
        ]
      end)

    rules ++ [%{"service" => "http_status:404"}]
  end

  # The DNS record

  @doc "The address's record when it is the environment's, nil when it has none or it is someone else's."
  @spec find_environment_record(Cloudflare.input(), map(), map()) :: {:ok, map() | nil} | Cloudflare.failure()
  def find_environment_record(input, address, environment) do
    comment = DeployPlan.record_comment(environment)

    with {:ok, records} <- Cloudflare.records(input, address["zone_id"], address["hostname"]),
         do: {:ok, Enum.find(records, &match?(%{"type" => "CNAME", "comment" => ^comment}, &1))}
  end

  defp claim(input, %{"zone_id" => zone_id, "hostname" => hostname, "target" => target}, environment, at) do
    comment = DeployPlan.record_comment(environment)
    write_marking_unanswered(at, fn -> Cloudflare.claim_cname(input, zone_id, hostname, target, comment) end)
  end

  @doc "Has the record of `deploy`, which serves its address, point where the deploy left it; one someone else made is refused."
  @spec keep_record(Cloudflare.input(), map(), map(), at()) :: kept()
  def keep_record(input, %{address: %{"target" => target} = address}, environment, at) do
    change_record(input, address, environment, fn record ->
      if record["content"] != target, do: claim(input, address, environment, at)
    end)
  end

  @doc """
  Puts the record back as it was before `deploy`, which failed. Found by its name: a switch whose answer was lost left
  no id, and a record that points neither where this deploy nor one it took over from sent it is not theirs.
  """
  @spec put_record_back(Cloudflare.input(), map(), map(), at()) :: kept()
  def put_record_back(input, %{address: %{"before" => before} = address} = deploy, environment, at) do
    change_record(input, address, environment, fn record ->
      sent? = record["content"] in address["targets"] and record["content"] != before["content"]
      if sent? and not taken?(deploy), do: restore(input, address, record, before, at)
    end)
  end

  # As it was `before`, nil for no record.
  defp restore(input, %{"zone_id" => zone_id}, %{"id" => id} = record, nil, at),
    do: write_marking_unanswered(at, fn -> Cloudflare.delete_cname(input, zone_id, id, record["content"]) end)

  defp restore(input, %{"zone_id" => zone_id}, %{"id" => id} = record, before, at),
    do: write_marking_unanswered(at, fn -> Cloudflare.restore_cname(input, zone_id, id, record["name"], before) end)

  @doc "Removes the record of an address no version serves any more, while it still points where it was left."
  @spec remove_record(Cloudflare.input(), map(), map(), at()) :: kept()
  def remove_record(input, %{"target" => target} = address, environment, at) do
    change_record(input, address, environment, fn record ->
      if record["content"] == target, do: restore(input, address, record, nil, at)
    end)
  end

  # `change` is given the record, nil for none, and answers nil when it is right.
  defp change_record(input, address, environment, change) do
    read_again(fn ->
      with {:ok, record} <- find_environment_record(input, address, environment), do: changed(change.(record), address["hostname"], record)
    end)
  end

  defp changed(nil, _hostname, _record), do: :ok
  defp changed({kind, _sentence} = failure, _hostname, _record) when kind in [:refused, :unanswered], do: failure
  defp changed(_done, hostname, record), do: {:changed, [%{hostname: hostname, was: record_was(hostname, record)}]}

  defp record_was(hostname, nil), do: "the DNS record of #{hostname} was gone"
  defp record_was(hostname, record), do: "the DNS record of #{hostname} pointed at #{record["content"]}"

  # What was changed is there only when it reads so.
  defp read_again(keep) do
    with {:changed, changes} <- keep.() do
      Logger.info("host_tunnel.changed #{Enum.map_join(changes, "; ", & &1.was)}")

      case keep.() do
        :ok -> {:changed, changes}
        {:changed, _again} -> {:refused, "Cloudflare took what Symphony set for the address, and has something else."}
        failure -> failure
      end
    end
  end

  # Whose the address is

  @doc "Whether a later deploy has the address of `deploy` by now: what it was before is then that one's to put back."
  @spec taken?(Deploys.deploy()) :: boolean()
  def taken?(deploy) do
    Enum.any?(same_address(deploy), &(later?(&1, deploy) and (&1.state == "live" or (&1.state == "running" and is_map_key(&1.address, "before")))))
  end

  @doc """
  The deploy before `deploy` that failed and has not put the address back, nil for none: what it found is what there
  was, unless a later one has the address by now.
  """
  @spec find_deploy_not_put_back(Deploys.deploy()) :: Deploys.deploy() | nil
  def find_deploy_not_put_back(deploy) do
    Enum.find(same_address(deploy), &(&1.state == "failed" and &1.stage == "undo" and not taken?(&1) and later?(deploy, &1) and is_map_key(&1.address, "before")))
  end

  defp same_address(%{address: %{"hostname" => hostname}}), do: Store.read(fn -> Enum.filter(Store.all(Deploy), &(&1.address["hostname"] == hostname)) end)
  defp later?(one, other), do: {one.created_at, one.id} > {other.created_at, other.id}
end
