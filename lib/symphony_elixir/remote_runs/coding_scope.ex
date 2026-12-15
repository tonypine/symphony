defmodule SymphonyElixir.RemoteRuns.CodingScope do
  @moduledoc """
  What a coding run of a ticket will work on beyond the files its branch changed so far, read from
  the ticket's record, for its host placement (`SymphonyElixir.RepoManifest.placement/3`): the
  `parts` of the map its plan names (`SymphonyElixir.TicketPlan`), and the QA passes that failed on
  its change (`qa_passes`), which its fix drives again.

  The failed passes are the newest QA verdict's (`verdict.recorded` of kind `qa`) when it did not
  pass: the passes judged at its head that did not pass (`qa_pass.judged`, a change with several
  passes), else every pass the change's reach gave QA at that head (`reach.traced`, decision `run`).
  A newest QA verdict that passed or skipped leaves none.
  """

  alias SymphonyElixir.{TicketEvents, TicketPlan}

  @failed_verdicts ~w(fail blocked inconclusive)

  @doc "The `parts` and `qa_passes` of the ticket `issue_id`'s coding run, for `RepoManifest.placement/3`."
  @spec of(String.t()) :: [parts: [String.t()], qa_passes: [map()]]
  def of(issue_id) when is_binary(issue_id) do
    [parts: plan_parts(TicketPlan.current(issue_id)), qa_passes: failed_passes(issue_id)]
  end

  defp plan_parts(%{parts: parts}) when is_list(parts), do: parts
  defp plan_parts(_plan), do: []

  defp failed_passes(issue_id) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ~w(verdict.recorded qa_pass.judged reach.traced), limit: :all), do: []

    case events |> Enum.filter(&qa_verdict?/1) |> List.last() do
      %{payload: %{outcome: outcome} = verdict} when outcome in @failed_verdicts -> passes_at(events, Map.get(verdict, :head))
      _passed_or_none -> []
    end
  end

  defp qa_verdict?(%{type: "verdict.recorded", payload: %{kind: kind}}), do: to_string(kind) == "qa"
  defp qa_verdict?(_event), do: false

  defp passes_at(events, head) do
    judged = for %{type: "qa_pass.judged", payload: %{head: ^head, verdict: verdict} = pass} <- events, verdict != "pass", do: %{part: pass.part, platform: Map.get(pass, :platform)}

    case judged do
      [] -> traced_passes(events, head)
      failed -> failed
    end
  end

  defp traced_passes(events, head) do
    traced = for %{type: "reach.traced", payload: %{head: ^head, decision: "run"} = reach} <- events, do: reach

    case List.last(traced) do
      %{passes: passes} -> Enum.map(passes, &%{part: pass_field(&1, :part), platform: pass_field(&1, :platform)})
      nil -> []
    end
  end

  defp pass_field(pass, field), do: Map.get(pass, field) || Map.get(pass, Atom.to_string(field))
end
