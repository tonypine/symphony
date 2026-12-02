defmodule SymphonyElixir.Pauses.Projector do
  @moduledoc """
  Renders a ticket's pause (`SymphonyElixir.Pauses`) and questions (`SymphonyElixir.Questions`)
  into Linear: its two machine labels, its request comments and the parts of its description
  Symphony writes. The record is the truth and Linear only shows it. A ticket's decisions live only
  on its record (`SymphonyElixir.Decisions`): the projector writes none into the description, and a
  Decisions section an older description carries is kept as it is.

  `desired/1` says what Linear should show, from the record alone:

    * `Needs Decision` while a question on the ticket is open;
    * `Blocked` while the pause has a reason that is not a question: a ticket, a person or the
      environment. A `:build` reason, the wait for a Symphony update (`SymphonyElixir.UpdateHold`),
      shows no label, as it showed none before the projector;
    * the walkthrough's proofs recorded as `evidence` events
      (`SymphonyElixir.Walkthrough.proofs_of/1`), with their hash: the description pass writes them
      as the walkthrough's `Proved by:` block
      (`Walkthrough.put_proofs/2`), and merges the summary block's push and verdict lines
      (`SymphonyElixir.IssueSummary.put_changelog/2`) while it holds the description;
    * per question a request comment shows in Linear (asked with `request: true`, as
      `SymphonyElixir.DecisionRequest.ask/4` asks it; one asked before questions said, once its
      comment was projected), the `## Decision needed:` comment
      (`Request.render_question/2`, carrying the question's id in its hidden line) and, once it
      ended, the reply under it (`Request.render_reply/1`): the Director's decision for an answer a
      person gave, the `## Action withdrawn` reason for a withdrawal.

  A groomed ticket's description is Symphony's whole (`SymphonyElixir.TicketProjection`): the same
  pass writes `## Ask`, `## Plan` and `## Checks` in place of everything but Symphony's own blocks,
  each time that text changes, so a person's edit of it in Linear is overwritten then. The write
  is one-way: the projector never reads the description from Linear.
  A ticket that holds no ask gets no such text. The walkthrough's `Proved by:` block is not written
  there: the checks say what is proved.

  A ticket created in Symphony whose Linear issue is not created yet (`TicketState.linear_behind?/1`)
  is not projected: `apply/2` writes and remembers nothing, and the whole projection is applied once
  the issue exists (`SymphonyElixir.LinearCopy`).

  `apply/2` writes only what differs from what it last applied, which the record keeps
  (`projected`: the labels and the description pass's hash). A record it never projected compares its labels
  with the ones the last observation of the ticket in Linear saw. The description is never read
  from Linear: the pass writes into the description Symphony last wrote, else the one the
  record took at filing (`SymphonyElixir.TicketDescription`), and the whole text is written and kept
  on the record. That build and write hold the description's lock
  (`SymphonyElixir.DescriptionLock`), which a run's summary tool holds for its own, so neither
  writes over the other. A write Linear refuses leaves the record as it is,
  keeps what did land in `projected`, and marks the projection pending (`pending_projection`,
  `:pause`): the reconciler applies it again (`SymphonyElixir.TicketObservation.reconcile_all/3`).
  A second apply of the same record writes nothing.

  Each comment is written once, decided from the record alone: `projected.comments` keeps, by
  question id, the id Linear gave the request comment when the projector posted it and the stamp of
  the ending whose reply was written. Linear's comments are never read: a question is answered
  through Symphony, never by a reply typed in Linear. A record whose comments were never projected
  counts the questions that already ended as replied.

  A repair of a ticket whose labels drifted
  (`force: true`) compares with the labels Linear shows instead, the ones the repair just read
  (`labels:`) or else the last observation's, so a label a person added or removed by hand is put
  back as the record says.

  `project_now/2` is called by `Pauses` and `Questions` after each write that changed the record,
  and by `linear_record_walkthrough_proofs` once its proofs are recorded.

  The projector is the only writer of its two labels (`labels/0`), which
  `SymphonyElixir.MachineLabels` keeps machine-only. It owns the request comments and replies while
  the internal flag `:pause_projector` is on (`owns?/0`, default on): the request comments and
  replies `DecisionRequest`,
  `SymphonyElixir.DirectorMoves`, `linear_withdraw_human_action` and
  `SymphonyElixir.Questions.withdraw_lapsed/3` post are skipped then.
  """

  import Kernel, except: [apply: 2]

  require Logger

  alias SymphonyElixir.{DescriptionLock, IssueSummary, RunStore}
  alias SymphonyElixir.HumanActions.Request
  alias SymphonyElixir.Linear.Usage
  alias SymphonyElixir.{TicketDescription, TicketProjection, TicketSignals, TicketState, Tracker, Walkthrough}

  @blocked "Blocked"
  @question_label "Needs Decision"
  @labels [@blocked, @question_label]
  # Reasons that show no Blocked label: a question shows Needs Decision, an update's wait shows none.
  @unlabelled_kinds [:question, :build]

  @typedoc """
  What Linear should show for one question: its request comment (`Request.render_question/2`) and,
  once it ended, the stamp of how it ended (`answered:` or `withdrawn:` and when) with the reply that
  goes under the request (`Request.render_reply/1`; nil when the answer came from no person, which
  posts no reply).
  """
  @type comment :: %{
          question_id: String.t(),
          title: String.t(),
          comment: String.t(),
          stamp: String.t() | nil,
          reply: String.t() | nil
        }

  @typedoc """
  What Linear should show for a record: its machine labels, the walkthrough's proofs, a groomed
  ticket's description text (`projection`), the hash of what the description pass writes, and the
  questions' comments.
  """
  @type desired :: %{
          labels: [String.t()],
          proofs: [Walkthrough.recorded()],
          changelog: [String.t()],
          projection: String.t() | nil,
          section: String.t() | nil,
          comments: [comment()]
        }

  @typedoc """
  `tracker:` (default `SymphonyElixir.Tracker`), `store:` (default `SymphonyElixir.RunStore`),
  `force: true`, which compares with the labels Linear shows instead of what was last applied, and
  writes the section again, as a repair of a ticket whose labels drifted does, and `labels:`, the
  labels Linear shows, which the repair just read (default: the ones the last observation saw).
  """
  @type opt :: {:tracker, module()} | {:store, module()} | {:force, boolean()} | {:labels, [String.t()]}

  @doc "Whether the projector owns the labels and the request comments: the internal flag `:pause_projector`, default on."
  @spec owns?() :: boolean()
  def owns?, do: Application.get_env(:symphony_elixir, :pause_projector, true) == true

  @doc "The machine labels the projector writes."
  @spec labels() :: [String.t()]
  def labels, do: @labels

  @doc "The label a ticket with an open question shows: `Needs Decision`."
  @spec question_label() :: String.t()
  def question_label, do: @question_label

  @doc """
  What Linear should show for `record`: its labels, sorted (`Needs Decision` while a question is
  open, `Blocked` while a reason other than a question or an update's wait pauses it), the
  walkthrough proofs, the changelog lines and a groomed ticket's text among the ticket's `events`,
  with the hash of what the description pass writes (nil when there is none). Pure.
  """
  @spec desired(map(), [map()]) :: desired()
  def desired(record, events \\ []) do
    record = TicketState.normalize(record)
    reasons = (record.pause && record.pause.reasons) || []

    labels =
      [
        {@blocked, Enum.any?(reasons, &(&1.kind not in @unlabelled_kinds))},
        {@question_label, Enum.any?(record.questions, &(&1.state == :open))}
      ]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    proofs = Walkthrough.proofs_of(events)
    changelog = IssueSummary.event_entries(events)
    projection = TicketProjection.render(events)

    %{labels: labels, proofs: proofs, changelog: changelog, comments: comments(record)}
    |> Map.merge(%{projection: projection, section: hash(proofs, changelog, projection)})
  end

  # A question a request comment shows in Linear: one asked with `request: true`; one asked before
  # questions said, once its comment was projected.
  defp comments(record) do
    projected = Map.keys(projected_comments(record) || %{})

    for question <- record.questions, request?(question, projected) do
      ended = ended(question)

      %{
        question_id: question.id,
        title: question.title,
        comment: Request.render_question(question, record.phase),
        stamp: ended && elem(ended, 0),
        reply: ended && elem(ended, 1)
      }
    end
  end

  defp request?(question, known) do
    case Map.get(question, :request) do
      nil -> question.id in known
      request -> request == true
    end
  end

  # How the question ended, as a stamp, and the reply it posts: an answer a person gave posts the
  # Director's decision, a withdrawal posts its reason. nil while it is open.
  defp ended(%{state: :answered, answer: %{at: at, by: by}} = question),
    do: {"answered:" <> DateTime.to_iso8601(at), if(Map.get(by, :kind) == :person, do: Request.render_reply(question))}

  defp ended(%{state: :withdrawn, withdrawn: %{at: at}} = question), do: {"withdrawn:" <> DateTime.to_iso8601(at), Request.render_reply(question)}
  defp ended(_open), do: nil

  defp projected_comments(%{projected: %{comments: comments}}), do: comments
  defp projected_comments(_record), do: nil

  @doc """
  Whether the request comment of the question `question_id` on `ticket` is on Linear as far as the
  projector knows: posted or found by it (`projected.comments`).
  """
  @spec commented?({:ticket, String.t(), String.t()}, String.t(), [opt()]) :: boolean()
  def commented?({:ticket, _repo_key, issue_id}, question_id, opts \\ []) do
    case Keyword.get(opts, :store, RunStore).get_ticket_state(issue_id) do
      %{} = record -> Map.has_key?(projected_comments(TicketState.normalize(record)) || %{}, question_id)
      _none -> false
    end
  end

  @doc """
  Writes what `desired/1` gives for `record` and differs from what was last applied: each label to
  set or clear, and the description when its hash changed. Records what landed in `projected`; a write
  that fails marks the projection pending and is returned. Its Linear requests are audited as the
  ticket's, under the caller of the process that asked for it, else `pause_projector`.
  """
  @spec apply(map(), [opt()]) :: :ok | {:error, term()}
  def apply(record, opts \\ []) do
    record = TicketState.normalize(record)
    ticket = %{issue_id: record.issue_id, repo_key: record.repo_key}

    # A ticket whose Linear issue is not created yet has nothing to write to: nothing is written and
    # nothing remembered, so the projection once the issue exists (`SymphonyElixir.LinearCopy`)
    # writes all of it.
    if TicketState.linear_behind?(record), do: :ok, else: project_as_caller(ticket, record, opts)
  end

  defp project_as_caller(ticket, record, opts) do
    Usage.with_default_caller(:pause_projector, fn ->
      Usage.with_context(ticket, fn -> project(record, opts) end)
    end)
  end

  defp project(record, opts) do
    tracker = Keyword.get(opts, :tracker, Tracker)
    events = history(record.issue_id)
    desired = desired(record, events)
    last = last_applied(record, opts)

    {labels, label_errors} = apply_labels(tracker, record.issue_id, last.labels, desired.labels)
    store = Keyword.get(opts, :store, RunStore)
    {section, described, section_errors} = apply_section({tracker, store}, record, last.section, desired, events)
    {comments, comment_errors} = apply_comments(tracker, record.issue_id, last.comments, desired.comments)
    projected = %{labels: labels, section: section, comments: comments}
    projected = if described, do: Map.put(projected, :described, true), else: projected
    remember(record, projected, store)

    case label_errors ++ section_errors ++ comment_errors do
      [] ->
        :ok

      [reason | _rest] ->
        Logger.warning("Failed to project the pause of issue_id=#{record.issue_id}: #{inspect(reason)}")
        TicketSignals.mark_projection(record.repo_key, record.issue_id, :pause, reason)
        {:error, reason}
    end
  end

  @doc """
  Applies the projection of `ticket`'s record as the store holds it now (`apply/2`), when the
  projector owns it (`owns?/0`). A ticket with no record has nothing to project, unless a repair
  read its labels (`labels:`): a machine label on a ticket Symphony keeps no record of is cleared.
  """
  @spec project_now({:ticket, String.t(), String.t()}, [opt()]) :: :ok | {:error, term()}
  def project_now({:ticket, repo_key, issue_id}, opts \\ []) do
    if owns?() do
      case Keyword.get(opts, :store, RunStore).get_ticket_state(issue_id) do
        %{} = record -> apply(record, opts)
        nil -> repair_unrecorded(repo_key, issue_id, opts)
        {:error, _reason} = error -> error
      end
    else
      :ok
    end
  end

  # A ticket Symphony keeps no record of wants no machine label, which only a repair that read its
  # labels in Linear can clear.
  defp repair_unrecorded(repo_key, issue_id, opts) do
    if is_list(opts[:labels]), do: apply(TicketState.new(repo_key, issue_id), opts), else: :ok
  end

  # Each label that differs, set or cleared; the labels that landed, sorted, and the errors.
  defp apply_labels(tracker, issue_id, last, desired) do
    {applied, errors} = Enum.reduce(@labels, {last, []}, &apply_label(tracker, issue_id, desired, &1, &2))
    {Enum.sort(applied), Enum.reverse(errors)}
  end

  defp apply_label(tracker, id, desired, name, {applied, errors} = acc) do
    case {name in desired, name in applied} do
      {same, same} -> acc
      {true, false} -> label_write(fn -> tracker.set_machine_label(id, name) end, {applied, [name | applied]}, errors)
      {false, true} -> label_write(fn -> tracker.clear_machine_label(id, name) end, {applied, List.delete(applied, name)}, errors)
    end
  end

  # The labels as they were and as they are once the write lands.
  defp label_write(write, {applied, landed}, errors) do
    case call(write) do
      :ok -> {landed, errors}
      {:error, reason} -> {applied, [reason | errors]}
    end
  end

  # The events the description pass renders: the proofs, and the pushes and verdicts of the summary
  # block's changelog. A store that cannot be read has none.
  defp history(issue_id) do
    types = ["evidence" | IssueSummary.event_types()] ++ TicketProjection.event_types()
    issue_id |> RunStore.list_ticket_events(types: types) |> List.wrap() |> Enum.filter(&is_struct/1)
  end

  # The section's hash as it stands in Linear now, whether a groomed ticket's description was ever
  # written, and the errors.
  defp apply_section(_tracker, record, last, %{section: section}, _events) when section in [nil, last],
    do: {last, described?(record), []}

  # The base, the write and keeping what was written are one turn at the description
  # (`DescriptionLock`): a run's summary tool writes it too.
  defp apply_section(writers, record, last, desired, events) do
    DescriptionLock.locked(record.issue_id, fn -> write_section(writers, record, last, desired, events) end)
  end

  # The description is built from the record (`TicketDescription.base/1`), never read from Linear;
  # a text Symphony already wrote is not written again. A record gone or unreadable under the lock
  # writes nothing: the section stays pending and is written at the next pass.
  defp write_section({tracker, store}, record, last, desired, events) do
    issue_id = record.issue_id
    current = store.get_ticket_state(issue_id)

    with {:ok, base} <- TicketDescription.base(current),
         updated = base |> projected(desired) |> put_proofs(desired) |> IssueSummary.put_changelog(events),
         :ok <- write_description({tracker, store}, issue_id, current, updated) do
      {desired.section, described?(record) or is_binary(desired.projection), []}
    else
      {:error, reason} -> {last, described?(record), [reason]}
    end
  end

  defp write_description({tracker, store}, issue_id, current, updated) do
    if TicketDescription.written?(current, updated), do: :ok, else: send_description(tracker, store, issue_id, updated)
  end

  defp send_description(tracker, store, issue_id, updated) do
    with :ok <- call(fn -> tracker.update_issue_description(issue_id, updated) end) do
      _ = TicketDescription.remember(issue_id, updated, store)
      :ok
    end
  end

  defp described?(record), do: match?(%{projected: %{described: true}}, record)

  # A groomed ticket's description is its ask, plan and checks, above Symphony's own blocks.
  defp projected(description, %{projection: nil}), do: description
  defp projected(description, %{projection: text}), do: TicketProjection.put(description, text)

  defp put_proofs(description, %{projection: nil, proofs: proofs}), do: Walkthrough.put_proofs(description, proofs)
  defp put_proofs(description, _groomed), do: description

  # The comments to write: a request not posted yet, a reply for an ending the projector has not
  # projected. A record whose comments were never projected counts the questions that already ended
  # as projected, since their comments were written before the projector wrote them.
  defp apply_comments(tracker, issue_id, last, desired) do
    last = last || ended_as_replied(desired)

    desired
    |> Enum.filter(&to_write?(&1, Map.get(last, &1.question_id)))
    |> Enum.reduce({last, []}, &write_comment(tracker, issue_id, &1, &2))
  end

  defp ended_as_replied(desired) do
    for %{stamp: stamp} = comment <- desired, stamp != nil, into: %{} do
      {comment.question_id, %{comment: nil, reply: stamp}}
    end
  end

  defp to_write?(%{stamp: nil}, entry), do: entry == nil
  defp to_write?(%{stamp: stamp}, entry), do: entry == nil or entry.reply != stamp

  defp write_comment(tracker, issue_id, comment, {written, errors}) do
    case comment_write(tracker, issue_id, comment, Map.get(written, comment.question_id)) do
      {:ok, entry} -> {Map.put(written, comment.question_id, entry), errors}
      {:error, reason} -> {written, errors ++ [reason]}
    end
  end

  # An open question: its request, posted once, with the id Linear gave the new comment.
  defp comment_write(tracker, issue_id, %{stamp: nil} = comment, _entry) do
    with {:ok, id} <- call(fn -> tracker.create_comment_with_id(issue_id, comment.comment) end),
         do: {:ok, %{comment: id, reply: nil}}
  end

  # An ended question: its reply under the request the projector posted, unless the answer posts
  # none. A request whose id the record lacks takes the reply as a comment; a question whose request
  # the projector never posted takes none.
  defp comment_write(tracker, issue_id, %{reply: reply} = comment, %{comment: id}) when is_binary(id) and is_binary(reply),
    do: landed(fn -> tracker.create_reply(issue_id, id, reply) end, %{comment: id, reply: comment.stamp})

  defp comment_write(tracker, issue_id, %{reply: reply} = comment, %{}) when is_binary(reply),
    do: landed(fn -> tracker.create_comment(issue_id, reply) end, %{comment: nil, reply: comment.stamp})

  defp comment_write(_tracker, _issue_id, comment, entry), do: {:ok, %{comment: entry && entry.comment, reply: comment.stamp}}

  # The entry once the write landed.
  defp landed(write, entry) do
    with :ok <- call(write), do: {:ok, entry}
  end

  defp remember(%{projected: projected}, projected, _store), do: :ok

  defp remember(record, projected, store) do
    with {:error, reason} <- store.update_ticket_state(record.issue_id, %{projected: projected}) do
      Logger.warning("Failed to record the pause projection of issue_id=#{record.issue_id}: #{inspect(reason)}")
    end
  end

  defp last_applied(record, opts) do
    case {record.projected, Keyword.get(opts, :force) == true} do
      {%{} = projected, false} -> projected
      _never_projected_or_forced -> %{labels: machine_labels(Keyword.get(opts, :labels, record.labels)), section: nil, comments: projected_comments(record)}
    end
  end

  # The machine labels among the ones Linear shows.
  defp machine_labels(labels) do
    observed = MapSet.new(labels, &String.downcase/1)
    Enum.filter(@labels, &MapSet.member?(observed, String.downcase(&1)))
  end

  # The empty list stands where the Decisions entries once hashed, so a ticket that recorded no
  # decision keeps the hash it had, and its description is not written again. A ticket whose
  # decisions hashed before gets a new hash; its pass builds the same text from the description
  # Symphony last wrote, old section included, which `TicketDescription.written?/2` skips.
  # A description with no push or verdict line keeps the hash it had before the changelog was
  # projected, so no ticket's description is written again for it.
  # A groomed ticket hashes its projection in place of the proofs, which it does not write.
  defp hash([], [], nil), do: nil
  defp hash(proofs, [], nil), do: digest({[], proofs})
  defp hash(proofs, changelog, nil), do: digest({[], proofs, changelog})
  defp hash(_proofs, changelog, projection), do: digest({[], changelog, {:projection, projection}})

  defp digest(term) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  # A tracker call that raises is a write that failed.
  defp call(fun) do
    case fun.() do
      :ok -> :ok
      {:ok, _value} = ok -> ok
      {:error, _reason} = error -> error
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
