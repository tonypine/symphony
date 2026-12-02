defmodule SymphonyElixir.Inbox.FromRecord do
  @moduledoc """
  The Inbox's rows, built from the tickets' records (`SymphonyElixir.TicketState`) and the
  orchestrator snapshot instead of Linear: the same items `SymphonyElixir.Inbox.items/2` returns,
  without the `references` and `context` `SymphonyElixir.Inbox.References` reads from Linear.

  Each record gives, in this order of precedence:

  - a plan in `Plan Review` with its captured brief: one `:plan` item (`Item.from_plan_brief/2`),
    whose open choices are its open Questions;
  - otherwise one `:action` item per open Question (`Item.from_question/2`), oldest first;
  - otherwise one `:blocked` item when its pause has a reason the Director may release
    (`Item.from_pause/2`);
  - otherwise one `:waiting` item when it waits in CI Fix on CI (`Item.from_ci_wait/1`), the one row
    that asks nothing of the Director;
  - otherwise one `:blocked` item when Symphony can't tell what it waits on
    (`SymphonyElixir.Situation.not_known?/3`, with the snapshot's runs, retries and slot waits): the
    ticket page's "Not known" status and this row are the same reading (`Item.from_not_known/1`).

  A record whose rows raise lists nothing and is logged with its ticket; the other records still
  list.

  Each open Question on Symphony itself or on a repository (`opts[:subject_questions]`,
  `SymphonyElixir.Questions.open_on_subjects/0`) adds an `:action` item with no ticket
  (`Item.from_subject_question/2`).

  The quality gate's holds and skips in the snapshot add a `:clarify` item each
  (`Item.from_quality_gate/1`) for a ticket nothing else lists. An item of a working ticket
  (`working_ids/1`) goes, so does one whose ticket the orchestrator saw leave the state it was listed
  in (one it watches in that very state stays) (a `:blocked` one stays: the pause is what waits), each takes the state the orchestrator saw,
  and the list is sorted oldest first, an item with no known wait last.

  `SymphonyElixir.Inbox.items/2` serves it.
  """

  require Logger

  alias SymphonyElixir.{Config, PlanReview, Situation, TicketState}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Inbox.Item

  @typedoc """
  `:settings_fun`: a repo key's settings (default `Config.settings_for_repo!/1`);
  `:subject_questions`: the open Questions on subjects that are not tickets, each with its subject
  (default none).
  """
  @type opt ::
          {:settings_fun, (String.t() -> Schema.t())}
          | {:subject_questions, [{:symphony | {:repository, String.t()}, map()}]}

  @doc "The items of `records` and `snapshot` (see the moduledoc)."
  @spec items([map()], map(), [opt()]) :: [Item.t()]
  def items(records, snapshot, opts \\ []) when is_list(records) and is_map(snapshot) do
    settings_fun = Keyword.get(opts, :settings_fun, &Config.settings_for_repo!/1)
    working_ids = working_ids(snapshot)
    watched_states = snapshot |> Map.get(:watching, []) |> Map.new(&{&1.issue_id, &1.state})

    records = Enum.map(records, &TicketState.normalize/1)

    records
    |> Enum.filter(&is_binary(&1.issue_id))
    |> Enum.flat_map(&record_items(&1, settings_fun, {snapshot, records}))
    |> Enum.reject(&(MapSet.member?(working_ids, &1.issue_id) or left_review?(&1, watched_states, settings_fun)))
    |> Enum.map(&%{&1 | state: Map.get(watched_states, &1.issue_id, &1.state)})
    |> with_clarify(snapshot)
    |> Enum.concat(opts |> Keyword.get(:subject_questions, []) |> Enum.map(fn {subject, question} -> Item.from_subject_question(subject, question) end))
    |> Enum.sort_by(&{is_nil(&1.waiting_since), sort_key(&1.waiting_since), &1.identifier || ""})
  end

  @doc """
  The tickets of `snapshot` a run is working on. A run whose step paused on a Question is not one:
  it stays among the running so the answer resumes it at once, but it has no session and waits on the
  Director (`SymphonyElixir.AgentRunner`, `step.waiting` is `"answer"`).
  """
  @spec working_ids(map()) :: MapSet.t(String.t())
  def working_ids(snapshot) when is_map(snapshot) do
    snapshot
    |> Map.get(:running, [])
    |> Enum.reject(&match?(%{step: %{waiting: "answer"}}, &1))
    |> MapSet.new(& &1.issue_id)
  end

  # One ticket's record that cannot be read as rows lists nothing, and the others still list: the
  # failure is logged with the ticket, so one bad record never takes the whole Inbox down.
  defp record_items(record, settings_fun, {snapshot, records}) do
    settings = settings_fun.(record.repo_key)

    case Item.from_plan_brief(record, settings) do
      %{} = plan -> [plan]
      nil -> questions_or_pause(record, fn -> Situation.live_facts(snapshot, DateTime.utc_now(), settings) end, records)
    end
  rescue
    error ->
      Logger.error("Inbox skipped a ticket whose record it could not read issue_id=#{record.issue_id} issue_identifier=#{record.issue_identifier}: #{Exception.format(:error, error, __STACKTRACE__)}")

      []
  end

  # `live` reads the snapshot's runs, retries and slot waits only for a ticket nothing else lists.
  defp questions_or_pause(record, live, records) do
    case Enum.filter(record.questions, &(&1.state == :open)) do
      [] -> List.wrap(Item.from_pause(record, record.pause) || Item.from_ci_wait(record) || not_known(record, live, records))
      open -> Enum.map(open, &Item.from_question(record, &1))
    end
  end

  # The records the Inbox already read say the ticket's sub-tickets: no other read is made for them.
  defp not_known(record, live, records), do: if(Situation.not_known?(record, live.(), records), do: Item.from_not_known(record))

  defp with_clarify(items, snapshot) do
    listed = MapSet.new(items, & &1.issue_id)

    clarify =
      (Map.get(snapshot, :awaiting_clarification, []) ++ Map.get(snapshot, :skipped, []))
      |> Enum.filter(&is_binary(Map.get(&1, :issue_id)))
      |> Enum.uniq_by(& &1.issue_id)
      |> Enum.reject(&MapSet.member?(listed, &1.issue_id))
      |> Enum.map(&Item.from_quality_gate/1)

    items ++ clarify
  end

  # A pause is what waits on the Director, whatever the state; a plan waits in its repo's own plan
  # review state, where the record lists it.
  defp left_review?(%{kind: :blocked}, _watched_states, _settings_fun), do: false

  # A ticket the orchestrator watches in the state its item was listed in has not left it: a run
  # stopped because its record left the active states is watched in its new phase, such as an idle
  # park's Backlog, and the park's Question holds it there (TP-1351).
  defp left_review?(item, watched_states, settings_fun) do
    case Map.fetch(watched_states, item.issue_id) do
      {:ok, state} -> not (same_state?(state, item.state) or PlanReview.in_state?(state) or (item.kind == :plan and PlanReview.in_state?(state, settings_fun.(item.repo_key))))
      :error -> false
    end
  end

  defp same_state?(left, right) when is_binary(left) and is_binary(right), do: String.downcase(String.trim(left)) == String.downcase(String.trim(right))
  defp same_state?(_left, _right), do: false

  defp sort_key(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp sort_key(_at), do: 0
end
