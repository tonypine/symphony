defmodule SymphonyElixir.Infrastructure.HostMemory do
  @moduledoc """
  What a host's memory is promised to: the one calculation behind what a host's card says when a person sets an
  environment up, whether a create, an edit or a deploy is let through, how many tickets run there
  (`SymphonyElixir.RemoteRuns.Placement`) and what the host's agent is told to keep free.

  An environment is promised what its containers may use at most, from the moment it is saved, deployed or not: the larger
  of what it was saved with, what its live version runs with and what a deploy that runs starts, since the saved one
  comes into force with the next deploy and a deploy runs with what it planned.
  A site on its way to another host is promised as much there too, from the moment its move starts
  (`SymphonyElixir.Infrastructure.EnvironmentMove`). A host with an environment also runs the connector to Cloudflare.
  Tickets and GitHub jobs get what is left, whole ones only, each counted with what the host's limits reserve for it
  (`SymphonyElixir.Infrastructure.VmLimits`).
  """

  alias SymphonyElixir.Infrastructure.{Compose, Deploy, Environment, EnvironmentRevision, Move, Store, VmLimits}

  # What a ticket's sandbox is counted with: the agent counts one for each 4 GB.
  @ticket_memory_mb 4096

  # What the system, Docker and the host's agent use, which no limit holds: no ticket's sandbox is sized into it.
  @system_memory_mb 1024

  @typedoc "An environment and the most memory it may use, in MB."
  @type promise :: %{environment_id: String.t(), label: String.t(), memory_mb: non_neg_integer()}

  @typedoc "How a host stands once `adds_mb` more is promised: what is left to spare, or what is missing, and the tickets at once before and after."
  @type fit :: %{
          total_mb: non_neg_integer(),
          tickets: non_neg_integer(),
          tickets_now: non_neg_integer(),
          left_mb: non_neg_integer(),
          missing_mb: non_neg_integer()
        }

  @doc "The environments saved on the host `host_id`, then those moving to it, each with what it is promised. Runs inside a transaction."
  @spec promises(String.t()) :: [promise()]
  def promises(host_id) do
    moving = for %{state: "running", to_host_id: ^host_id} = move <- Store.all(Move), environment = Store.get(Environment, move.environment_id), environment.host_id != host_id, do: environment

    for environment <- Store.where(Environment, :host_id, host_id) ++ moving do
      %{environment_id: environment.id, label: "#{environment.repository_id}, #{environment.name}", memory_mb: promised_to(environment)}
    end
  end

  @doc "What `environment` is promised, in MB. Runs inside a transaction."
  @spec promised_to(map()) :: non_neg_integer()
  def promised_to(environment) do
    revision = environment.current_revision_id && Store.get(EnvironmentRevision, environment.current_revision_id)
    deploys = Deploy |> Store.where(:environment_id, environment.id) |> Enum.filter(&(&1.state in ["live", "running"]))
    Enum.max([if(revision, do: saved_mb(environment, revision.services), else: 0) | Enum.map(deploys, &deployed_mb(&1.plan, environment))])
  end

  @doc "What an environment saved with `services` may use at most, in MB. The data a person put up by hand keeps the limits it has."
  @spec saved_mb(map(), map()) :: non_neg_integer()
  def saved_mb(environment, services) do
    case Map.get(environment, :adopted_data) do
      %{"services" => by_hand, "memory_mb" => memory_mb} -> memory_mb + sum(Map.drop(services, by_hand))
      _own -> sum(services)
    end
  end

  defp sum(services), do: services |> Map.keys() |> Enum.map(&Compose.memory_mb(&1, services)) |> Enum.sum()

  @doc "What a deploy's `plan` runs with, in MB. One saved before plans said it says each project's."
  @spec deployed_mb(map(), map()) :: non_neg_integer()
  def deployed_mb(%{"memory_mb" => memory_mb}, _environment), do: memory_mb

  def deployed_mb(plan, environment) do
    app = plan["adopted"] || plan["app"]["project"]
    data = get_in(plan, ["adopts", "data"]) || plan["data_project"] || Map.get(environment, :adopted_data) || %{}
    (app["memory_mb"] || 0) + (data["memory_mb"] || 0)
  end

  @doc "What the host of `promises` keeps for them, the connector's share included, in MB."
  @spec reserved_mb([promise()]) :: non_neg_integer()
  def reserved_mb([]), do: 0
  def reserved_mb(promises), do: Compose.connector_memory_mb() + (promises |> Enum.map(& &1.memory_mb) |> Enum.sum())

  @doc """
  The memory the tickets' runs and the GitHub jobs on `host`, which works by `limits`, may use together beside `promises`,
  in MB: what the host has, less what is promised, what the system uses and the floor it keeps free. The host's agent
  shares it between those that run at once, and holds back the reserve of each place kept for GitHub that no job uses.
  Nil before the host's agent reported its memory.
  """
  @spec work_room_mb(map(), VmLimits.t(), [promise()]) :: non_neg_integer() | nil
  def work_room_mb(host, limits, promises) do
    with reported_mb when is_integer(reported_mb) <- reported_mb(host) do
      max(reported_mb - reserved_mb(promises) - @system_memory_mb - limits.free_memory_floor_mb, 0)
    end
  end

  @doc """
  What of `work_room_mb/3` the tickets' sandboxes on `host` may use together with no GitHub job there, in MB: all of it but
  the reserve of each place always kept for GitHub jobs. Placement counts with it, and a run's spec carries it: an agent
  from before the jobs shared the memory holds its runs to it, and gives each job a fixed limit beside them. A GitHub job
  beyond the kept places starts once the host has its reserve free, as a ticket does
  (`SymphonyElixir.RemoteRuns.Places.low_memory/2`). Nil before the host's agent reported its memory.
  """
  @spec sandboxes_room_mb(map(), VmLimits.t(), [promise()]) :: non_neg_integer() | nil
  def sandboxes_room_mb(host, limits, promises) do
    with room_mb when is_integer(room_mb) <- work_room_mb(host, limits, promises),
         do: max(room_mb - limits.kept_for_github * limits.place_reserve_mb, 0)
  end

  @doc """
  The limits set on `host`, as its agent is sent them (`SymphonyElixir.Infrastructure.VmLimits.to_map/1`), with
  `work_room_mb`: the memory it shares between its runs and GitHub jobs (`work_room_mb/3`), never less than one's reserve,
  and left out while the host's memory is not known. Nil for a host nobody set limits on. Runs inside a transaction.
  """
  @spec limits_for_agent(map()) :: %{String.t() => non_neg_integer()} | nil
  def limits_for_agent(host) do
    with %VmLimits{} = limits <- VmLimits.read(host) do
      case work_room_mb(host, limits, promises(host.id)) do
        nil -> VmLimits.to_map(limits)
        room_mb -> limits |> VmLimits.to_map() |> Map.put("work_room_mb", max(room_mb, limits.place_reserve_mb))
      end
    end
  end

  @doc "What a ticket on `host` is counted with, in MB."
  @spec ticket_memory_mb(map()) :: pos_integer()
  def ticket_memory_mb(host) do
    case VmLimits.of(host) do
      nil -> @ticket_memory_mb
      limits -> limits.place_reserve_mb
    end
  end

  @doc "The most tickets `host` takes at once, whatever its memory is promised to: by the limits set on it, else what its agent says."
  @spec most_tickets(map()) :: non_neg_integer()
  def most_tickets(host) do
    case VmLimits.of(host) do
      nil -> 0
      limits -> min(limits.tickets, limits.places - limits.kept_for_github)
    end
  end

  @doc "The tickets and GitHub jobs `host`, which works by `limits`, holds at once beside `promises`: no more than its memory has room for."
  @spec places_at_once(map(), VmLimits.t(), [promise()]) :: non_neg_integer()
  def places_at_once(_host, limits, []), do: limits.places

  def places_at_once(host, limits, promises) do
    case reported_mb(host) do
      nil -> limits.places
      reported_mb -> min(limits.places, places_in(limits, reported_mb - reserved_mb(promises)))
    end
  end

  @doc """
  Why `host`, which works by `limits`, holds fewer tickets and GitHub jobs at once beside `promises` than it is set to
  (`places_at_once/3`), with the numbers; nil when it holds what it is set to.
  """
  @spec describe_fewer_places(map(), VmLimits.t(), [promise()]) :: String.t() | nil
  def describe_fewer_places(host, limits, promises) do
    case places_at_once(host, limits, promises) do
      places when places < limits.places ->
        "set to #{limits.places} at once, #{places} #{if places == 1, do: "fits", else: "fit"}: #{reported_mb(host)} MB reported, " <>
          "#{reserved_mb(promises)} MB promised to its sites and their connector, #{limits.free_memory_floor_mb} MB kept free, " <>
          "#{limits.place_reserve_mb} MB guaranteed to each"

      _as_set ->
        nil
    end
  end

  defp places_in(limits, room_mb), do: div(max(room_mb - limits.free_memory_floor_mb, 0), limits.place_reserve_mb)

  @doc "The host's memory as its agent reports it, in MB; nil before it has."
  @spec reported_mb(map()) :: pos_integer() | nil
  def reported_mb(%{last_report: %{"ram_gb" => ram_gb}}) when is_number(ram_gb) and ram_gb > 0, do: trunc(ram_gb * 1024)
  def reported_mb(_host), do: nil

  @doc "The tickets `host` runs at once beside `promises`. One whose memory is not known takes what its agent says."
  @spec tickets_at_once(map(), [promise()]) :: non_neg_integer()
  def tickets_at_once(host, []), do: most_tickets(host)

  def tickets_at_once(host, promises) do
    case reported_mb(host) do
      nil -> most_tickets(host)
      reported_mb -> tickets_in(host, reported_mb - reserved_mb(promises))
    end
  end

  defp tickets_in(host, room_mb) do
    case VmLimits.of(host) do
      nil -> 0
      limits -> min(most_tickets(host), max(places_in(limits, room_mb) - limits.kept_for_github, 0))
    end
  end

  @doc "How `host`, whose memory is known, stands with `promises` and an environment of `adds_mb` more."
  @spec fit(map(), [promise()], non_neg_integer()) :: fit()
  def fit(host, promises, adds_mb) do
    total_mb = reported_mb(host) - Compose.connector_memory_mb()
    room_mb = total_mb - (promises |> Enum.map(& &1.memory_mb) |> Enum.sum()) - adds_mb
    tickets = tickets_in(host, room_mb)

    %{
      total_mb: total_mb,
      tickets: tickets,
      tickets_now: tickets_at_once(host, promises),
      left_mb: max(room_mb - tickets * ticket_memory_mb(host), 0),
      missing_mb: max(-room_mb, 0)
    }
  end
end
