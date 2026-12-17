defmodule SymphonyElixir.Infrastructure.HostTunnel do
  @moduledoc """
  What Cloudflare has of the environments on a host: the rules of the host's tunnel (which version each address
  reaches) and the DNS records that point at it. `SymphonyElixir.Infrastructure.Deploys` moves them as a deploy
  goes, and `SymphonyElixir.Infrastructure.AddressKeeper` keeps them so afterwards.

  Cloudflare can do a write it never answered, and do it after a later one it did answer. So what is there is read,
  never taken from what was sent:

  - each function here that keeps something reads it first, writes only what differs, and reads it again: `:ok` when
    nothing was to be done, `{:changed, changes}` when it was, each change a phrase of what was there instead;
  - the rules of a deploy's hostname are Symphony's. Every other one, and what else is set of the tunnel, stays as it
    is found;
  - a write without an answer (`{:unanswered, sentence}`) is kept on the host (`unanswered_write_at`), and so is one
    that Symphony's end cut short: it is put there before the write and taken away by the answer. For
    two minutes after it, the time given to a late write, `late_write_until/2` says so, and no version
    on the host is taken down.
  """

  require Logger

  alias SymphonyElixir.Infrastructure.{Deploy, DeployAddresses, DeployPlan, Deploys, EnvironmentRemoval, Host, Store}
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

  @typedoc """
  What was changed at Cloudflare: the `hostname`, `was`, what it had instead (`the tunnel sent ...`), and `symphonys?`,
  whether that is something Symphony itself had set for the address, as a late write of its own leaves it.
  """
  @type change :: %{hostname: String.t(), was: String.t(), symphonys?: boolean()}

  @typedoc """
  How keeping something went: `undone` when it was changed, and is not as it was set when it is read again, with what
  there is instead.
  """
  @type kept :: :ok | {:changed, [change()]} | {:undone, String.t(), [change()]} | Cloudflare.failure()

  @typedoc """
  Whether an address that someone else keeps changing is left as it is found for now: `nil` for no, `:always`, or
  `:while_served`, only while what is found sends it somewhere. A late write of Symphony's own is never left.
  """
  @type rest :: nil | :always | :while_served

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
    case kept(put_rules(input, deploy, at)) do
      {kind, _sentence} = failure when kind in [:refused, :unanswered] -> failure
      _there -> claim(input, address, environment, at)
    end
  end

  @doc """
  Has the host's tunnel send each address to the version that is live, or that it was switched to. The rules of the
  hostnames in `leave` stay as they are found, and those in `rest` as each one's says. `back` is one whose failed
  deploy waits for it: refused when the site by hand it goes back to can't be reached there.
  """
  @spec keep_rules(Cloudflare.input(), at(), leave: [String.t()], rest: %{String.t() => rest()}, back: String.t()) :: kept()
  def keep_rules(input, at, options \\ []), do: input |> try_rules(at, options) |> kept()

  defp try_rules(input, at, options), do: read_again(fn -> put_rules(input, nil, at, options) end)

  @doc """
  Puts the address of `deploy`, which failed, back as it was before it. `{:ok, moved?}` when it reads so, `moved?`
  whether it had to be put there; else why not, and `elsewhere?`: whether it was read, and is not as it was.
  """
  @spec put_back(Cloudflare.input(), map(), map(), at()) :: {:ok, boolean()} | {:not_back, Cloudflare.failure(), boolean()}
  def put_back(input, %{address: %{"hostname" => hostname}} = deploy, environment, at) do
    # The record first: its tunnel of before still knows the address.
    with {:ok, record_moved?} <- input |> try_record_back(deploy, environment, at) |> back(hostname),
         {:ok, rules_moved?} <- input |> try_rules(at, back: hostname) |> back(hostname),
         do: {:ok, record_moved? or rules_moved?}
  end

  defp back(:ok, _hostname), do: {:ok, false}
  defp back({:changed, changes}, hostname), do: {:ok, of?(changes, hostname)}
  defp back({:undone, sentence, changes}, hostname), do: {:not_back, {:refused, sentence}, of?(changes, hostname)}
  defp back({:unwritten, failure, changes}, hostname), do: {:not_back, failure, of?(changes, hostname)}
  defp back(unread, _hostname), do: {:not_back, unread, false}

  defp of?(changes, hostname), do: Enum.any?(changes, &(&1.hostname == hostname))

  # What was found otherwise, and could not be put right, is why it could not to those who ask no more.
  defp kept({:unwritten, failure, _changes}), do: failure
  defp kept(kept), do: kept

  defp put_rules(input, switching, %{host: %{tunnel: %{"account_id" => account_id, "id" => tunnel_id}} = host} = at, options \\ []) do
    with {:ok, configuration} <- Cloudflare.configuration(input, account_id, tunnel_id),
         found = configuration["ingress"] || [],
         served = served(host, switching),
         nameless = for({hostname, deploy} <- served, nameless?(host, deploy), do: hostname),
         nil <- stranded(served[options[:back]], nameless, found),
         rest = for({hostname, rest} <- Keyword.get(options, :rest, %{}), rules_rest?(rest, host, found, hostname, served[hostname]), do: hostname),
         wanted = rules(found, served, gone(host, found), nameless ++ rest ++ Keyword.get(options, :leave, [])),
         [_one | _more] = changes <- rule_changes(host, found, wanted) do
      configuration = Map.put(configuration, "ingress", wanted)
      put = fn -> Cloudflare.put_configuration(input, account_id, tunnel_id, configuration) end
      at |> write_marking_unanswered(put) |> written(changes)
    else
      [] -> :ok
      failure -> failure
    end
  end

  defp written({kind, _sentence} = failure, changes) when kind in [:refused, :unanswered], do: {:unwritten, failure, changes}
  defp written(_done, changes), do: {:changed, changes}

  defp rules_rest?(rest, host, found, hostname, deploy),
    do: rests?(rest, symphonys?(host, found, hostname, deploy && deploy.plan["public"]["upstream"]), reaches_nobody?(found, hostname))

  defp rests?(nil, _symphonys?, _gone?), do: false
  defp rests?(_rest, true, _gone?), do: false
  defp rests?(:always, false, _gone?), do: true
  defp rests?(:while_served, false, gone?), do: not gone?

  # Which deploy each address is sent to: the live versions on the host, with the one the address is being switched to,
  # `switching` or another deploy that did already, in the place of the one it replaces. A site taken over is
  # among them though its address may be on a tunnel of its own: it answers through this one too when a switch fails.
  defp served(host, switching) do
    own = Enum.reject(on_host(host), & &1.removing?)
    live = Enum.filter(own, &(&1.state == "live"))
    switched = Enum.filter(own, &(&1.state == "running" and &1.address["switched"] == true))
    for %{address: %{"hostname" => hostname}} = deploy <- live ++ switched ++ List.wrap(switching), into: %{}, do: {hostname, deploy}
  end

  # Each deploy on the host once for each of its addresses. None is sent to one of an environment being removed.
  defp on_host(host) do
    Store.read(fn ->
      removing = EnvironmentRemoval.environment_ids()
      for deploy <- Store.where(Deploy, :host_id, host.id), seen <- DeployAddresses.each(deploy), do: Map.put(seen, :removing?, deploy.environment_id in removing)
    end)
  end

  # The whole list the tunnel is to have: Symphony's rules first, so that none for `*` takes an address before them,
  # then every other rule as it was found and in its order, the last one for what has none.
  defp rules(found, served, gone, leave) do
    {others, last} = found |> Enum.reject(&own?(&1, Map.keys(served) ++ gone, leave)) |> Enum.split_while(&(not catch_all?(&1)))
    own = for {hostname, deploy} <- Enum.sort(served), hostname not in leave, rule <- deploy_rules(hostname, deploy), do: found_rule(found, rule)
    Enum.map(own ++ others ++ if(last == [], do: [%{"service" => "http_status:404"}], else: last), &Map.delete(&1, "id"))
  end

  defp own?(rule, hostnames, leave), do: rule["hostname"] in hostnames and rule["hostname"] not in leave
  defp catch_all?(rule), do: rule["hostname"] in [nil, "", "*"] and not is_map_key(plain(rule), "path")

  # With what else is set of it.
  defp found_rule(found, rule), do: Enum.find(found, rule, &(plain(&1) == rule))

  # The hostnames whose rules are Symphony's to take away when no deploy serves them: those with the path only its
  # deploys answer, and the one of a site taken over that was removed since, as its person had set it.
  defp gone(host, found) do
    removed =
      for %{kind: "adopted", state: state, address: %{}} = deploy <- on_host(host),
          state in ["replaced", "removed"] or deploy.removing?,
          do: deploy

    reached = fn %{address: address, plan: plan} -> service(found, address["hostname"]) == plan["public"]["upstream"] end
    by_hand = for deploy <- removed, reached.(deploy), do: deploy.address["hostname"]
    marked = for %{"path" => "^" <> _ = path} = rule <- found, String.starts_with?(path, marker_rule("")), do: rule["hostname"]
    marked ++ by_hand
  end

  defp deploy_rules(hostname, deploy) do
    [
      %{"hostname" => hostname, "path" => marker_rule(deploy.id) <> "$", "service" => "http_status:204"},
      %{"hostname" => hostname, "service" => deploy.plan["public"]["upstream"]}
    ]
  end

  defp marker_rule(deploy_id), do: "^#{Regex.escape(Deploys.marker_path(deploy_id))}"

  # What matters of a rule: Cloudflare gives what was not set too, empty.
  defp plain(rule), do: rule |> Map.take(["hostname", "path", "service"]) |> Map.reject(fn {_name, value} -> value in [nil, ""] end)

  # What differs for an address, not for the list: where a rule stands counts only when it is met.
  defp rule_changes(host, found, wanted) do
    for hostname <- Enum.uniq(for(%{"hostname" => hostname} <- wanted ++ found, is_binary(hostname), not String.contains?(hostname, "*"), hostname != "", do: hostname)),
        met(found, hostname) != met(wanted, hostname) do
      was = rules_were(hostname, found_service(found, hostname), service(wanted, hostname))
      %{hostname: hostname, was: was, symphonys?: symphonys?(host, found, hostname, service(wanted, hostname))}
    end
  end

  # Whether the address is sent to a version of its own other than the one it is to go to, as a late write leaves it.
  # Symphony's path beside another service says nothing: a person who edits where the address goes leaves it there. Nor
  # do other rules beside the right service: a late write of a whole version's rules has that version's service.
  defp symphonys?(host, found, hostname, wanted) do
    service = service(found, hostname)
    service != wanted and Enum.any?(on_host(host), &(&1.address["hostname"] == hostname and &1.plan["public"]["upstream"] == service))
  end

  # Whether no rule takes every path of the address but the last one for every name, and that one only answers a status.
  # A person's last rule may serve a site: that is someone's, as a rule of the address is.
  defp reaches_nobody?(found, hostname) do
    rule = found |> met(hostname) |> List.last(%{})
    is_map_key(rule, "path") or (catch_all?(rule) and String.starts_with?(rule["service"] || "http_status:", "http_status:"))
  end

  # What the address is sent to by whichever rule takes it, nil when it reaches nobody.
  defp found_service(found, hostname), do: if(reaches_nobody?(found, hostname), do: nil, else: List.last(met(found, hostname))["service"])

  defp rules_were(hostname, service, service), do: "the tunnel had other rules for #{hostname}"
  defp rules_were(hostname, nil, _wanted), do: "the tunnel sent #{hostname} nowhere"
  defp rules_were(hostname, service, _wanted), do: "the tunnel sent #{hostname} to #{service}"

  # The rules a request for `hostname` meets, in their order, to the one that takes every path.
  defp met(rules, hostname) do
    {some_paths, every_path} = rules |> Enum.map(&plain/1) |> Enum.filter(&takes?(&1["hostname"], hostname)) |> Enum.split_while(&is_map_key(&1, "path"))
    some_paths ++ Enum.take(every_path, 1)
  end

  defp takes?(nil, _hostname), do: true
  defp takes?("*" <> ending, hostname), do: String.ends_with?(hostname, ending)
  defp takes?(name, hostname), do: name == hostname

  # nil for the one that takes what has no rule.
  defp service(rules, hostname) do
    case rules |> met(hostname) |> List.last() do
      %{"hostname" => _name, "service" => service} -> service
      _none -> nil
    end
  end

  # Whether the host's agent found the site by hand on Symphony's network without the name its address has.
  defp nameless?(%{last_report: %{"adopted" => reports}}, %{kind: "adopted", plan: %{"adopted" => %{"project" => project}, "public" => %{"service" => service}}}),
    do: Enum.any?(reports, &match?(%{"project" => ^project, "aliases" => %{^service => false}}, &1))

  defp nameless?(_host, _deploy), do: false

  # Its own tunnel, when it has one, reaches it all the same.
  defp stranded(%{address: %{"hostname" => hostname} = address, plan: plan} = deploy, nameless, found) do
    reached? = service(found, hostname) == plan["public"]["upstream"]
    here? = address["target"] == target(Store.read(fn -> Store.get(Host, deploy.host_id) end))

    if hostname in nameless and here? and not reached? do
      why = "#{plan["public"]["service"]} of #{plan["adopted"]["project"]} has no name on Symphony's network, where the address would look for it."
      was = rules_were(hostname, found_service(found, hostname), plan["public"]["upstream"])
      {:unwritten, {:refused, why}, [%{hostname: hostname, was: was, symphonys?: false}]}
    end
  end

  defp stranded(nil, _nameless, _found), do: nil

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

  @doc """
  Has the record of `deploy`, which serves its address, point where the deploy left it; one someone else made is
  refused. With `rest` it may be left as it is found.
  """
  @spec keep_record(Cloudflare.input(), map(), map(), at(), rest()) :: kept()
  def keep_record(input, %{address: %{"target" => target} = address}, environment, at, rest) do
    change_record(input, address, environment, fn record ->
      rests? = rests?(rest, sent?(address, record), record == nil)
      if record["content"] != target and not rests?, do: claim(input, address, environment, at)
    end)
  end

  # Whether a deploy of the address had its record point there. One that is gone points nowhere, as no deploy sends it.
  defp sent?(_address, nil), do: false

  defp sent?(address, record) do
    Enum.any?(same_address(%{address: address}), &(record["content"] in [&1.address["target"] | &1.address["targets"] || []]))
  end

  @doc """
  Puts the record back as it was before `deploy`, which failed. Found by its name: a switch whose answer was lost left
  no id, and a record that points neither where this deploy nor one it took over from sent it is not theirs.
  """
  @spec put_record_back(Cloudflare.input(), map(), map(), at()) :: kept()
  def put_record_back(input, deploy, environment, at), do: input |> try_record_back(deploy, environment, at) |> kept()

  defp try_record_back(input, %{address: %{"before" => before} = address} = deploy, environment, at) do
    try_record(input, address, environment, fn record ->
      sent? = record["content"] in address["targets"] and record["content"] != before["content"]
      if sent? and not taken?(deploy), do: restore(input, address, record, before, at)
    end)
  end

  # As it was `before`, nil for no record.
  defp restore(input, %{"zone_id" => zone_id}, %{"id" => id} = record, nil, at),
    do: write_marking_unanswered(at, fn -> Cloudflare.delete_cname(input, zone_id, id, record["content"]) end)

  defp restore(input, %{"zone_id" => zone_id}, %{"id" => id} = record, before, at),
    do: write_marking_unanswered(at, fn -> Cloudflare.restore_cname(input, zone_id, id, record["name"], before) end)

  @doc "Removes the record Symphony made for an address of an environment being removed, wherever it points by now."
  @spec forget_record(Cloudflare.input(), map(), map(), at()) :: kept()
  def forget_record(input, address, environment, at),
    do: change_record(input, address, environment, &(&1 && restore(input, address, &1, nil, at)))

  @doc "Removes the record of an address no version serves any more, while it still points where it was left."
  @spec remove_record(Cloudflare.input(), map(), map(), at()) :: kept()
  def remove_record(input, %{"target" => target} = address, environment, at) do
    change_record(input, address, environment, fn record ->
      if record["content"] == target, do: restore(input, address, record, nil, at)
    end)
  end

  # `change` is given the record, nil for none, and answers nil when it is right.
  defp change_record(input, address, environment, change), do: input |> try_record(address, environment, change) |> kept()

  defp try_record(input, address, environment, change) do
    read_again(fn ->
      with {:ok, record} <- find_environment_record(input, address, environment),
           do: changed(change.(record), address, record)
    end)
  end

  defp changed(nil, _address, _record), do: :ok

  defp changed(answer, %{"hostname" => hostname} = address, record),
    do: written(answer, [%{hostname: hostname, was: record_was(hostname, record), symphonys?: sent?(address, record)}])

  defp record_was(hostname, nil), do: "the DNS record of #{hostname} was gone"
  defp record_was(hostname, record), do: "the DNS record of #{hostname} pointed at #{record["content"]}"

  # What was changed is there only when it reads so.
  defp read_again(keep) do
    with {:changed, changes} <- keep.() do
      Logger.info("host_tunnel.changed #{Enum.map_join(changes, "; ", & &1.was)}")

      case keep.() do
        :ok -> {:changed, changes}
        {:changed, again} -> {:undone, "Cloudflare took what Symphony set for the address, and has something else.", again}
        {:unwritten, _failure, _again} = unwritten -> unwritten
        failure -> {:unwritten, failure, changes}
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

  defp same_address(%{address: %{"hostname" => hostname}}),
    do: Store.read(fn -> Deploy |> Store.all() |> Enum.flat_map(&DeployAddresses.each/1) |> Enum.filter(&(&1.address["hostname"] == hostname)) end)

  defp later?(one, other), do: {one.created_at, one.id} > {other.created_at, other.id}
end
