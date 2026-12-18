defmodule SymphonyElixir.Infrastructure.AddressKeeper do
  @moduledoc """
  Keeps the addresses of a host's environments as the last deploy left them, once it ended. Each time the host
  reports, when it has said nothing for a while, and when Symphony starts, `SymphonyElixir.Infrastructure.DeployRunner` runs it for the host:

  - the rules of the host's tunnel and each address's DNS record are read, and put back when they are not what
    Symphony set (a write of its own done late, or anyone's). Until a deploy has been at the switch, both are as the
    person who put the site up left them: the tunnel's rules are Symphony's once a deploy on the host came to it, a
    record once one of that address did;
  - the live version's address is asked from outside, as a visitor would.

  That is at most one request to Cloudflare for the host and one for each address, every 30 seconds. An
  address that is being switched, put back or removed is left to the deploy that does it, its rules as they are found.
  One that someone else changed again within the hour is put back later each time, by a quarter of an hour at most, and
  by a minute while it has no rule or no record, when it reaches nobody, though it is said at the slower pace; one found
  on what Symphony itself had set, as a late write leaves it, at once and uncounted.

  What was put back is said on the environment for a day, or until the next deploy is live, and as an event. An
  address that does not answer, or that Cloudflare does not let Symphony keep, is said once it has been so for a minute.
  It is all on the deploy that stands for the address (`address_check`): `corrected` and `corrected_at`, and
  `unkept` and `unanswered`, each with its `sentence`, `since` when, and whether it is `said`. `kept_changing` counts
  the `times` it was put back `since` when, and `next_at` is when it is again; `changed_at` was
  the last time, and `unsaid` how many times it was put back before its next one, since it reached nobody.
  """

  require Logger

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    Deploy,
    DeployAddresses,
    Deploys,
    Environment,
    EnvironmentMove,
    EnvironmentRemoval,
    Host,
    HostProjects,
    HostTunnel,
    Reachability,
    Store
  }

  # How long something is wrong before it is said: one check may meet a passing failure.
  @said_after_seconds 60
  @corrected_seconds 24 * 60 * 60
  # How long an address changed again is left before it is put back once more, each time twice as long, and
  # for how long nothing changes it before it counts as left alone.
  @rest_seconds 60
  @longest_rest_seconds 15 * 60
  @left_alone_seconds 60 * 60
  # From this many times on it is said that something keeps changing it.
  @kept_changing_times 3

  @doc "The hosts whose addresses are Symphony's to look at: those with a tunnel."
  @spec host_ids() :: [String.t()]
  def host_ids, do: Store.read(fn -> for host <- Store.all(Host), HostProjects.tunnel(host), do: host.id end)

  @doc "Looks at every address of the host `host_id`, and puts back what is not as it was set."
  @spec keep(String.t(), DateTime.t()) :: :ok
  def keep(host_id, %DateTime{} = now) when is_binary(host_id) do
    {host, deploys, moving_away, standing} =
      Store.read(fn ->
        removing = EnvironmentRemoval.environment_ids()
        deploys = for deploy <- Store.where(Deploy, :host_id, host_id), deploy.environment_id not in removing, seen <- DeployAddresses.each(deploy), do: seen
        {Store.get(Host, host_id), deploys, moving_away(host_id), for(deploy <- standing(deploys), do: {deploy, Store.get(Environment, deploy.environment_id)})}
      end)

    if host != nil and HostProjects.tunnel(host) != nil and standing != [] do
      at = %{host: host, now: now, began: System.monotonic_time(:second)}
      moving = Enum.flat_map(deploys, &moving/1) ++ moving_away
      standing = Enum.reject(standing, fn {deploy, _environment} -> deploy.address["hostname"] in moving end)
      rest = for {deploy, _environment} <- standing, into: %{}, do: {deploy.address["hostname"], rest(deploy, now)}
      rules = if Enum.any?(deploys, &switched?/1), do: keep_rules(at, leave: moving, rest: rest), else: :ok
      for {deploy, environment} <- standing, do: keep_address(deploy, environment, rules, deploys, at)
    end

    :ok
  end

  @doc """
  Puts the address of a running deploy, which was switched and does not answer, back to it (`at` as
  `SymphonyElixir.Infrastructure.Deploys.advance/2` has it). What was put back is said once the deploy is live.
  """
  @spec keep_switched(map()) :: :ok
  def keep_switched(%{deploy: deploy, environment: environment, now: now} = at) do
    rules = keep_rules(at, rest: %{deploy.address["hostname"] => rest(deploy, now)})
    found = kept(deploy, rules, fn -> keep_record(deploy, environment, at) end)
    save_findings(deploy, environment, deploy |> checked() |> note_correction(found, now), now)
  end

  @doc """
  Asks the address of the live `deploy` from outside while a failed deploy puts it back. With `at_once?` the answer is
  said as it is, down or not; else as ever: what was not said yet is once it has been so for a minute.
  """
  @spec ask(map(), map(), DateTime.t(), boolean()) :: :ok
  def ask(deploy, environment, now, at_once?) do
    check = checked(deploy)
    fault = track_fault(check["unanswered"], unanswered(deploy), now)
    fault = if fault != nil and at_once?, do: %{fault | "said" => true}, else: fault
    save_findings(deploy, environment, Map.put(check, "unanswered", fault), now)
  end

  # For each address the deploy that stands for it: the live one, else the last that came to the switch, if it failed.
  defp standing(deploys) do
    for {hostname, own} <- Enum.group_by(deploys, & &1.address["hostname"]),
        hostname != nil,
        deploy = Enum.find(own, &(&1.state == "live")) || own |> Enum.filter(&switched?/1) |> List.last(),
        deploy.state in ["live", "failed"],
        do: deploy
  end

  # What the address was before is kept just before the switch, so a deploy that has it may have changed it.
  defp switched?(deploy), do: is_map(deploy.address) and is_map_key(deploy.address, "before")

  # The hostnames that are a deploy's own to move now: being switched, put back or removed.
  defp moving(%{state: "running", stage: stage, address: %{"hostname" => hostname}}) when stage in ["address", "ready"], do: [hostname]
  defp moving(%{state: "failed", stage: "undo", address: %{"hostname" => hostname}}), do: [hostname]
  defp moving(%{state: state, cleanup: [_one | _more] = left}) when state in ["live", "replaced"], do: Enum.map(left, & &1["hostname"])
  defp moving(_deploy), do: []

  # A site that moves is being switched by its version on the other host.
  defp moving_away(host_id) do
    for deploy <- Store.all(Deploy), deploy.host_id != host_id, is_binary(Map.get(deploy, :move_id)), hostname <- moving(deploy), do: hostname
  end

  # Put back not long ago, and changed again and again by someone: the next time is later, but no later than a minute
  # for an address that reaches nobody.
  defp rest(deploy, now) do
    check = checked(deploy)

    cond do
      not waiting?(check, now) -> nil
      seconds_since(check["changed_at"], now) < @rest_seconds -> :always
      true -> :while_served
    end
  end

  defp waiting?(%{"kept_changing" => %{"next_at" => next_at}}, now), do: seconds_since(next_at, now) < 0
  defp waiting?(_seldom, _now), do: false

  defp keep_address(%{address: %{"hostname" => hostname}} = deploy, environment, rules, deploys, %{now: now} = at) do
    ours? = Enum.any?(deploys, &(switched?(&1) and &1.address["hostname"] == hostname))
    found = kept(deploy, rules, fn -> if(ours?, do: keep_record(deploy, environment, at), else: :ok) end)
    # A site taken over on a tunnel of its own gets its rules on the host's here: nothing of its address was changed.
    found = if ours?, do: found, else: %{found | changes: [], someone_elses?: false}
    before = checked(deploy)

    check =
      before
      |> note_correction(found, now)
      |> Map.merge(%{"unkept" => track_fault(before["unkept"], unkept(found), now), "unanswered" => track_fault(before["unanswered"], unanswered(deploy), now)})

    save_findings(deploy, environment, check, now)
  end

  # Cloudflare

  defp keep_rules(%{host: %{tunnel: tunnel}} = at, options), do: with({:ok, input} <- access(tunnel), do: HostTunnel.keep_rules(input, at, options))

  defp keep_record(%{state: "failed"} = deploy, environment, at),
    do: with({:ok, input} <- access(deploy.address), do: HostTunnel.put_record_back(input, deploy, environment, at))

  defp keep_record(deploy, environment, at) do
    with {:ok, input} <- access(deploy.address),
         do: HostTunnel.keep_record(input, deploy, environment, at, rest(deploy, at.now))
  end

  defp access(%{"domain_provider_account_id" => account_id}) do
    case Infrastructure.domain_account_access(account_id) do
      {:error, reason} -> {:refused, Infrastructure.refusal_message(reason)}
      access -> access
    end
  end

  # What was changed of the deploy's address, whether any of it was another's doing than Symphony's, and why the rest
  # could not be kept, nil when it is as it was set. The record is not asked for when the rules failed: Cloudflare is
  # the same for both.
  defp kept(deploy, rules, keep_record) do
    rules = own(rules, deploy.address["hostname"])
    results = if failure(rules), do: [rules], else: [rules, keep_record.()]
    done = for {:changed, changes} <- results, change <- of(changes, deploy.address["hostname"]), do: change
    undone = for {:undone, _sentence, changes} <- results, change <- changes, do: change
    %{changes: Enum.map(done, & &1.was), someone_elses?: not Enum.all?(done ++ undone, & &1.symphonys?), failure: Enum.find_value(results, &failure/1)}
  end

  # What could not be kept of another address is not this one's.
  defp own({:undone, sentence, changes}, hostname), do: if(of(changes, hostname) != [], do: {:undone, sentence, of(changes, hostname)}, else: :ok)
  defp own(rules, _hostname), do: rules

  defp of(changes, hostname), do: Enum.filter(changes, &(&1.hostname == hostname))

  defp failure({kind, sentence}) when kind in [:refused, :unanswered], do: sentence
  defp failure({:undone, sentence, _changes}), do: sentence
  defp failure(_kept), do: nil

  defp unkept(%{failure: nil}), do: nil
  defp unkept(%{failure: sentence}), do: "Symphony can't check that the address is as it set it: #{sentence}"

  # Outside

  defp unanswered(%{state: "live", address: %{"hostname" => hostname}} = deploy) do
    # A site a move holds answers its maintenance page's 503 on purpose.
    if Store.read(fn -> EnvironmentMove.showing_maintenance?(deploy.environment_id) end), do: nil, else: outside(deploy, hostname)
  end

  defp unanswered(_failed), do: nil

  defp outside(deploy, hostname) do
    case {Reachability.status(hostname, deploy.plan["public"]["health_path"] || "/"), deploy.kind} do
      {{:ok, status}, "deploy"} when status in 200..299 -> nil
      # The page of a site put up by hand may redirect, or want a sign-in.
      {{:ok, status}, "adopted"} when status < 500 -> nil
      {{:ok, status}, _kind} -> "#{hostname} answers #{status} from outside."
      {{:error, cause}, _kind} -> "#{hostname} does not answer from outside: #{cause}."
    end
  end

  # What is kept of it

  defp checked(deploy), do: Map.get(deploy, :address_check) || %{}

  # An address that reached nobody is put back before its next time: that is said, and paces the times after it, only
  # with the next one.
  defp note_correction(check, %{someone_elses?: someone_elses?, changes: changes}, now) do
    if someone_elses? and waiting?(check, now) do
      unsaid = Map.get(check["kept_changing"], "unsaid", 0) + 1
      Map.merge(check, %{"kept_changing" => Map.put(check["kept_changing"], "unsaid", unsaid), "changed_at" => DateTime.to_iso8601(now)})
    else
      check |> note_changes(changes, now) |> count_change(someone_elses?, now)
    end
  end

  defp note_changes(check, [], now), do: drop_after(check, "corrected_at", @corrected_seconds, ["corrected", "corrected_at"], now)

  defp note_changes(check, changes, now) do
    at = DateTime.to_iso8601(now)
    sentence = "At #{clock(at)} UTC #{Enum.join(changes, " and ")}, which is not what Symphony set: Symphony put it back."
    Map.merge(check, %{"corrected" => sentence, "corrected_at" => at})
  end

  # A late write of Symphony's own is no one's who keeps at it: it neither counts nor waits.
  defp count_change(check, false, now), do: drop_after(check, "changed_at", @left_alone_seconds, ["kept_changing", "changed_at"], now)

  defp count_change(check, true, now) do
    at = DateTime.to_iso8601(now)
    before = count_change(check, false, now)["kept_changing"] || %{"times" => 0, "since" => at}
    times = before["times"] + Map.get(before, "unsaid", 0) + 1
    next_at = now |> DateTime.add(rest_seconds(times)) |> DateTime.to_iso8601()
    Map.merge(check, %{"kept_changing" => %{"times" => times, "since" => before["since"], "next_at" => next_at}, "changed_at" => at})
  end

  # The first time may be a passing one, and is looked at again as ever.
  defp rest_seconds(1), do: 0
  defp rest_seconds(times), do: min(@rest_seconds * 2 ** min(times - 2, 10), @longest_rest_seconds)

  defp drop_after(check, name, seconds, names, now),
    do: if(check[name] != nil and seconds_since(check[name], now) > seconds, do: Map.drop(check, names), else: check)

  defp clock(at), do: String.slice(at, 11, 5)

  defp track_fault(_before, nil, _now), do: nil

  defp track_fault(before, sentence, now) do
    since = before["since"] || DateTime.to_iso8601(now)
    %{"sentence" => sentence, "since" => since, "said" => before["said"] == true or seconds_since(since, now) >= @said_after_seconds}
  end

  defp seconds_since(at, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(now, at)
  end

  defp save_findings(deploy, environment, check, now) do
    check = Map.reject(check, fn {_name, value} -> value == nil end)
    if check != checked(deploy), do: write_findings(deploy, environment, check, now), else: :ok
  end

  defp write_findings(deploy, environment, check, now) do
    {before, after_it} = {said_first(deploy), said_first(Map.put(deploy, :address_check, check))}
    new = after_it -- before
    if new != [], do: Logger.warning("address_keeper.wrong deploy_id=#{deploy.id} environment_id=#{environment.id} #{Enum.join(new, " ")}")

    {:ok, _noted, _events} =
      Store.write(fn ->
        changes = DeployAddresses.changes(Store.get(Deploy, deploy.id), deploy, %{address_check: check})
        {:ok, noted} = Store.update(Deploy, deploy.id, changes, now)
        :ok = Deploys.show(environment.id, now)
        wrong = for sentence <- new, do: Deploys.trouble_event(noted, environment, sentence, now)
        {:ok, noted, if(new == [], do: gone(before -- after_it, deploy, noted, now), else: wrong)}
      end)

    :ok
  end

  # What was put back is no more said after a day: nothing was put right then.
  defp gone([], _deploy, _noted, _now), do: []

  defp gone(sentences, deploy, noted, now) do
    what = if sentences == List.wrap(checked(deploy)["corrected"]), do: :changed, else: :put_right
    [Deploys.trouble_over_event(noted, what, now)]
  end

  # What an event says: that something keeps changing the address once, not each time with its count.
  defp said_first(deploy) do
    kept_changing = kept_changing(deploy, checked(deploy)["kept_changing"])
    (address_sentences(deploy) -- kept_changing) ++ Enum.map(kept_changing, &hd(String.split(&1, ": ")))
  end

  @doc "Whether an address of `deploy` has not answered from outside as it should for long enough to be said."
  @spec unanswered?(map()) :: boolean()
  def unanswered?(deploy), do: deploy |> DeployAddresses.each() |> Enum.any?(&match?(%{"unanswered" => %{"said" => true}}, checked(&1)))

  @doc "What its page says is wrong with the addresses `deploy` stands for, or was and was put back."
  @spec sentences(map()) :: [String.t()]
  def sentences(deploy), do: deploy |> DeployAddresses.each() |> Enum.flat_map(&address_sentences/1)

  defp address_sentences(deploy) do
    check = checked(deploy)
    wrong(check) ++ List.wrap(check["corrected"]) ++ kept_changing(deploy, check["kept_changing"])
  end

  @doc "Whether something is wrong now with an address `deploy` stands for: not what was, and was put back."
  @spec wrong?(map()) :: boolean()
  def wrong?(deploy) do
    Enum.any?(DeployAddresses.each(deploy), fn seen ->
      check = checked(seen)
      wrong(check) != [] or kept_changing(seen, check["kept_changing"]) != []
    end)
  end

  defp wrong(check), do: for(name <- ["unanswered", "unkept"], %{"said" => true, "sentence" => sentence} <- [check[name]], do: sentence)

  defp kept_changing(deploy, %{"times" => times, "since" => since, "next_at" => next_at}) when times >= @kept_changing_times do
    ["Something else keeps changing #{deploy.address["hostname"]}: Symphony put it back #{times} times since #{clock(since)} UTC, and looks again at #{clock(next_at)} UTC."]
  end

  defp kept_changing(_deploy, _seldom), do: []
end
