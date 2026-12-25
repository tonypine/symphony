defmodule SymphonyElixir.Conductor.WaitFor do
  @moduledoc """
  The tickets a Conductor turn makes its ticket wait for (`wait_for`,
  `SymphonyElixir.Conductor.Answer`), at any turn: the ticket needs what they deliver, and the code
  does not hold it yet.

  Each becomes a stored dependency of the ticket (`:done`, `SymphonyElixir.RunStore.add_dependency/3`),
  so the `:depends_on` dispatch gate holds it (`SymphonyElixir.Dispatch.DependsOn`) and it starts by
  itself once they are merged: nobody is asked, and nobody has to say that they are. A new ticket's
  Grooming then runs again, on the code those tickets left.
  """

  alias SymphonyElixir.Dispatch.{DependsOn, Queue}
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.{RunStore, TicketEvents, TicketState}

  @max_open_tickets 100
  @closed ["done", "canceled", "cancelled", "duplicate", "backlog"]

  @typedoc "What the answer's `wait_for` says: the tickets, by identifier, and what is needed of them."
  @type wait :: %{tickets: [String.t()], reason: String.t()}

  @doc """
  The tickets the ticket `issue_id` of `repo_key` may wait for, as the facts give them
  (`open_tickets`): each ticket of its repository that is in work or in the queue and not merged
  yet, but for itself and the tickets it is a part of, by identifier, at most #{@max_open_tickets}.
  """
  @spec open_tickets(String.t(), String.t()) :: [%{identifier: String.t(), title: String.t() | nil, stage: String.t()}]
  def open_tickets(repo_key, issue_id) do
    records = records()

    records
    |> Enum.filter(&(&1.repo_key == repo_key and refusal(&1, issue_id, records) == nil))
    |> Enum.sort_by(&{String.length(&1.issue_identifier), &1.issue_identifier})
    |> Enum.take(@max_open_tickets)
    |> Enum.map(&%{identifier: &1.issue_identifier, title: &1.title, stage: &1.phase})
  end

  @doc """
  Makes the ticket `issue_id` wait for the tickets `wait` names, with the reason said on the ticket
  as the turn `run_id`'s. Answers the identifiers it now waits for (`waits`) and, for each other one,
  why it does not (`refused`): a ticket Symphony does not hold, one that is closed, merged or in
  Backlog, or one that waits for this ticket itself.
  """
  @spec store(String.t(), String.t(), wait(), String.t()) :: %{waits: [String.t()], refused: [String.t()]}
  def store(repo_key, issue_id, %{tickets: identifiers, reason: reason}, run_id) do
    records = records()
    outcomes = Enum.map(identifiers, &{&1, depend(issue_id, Enum.find(records, fn record -> record.issue_identifier == &1 end), records)})
    waits = for {identifier, :ok} <- outcomes, do: identifier

    if waits != [] do
      text = "This ticket waits for #{Enum.join(waits, ", ")}: #{reason}"
      {:ok, _event} = TicketEvents.record(repo_key, issue_id, "note", %{text: text, status: true}, run_id: run_id, idempotency: "conductor.wait_for:#{run_id}")
    end

    %{waits: waits, refused: for({identifier, {:error, why}} <- outcomes, do: "the wait for #{identifier} was not set: #{why}")}
  end

  defp depend(_issue_id, nil, _records), do: {:error, "Symphony holds no such ticket"}

  defp depend(issue_id, record, records) do
    with nil <- refusal(record, issue_id, records),
         :ok <- RunStore.add_dependency(issue_id, record.issue_id, :done) do
      :ok
    else
      why when is_binary(why) -> {:error, why}
      {:error, :dependency_cycle} -> {:error, "it waits for this ticket"}
      {:error, reason} -> {:error, FailureCause.describe(reason)}
    end
  end

  # Why the ticket `issue_id` can't wait for the ticket of `record`, nil when it can. One that is
  # merged already would hold nothing.
  defp refusal(record, issue_id, records) do
    cond do
      record.issue_id == issue_id -> "it is this ticket"
      record.issue_id in Queue.ancestors(records, issue_id) -> "this ticket is a part of it"
      closed?(record) -> "it is in #{record.phase}"
      DependsOn.open([%{kind: :done, issue_id: record.issue_id, identifier: record.issue_identifier}], %{record.issue_id => record}) == [] -> "its work is merged already"
      true -> nil
    end
  end

  defp closed?(%{phase: phase}), do: phase |> String.trim() |> String.downcase() |> Kernel.in(@closed)

  defp records do
    for record <- List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])),
        record = TicketState.normalize(record),
        is_binary(record.issue_id) and is_binary(record.issue_identifier) and is_binary(record.phase) and is_nil(record.removed_at),
        do: record
  end
end
