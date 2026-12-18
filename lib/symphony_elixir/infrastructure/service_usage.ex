defmodule SymphonyElixir.Infrastructure.ServiceUsage do
  @moduledoc """
  What an environment's services used of their host's processor and memory in the last day (table `service_usage`): one row
  for each environment and quarter of an hour (`quarter`, when it began), with the `services`, by name, each with the `last`
  and the `highest` `cpu` and `memory_mb` of that quarter and when the highest was.

  A host's agent reads its containers every few seconds and reports quarters, the one that runs again and again
  (`record/4`). The higher of two highest values is kept, so a spike is never averaged away, and a report read twice adds
  nothing. Rows older than a day go as new ones come: an environment never has more than 97.

  What a service uses now is not kept here: it is the host's last report's, and is nothing once the host is silent.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  alias SymphonyElixir.Infrastructure.{Compose, Deploy, DeployPlan, Entity, Environment, Store}

  @quarter_seconds 15 * 60
  @day_seconds 24 * 60 * 60

  @impl true
  def table, do: :symphony_infrastructure_service_usage

  @impl true
  def prefix, do: "sus"

  @impl true
  def fields, do: ~w(environment_id quarter services)a

  @impl true
  def append_only?, do: false

  @typedoc "The usage a report gave: what is used `now`, the `storage_mb`, each by `<project>/<service>`, and the `buckets` of the last quarters."
  @type usage :: %{String.t() => term()}

  # Reading a report

  @doc "The usage a host's report gave; nil when it gave none. What does not read is left out."
  @spec read_report(term()) :: usage() | nil
  def read_report(%{} = usage) do
    now = for {at, %{} = used} <- map(usage["now"]), is_binary(at), into: %{}, do: {at, numbers(used, ~w(cpu_percent memory_mb limit_mb))}
    buckets = for %{"seconds_ago" => ago, "services" => %{} = services} when is_integer(ago) and ago >= 0 <- List.wrap(usage["buckets"]), do: %{"seconds_ago" => ago, "services" => bucket(services)}
    %{"now" => now, "storage_mb" => numbers(map(usage["storage_mb"])), "buckets" => Enum.take(buckets, div(@day_seconds, @quarter_seconds) + 1)}
  end

  def read_report(_none), do: nil

  defp bucket(services) do
    for {at, %{} = read} <- services, is_binary(at), into: %{} do
      {at, values(read)}
    end
  end

  defp values(read) do
    for key <- ~w(cpu memory_mb),
        %{} = value <- [read[key]],
        numbers = numbers(value, ~w(last highest highest_seconds_ago)),
        map_size(numbers) == 3,
        into: %{},
        do: {key, numbers}
  end

  defp numbers(map, keys), do: map |> Map.take(keys) |> numbers()
  defp numbers(map), do: for({key, value} when is_binary(key) and is_number(value) and value >= 0 <- map, into: %{}, do: {key, value})
  defp map(%{} = map), do: map
  defp map(_other), do: %{}

  # Keeping it

  @doc "Keeps the quarters `usage` has of the environments on the host `host_id`, read at `now`. Runs inside a transaction."
  @spec record(String.t(), usage() | nil, DateTime.t()) :: :ok
  def record(_host_id, nil, _now), do: :ok

  def record(host_id, %{"buckets" => buckets}, now) do
    for {environment_id, names} <- containers(host_id), bucket <- buckets do
      services =
        for {at, name} <- names, %{} = read <- [bucket["services"][at]], read != %{}, reduce: %{} do
          services -> Map.update(services, name, dated(read, now), &higher(&1, dated(read, now)))
        end

      quarter = quarter(DateTime.add(now, -bucket["seconds_ago"]))
      if services != %{} and DateTime.diff(now, quarter) <= @day_seconds, do: keep(environment_id, DateTime.to_iso8601(quarter), services, now)
    end

    oldest = now |> DateTime.add(-@day_seconds) |> quarter() |> DateTime.to_iso8601()
    Store.erase(__MODULE__, &(&1.quarter < oldest))
  end

  # Each environment on the host with what its services are called there, the live version's last.
  defp containers(host_id) do
    deploys = Deploy |> Store.where(:host_id, host_id) |> Enum.filter(&(&1.state in ["live", "replaced"]))

    for {environment_id, deploys} <- Enum.group_by(deploys, & &1.environment_id), environment = Store.get(Environment, environment_id) do
      {environment_id, deploys |> Enum.sort_by(&(&1.state == "live")) |> Enum.flat_map(&names(environment, &1)) |> Enum.uniq()}
    end
  end

  # To the nearest minute's quarter: the agent's clock and the way here make a quarter begin a moment off.
  defp quarter(at) do
    seconds = at |> DateTime.add(@quarter_seconds |> div(2)) |> DateTime.to_unix()
    DateTime.from_unix!(seconds - rem(seconds, @quarter_seconds))
  end

  defp dated(read, now) do
    Map.new(read, fn {key, value} ->
      {key, %{"last" => value["last"], "highest" => value["highest"], "highest_at" => now |> DateTime.add(-trunc(value["highest_seconds_ago"])) |> DateTime.truncate(:second) |> DateTime.to_iso8601()}}
    end)
  end

  defp higher(kept, read) do
    Map.merge(kept, read, fn _key, kept, read -> if kept["highest"] >= read["highest"], do: %{kept | "last" => read["last"]}, else: read end)
  end

  defp keep(environment_id, quarter, services, now) do
    case Enum.find(Store.where(__MODULE__, :environment_id, environment_id), &(&1.quarter == quarter)) do
      nil ->
        :ok = Store.insert(__MODULE__, Entity.new(__MODULE__, %{environment_id: environment_id, quarter: quarter, services: services}, now))

      row ->
        {:ok, _row} = Store.update(__MODULE__, row.id, %{services: Map.merge(row.services, services, fn _name, kept, read -> higher(kept, read) end)}, now)
    end
  end

  @doc "The services of `deploy`, a version of `environment`, and of its data: where its host reports each, `<project>/<service>`, and its name."
  @spec names(map(), map()) :: [{String.t(), String.t()}]
  def names(environment, %{plan: plan} = deploy) do
    data_project = get_in(environment, [Access.key(:adopted_data), "project"]) || Compose.project_name(environment.repository_id, environment.name)

    app =
      case plan do
        %{"adopted" => %{"project" => project}} -> for name <- plan["services"], do: {"#{project}/#{name}", name}
        _deployed -> for name <- plan["services"], do: {"#{plan["app"]["project"]["name"]}/#{Compose.app_service(name, deploy.id)}", name}
      end

    app ++ for(name <- plan["data_services"], do: {"#{data_project}/#{name}", name})
  end

  # Showing it

  @doc """
  What each service of `names`, of `environment`, used in the last day, by name: its `cpu`, its `memory` and its `storage_mb`,
  as the page reads them. `live` is the version that runs and `host` where; a silent host's present is not known.
  """
  @spec of_services([map()], map(), map() | nil, map() | nil) :: %{String.t() => map()}
  def of_services(rows, environment, live, host) do
    {now, storage} = reported(live, host)
    at = if live, do: Map.new(names(environment, live), fn {at, name} -> {name, at} end), else: %{}
    rows = Enum.sort_by(rows, & &1.quarter)
    names = Enum.uniq(Map.keys(at) ++ Enum.flat_map(rows, &Map.keys(&1.services)))

    Map.new(names, fn name ->
      used = now[at[name]] || %{}
      cpu = line(rows, name, "cpu")
      memory = line(rows, name, "memory_mb")

      {name,
       %{
         cpu: if(cpu.points != [] or used["cpu_percent"], do: Map.put(cpu, :now, used["cpu_percent"])),
         memory: %{now_mb: used["memory_mb"], highest_mb: memory.highest, highest_at: memory.highest_at, limit_mb: used["limit_mb"], points: memory.points},
         storage_mb: storage[at[name]]
       }}
    end)
  end

  @doc "What a service nothing is known of used, as `of_services/4` has it."
  @spec none() :: map()
  def none do
    memory = %{now_mb: nil, highest_mb: nil, highest_at: nil, limit_mb: nil, points: []}
    %{cpu: nil, memory: memory, storage_mb: nil}
  end

  # What the host last said is used now, and of its disk; what is used now is not known of a silent host.
  defp reported(live, host) when live == nil or host == nil, do: {%{}, %{}}

  defp reported(_live, host) do
    usage = host.last_report["usage"] || %{}
    {if(DeployPlan.silent?(host), do: %{}, else: usage["now"] || %{}), usage["storage_mb"] || %{}}
  end

  # Each quarter by its highest, so that the line shows the spike the maximum names.
  defp line(rows, name, key) do
    read = for %{quarter: quarter, services: %{^name => %{^key => value}}} <- rows, do: {quarter, value}
    {_quarter, highest} = Enum.max_by(read, fn {_quarter, value} -> value["highest"] end, fn -> {nil, %{}} end)
    points = for {quarter, value} <- read, do: %{at: quarter, value: value["highest"]}
    %{highest: highest["highest"], highest_at: highest["highest_at"], points: points}
  end
end
