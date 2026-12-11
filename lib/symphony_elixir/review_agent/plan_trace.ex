defmodule SymphonyElixir.ReviewAgent.PlanTrace do
  @moduledoc """
  The trace the ticket's plan was published with (the newest `plan.traced` event a `plan.written`
  follows), as the reviewer's prompt carries it.
  """

  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TicketEvents.Event

  @doc "The prompt's section for the ticket's plan; empty when its plan was published with no trace."
  @spec prompt_section(String.t()) :: String.t()
  def prompt_section(issue_id) do
    case RunStore.list_ticket_events(issue_id, types: ["plan.traced", "plan.written"]) do
      events when is_list(events) -> events |> published_segments() |> section()
      {:error, _reason} -> ""
    end
  end

  @doc "The segments of the trace the plan was published with, from the ticket's events (oldest first)."
  @spec published_segments([Event.t()]) :: [map()]
  def published_segments(events) do
    events
    |> Enum.reverse()
    |> Enum.drop_while(&(&1.type != "plan.written"))
    |> Enum.find_value([], &if(&1.type == "plan.traced", do: field(&1.payload, :segments)))
  end

  @doc "The section that lists `segments`; empty for none."
  @spec section([map()]) :: String.t()
  def section([]), do: ""

  def section(segments) do
    """
    The path the plan traced. Check that each segment the plan was to make got built:
    #{Enum.map_join(segments, "\n", &line/1)}

    """
  end

  defp line(segment) do
    owner = field(segment, :owner) || "nobody"
    "- #{field(segment, :name)} (#{field(segment, :where)}): existed: #{field(segment, :exists)}; made by: #{owner}"
  end

  defp field(map, name), do: Map.get(map, name, Map.get(map, Atom.to_string(name)))
end
