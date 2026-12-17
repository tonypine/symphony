defmodule SymphonyElixir.RepoManifest.Slice do
  @moduledoc """
  The slice of a repository's architecture map (`SymphonyElixir.RepoManifest`, v7) a ticket's work
  lives on, computed by Symphony from the parts a plan names (`build_from_parts/2`) or, once there is
  a diff, from the changed files (`build_from_files/2`), through what they reach
  (`SymphonyElixir.RepoManifest.Reach`). It is the stable starting point Grooming, the plan's trace
  and Code Review share; they read the code at each junction for the detail.

  As plain data, so a prompt's facts carry it as they are:

    * `parts`, in flow order (a part that calls another comes before it, the map's order between
      equals): each with its `id`, `kind`, `platforms`, the scenarios covering it and its `role`:
      `touched` (built or run differently: the named or owning parts and what uses, runs in or
      catalogs them), `reached` (calls a touched part, at any depth: an API change reaches its
      clients) or `beside` (the other end of a connection of the slice: a store, a queue or a
      service a touched part calls);
    * `connections`: every connection of the map with a touched or reached end, both directions,
      in flow order: `id` (`from>to`), `from`, `to`, `protocol` and the `scenarios` covering it;
    * `scenarios`: the end-to-end scenarios covering a part or a connection of the slice: `id`,
      what of the slice it `covers`, its `run` line (the coding run's step list runs it on the
      branch) or its CI `workflow` (whose `on:` says whether a pull request runs it), and what it
      `needs`;
    * `delivery`: for each touched or reached part that ships, how: the `chain` of `ships_with` up
      to the part that is delivered, the `delivery` (`release`, `deploy`, `store`, `publish`,
      `none`, or nil when the map does not say), what is `provable_before_merge` and what is
      provable `only_after_delivery` (nil when nothing is);
    * `unknown`: the ids asked for that the map does not hold.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Part, Reach}

  @before_merge "Tests, the scenarios that run the branch's build, and a QA pass on the branch's build."
  @after_delivery %{
    release: "The released build where its users run it: the app update, their machines, their data.",
    deploy: "The deployed service with its real data, traffic and configuration.",
    store: "The build the store ships to its users. Symphony cannot observe it.",
    publish: "The published artifact as its users fetch it. Symphony cannot observe it.",
    none: nil
  }

  @type t :: %{
          parts: [map()],
          connections: [map()],
          scenarios: [map()],
          delivery: [map()],
          unknown: [String.t()]
        }

  @doc "The slice of `manifest`'s map that changing the parts `ids` lives on (see the moduledoc)."
  @spec build_from_parts(RepoManifest.t(), [String.t()]) :: t()
  def build_from_parts(%RepoManifest{} = manifest, ids) do
    known = MapSet.new(manifest.parts, & &1.id)
    unknown = Enum.reject(Enum.uniq(ids), &MapSet.member?(known, &1))
    manifest |> build(Reach.trace_parts(manifest, ids)) |> Map.put(:unknown, unknown)
  end

  @doc "The slice of `manifest`'s map that changing `files` (paths from the repository's root) lives on."
  @spec build_from_files(RepoManifest.t(), [String.t()]) :: t()
  def build_from_files(%RepoManifest{} = manifest, files),
    do: manifest |> build(Reach.trace(manifest, files)) |> Map.put(:unknown, [])

  defp build(manifest, %Reach{code_parts: touched, parts: reached}) do
    in_reach = MapSet.new(reached)
    connections = Enum.filter(manifest.connections, &(&1.from in reached or &1.to in reached))
    beside = for(%{from: from, to: to} <- connections, id <- [from, to], not MapSet.member?(in_reach, id), uniq: true, do: id)
    order = flow_order(manifest, MapSet.new(reached ++ beside), connections)
    scenarios = crossing(manifest.scenarios, MapSet.new(reached ++ Enum.map(connections, &connection_id/1)))
    covering = &for({scenario, covers} <- scenarios, &1 in covers, do: scenario.id)
    roles = beside |> roles("beside") |> Map.merge(roles(reached, "reached")) |> Map.merge(roles(touched, "touched"))
    parts_by_id = Map.new(manifest.parts, &{&1.id, &1})

    %{
      parts: for(id <- order, %Part{} = part = parts_by_id[id], do: part_facts(part, roles[id], covering.(id))),
      connections: connection_facts(connections, order, covering),
      scenarios: for({scenario, covers} <- scenarios, do: scenario_facts(scenario, covers)),
      delivery: delivery_facts(order, roles, parts_by_id)
    }
  end

  # How each touched or reached part that ships is delivered.
  defp delivery_facts(order, roles, parts_by_id) do
    for id <- order, roles[id] != "beside", %Part{} = part = parts_by_id[id], shipped?(part), do: delivery(part, parts_by_id)
  end

  defp roles(ids, role), do: Map.new(ids, &{&1, role})

  # The scenarios covering what is in the slice, each with what of it they cover.
  defp crossing(scenarios, covered) do
    for scenario <- scenarios, covers = Enum.filter(scenario.covers, &MapSet.member?(covered, &1)), covers != [], do: {scenario, covers}
  end

  defp connection_facts(connections, order, covering) do
    position = order |> Enum.with_index() |> Map.new()

    connections
    |> Enum.sort_by(&{position[&1.from], position[&1.to]})
    |> Enum.map(&%{id: connection_id(&1), from: &1.from, to: &1.to, protocol: &1.protocol, scenarios: covering.(connection_id(&1))})
  end

  defp scenario_facts(scenario, covers) do
    %{id: scenario.id, covers: covers, run: scenario.run, workflow: scenario.workflow, needs: Enum.map(scenario.needs, &Atom.to_string/1)}
  end

  defp connection_id(%{from: from, to: to}), do: "#{from}>#{to}"

  defp part_facts(part, role, scenarios) do
    platforms = Enum.map(part.platforms, &Atom.to_string/1)
    %{id: part.id, kind: Atom.to_string(part.kind), platforms: platforms, role: role, scenarios: scenarios}
  end

  # A part is delivered when the map says how: it ships with another, or it is delivered itself.
  defp shipped?(%Part{ships_with: ships_with, delivery: delivery}), do: not is_nil(ships_with) or not is_nil(delivery)

  defp delivery(part, parts_by_id) do
    chain = chain(part, parts_by_id, [part.id])
    delivery = parts_by_id[List.last(chain)].delivery

    %{
      part: part.id,
      chain: chain,
      delivery: delivery && Atom.to_string(delivery),
      provable_before_merge: @before_merge,
      only_after_delivery: Map.get(@after_delivery, delivery, "The map does not say how it reaches its users.")
    }
  end

  # Up `ships_with` to the part that is delivered; a cycle or an id the map lacks ends it.
  defp chain(%Part{ships_with: next}, parts_by_id, chain) when is_binary(next) do
    case {parts_by_id[next], next in chain} do
      {%Part{} = shipped, false} -> chain(shipped, parts_by_id, chain ++ [next])
      _cycle_or_missing -> chain
    end
  end

  defp chain(_delivered, _parts_by_id, chain), do: chain

  # The slice's parts with each caller before what it calls (`from` before `to`), the map's order
  # between equals and to break a cycle.
  defp flow_order(manifest, ids, connections) do
    in_map = for part <- manifest.parts, MapSet.member?(ids, part.id), do: part.id
    edges = for %{from: from, to: to} <- connections, from != to, do: {from, to}
    order_callers_first(in_map, edges, [])
  end

  defp order_callers_first([], _edges, ordered), do: Enum.reverse(ordered)

  defp order_callers_first(left, edges, ordered) do
    next = Enum.find(left, hd(left), fn id -> not Enum.any?(edges, fn {from, to} -> to == id and from in left end) end)
    order_callers_first(List.delete(left, next), edges, [next | ordered])
  end
end
