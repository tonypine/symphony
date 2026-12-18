defmodule SymphonyElixir.Infrastructure.EnvironmentRemoval do
  @moduledoc """
  An environment going away for good, which a person asks for by its name (`start/2`): its containers, its data, its DNS
  records, its rules at the tunnel and what Symphony holds of it, and nothing of any other.

  `SymphonyElixir.Infrastructure.DeployRunner` moves it on (`advance/2`), a step at a time, kept on the environment's row (`removal`)
  before anything of it is done:

  - `address`: the DNS records Symphony made for it, then its rules at the tunnel of each host, so that visitors stop first;
  - `host:<id>`, one for each host that has anything of it: the host's agent takes its Compose projects away with their
    volumes and folders, named one by one (`on_host/1`);
  - `records`: its secrets, samples, moves, deploys, revisions and the environment itself, last, so that whatever fails before can
    be named and done again.

  Each step reads what is there and does only what is left, so one that failed is simply done again: the environment
  stays, says why, and `start/2` goes on from there. Of a site a person put up by hand the containers and volumes go; the
  files of its folder are the person's and stay, as does a DNS record Symphony did not make.
  """

  alias SymphonyElixir.Infrastructure

  alias SymphonyElixir.Infrastructure.{
    CommandStream,
    Compose,
    Deploy,
    DeployAddresses,
    DeployPlan,
    DeployRunner,
    Environment,
    EnvironmentMove,
    EnvironmentRevision,
    Host,
    HostTunnel,
    Move,
    Secret,
    ServiceUsage,
    Store
  }

  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.TicketEvents

  # How long a host that answers may take, as its volumes may be large.
  @host_seconds 30 * 60

  @typedoc "Why a removal was refused: nothing changed."
  @type refusal :: {:error, {:not_found | :cannot_remove | :deploy_running, String.t()}}

  # Asking for it

  @doc "Removes the environment `environment_id`, whose `name` the person typed. One that failed goes on from where it did."
  @spec start(String.t(), %{required(:name) => String.t() | nil, required(:by) => String.t() | nil}) ::
          {:ok, map()} | refusal()
  def start(environment_id, %{name: name, by: by}) when is_binary(environment_id) do
    now = DateTime.utc_now()

    result =
      Store.write(fn ->
        with %{} = environment <- Store.get(Environment, environment_id) || {:error, {:not_found, environment_id}},
             :ok <- named(environment, name),
             deploys = Store.where(Deploy, :environment_id, environment_id),
             :ok <- stays(environment_id),
             :ok <- nothing_runs(deploys),
             hosts = hosts(environment, deploys),
             :ok <- can_remove(hosts) do
          removal = begun(Map.get(environment, :removal), hosts, by, now)
          {:ok, environment} = Store.update(Environment, environment_id, %{removal: removal}, now)
          {:ok, environment, [event("infrastructure.environment_removing", environment, %{state: "running"}, now)]}
        end
      end)

    with {:ok, environment, _events} <- result do
      :ok = DeployRunner.wake()
      {:ok, environment}
    end
  end

  defp named(%{name: name}, name), do: :ok
  defp named(%{name: name}, _typed), do: {:error, {:cannot_remove, "To remove #{name}, type its name."}}

  defp nothing_runs(deploys) do
    if Enum.any?(deploys, &(&1.state == "running" or (&1.state == "live" and &1.stage == "undo_migrations"))),
      do: {:error, {:deploy_running, "A deploy of it is running."}},
      else: :ok
  end

  defp stays(environment_id) do
    case EnvironmentMove.find_unfinished(environment_id) do
      nil -> :ok
      move -> {:error, {:deploy_running, EnvironmentMove.busy_message(move)}}
    end
  end

  # The hosts with anything of it, each once: where it is saved, if anything was applied there, and where its deploys
  # ran.
  defp hosts(environment, deploys) do
    applied = if environment.applied_revision_id, do: [environment.host_id], else: []
    ids = Enum.uniq(applied ++ Enum.map(deploys, & &1.host_id))
    for id <- ids, host = Store.get(Host, id), do: host
  end

  defp can_remove(hosts) do
    Enum.find_value(hosts, :ok, fn host ->
      cond do
        DeployPlan.silent?(host) -> {:error, {:cannot_remove, DeployPlan.silence(host)}}
        host.last_report["carries_removals"] != true -> {:error, {:cannot_remove, "The agent on #{host.name} is too old to remove an environment."}}
        true -> nil
      end
    end)
  end

  # Asked again, what is done stays done.
  defp begun(nil, hosts, by, now) do
    names = ["address"] ++ Enum.map(hosts, &("host:" <> &1.id)) ++ ["records"]
    %{"state" => "running", "attempt" => 1, "by" => by, "cause" => nil, "steps" => names |> Enum.map(&pending/1) |> start_next(now)}
  end

  defp begun(%{"state" => "failed", "steps" => steps} = removal, _hosts, by, now) do
    steps = Enum.map(steps, &if(&1["state"] == "failed", do: pending(&1["name"]), else: &1))
    attempt = (removal["attempt"] || 1) + 1
    Map.merge(removal, %{"state" => "running", "attempt" => attempt, "by" => by, "cause" => nil, "steps" => start_next(steps, now)})
  end

  defp begun(running, _hosts, _by, _now), do: running

  defp pending(name), do: %{"name" => name, "state" => "pending", "started_at" => nil, "seconds" => nil}

  defp start_next(steps, now) do
    index = Enum.find_index(steps, &(&1["state"] == "pending"))
    List.update_at(steps, index, &%{&1 | "state" => "running", "started_at" => DateTime.to_iso8601(now)})
  end

  # Reading

  @doc "The environments being removed, or whose removal failed. Runs inside a transaction."
  @spec environment_ids() :: [String.t()]
  def environment_ids, do: Enum.map(removing(), & &1.id)

  @doc "Those with something left to do."
  @spec unfinished() :: [map()]
  def unfinished, do: Store.read(fn -> Enum.filter(removing(), &(&1.removal["state"] == "running")) end)

  defp removing, do: Enum.filter(Store.all(Environment), &is_map(Map.get(&1, :removal)))

  @doc "What the host's agent is to take away: the Compose projects of each environment, by its id. Runs inside a transaction."
  @spec on_host(String.t()) :: [%{String.t() => term()}]
  def on_host(host_id) do
    for environment <- removing(), Enum.any?(environment.removal["steps"], &(&1["name"] == "host:" <> host_id and &1["state"] != "pending")) do
      deploys = environment.id |> then(&Store.where(Deploy, :environment_id, &1)) |> Enum.filter(&(&1.host_id == host_id))
      %{"id" => environment.id, "attempt" => environment.removal["attempt"], "projects" => started(environment, deploys), "taken_over" => taken_over(deploys)}
    end
  end

  # The projects Symphony started: its data and each version of its app. The agent takes one only when Symphony started
  # it there, so a person's project of the same name stays. Another environment's taken-over project is never named: its
  # removal would never finish.
  defp started(environment, deploys) do
    apps = for %{kind: "deploy", plan: %{"app" => %{"project" => %{"name" => name}}}} <- deploys, do: name
    others = Store.all(Deploy) |> Enum.reject(&(&1.environment_id == environment.id)) |> taken_over()
    Enum.uniq([Compose.project_name(environment.repository_id, environment.name) | apps]) -- others
  end

  @doc "The projects a person started that the deploys `deploys` took over: their site and their data."
  @spec taken_over([map()]) :: [String.t()]
  def taken_over(deploys) do
    for(deploy <- deploys, project <- [deploy.plan["adopted"]["project"], deploy.plan["adopts"]["data"]["project"]], is_binary(project), do: project)
    |> Enum.uniq()
  end

  @doc "A removal as a page shows it: its `state`, its `steps` and its `cause`. Nil for none."
  @spec view(map()) :: %{String.t() => term()} | nil
  def view(%{removal: %{"state" => state, "steps" => steps, "cause" => cause}}),
    do: %{"state" => state, "cause" => cause, "steps" => Enum.map(steps, &%{"title" => title(&1["name"]), "state" => shown(&1["state"]), "seconds" => &1["seconds"]})}

  def view(_environment), do: nil

  defp shown("running"), do: "current"
  defp shown(state), do: state

  defp title("address"), do: "Take the address down"
  defp title("host:" <> id), do: "Remove it from #{host_name(id)}"
  defp title("records"), do: "Forget it"

  defp host_name(id), do: Store.read(fn -> (Store.get(Host, id) || %{name: "its host"}).name end)

  # Moving on

  @doc "Does the next step of the environment's removal: `:again` when there is more to do at once, `:wait` when it waits, `:ended` when it is gone or failed."
  @spec advance(String.t(), DateTime.t()) :: :again | :wait | :ended
  def advance(environment_id, %DateTime{} = now) do
    {environment, deploys} = Store.read(fn -> {Store.get(Environment, environment_id), Store.where(Deploy, :environment_id, environment_id)} end)

    case environment.removal do
      %{"state" => "running", "steps" => steps} ->
        step = Enum.find(steps, &(&1["state"] == "running"))
        take(step["name"], step, %{environment: environment, deploys: deploys, now: now})

      _ended ->
        :ended
    end
  end

  defp take("address", _step, at) do
    seen = for deploy <- at.deploys, seen <- DeployAddresses.each(deploy), is_map(seen.address) and (is_map_key(seen.address, "before") or is_map_key(seen.address, "record_id")), do: seen
    records = Enum.uniq_by(seen, & &1.address["hostname"])
    tunnels = for id <- Enum.uniq(Enum.map(at.deploys, & &1.host_id)), %{tunnel: %{"id" => _id}} = host <- [Store.read(fn -> Store.get(Host, id) end)], do: host

    with :ok <- each(records, &forget_record(&1, at)),
         :ok <- each(tunnels, &forget_rules(&1, at)) do
      if Enum.any?(tunnels, &HostTunnel.late_write_until(&1.id, at.now)), do: :wait, else: done(at)
    else
      {_kind, sentence} -> failed(at, sentence)
    end
  end

  defp take("host:" <> host_id, step, at) do
    case Store.read(fn -> Store.get(Host, host_id) end) do
      nil -> done(at)
      host -> host |> answer(at.environment) |> follow(host, step, at)
    end
  end

  # The secrets' values first: a row that is gone could not name them.
  defp take("records", _step, %{environment: environment, now: now} = at) do
    scope = "#{environment.repository_id}/#{environment.name}/"
    secret? = &(&1.kind == "application_secret" and is_binary(&1.name) and String.starts_with?(&1.name, scope))
    deleted = for secret <- Store.read(fn -> Enum.filter(Store.all(Secret), secret?) end), do: Vault.delete(secret.id)

    case Enum.find(deleted, &(&1 != :ok)) do
      nil ->
        own? = &(&1.environment_id == environment.id)

        {:ok, _environment, _events} =
          Store.write(fn ->
            :ok = Store.erase(Secret, secret?)
            :ok = Store.erase(ServiceUsage, own?)
            :ok = Store.erase(Move, own?)
            :ok = Store.erase(Deploy, own?)
            :ok = Store.erase(EnvironmentRevision, own?)
            :ok = Store.delete(Environment, environment.id)
            {:ok, environment, [event("infrastructure.environment_removed", environment, %{}, now)]}
          end)

        for host_id <- Enum.uniq([environment.host_id | Enum.map(at.deploys, & &1.host_id)]), do: tell(host_id)
        :ended

      {:error, reason} ->
        failed(at, Infrastructure.refusal_message(reason))
    end
  end

  # What the host said of this attempt at the removal; nil while it said nothing of it. What it said of an earlier one
  # is no answer.
  defp answer(host, %{id: id, removal: removal}) do
    Enum.find(host.last_report["removals"] || [], &(&1["id"] == id and &1["attempt"] == removal["attempt"]))
  end

  defp follow(%{"state" => "done"}, _host, _step, at), do: done(at)
  defp follow(%{"state" => "failed"} = said, host, _step, at), do: failed(at, said["error"] || "#{host.name} gave no reason.")

  defp follow(_not_ended, host, step, at) do
    {:ok, started_at, _offset} = DateTime.from_iso8601(step["started_at"])
    waited = DateTime.diff(at.now, started_at)
    silent? = waited > 0 and DeployPlan.silent?(host)
    if silent? or waited > @host_seconds, do: failed(at, "#{host.name} did not answer."), else: :wait
  end

  defp each(items, remove) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case remove.(item) do
        done when done == :ok or elem(done, 0) == :changed -> {:cont, :ok}
        {:undone, sentence, _changes} -> {:halt, {:refused, sentence}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp forget_record(%{address: address, host_id: host_id}, at) do
    with {:ok, input} <- access(address) do
      HostTunnel.forget_record(input, address, at.environment, tunnel_at(host_id, at))
    end
  end

  defp forget_rules(host, at), do: with({:ok, input} <- access(host.tunnel), do: HostTunnel.keep_rules(input, %{host: host, now: at.now}))

  defp tunnel_at(host_id, at), do: %{host: Store.read(fn -> Store.get(Host, host_id) end), now: at.now}

  defp access(%{"domain_provider_account_id" => account_id}) do
    with {:error, reason} <- Infrastructure.domain_account_access(account_id) do
      {:refused, Infrastructure.refusal_message(reason)}
    end
  end

  defp done(at), do: keep(at, "done", "running", nil)
  defp failed(at, cause), do: keep(at, "failed", "failed", cause)

  defp keep(%{environment: environment, now: now}, step_state, state, cause) do
    steps =
      Enum.map(environment.removal["steps"], fn
        %{"state" => "running", "started_at" => started_at} = step ->
          {:ok, started_at, _offset} = DateTime.from_iso8601(started_at)
          %{step | "state" => step_state, "seconds" => max(DateTime.diff(now, started_at), 0)}

        step ->
          step
      end)

    steps = if state == "running", do: start_next(steps, now), else: steps
    removal = Map.merge(environment.removal, %{"state" => state, "steps" => steps, "cause" => cause})

    said = if cause, do: %{state: state, cause: cause}, else: %{state: state}

    {:ok, _environment, _events} =
      Store.write(fn ->
        {:ok, environment} = Store.update(Environment, environment.id, %{removal: removal}, now)
        {:ok, environment, [event("infrastructure.environment_removing", environment, said, now)]}
      end)

    for %{"name" => "host:" <> host_id, "state" => "running"} <- steps, do: tell(host_id)
    if state == "running", do: :again, else: :ended
  end

  defp tell(host_id) do
    {:ok, _id} = CommandStream.send(host_id, %{type: "environments.changed", host_id: host_id})
    :ok
  end

  defp event(type, environment, more, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    payload = Map.merge(%{environment_id: environment.id, repository_id: environment.repository_id, name: environment.name}, more)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end

  @doc "What the host's report says of its removals; what does not read is left out."
  @spec read_report(term()) :: [map()]
  def read_report(removals),
    do: for(%{"id" => id, "state" => state} = removal when is_binary(id) and state in ["done", "failed"] <- List.wrap(removals), do: Map.take(removal, ~w(id attempt state error)))
end
