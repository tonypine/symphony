defmodule SymphonyElixir.TicketDescription do
  @moduledoc """
  The description Symphony writes to a ticket in Linear, built from Symphony's record alone. Once a
  ticket is filed its record is the ask, so no write reads the description back from Linear.

  Each write starts from `base/1`: the description Symphony last wrote (`shown_description` on the
  ticket's record), else the one the record took when it first observed the ticket. The writer
  sets its own block in it (the pause projector's ask, plan, checks and proofs,
  `SymphonyElixir.Pauses.Projector`; a run's summary block, `SymphonyElixir.IssueSummary`), writes
  the whole text to Linear, and keeps it with `remember/3`, so the next write, by either writer,
  keeps the other's block. A person's edit of the description in Linear is overwritten by the next
  write. Both writers hold the description's lock (`SymphonyElixir.DescriptionLock`) from the read
  of the base to `remember/3`, so neither writes between the other's.
  """

  alias SymphonyElixir.{DescriptionLock, RunStore, TicketState}

  @doc """
  The text the next write of the ticket whose record this is starts from: what Symphony last wrote,
  else the description the record took at filing, which may be empty. A ticket with no record has
  none (`{:error, :no_ticket_record}`), nor has a store that can't be read (its error).
  """
  @spec base(map() | nil | {:error, term()}) :: {:ok, String.t()} | {:error, term()}
  def base(%{} = record) do
    record = TicketState.normalize(record)
    {:ok, record.shown_description || record.description || ""}
  end

  def base(nil), do: {:error, :no_ticket_record}
  def base({:error, _reason} = error), do: error

  @doc "Whether `text` is the description Symphony last wrote to the ticket whose record this is."
  @spec written?(map() | nil | {:error, term()}, String.t()) :: boolean()
  def written?(%{} = record, text), do: TicketState.normalize(record).shown_description == text
  def written?(_none, _text), do: false

  @doc """
  Keeps `text` as the description Symphony last wrote to the ticket `issue_id`, in `store`'s
  record of it (default `SymphonyElixir.RunStore`).
  """
  @spec remember(String.t(), String.t(), module()) :: :ok | {:error, term()}
  def remember(issue_id, text, store \\ RunStore) when is_binary(issue_id) and is_binary(text),
    do: store.update_ticket_state(issue_id, %{shown_description: text})

  @doc """
  Writes the description the record of `issue_id` keeps to Linear, through `tracker`: the text a
  run's tool kept while Linear could not be reached (its `:description` mark,
  `SymphonyElixir.TicketState.mark_projection/4`).
  """
  @spec write_kept(String.t(), module()) :: :ok | {:error, term()}
  def write_kept(issue_id, tracker) when is_binary(issue_id) do
    DescriptionLock.locked(issue_id, fn ->
      with {:ok, text} <- issue_id |> RunStore.get_ticket_state() |> base(),
           do: tracker.update_issue_description(issue_id, text)
    end)
  end
end
