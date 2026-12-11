defmodule SymphonyElixir.ReviewAgent.EarlierReview do
  @moduledoc """
  What the earlier reviews of a change asked for, which a review checks in its second turn, and how
  its verdict carries the answer: each one marked `closed`, `partly` or `open` in the verdict's
  `trace.earlier`. One left unmarked is open, and an open one refuses an approve.
  """

  alias SymphonyElixir.CodeReview.ChangeRequests
  alias SymphonyElixir.ReviewAgent.Verdict
  alias SymphonyElixir.TraceRecord

  @doc "What the standing change requests of the ticket asked for (`ChangeRequests.open/1`)."
  @spec requested_changes(String.t() | nil) :: {:ok, [ChangeRequests.requested_change()]} | {:error, term()}
  def requested_changes(issue_id) do
    with {:ok, events} <- ChangeRequests.events(issue_id), do: {:ok, ChangeRequests.open(events)}
  end

  @doc "The ids of the `requested` changes `verdict` does not mark."
  @spec unmarked(map(), [ChangeRequests.requested_change()]) :: [String.t()]
  def unmarked(verdict, requested) do
    marked = for mark <- earlier(Map.get(verdict, :trace)), do: mark.id
    for %{id: id} <- requested, id not in marked, do: id
  end

  @doc """
  `verdict` with its trace's `earlier` holding exactly the `requested` changes, each with its own
  fields, and the unmarked ones open. An approve that leaves one open becomes a change request.
  """
  @spec settle(map(), [ChangeRequests.requested_change()]) :: map()
  def settle(%{trace: %{} = trace} = verdict, requested) do
    {:ok, earlier} = TraceRecord.parse_earlier(%{earlier: earlier(trace)}, requested)
    hold_open(%{verdict | trace: %{trace | earlier: earlier}})
  end

  def settle(verdict, _requested), do: verdict

  @doc """
  `verdict`, the answer of a follow-up turn, with the trace and the marks of the `previous` one that
  it left out. An approve that leaves a major gap open becomes a change request.
  """
  @spec keep_trace(map(), map()) :: map()
  def keep_trace(%{trace: %{} = trace} = verdict, %{trace: %{} = previous}) do
    marks = Map.new(trace.earlier, &{&1.id, &1})
    kept = Enum.map(previous.earlier, &Map.merge(&1, Map.get(marks, &1.id, %{})))
    known = MapSet.new(previous.earlier, & &1.id)
    hold_open(%{verdict | trace: %{trace | earlier: kept ++ Enum.reject(trace.earlier, &(&1.id in known))}})
  end

  def keep_trace(verdict, %{trace: %{} = previous}), do: verdict |> Map.put(:trace, previous) |> hold_open()
  def keep_trace(verdict, _previous), do: verdict

  @doc """
  `keep_trace/2` of a follow-up turn once the marks are settled (`settle/2`): a mark of an id the
  `previous` verdict does not mark names nothing that was asked for, and is left out.
  """
  @spec keep_settled(map(), map()) :: map()
  def keep_settled(verdict, previous), do: verdict |> only_known(previous) |> keep_trace(previous)

  defp only_known(%{trace: %{} = trace} = verdict, previous) do
    known = for mark <- earlier(Map.get(previous, :trace)), do: mark.id
    %{verdict | trace: %{trace | earlier: Enum.filter(trace.earlier, &(&1.id in known))}}
  end

  defp only_known(verdict, _previous), do: verdict

  defp earlier(%{earlier: earlier}), do: earlier
  defp earlier(nil), do: []

  defp hold_open(%{verdict: :approve} = verdict) do
    case Verdict.trace_fault(verdict) do
      {:open_majors, _ids} -> %{verdict | verdict: :request_changes}
      nil -> verdict
    end
  end

  defp hold_open(verdict), do: verdict
end
