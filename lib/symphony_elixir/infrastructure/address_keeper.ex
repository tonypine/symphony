defmodule SymphonyElixir.Infrastructure.AddressKeeper do
  @moduledoc """
  Keeps the addresses of a host's environments as the last deploy left them, once it ended. Each time the host
  reports, and when Symphony starts, `SymphonyElixir.Infrastructure.DeployRunner` runs it for the host:

  - the rules of the host's tunnel and each address's DNS record are read, and put back when they are not what
    Symphony set (a write of its own done late, or anyone's). Until a deploy has been at the switch, both are as the
    person who put the site up left them: the tunnel's rules are Symphony's once a deploy on the host came to it, a
    record once one of that address did;
  - the live version's address is asked from outside, as a visitor would.

  That is at most one request to Cloudflare for the host and one for each address, every 30 seconds. A host whose
  address is being switched, put back or removed is left to the deploy that does it.

  What was put back is said on the environment for a day, or until the next deploy is live, and as an event. An
  address that does not answer, or that Cloudflare does not let Symphony keep, is said once it has been so for a minute.
  It is all on the deploy that stands for the address (`address_check`): `corrected` and `corrected_at`, and
  `unkept` and `unanswered`, each with its `sentence`, `since` when, and whether it is `said`.
  """

  require Logger

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    Deploy,
    Deploys,
    Environment,
    Host,
    HostProjects,
    HostTunnel,
    Reachability,
    Store
  }

  # How long something is wrong before it is said: one check may meet a passing failure.
  @said_after_seconds 60
  @corrected_seconds 24 * 60 * 60

  @doc "The hosts whose addresses are Symphony's to look at: those with a tunnel."
  @spec host_ids() :: [String.t()]
  def host_ids, do: Store.read(fn -> for host <- Store.all(Host), HostProjects.tunnel(host), do: host.id end)

  @doc "Looks at every address of the host `host_id`, and puts back what is not as it was set."
  @spec run(String.t(), DateTime.t()) :: :ok
  def run(host_id, %DateTime{} = now) when is_binary(host_id) do
    {host, deploys, standing} =
      Store.read(fn ->
        deploys = Store.where(Deploy, :host_id, host_id)
        {Store.get(Host, host_id), deploys, for(deploy <- standing(deploys), do: {deploy, Store.get(Environment, deploy.environment_id)})}
      end)

    if host != nil and HostProjects.tunnel(host) != nil and standing != [] and not Enum.any?(deploys, &moving?/1) do
      at = %{host: host, now: now, began: System.monotonic_time(:second)}
      rules = if Enum.any?(deploys, &switched?/1), do: keep_rules(at), else: :ok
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
    found = kept(deploy, keep_rules(at), fn -> keep_record(deploy, environment, at) end)
    save_findings(deploy, environment, deploy |> checked() |> note_correction(found, now), now)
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

  defp moving?(%{state: "running", stage: "address"}), do: true
  defp moving?(%{state: "failed", stage: "undo"}), do: true
  defp moving?(%{state: state, cleanup: [_one | _more]}) when state in ["live", "replaced"], do: true
  defp moving?(_deploy), do: false

  defp keep_address(%{address: %{"hostname" => hostname}} = deploy, environment, rules, deploys, %{now: now} = at) do
    ours? = Enum.any?(deploys, &(switched?(&1) and &1.address["hostname"] == hostname))
    found = kept(deploy, rules, fn -> if(ours?, do: keep_record(deploy, environment, at), else: :ok) end)
    # A site taken over on a tunnel of its own gets its rules on the host's here: nothing of its address was changed.
    found = if ours?, do: found, else: %{found | changes: []}
    before = checked(deploy)

    check =
      before
      |> note_correction(found, now)
      |> Map.merge(%{"unkept" => track_fault(before["unkept"], unkept(found), now), "unanswered" => track_fault(before["unanswered"], unanswered(deploy), now)})

    save_findings(deploy, environment, check, now)
  end

  # Cloudflare

  defp keep_rules(%{host: %{tunnel: tunnel}} = at), do: with({:ok, input} <- access(tunnel), do: HostTunnel.keep_rules(input, at))

  defp keep_record(deploy, environment, at) do
    with {:ok, input} <- access(deploy.address) do
      if deploy.state == "failed", do: HostTunnel.put_record_back(input, deploy, environment, at), else: HostTunnel.keep_record(input, deploy, environment, at)
    end
  end

  defp access(%{"domain_provider_account_id" => account_id}) do
    case Infrastructure.domain_account_access(account_id) do
      {:error, reason} -> {:refused, Infrastructure.refusal_message(reason)}
      access -> access
    end
  end

  # What was changed of the deploy's address, and why the rest could not be kept, nil when it is as it was set. The
  # record is not asked for when the rules failed: Cloudflare is the same for both.
  defp kept(deploy, rules, keep_record) do
    results = if failure(rules), do: [rules], else: [rules, keep_record.()]
    all = Enum.flat_map(results, &if(match?({:changed, _changes}, &1), do: elem(&1, 1), else: []))
    own = for %{hostname: hostname, was: was} <- all, hostname == deploy.address["hostname"], do: was
    %{changes: own, failure: Enum.find_value(results, &failure/1)}
  end

  defp failure({kind, sentence}) when kind in [:refused, :unanswered], do: sentence
  defp failure(_kept), do: nil

  defp unkept(%{failure: nil}), do: nil
  defp unkept(%{failure: sentence}), do: "Symphony can't check that the address is as it set it: #{sentence}"

  # Outside

  defp unanswered(%{state: "live", address: %{"hostname" => hostname}} = deploy) do
    case {Reachability.status(hostname, deploy.plan["public"]["health_path"] || "/"), deploy.kind} do
      {{:ok, status}, "deploy"} when status in 200..299 -> nil
      # The page of a site put up by hand may redirect, or want a sign-in.
      {{:ok, status}, "adopted"} when status < 500 -> nil
      {{:ok, status}, _kind} -> "#{hostname} answers #{status} from outside."
      {{:error, cause}, _kind} -> "#{hostname} does not answer from outside: #{cause}."
    end
  end

  defp unanswered(_failed), do: nil

  # What is kept of it

  defp checked(deploy), do: Map.get(deploy, :address_check) || %{}

  defp note_correction(check, %{changes: []}, now) do
    if check["corrected_at"] != nil and seconds_since(check["corrected_at"], now) > @corrected_seconds, do: Map.drop(check, ["corrected", "corrected_at"]), else: check
  end

  defp note_correction(check, %{changes: changes}, now) do
    sentence = "At #{Calendar.strftime(now, "%H:%M")} UTC #{Enum.join(changes, " and ")}, which is not what Symphony set: Symphony put it back."
    Map.merge(check, %{"corrected" => sentence, "corrected_at" => DateTime.to_iso8601(now)})
  end

  defp track_fault(_before, nil, _now), do: nil

  defp track_fault(before, sentence, now) do
    since = before["since"] || DateTime.to_iso8601(now)
    %{"sentence" => sentence, "since" => since, "said" => seconds_since(since, now) >= @said_after_seconds}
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
    new = sentences(%{address_check: check}) -- sentences(deploy)
    if new != [], do: Logger.warning("address_keeper.wrong deploy_id=#{deploy.id} environment_id=#{environment.id} #{Enum.join(new, " ")}")

    {:ok, _noted, _events} =
      Store.write(fn ->
        {:ok, noted} = Store.update(Deploy, deploy.id, %{address_check: check}, now)
        :ok = Deploys.show(environment.id, now)
        {:ok, noted, for(sentence <- new, do: Deploys.trouble_event(noted, environment, sentence, now))}
      end)

    :ok
  end

  @doc "What its page says is wrong with the address `deploy` stands for, or was and was put back."
  @spec sentences(map()) :: [String.t()]
  def sentences(deploy) do
    check = checked(deploy)
    wrong = for name <- ["unanswered", "unkept"], %{"said" => true, "sentence" => sentence} <- [check[name]], do: sentence
    wrong ++ List.wrap(check["corrected"])
  end
end
