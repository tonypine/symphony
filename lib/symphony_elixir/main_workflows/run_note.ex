defmodule SymphonyElixir.MainWorkflows.RunNote do
  @moduledoc """
  What a workflow did on `main` since its fix ticket was filed, kept on that ticket's own history: a
  later failure, a rerun GitHub refused, a rerun that passed, a pass on a later commit. `SymphonyElixir.MainWorkflows` hears
  of each from GitHub's delivery and records it here, as a `note` whose key names the run, its attempt
  and how it ended, so a redelivery writes nothing.

  While the ticket has no plan yet, a note changes what the plan rests on: the next draft is written
  with it (`SymphonyElixir.Conductor.PlanTrace`, `SymphonyElixir.Conductor.Facts`), and a question
  whether to go on with the plan as it stood no longer asks about the plan there will be, so it is
  settled. Once a run works on the ticket, a later failure makes the Conductor look at it
  (`SymphonyElixir.Conductor.Watch`): it may show more than the plan covers.
  """

  require Logger

  alias SymphonyElixir.Conductor.PlanTrace
  alias SymphonyElixir.{Questions, TicketEvents}
  alias SymphonyElixir.TicketEvents.Event

  @key "main_run:"
  @text_max 4_000
  @settled "The workflow ran again on main after this question was asked, so Symphony writes the plan again with what that run showed."

  @doc """
  Records on the fix ticket `issue` (its record as `SymphonyElixir.TicketRecord.fetch/2` reads it)
  how `run` ended (`outcome`), in the words of `text`, and settles the open question about the gaps of
  its plan. One that cannot be written is logged: the comment on the ticket still says it.
  """
  @spec record(map(), map(), :failed | :passed | :rerun_refused, String.t()) :: :ok
  def record(%{id: issue_id, repo_key: repo_key} = issue, run, outcome, text) when is_binary(issue_id) and is_binary(repo_key) do
    key = "#{@key}#{Map.get(run, :run_id) || run.sha}:#{Map.get(run, :attempt) || 1}:#{outcome}"

    case TicketEvents.record(repo_key, issue_id, "note", %{text: fit(text)}, idempotency: key) do
      {:ok, note} ->
        settle_gaps_question({:ticket, repo_key, issue_id}, note)

      {:error, reason} ->
        Logger.warning("Could not record a run on main on its fix ticket issue_id=#{issue_id} issue_identifier=#{issue.identifier}: #{inspect(reason)}")
        :ok
    end
  end

  @doc "Whether `event` is one of these notes."
  @spec note?(Event.t()) :: boolean()
  def note?(%Event{type: "note", idempotency: @key <> _run}), do: true
  def note?(_event), do: false

  @doc "Whether `event` is one of these notes and says the workflow failed again."
  @spec failure?(Event.t()) :: boolean()
  def failure?(%Event{idempotency: key} = event), do: note?(event) and String.ends_with?(key, ":failed")

  # A redelivery finds the note it already wrote: a question asked since then knew of that run.
  defp settle_gaps_question(ticket, note) do
    for question <- Questions.open(ticket), PlanTrace.gaps_question?(question), DateTime.before?(question.asked_at, note.at), do: Questions.settle(ticket, question.id, @settled)
    :ok
  end

  defp fit(text), do: if(String.length(text) > @text_max, do: String.slice(text, 0, @text_max - 1) <> "…", else: text)
end
