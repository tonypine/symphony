defmodule SymphonyElixir.TicketState do
  @moduledoc """
  The canonical per-ticket state machine record.

  A record holds everything the machine owns for one ticket: its current phase, the phase
  a CI Fix stay came from (so a mechanical repair can return it), the CI state of each PR head it has seen, when the phase was last written
  (`phase_at`, by a move of Symphony's or an observation that changed it) and by whom (`phase_owner`:
  `:symphony` for a move of Symphony's or the Director's, `:external` for an observation of Linear),
  and whether a move wrote that phase ahead of the tracker's answer and still waits for it (`phase_unsettled`),
  and the decisions a person recorded
  on it (`SymphonyElixir.Decisions`), which live only here, never in the description, and
  the PR and CI watcher's fact record (`pr_watch`, written by `SymphonyElixir.PrWatch.Repo`) and what
  it last read of the PR for the ticket read (`pull_request`, kept once the watch ends), and
  the sequence number of the last event in its event stream (`event_seq`, `SymphonyElixir.TicketEvents`),
  and what the read that filed the ticket found in Linear (`observe/4`): its title, description,
  team, project, labels, priority, assignee, parent (the ticket it is a sub-ticket of: the one
  place that says so, `sub_tickets/2` derives a ticket's sub-tickets from it),
  URL, creation time and the tracker's last update time (`source_updated_at`), with when it was observed and which read filed it
  (`observed_from`), and, on a record an older build kept, when a webhook said the ticket was removed
  (`removed_at`; no build writes it any more), and the projections to Linear that failed and wait for the reconciler
  (`pending_projection`, `mark_projection/4`), and when the reconciler's by-id read of a record no
  read had observed did not find the ticket, archived or deleted in Linear (`not_found_at`), so it
  does not read it again; dispatch ignores it; and the ticket's `pause` (`SymphonyElixir.Pauses`):
  why it does not move, with each reason, who set it and since when, nil when nothing pauses it;
  and the `questions` asked of a person on it (`SymphonyElixir.Questions`), open, answered or
  withdrawn, in the order they were asked; and when the backfill from its holds and decisions
  converted the record into its pause and questions (`pause_backfilled_at`,
  `SymphonyElixir.Pauses.Backfill`), so it never converts it again; and what the pause projector
  last applied to Linear from the pause and the questions (`projected`,
  `SymphonyElixir.Pauses.Projector`): the machine labels, the hash of its description pass and the
  questions' request comments and replies; and the description Symphony last wrote to the ticket in
  Linear (`shown_description`, `SymphonyElixir.TicketDescription`), which its next write starts from,
  so no write reads the description back; and the Linear comment that is the ticket's review brief
  (`review_brief`: its `comment_id`, chosen by Symphony and stored before the comment is created, and
  its `url` once Linear answered, and its `pending_body`, the text Linear could not be given yet),
  which every run of the ticket edits in place
  (`SymphonyElixir.AgentTools.Linear.write_review_brief/3`); and the ticket's place in the dispatch queue (`sort_key`, `SymphonyElixir.Dispatch.Queue`): a
  fractional sort key (`SymphonyElixir.Dispatch.SortKey`) ordering a top-level ticket in the one
  queue, and a sub-ticket among the sub-tickets of the same parent, given by
  `SymphonyElixir.RunStore` when an open ticket's record is first written (or its parent changes)
  and kept until the ticket leaves the queue (`queued?/1`) or a move rewrites it; no observation
  writes it, so a change of priority never moves it. No position number is stored;
  the tickets it depends on (`depends_on`, `SymphonyElixir.Dispatch.DependsOn`): each by its issue
  id and identifier, with what it needs of it, `:done` (merged) or `:released` (merged and in the
  running build). Only `SymphonyElixir.RunStore.add_dependency/3` and `remove_dependency/2` write
  it: no read of Linear fills, changes or clears it, and Linear's blocker links are never read (a
  record stored with the `blockers` an older build observed loads without them);
  since when the ticket holds a dispatch slot (`slot_held_since`, `SymphonyElixir.Dispatch.Slots`):
  set by the orchestrator when the ticket takes a slot and cleared when it gives the slot up, nil
  while it holds none, so a restart keeps every holder; and the number of that slot
  (`slot_number`, from 1), written and cleared with it, so a restart keeps each holder's number; and
  the issue id of the holder that lent it that slot (`slot_lent_by`), when it runs through the slot
  of a ticket that waits on it, nil otherwise, so a restart keeps the loan;
  the ticket's external references (`references`, `t:external_reference/0`): the issues that stand for it in
  another tracker, each by its system (`linear` today), that system's id, its key (`TP-1722`) and its
  URL. A ticket holds none, one or several; nothing else in the record names a tracker, so every
  call to Linear about the ticket addresses the issue by its `linear` reference's id
  (`linear_id/1`), and a key resolves to its ticket through them (`known_as?/2`). A record stored
  before references existed reads back with one `linear` reference built from its id, identifier
  and URL, and one stored with `linear_updated_at` reads it as `source_updated_at`;
  and, on a record from before the event stream existed, the `signals`, `verdicts` and `dispatches`
  it kept then (`legacy_history`), until the ledger's backfill converts them into events
  (`SymphonyElixir.TicketEvents.Backfill`) and drops them.

  The ticket's verdicts, its signals (the timeline both the machinery and agents read) and the runs
  dispatched since it last made progress, which `SymphonyElixir.DispatchLoop` counts, are views over
  its event stream (`signals/1`, `recent_signals/2`, `verdicts/1`, `dispatches/1`), never fields of
  the record: `SymphonyElixir.TicketSignals` and the orchestrator record them only as events.

  The record is persisted by `SymphonyElixir.RunStore`; this module owns its shape and the
  operations that move it. It exists so the machinery reads and writes the ticket's state in one
  place, and so the signals can be injected into run prompts (see `SymphonyElixir.PromptBuilder`).
  """

  alias SymphonyElixir.Dispatch.SortKey
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Pauses
  alias SymphonyElixir.PrDecision
  alias SymphonyElixir.PrWatch.Attempts
  alias SymphonyElixir.Questions
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixir.TicketEvents.VerdictFacts

  @max_ci_states 20
  # The dispatch-loop limits are validated to at most this many runs (`Config.Schema.Watchdog`).
  @max_dispatches 50
  # A verdict and a lifted pause reason are progress: the runs dispatched before them are no longer
  # counted as a loop (`dispatches_in/1`).
  @progress_types ["pause.reason_cleared", "pause.cleared"]
  @dispatch_types ["run.started", "run.ended", "verdict.recorded" | @progress_types]

  @typedoc """
  A verdict record binds an outcome to the head SHA it judged. `details` is what the verdict
  recorded about itself, such as a QA block's reason and the model it ran on; empty when none.
  """
  @type verdict :: %{
          kind: String.t(),
          head_sha: String.t() | nil,
          outcome: String.t(),
          recorded_at: DateTime.t() | nil,
          details: map(),
          findings: [map()],
          qa_findings: [map()]
        }

  @typedoc """
  A ticket the observed one links to (an open blocker, a sub-issue) as the read saw it: its id,
  identifier and state, each nil when the read didn't carry it.
  """
  @type link :: %{id: String.t() | nil, identifier: String.t() | nil, state: String.t() | nil}

  @typedoc """
  A ticket this one depends on, as Symphony stores it: its issue id, its identifier (for the lines
  that name it) and what this ticket needs of it, `:done` (merged) or `:released` (in the running
  build).
  """
  @type dependency :: %{issue_id: String.t(), identifier: String.t() | nil, kind: dependency_kind()}

  @typedoc "What a dependency needs of the ticket depended on: `:done` (merged) or `:released` (in the running build)."
  @type dependency_kind :: :done | :released

  @typedoc "The ticket's team as the read saw it: its key and name."
  @type team :: %{key: String.t() | nil, name: String.t() | nil}

  @typedoc "The ticket's project as the read saw it: its id, name and slug id."
  @type project :: %{id: String.t() | nil, name: String.t() | nil, slug_id: String.t() | nil}

  @typedoc """
  What a record from before the event stream existed kept in its own fields, each list newest
  first, until the ledger's backfill converts it into events (`legacy_history/1`).
  """
  @type legacy_history :: %{signals: [signal()], verdicts: [verdict()], dispatches: [dispatch()]}

  @typedoc "One signal the ticket's events record (`signals/1`)."
  @type signal :: %{name: String.t(), details: map(), at: DateTime.t()}

  @typedoc """
  One run Symphony dispatched for the ticket: its run kind, the state and PR head it started on, and
  how it ended (`outcome`, nil while it runs): the exit, and the PR head it left.
  """
  @type dispatch :: %{
          kind: String.t(),
          run_id: String.t() | nil,
          state: String.t() | nil,
          head: String.t() | nil,
          at: DateTime.t() | nil,
          outcome: %{exit: String.t(), head: String.t() | nil, at: DateTime.t() | nil} | nil
        }

  @typedoc """
  A person's grant to unlock a protected path that a run used (`SymphonyElixir.PathUnlock`): the
  grant's id, the run that first used it and when. The grant stays the ticket's: later runs use it too.
  """
  @type path_unlock :: %{id: String.t(), run_id: String.t() | nil, at: DateTime.t() | nil}

  @typedoc """
  One decision a person recorded on the ticket (`SymphonyElixir.Decisions`): the id of the request
  comment it answers (or `ruling-<comment id>`), the day, the request's title and question, the
  answer and what it means for scope, and the protected paths the picked option unlocks when it
  unlocks any (`SymphonyElixir.PathUnlock`). The list keeps the order they were recorded in, which
  numbers them `D1`, `D2`…
  """
  @type decision :: %{
          optional(:unlocks) => [String.t()],
          key: String.t(),
          date: Date.t() | String.t(),
          title: String.t(),
          question: String.t(),
          answer: String.t(),
          scope: String.t()
        }

  @typedoc "The CI state of one PR head."
  @type ci_state :: %{head_sha: String.t() | nil, status: String.t(), updated_at: DateTime.t() | nil}

  @typedoc """
  What the self-heal lane last did for this ticket: the broken component and the failure signature
  it last saw, the repo that owns the fix (the design's scope rule), the fix ticket it filed or
  reused, and how many times the flow has retried the block. It is how a recurring block is
  compared old against new (`SymphonyElixir.SelfHeal`).
  """
  @type self_heal :: %{
          component: String.t(),
          scope: String.t() | nil,
          signature: String.t(),
          fix_ticket: String.t() | nil,
          attempts: non_neg_integer(),
          at: DateTime.t() | nil
        }

  @typedoc """
  What the landing order keeps of a watched ticket: its state and head, and since when; the files
  its open PR changes; and the PR it waits for (`SymphonyElixir.LandingOrder.wait/0`), and since when.
  """
  @type landing :: %{
          state: String.t() | nil,
          head_sha: String.t() | nil,
          state_since: DateTime.t(),
          progress_at: DateTime.t(),
          files: [String.t()] | nil,
          waits_for: map() | nil,
          waits_since: DateTime.t() | nil
        }

  @typedoc "GitHub's rate limit as a read left it: requests remaining of the window's limit, and when it resets."
  @type rate_limit :: %{remaining: non_neg_integer() | nil, limit: pos_integer() | nil, reset_at: DateTime.t() | nil}

  @typedoc "The upkeep action GitHub refused on a read of the PR: its rule, kind, head, the error and when."
  @type upkeep_failure :: %{
          rule: String.t(),
          kind: atom(),
          head_sha: String.t() | nil,
          error: String.t(),
          at: DateTime.t() | nil
        }

  @typedoc """
  What the PR and CI watcher last read of the ticket's PR (`SymphonyElixir.PrWatch`): the facts
  `SymphonyElixir.PrDecision.decide/1` reads, the PR and head they were read on, how they arrived
  (`:poll` or `:webhook`) and when, when a webhook delivery last named the PR (`delivered_at`), the
  CI the last read found (`read_ci`, which a delivery's patch of `facts` leaves), the base branch it
  was read on, whether GitHub's rate limit stopped the read (with when it
  resets), the rate limit the read left, and what the landing order keeps of the ticket (its state
  and head, and since when, its files and the PR it waits for). `decision` is what the watcher
  decided on the last read (`SymphonyElixir.PrDecision`): the rule, the kind of action, its reason,
  who a wait is on and what ends it. `stay` is the phase of the current stay (the one a move of the
  watcher put the ticket in, else the one it was read in), and `applied` lists the actions done in
  that stay, per head and rule (`SymphonyElixir.PrDecision.Apply`), `attempts` the CI Fix runs counted and what
  else the watcher keeps between reads (`SymphonyElixir.PrWatch.Attempts`), `fix` what the ticket's
  CI Fix run reads (the red head's failure, the conflict), and `links` the links it added.
  `actions` lists the last five actions applied, newest first, across stays, with how the facts
  that called for each arrived, and `silent` the ticket's silence (`SymphonyElixir.PrWatch.SilentWait`),
  nil while something is under way or it waits with a reason. `protected_files` lists, for a head
  red only on a check a person clears (R18), the protected paths its PR changes, read once per
  head; nil for any other head. `head_failure` is the CI failure of a red head QA is on, or whose code is about to change (a QA
  fail, a changes verdict, a merge the plan holds), as a run's prompt
  renders it, which the rework run is told (`SymphonyElixir.PrWatch.ci_failure_for_run/2`);
  nil for any other head. `upkeep_failure` is the upkeep action GitHub refused on the last
  read (`SymphonyElixir.PrDecision.upkeep/1`: its rule, kind, head, the error and when), nil when
  the read's upkeep had none. `stale_checks_noted` names the checks of a head whose signal says
  GitHub still reads them as running though they finished, so each is recorded once per head.
  """
  @type pr_watch :: %{
          facts: PrDecision.Facts.t(),
          pr_url: String.t() | nil,
          head_sha: String.t() | nil,
          source: :poll | :webhook,
          read_at: DateTime.t() | nil,
          delivered_at: DateTime.t() | nil,
          read_ci: :pending | :green | :none | :red | :required_missing | nil,
          base_ref: String.t() | nil,
          github: :ok | {:rate_limited, DateTime.t() | nil},
          rate_limit: rate_limit() | nil,
          landing: landing() | nil,
          stay: PrDecision.Facts.phase() | nil,
          decision: map() | nil,
          applied: [map()],
          attempts: map(),
          fix: %{ci_failure: map() | nil, pr_conflict: map() | nil},
          links: [map()],
          actions: [map()],
          silent: SymphonyElixir.PrWatch.SilentWait.t() | nil,
          protected_files: %{head_sha: String.t() | nil, paths: [String.t()]} | nil,
          head_failure: map() | nil,
          upkeep_failure: upkeep_failure() | nil,
          stale_checks_noted: %{head_sha: String.t() | nil, names: [String.t()]} | nil
        }

  @typedoc "A projection to Linear a ticket has one of, named by its type alone."
  @type plain_projection :: :phase | :pause | :linear_issue | :title | :description | :review_brief

  @typedoc """
  A projection of the record to Linear whose write failed, so Linear may not show what the record
  holds: the phase a move of Symphony's wrote (`type: :phase`), a question's request comment
  (`type: :question_comment`, with the `question` id), the reply of a
  question the Director answered (`type: :question_answer`, with the `question` id and the request
  `comment` the reply goes under, nil when unknown), or the labels, comments and description the pause
  projector renders from the pause and the questions (`type: :pause`,
  `SymphonyElixir.Pauses.Projector`), or the ticket's Linear issue itself, for a ticket created in
  Symphony whose issue Linear has not created yet (`type: :linear_issue`,
  `SymphonyElixir.LinearCopy`): its Linear copy is behind (`linear_behind?/1`), or the title Symphony
  gave the ticket (`type: :title`, `SymphonyElixir.SelfHeal.Fixer.retitle/3`), or what a run wrote while
  Linear could not be reached: the summary block (`type: :description`) or the review brief
  (`type: :review_brief`, `SymphonyElixir.AgentTools.Linear`). The reconciler projects the record's truth
  again and drops the mark (`SymphonyElixir.TicketObservation.reconcile_all/3`). A mark a record
  kept from before the holds were retired, of a hold's machine label, reads as a mark of the pause,
  whose projector writes the labels now. The mark only says what to re-project and when and why it
  failed.
  """
  @type projection :: %{
          required(:type) => plain_projection() | :question_comment | :question_answer,
          optional(:question) => String.t(),
          optional(:comment) => String.t() | nil,
          required(:error) => String.t() | nil,
          required(:at) => DateTime.t() | nil
        }

  @typedoc "What a projection mark names: the phase, a question's request comment or its answer, the pause's labels and section, the Linear issue, the title, the description a run's summary tool wrote, or the review brief."
  @type projection_name ::
          plain_projection()
          | {:question_comment, String.t()}
          | {:question_answer, String.t(), String.t() | nil}

  @typedoc """
  What the pause projector last applied to Linear (`SymphonyElixir.Pauses.Projector`): the machine
  labels the ticket carries, the hash of what its description pass wrote, nil before it wrote one,
  each question's comments by its id (`projected_comment/0`), nil before it wrote any, and
  `described`, there once it wrote a groomed ticket's description
  (`SymphonyElixir.TicketProjection`).
  """
  @type projected :: %{
          required(:labels) => [String.t()],
          required(:section) => String.t() | nil,
          required(:comments) => %{String.t() => projected_comment()} | nil,
          optional(:described) => true
        }

  @typedoc """
  A question's comments the pause projector wrote or found: the id of its request comment (nil until
  it read it from Linear) and the stamp of the ending whose reply it wrote (nil while none).
  """
  @type projected_comment :: %{comment: String.t() | nil, reply: String.t() | nil}

  @typedoc """
  An external reference of the ticket: an issue that stands for it in a tracker. `system` names the
  tracker (`"linear"` today; any name is accepted, so another tracker needs no change here), `id` is
  that system's id of the issue, `key` its human key (`TP-1722`) and `url` its link.
  """
  @type external_reference :: %{system: String.t(), id: String.t() | nil, key: String.t() | nil, url: String.t() | nil}

  @typedoc """
  A ticket's record. `sub_issues` is no longer kept: it is the list a read of Linear once copied onto
  a parent's record, which only a record written by an older build still holds and only the one-time
  repair reads (`SymphonyElixir.TicketSignals.backfill_listed_parents/1`). A ticket's sub-tickets are
  the records whose `parent` names it (`sub_tickets/2`), each in the phase its own record holds.
  """
  @type t :: %{
          repo_key: String.t() | nil,
          issue_id: String.t() | nil,
          issue_identifier: String.t() | nil,
          references: [external_reference()],
          phase: String.t() | nil,
          phase_at: DateTime.t() | nil,
          phase_owner: phase_owner(),
          phase_unsettled: phase_unsettled() | nil,
          ci_fix_origin: String.t() | nil,
          ci_states: [ci_state()],
          self_heal: self_heal() | nil,
          path_unlocks: [path_unlock()],
          decisions: [decision()],
          pr_watch: pr_watch() | nil,
          pull_request: SymphonyElixir.PrWatch.Snapshot.t() | nil,
          event_seq: non_neg_integer(),
          title: String.t() | nil,
          description: String.t() | nil,
          team: team() | nil,
          project: project() | nil,
          labels: [String.t()],
          priority: integer() | nil,
          assignee: String.t() | nil,
          sub_issues: [link()],
          parent: SymphonyElixir.Connected.parent() | nil,
          url: String.t() | nil,
          created_at: DateTime.t() | nil,
          source_updated_at: DateTime.t() | nil,
          observed_at: DateTime.t() | nil,
          observed_from: observation_source() | nil,
          removed_at: DateTime.t() | nil,
          pending_projection: [projection()],
          not_found_at: DateTime.t() | nil,
          pause: Pauses.pause() | nil,
          questions: [Questions.question()],
          pause_backfilled_at: DateTime.t() | nil,
          projected: projected() | nil,
          shown_description: String.t() | nil,
          review_brief: review_brief() | nil,
          legacy_history: legacy_history() | nil,
          looked: looked(),
          sort_key: String.t() | nil,
          depends_on: [dependency()],
          slot_held_since: DateTime.t() | nil,
          slot_number: pos_integer() | nil,
          slot_lent_by: String.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @typedoc """
  The Linear comment that is the ticket's review brief; its `url` is nil until Linear answered the
  write that created it, and its `pending_body` is there while Linear could not be given that text.
  """
  @type review_brief :: %{
          required(:comment_id) => String.t(),
          required(:url) => String.t() | nil,
          optional(:pending_body) => String.t()
        }

  @typedoc """
  When each person last looked at the ticket, by the person's name (`SymphonyElixir.Marks`): a view
  mark, not history, so no ledger event records it. The control API names one person today, the
  Director.
  """
  @type looked :: %{String.t() => DateTime.t()}

  @typedoc """
  Which read of Linear an observation came from: the repo poll, a by-id read, the PR and CI
  watcher's read, or a webhook delivery; or `:filed`, a ticket an older build filed in Linear
  itself, from what it sent and the create's answer, and the QA seed's existing tickets; or
  `:created`, a ticket created in Symphony itself (`SymphonyElixir.TicketCreation`), whose Linear
  issue is created from its record afterwards.
  """
  @type observation_source :: :poll | :by_id | :watcher | :webhook | :filed | :created

  @typedoc """
  Who wrote the record's phase: `:symphony` for a move of Symphony's or the Director's (`put_phase/4`),
  `:external` for the read that filed the ticket (`observe/4`) and for a record written before
  Symphony kept the owner. No read of Linear changes a filed ticket's phase.
  """
  @type phase_owner :: :symphony | :external

  @typedoc """
  The mark of a phase a move wrote ahead of the tracker's answer (`put_phase_ahead/3`), with the phase the record held
  `before` it, which the move puts back when the tracker says the ticket never entered the target. A record that holds
  it is not settled in its phase: the move may still be put back, so nothing a ticket's end takes with it may go
  (`settled?/1`). The write that confirms the move or puts the phase back drops it
  (`SymphonyElixir.TicketSignals.settle_phase/2`, `put_phase/4`).
  """
  @type phase_unsettled :: %{before: String.t() | nil}

  @observation_sources [:poll, :by_id, :watcher, :webhook, :filed, :created]

  @queue_terminal_phases %SymphonyElixir.Config.Schema.Tracker{}.terminal_states |> MapSet.new(&String.downcase/1)

  # The observed fields a read that doesn't carry them (nil) leaves as the record has them.
  @kept_when_missing [:issue_identifier, :phase, :parent, :created_at, :source_updated_at]

  # The fields an observation of the ticket in Linear writes (`observe/4`).
  @observed_fields ~w(issue_identifier references phase title description team project labels priority assignee parent url created_at source_updated_at)a

  @linear "linear"

  # The projections to Linear a ticket has one of, named by their type alone (`t:projection/0`).
  @plain_projections [:phase, :pause, :linear_issue, :title, :description, :review_brief]

  @doc """
  A new record for `repo_key`'s `issue_id`, with any `attrs` applied. `attrs` may set `:phase`,
  `:issue_identifier` and `:ci_states`; anything else is kept.
  """
  @spec new(String.t(), String.t(), map()) :: t()
  def new(repo_key, issue_id, attrs \\ %{}) when is_binary(issue_id) do
    attrs
    |> Map.new()
    |> Map.put(:repo_key, repo_key)
    |> Map.put(:issue_id, issue_id)
    |> normalize()
  end

  @doc """
  Fills a record's defaults and normalizes its lists, so a record read from the store and a record
  built by a caller have the same shape. A non-map is treated as an empty record.
  """
  @spec normalize(map() | term()) :: t()
  def normalize(record) when is_map(record) do
    %{
      repo_key: map_string(record, :repo_key),
      issue_id: map_string(record, :issue_id),
      issue_identifier: map_string(record, :issue_identifier),
      references: normalize_references(record),
      phase: map_string(record, :phase),
      phase_at: map_datetime(record, :phase_at),
      phase_owner: phase_owner(Map.get(record, :phase_owner)),
      phase_unsettled: phase_unsettled(Map.get(record, :phase_unsettled)),
      ci_fix_origin: map_string(record, :ci_fix_origin),
      ci_states: normalize_ci_states(Map.get(record, :ci_states)),
      self_heal: normalize_self_heal(Map.get(record, :self_heal)),
      path_unlocks: normalize_path_unlocks(Map.get(record, :path_unlocks)),
      decisions: normalize_decisions(Map.get(record, :decisions)),
      pr_watch: normalize_pr_watch(Map.get(record, :pr_watch)),
      pull_request: normalize_pull_request(Map.get(record, :pull_request)),
      event_seq: normalize_event_seq(Map.get(record, :event_seq)),
      title: map_string(record, :title),
      description: text(Map.get(record, :description)),
      team: normalize_team(Map.get(record, :team)),
      project: normalize_project(Map.get(record, :project)),
      labels: string_list(Map.get(record, :labels)),
      priority: integer_or_nil(Map.get(record, :priority)),
      assignee: map_string(record, :assignee),
      sub_issues: links(Map.get(record, :sub_issues)),
      parent: normalize_parent(Map.get(record, :parent)),
      url: map_string(record, :url),
      created_at: map_datetime(record, :created_at),
      # A record stored before the field was renamed holds it as `linear_updated_at`.
      source_updated_at: map_datetime(record, :source_updated_at) || map_datetime(record, :linear_updated_at),
      observed_at: map_datetime(record, :observed_at),
      observed_from: observation_source(Map.get(record, :observed_from)),
      removed_at: map_datetime(record, :removed_at),
      pending_projection: normalize_projections(Map.get(record, :pending_projection)),
      not_found_at: map_datetime(record, :not_found_at),
      pause: Pauses.normalize(Map.get(record, :pause)),
      questions: record |> Map.get(:questions) |> Questions.normalize() |> carried_requests(Map.get(record, :holds)),
      pause_backfilled_at: map_datetime(record, :pause_backfilled_at),
      projected: normalize_projected(Map.get(record, :projected)),
      shown_description: text(Map.get(record, :shown_description)),
      review_brief: normalize_review_brief(Map.get(record, :review_brief)),
      legacy_history: carried_history(record),
      looked: normalize_looked(Map.get(record, :looked)),
      sort_key: sort_key(Map.get(record, :sort_key)),
      depends_on: normalize_dependencies(Map.get(record, :depends_on)),
      slot_held_since: map_datetime(record, :slot_held_since),
      slot_number: slot_number(Map.get(record, :slot_number)),
      slot_lent_by: Map.get(record, :slot_lent_by),
      updated_at: map_datetime(record, :updated_at)
    }
  end

  def normalize(_record) do
    %{
      repo_key: nil,
      issue_id: nil,
      issue_identifier: nil,
      references: [],
      phase: nil,
      phase_at: nil,
      phase_owner: :external,
      phase_unsettled: nil,
      ci_fix_origin: nil,
      ci_states: [],
      self_heal: nil,
      path_unlocks: [],
      decisions: [],
      pr_watch: nil,
      pull_request: nil,
      event_seq: 0,
      title: nil,
      description: nil,
      team: nil,
      project: nil,
      labels: [],
      priority: nil,
      assignee: nil,
      sub_issues: [],
      parent: nil,
      url: nil,
      created_at: nil,
      source_updated_at: nil,
      observed_at: nil,
      observed_from: nil,
      removed_at: nil,
      pending_projection: [],
      not_found_at: nil,
      pause: nil,
      questions: [],
      pause_backfilled_at: nil,
      projected: nil,
      shown_description: nil,
      review_brief: nil,
      legacy_history: nil,
      looked: %{},
      sort_key: nil,
      depends_on: [],
      slot_held_since: nil,
      slot_number: nil,
      slot_lent_by: nil,
      updated_at: nil
    }
  end

  @typedoc "A sub-ticket as its own record gives it: its id, identifier and `state` (its phase)."
  @type sub_ticket :: %{id: String.t(), identifier: String.t() | nil, state: String.t() | nil}

  # What a sub-ticket Linear removed, or no longer finds, reads as when its record's phase is not an
  # ended one already: the tracker's cancelled state, which every reader counts as ended.
  @gone_state "Canceled"

  @doc """
  Every ticket's sub-tickets among `records`, by the parent's identifier: the records whose `parent`
  names it, oldest first (by creation time, one with none last, then by identifier), each as
  `t:sub_ticket/0`. The one derivation of "which sub-tickets does a ticket have, and in which
  state": nothing about them is stored on the parent's record. A reader that holds the records
  indexes them once with this; `sub_tickets/2` answers for one ticket.

  A sub-ticket never stops being one: a record a webhook marked removed, or one Linear no longer
  finds (`not_found_at`), stays listed and counted under its parent. It is ended, whatever phase it
  last held: its `state` is that phase when it is one of the tracker's default terminal states
  (a ticket removed after it was Done stays Done), else `Canceled`, so no reader that asks whether
  a sub-ticket is still open waits on it. That is decided here and nowhere else.
  """
  @spec sub_tickets_by_parent([map()]) :: %{String.t() => [sub_ticket()]}
  def sub_tickets_by_parent(records) when is_list(records) do
    records
    |> sub_ticket_records()
    |> Map.new(fn {parent, children} -> {parent, Enum.map(children, &sub_ticket/1)} end)
  end

  @doc """
  The sub-tickets of the ticket `identifier` among `records`, as `sub_tickets_by_parent/1` gives them
  for it, from one pass over the records; none for nil.
  """
  @spec sub_tickets([map()], String.t() | nil) :: [sub_ticket()]
  def sub_tickets(records, identifier) when is_list(records) and is_binary(identifier) do
    records
    |> Enum.filter(&(sub_ticket_record?(&1) and &1.parent.identifier == identifier))
    |> Enum.sort_by(&created_order/1)
    |> Enum.map(&sub_ticket/1)
  end

  def sub_tickets(records, _identifier) when is_list(records), do: []

  @doc """
  The records under each parent, by the parent's identifier, in the order of
  `sub_tickets_by_parent/1`. The record of a sub-ticket Linear removed or no longer finds is given
  with the ended state `sub_tickets_by_parent/1` gives it as its `phase`, so a view built from the
  records counts it as ended too.
  """
  @spec sub_ticket_records([map()]) :: %{String.t() => [map()]}
  def sub_ticket_records(records) when is_list(records) do
    records
    |> Enum.filter(&sub_ticket_record?/1)
    |> Enum.sort_by(&created_order/1)
    |> Enum.group_by(&Map.get(&1, :parent).identifier, &ended_when_gone/1)
  end

  defp sub_ticket_record?(%{issue_id: id, parent: %{identifier: parent}}) when is_binary(id) and is_binary(parent), do: true
  defp sub_ticket_record?(_record), do: false

  defp sub_ticket(record), do: %{id: record.issue_id, identifier: Map.get(record, :issue_identifier), state: sub_ticket_state(record)}

  defp ended_when_gone(record) do
    state = sub_ticket_state(record)
    if state == Map.get(record, :phase), do: record, else: Map.put(record, :phase, state)
  end

  defp sub_ticket_state(record) do
    phase = Map.get(record, :phase)

    cond do
      is_nil(Map.get(record, :removed_at)) and is_nil(Map.get(record, :not_found_at)) -> phase
      is_binary(phase) and MapSet.member?(@queue_terminal_phases, phase |> String.trim() |> String.downcase()) -> phase
      true -> @gone_state
    end
  end

  defp created_order(record) do
    case map_datetime(record, :created_at) do
      nil -> {true, nil, Map.get(record, :issue_identifier)}
      at -> {false, DateTime.to_unix(at, :microsecond), Map.get(record, :issue_identifier)}
    end
  end

  @doc """
  Files the ticket from what Linear says of it (`issue`, a `SymphonyElixir.Linear.Issue`), the read
  that first observes it: its state as the `phase` (unless the record already holds one, which a move
  of Symphony's wrote before the ticket was filed), identifier, title, description, team, project,
  labels, priority, assignee, parent, URL, `created_at` and `updated_at` as
  `source_updated_at` (a record whose own id is not the issue's and that holds an identifier keeps
  that identifier: a Symphony-issued one is never replaced by Linear's key), its `linear`
  reference (the issue's id, identifier and URL, replacing the one
  the record held and keeping any other system's), with `observed_at` and `updated_at` set to `observed_at` and `observed_from`
  to the read's `source` (`t:observation_source/0`); `phase_at` too when the phase changed, and
  `phase_owner` to `:external`, as Linear wrote it.

  A missing state, parent, `created_at` or `updated_at` never overwrites the record's value: a
  missing fact is missing information. Once filed, a ticket's record changes through Symphony only:
  `SymphonyElixir.TicketObservation` never observes a filed ticket again. Writing the record never
  records a ledger event.
  """
  @spec observe(t(), Issue.t(), DateTime.t(), observation_source() | nil) :: t()
  def observe(record, %Issue{} = issue, %DateTime{} = observed_at, source \\ nil) do
    record = normalize(record)
    stamps = %{observed_at: observed_at, observed_from: observation_source(source), updated_at: observed_at}
    issue = if record.phase, do: %{issue | state: nil}, else: issue

    record
    |> Map.merge(observed_fields(issue) |> keep_own_identifier(record, issue))
    |> Map.put(:references, put_reference(record.references, linear_reference(issue)))
    |> normalize()
    |> Map.merge(stamps)
    |> stamp_phase_change(record.phase, observed_at)
  end

  @doc """
  The fields `observe/4` writes, with `phase_at`, `phase_owner`, `observed_at`, `observed_from` and
  `updated_at`, as an update of the stored record.
  """
  @spec observation(t()) :: map()
  def observation(record),
    do: record |> normalize() |> Map.take(@observed_fields ++ [:phase_at, :phase_owner, :observed_at, :observed_from, :updated_at])

  @doc """
  Marks a projection of the record to Linear as failed (`t:projection/0`): `projection` is `:phase`,
  `:pause`, `:title`, `:description`, `:review_brief`, `{:question_comment, question_id}` or `{:question_answer, question_id, comment_id}`, and `error` what Linear said. A mark of the same projection is replaced,
  so a record keeps one per projection, the latest.
  """
  @spec mark_projection(t(), projection_name(), term(), DateTime.t()) :: t()
  def mark_projection(record, projection, error, %DateTime{} = at \\ DateTime.utc_now()) do
    record = normalize(record)
    mark = Map.merge(projection_key(projection), %{error: error_text(error), at: at})
    %{record | pending_projection: [mark | Enum.reject(record.pending_projection, &(projection_of(&1) == projection))]}
  end

  @doc """
  Drops `mark` (`mark_projection/4`) once it was projected again: the mark of the same projection
  marked at the same time, so a newer mark of that projection, written while the reconciler wrote
  the older one, stays.
  """
  @spec clear_projection(t(), projection()) :: t()
  def clear_projection(record, mark) do
    record = normalize(record)
    %{record | pending_projection: Enum.reject(record.pending_projection, &same_mark?(&1, mark))}
  end

  @doc "The projection a mark names: `:phase`, `:pause`, `:linear_issue`, `:title`, `:description`, `:review_brief`, `{:question_comment, question_id}` or `{:question_answer, question_id, comment_id}`."
  @spec projection_of(projection()) :: projection_name()
  def projection_of(%{type: :question_comment, question: id}), do: {:question_comment, id}
  def projection_of(%{type: :question_answer, question: id} = mark), do: {:question_answer, id, Map.get(mark, :comment)}
  def projection_of(%{type: type}) when type in @plain_projections, do: type

  @doc """
  Whether the ticket's Linear copy is behind: it was created in Symphony and its Linear issue is not
  created yet (a `:linear_issue` mark, `SymphonyElixir.LinearCopy`). Its `linear` reference then
  holds the id Symphony chose for the issue and no key: incoming Linear data about that id finds
  the ticket, and no write to Linear is made about it (`SymphonyElixir.TicketRecord.linear_id/2`).
  """
  @spec linear_behind?(t() | map()) :: boolean()
  def linear_behind?(record), do: record |> normalize() |> Map.fetch!(:pending_projection) |> Enum.any?(&(&1.type == :linear_issue))

  defp same_mark?(mark, other), do: projection_of(mark) == projection_of(other) and mark.at == Map.get(other, :at)

  defp projection_key(type) when type in @plain_projections, do: %{type: type}
  defp projection_key({:question_comment, id}) when is_binary(id), do: %{type: :question_comment, question: id}

  defp projection_key({:question_answer, id, comment}) when is_binary(id) and (is_binary(comment) or is_nil(comment)),
    do: %{type: :question_answer, question: id, comment: comment}

  defp error_text(nil), do: nil
  defp error_text(error) when is_binary(error), do: error
  defp error_text(error), do: inspect(error)

  defp normalize_projections(marks) when is_list(marks), do: Enum.flat_map(marks, &normalize_projection/1)
  defp normalize_projections(_marks), do: []

  defp normalize_projection(%{} = mark) do
    stamps = %{error: map_string(mark, :error), at: map_datetime(mark, :at)}

    # A hold's label, which the pause projector writes since the holds were retired, is the pause's.
    case Map.get(mark, :type) do
      :hold_label -> [Map.merge(%{type: :pause}, stamps)]
      type when type in @plain_projections -> [Map.merge(%{type: type}, stamps)]
      :question_comment -> question_mark(Map.get(mark, :question), stamps)
      :question_answer -> answer_mark(Map.get(mark, :question), map_string(mark, :comment), stamps)
      _unknown -> []
    end
  end

  defp normalize_projection(_mark), do: []

  defp normalize_projected(%{} = projected) do
    normalized = %{
      labels: projected |> Map.get(:labels) |> string_list() |> Enum.sort(),
      section: map_string(projected, :section),
      comments: projected_comments(Map.get(projected, :comments))
    }

    if Map.get(projected, :described) == true, do: Map.put(normalized, :described, true), else: normalized
  end

  defp normalize_projected(_projected), do: nil

  # Each question's projected comments by its id: the request comment's id (nil until the projector
  # read it) and the stamp of the ending whose reply it wrote. nil before the projector wrote any.
  defp projected_comments(%{} = comments) do
    for {id, %{} = entry} <- comments, is_binary(id), into: %{} do
      {id, %{comment: map_string(entry, :comment), reply: map_string(entry, :reply)}}
    end
  end

  defp projected_comments(_comments), do: nil

  defp question_mark(id, stamps) when is_binary(id), do: [Map.merge(%{type: :question_comment, question: id}, stamps)]
  defp question_mark(_id, _stamps), do: []

  defp answer_mark(id, comment, stamps) when is_binary(id), do: [Map.merge(%{type: :question_answer, question: id, comment: comment}, stamps)]
  defp answer_mark(_id, _comment, _stamps), do: []

  defp observation_source(source) when source in @observation_sources, do: source
  defp observation_source(_source), do: nil

  defp stamp_phase_change(%{phase: phase} = observed, phase, _observed_at), do: observed
  defp stamp_phase_change(observed, _phase, observed_at), do: %{observed | phase_at: observed_at, phase_owner: :external}

  defp phase_owner(owner) when owner in [:symphony, "symphony"], do: :symphony
  defp phase_owner(_owner), do: :external

  defp phase_unsettled(%{} = mark), do: %{before: map_string(mark, :before)}
  defp phase_unsettled(_none), do: nil

  defp observed_fields(issue) do
    [
      issue_identifier: issue.identifier,
      phase: issue.state,
      title: issue.title,
      description: issue.description,
      team: issue.team,
      project: issue.project,
      labels: issue.labels,
      priority: issue.priority,
      assignee: issue.assignee_id,
      parent: issue.parent,
      url: issue.url,
      created_at: issue.created_at,
      source_updated_at: issue.updated_at
    ]
    |> Enum.reject(fn {field, value} -> is_nil(value) and field in @kept_when_missing end)
    |> Map.new()
  end

  # A ticket whose id is its own, not the issue's (a Symphony-issued one, or one found through its
  # `linear` reference), keeps the identifier it holds: Linear's key is its reference's only.
  defp keep_own_identifier(fields, %{issue_id: issue_id, issue_identifier: identifier}, %Issue{id: linear_id})
       when is_binary(identifier) and issue_id != linear_id,
       do: Map.delete(fields, :issue_identifier)

  defp keep_own_identifier(fields, _record, _issue), do: fields

  defp linear_reference(%Issue{} = issue), do: %{system: @linear, id: issue.id, key: issue.identifier, url: issue.url}

  @doc """
  The record's references of `system` (`"linear"`, say), in the order it holds them; empty when it
  holds none.
  """
  @spec references(t() | map(), String.t()) :: [external_reference()]
  def references(record, system) when is_binary(system), do: record |> normalize() |> Map.fetch!(:references) |> Enum.filter(&(&1.system == system))

  @doc "The record's first reference of `system`, or nil when it holds none."
  @spec reference(t() | map(), String.t()) :: external_reference() | nil
  def reference(record, system) when is_binary(system), do: record |> references(system) |> List.first()

  @doc """
  The id of the Linear issue that stands for the ticket: its `linear` reference's id, nil when it
  holds no `linear` reference. Every call to Linear about a ticket addresses the issue by it, never
  by the ticket's own id.
  """
  @spec linear_id(t() | map()) :: String.t() | nil
  def linear_id(record) do
    case reference(record, @linear) do
      %{id: id} -> id
      nil -> nil
    end
  end

  @doc """
  Whether `key` names the ticket: its own identifier or the key of one of its external references
  (`TP-1722`), compared as given.
  """
  @spec known_as?(t() | map(), String.t()) :: boolean()
  def known_as?(record, key) when is_binary(key) do
    record = normalize(record)
    record.issue_identifier == key or Enum.any?(record.references, &(&1.key == key))
  end

  def known_as?(_record, _key), do: false

  @doc """
  The ids and keys of the issues that stand for a ticket other than themselves: every id and key of
  each record's external references that differs from that record's own id and identifier (a
  Symphony ticket's Linear issue, `TP-1745` and its id, for SY-9). Such an issue is that ticket, never
  a ticket of its own (`external_relation?/2`).
  """
  @spec external_relations([t() | map()]) :: MapSet.t(String.t())
  def external_relations(records) when is_list(records) do
    for record <- Enum.map(records, &normalize/1),
        %{id: id, key: key} <- record.references,
        value <- [id, key],
        is_binary(value) and value not in [record.issue_id, record.issue_identifier],
        into: MapSet.new(),
        do: value
  end

  @doc """
  Whether the record is the external relation of another ticket (`external_relations/1`): its id or
  identifier is the id or key another ticket's reference names. A record stored for a Symphony
  ticket's Linear issue (filed by an earlier read) is that ticket's, and is neither listed nor
  dispatched as a ticket of its own.
  """
  @spec external_relation?(t() | map(), MapSet.t(String.t())) :: boolean()
  def external_relation?(record, %MapSet{} = relations) do
    %{issue_id: id, issue_identifier: identifier} = normalize(record)
    Enum.any?([id, identifier], &(is_binary(&1) and MapSet.member?(relations, &1)))
  end

  @doc """
  The records that are tickets of their own: `records` without those that are another ticket's
  external relation (`external_relation?/2`), in their order and as given.
  """
  @spec drop_external_relations([t() | map()]) :: [t() | map()]
  def drop_external_relations(records) when is_list(records) do
    relations = external_relations(records)
    Enum.reject(records, &external_relation?(&1, relations))
  end

  # Replaces the references of `reference`'s system with it, in the place of the first, keeping the
  # other systems' references.
  defp put_reference(references, %{system: system} = reference) do
    {before, rest} = Enum.split_while(references, &(&1.system != system))
    before ++ [reference | Enum.reject(rest, &(&1.system == system))]
  end

  # A record stored before references existed (no `references` key) holds one `linear` reference,
  # built from its id, identifier and URL, which were Linear's. A record that holds a list keeps it.
  defp normalize_references(record) do
    case Map.get(record, :references) do
      references when is_list(references) -> Enum.flat_map(references, &normalize_reference/1)
      _missing -> derived_references(record)
    end
  end

  defp derived_references(record) do
    case map_string(record, :issue_id) do
      nil -> []
      id -> [%{system: @linear, id: id, key: map_string(record, :issue_identifier), url: map_string(record, :url)}]
    end
  end

  defp normalize_reference(%{} = reference) do
    case map_string(reference, :system) do
      nil ->
        []

      system ->
        [
          %{
            system: system,
            id: map_string(reference, :id),
            key: map_string(reference, :key),
            url: map_string(reference, :url)
          }
        ]
    end
  end

  defp normalize_reference(_reference), do: []

  defp normalize_team(%{} = team), do: %{key: map_string(team, :key), name: map_string(team, :name)}
  defp normalize_team(_team), do: nil

  defp normalize_project(%{} = project), do: %{id: map_string(project, :id), name: map_string(project, :name), slug_id: map_string(project, :slug_id)}
  defp normalize_project(_project), do: nil

  # A description is kept as the read gave it, not trimmed, so the rebuilt issue's equals the read's.
  defp text(value) when is_binary(value), do: value
  defp text(_value), do: nil

  defp normalize_review_brief(%{comment_id: comment_id} = brief) when is_binary(comment_id) do
    pending = with body when is_binary(body) <- Map.get(brief, :pending_body), do: %{pending_body: body}
    Map.merge(%{comment_id: comment_id, url: map_string(brief, :url)}, pending || %{})
  end

  defp normalize_review_brief(_none), do: nil

  # A record read before links kept their id and state holds the blocker's identifier alone.
  defp links(links) when is_list(links), do: Enum.flat_map(links, &link/1)
  defp links(_links), do: []

  defp link(identifier) when is_binary(identifier), do: link(%{identifier: identifier})

  defp link(%{} = link) do
    case {map_string(link, :id), map_string(link, :identifier)} do
      {nil, nil} -> []
      {id, identifier} -> [%{id: id, identifier: identifier, state: map_string(link, :state)}]
    end
  end

  defp link(_link), do: []

  defp normalize_parent(%{identifier: identifier} = parent) when is_binary(identifier) do
    %{
      identifier: identifier,
      title: map_string(parent, :title),
      done: count(Map.get(parent, :done)),
      total: count(Map.get(parent, :total)),
      children: children(Map.get(parent, :children))
    }
  end

  defp normalize_parent(_parent), do: nil

  # Each child's state type, nil when Linear gave none.
  defp children(children) when is_list(children), do: Enum.map(children, &normalize_string/1)
  defp children(_children), do: []

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_value), do: 0

  @doc """
  Marks the grants in `ids` that no run used yet as used by `run_id`, and returns them with the
  record: the run that first used each grant. A grant stays the ticket's (`SymphonyElixir.PathUnlock`).
  """
  @spec claim_path_unlocks(t(), [String.t()], String.t() | nil, DateTime.t()) :: {t(), [String.t()]}
  def claim_path_unlocks(record, ids, run_id, at \\ DateTime.utc_now()) when is_list(ids) do
    record = normalize(record)
    used = MapSet.new(record.path_unlocks, & &1.id)
    claimed = ids |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.reject(&MapSet.member?(used, &1))

    case claimed do
      [] ->
        {record, []}

      claimed ->
        unlocks = Enum.map(claimed, &%{id: &1, run_id: normalize_string(run_id), at: at})
        {%{record | path_unlocks: record.path_unlocks ++ unlocks, updated_at: at}, claimed}
    end
  end

  @doc """
  Appends the `entries` whose key the record does not hold yet to its decisions, each once, and
  returns the record with its whole list. A record nothing is added to is returned as it was.
  """
  @spec put_decisions(t(), [map()], DateTime.t()) :: t()
  def put_decisions(record, entries, at \\ DateTime.utc_now()) when is_list(entries) do
    record = normalize(record)
    base = record.decisions
    keys = MapSet.new(base, & &1.key)
    added = entries |> normalize_decisions() |> Enum.reject(&MapSet.member?(keys, &1.key))

    case base ++ added do
      same when same == record.decisions -> record
      decisions -> %{record | decisions: decisions, updated_at: at}
    end
  end

  @doc "The decisions recorded on the ticket, in the order they were recorded."
  @spec decisions(t()) :: [decision()]
  def decisions(record), do: record |> normalize() |> Map.fetch!(:decisions)

  @doc """
  Sets the watcher's fact record (`t:pr_watch/0`); nil clears it, as when the ticket leaves the
  watched phases. A record whose `facts` is not a `PrDecision.Facts` struct reads as nil. A record
  carrying `pull_request` (`SymphonyElixir.PrWatch.Snapshot`) leaves it on the ticket's record, where
  it outlives the watch: a merged ticket still reads its PR.
  """
  @spec put_pr_watch(t(), map() | nil, DateTime.t()) :: t()
  def put_pr_watch(record, pr_watch, at \\ DateTime.utc_now()) do
    record
    |> normalize()
    |> Map.put(:pr_watch, normalize_pr_watch(pr_watch))
    |> keep_pull_request(pr_watch)
    |> Map.put(:updated_at, at)
  end

  @doc "The watcher's fact record, or nil when the ticket is not watched."
  @spec pr_watch(t()) :: pr_watch() | nil
  def pr_watch(record), do: record |> normalize() |> Map.fetch!(:pr_watch)

  @doc """
  Sets the ticket's pause (`SymphonyElixir.Pauses`, its only writer); nil, or a pause with no reason
  left, clears it. A reason that lifts is progress — a person unblocked it, answered its question,
  or what it waited on landed — which its `pause.reason_cleared` or `pause.cleared` event records
  (`dispatches/1`).
  """
  @spec put_pause(t(), map() | nil, DateTime.t()) :: t()
  def put_pause(record, pause, at \\ DateTime.utc_now()) do
    record
    |> normalize()
    |> Map.put(:pause, Pauses.normalize(pause))
    |> Map.put(:updated_at, at)
  end

  @doc "The reasons the ticket is paused for, in the order they were set; empty when it is not paused."
  @spec pause_reasons(t()) :: [Pauses.reason()]
  def pause_reasons(record) do
    case record |> normalize() |> Map.fetch!(:pause) do
      %{reasons: reasons} -> reasons
      nil -> []
    end
  end

  @doc """
  Puts `question` on the ticket (`SymphonyElixir.Questions`, its only writer): it replaces the one
  with its id, else it is added after the others. A malformed question changes nothing.
  """
  @spec put_question(t(), map()) :: t()
  def put_question(record, question) do
    record = normalize(record)

    case Questions.normalize([question]) do
      [question] -> %{record | questions: replace_question(record.questions, question)}
      [] -> record
    end
  end

  defp replace_question(questions, %{id: id} = question) do
    if Enum.any?(questions, &(&1.id == id)),
      do: Enum.map(questions, &if(&1.id == id, do: question, else: &1)),
      else: questions ++ [question]
  end

  @doc "The questions on the ticket still waiting for an answer, in the order they were asked."
  @spec open_questions(t()) :: [Questions.question()]
  def open_questions(record), do: record |> normalize() |> Map.fetch!(:questions) |> Enum.filter(&(&1.state == :open))

  @doc """
  Sets the record's phase, the state the machine believes the ticket is in, when it was written
  (`phase_at`) and who wrote it (`phase_owner`, `t:phase_owner/0`): `:symphony` by default, for a move
  of Symphony's or the Director's; `:external` for a phase taken from Linear.
  """
  @spec put_phase(t(), String.t() | nil, DateTime.t(), phase_owner()) :: t()
  def put_phase(record, phase, at \\ DateTime.utc_now(), owner \\ :symphony) when owner in [:symphony, :external] do
    record
    |> normalize()
    |> Map.put(:phase, normalize_string(phase))
    |> Map.put(:phase_at, at)
    |> Map.put(:phase_owner, owner)
    |> Map.put(:phase_unsettled, nil)
    |> Map.put(:updated_at, at)
  end

  @doc """
  `put_phase/4` for a move of Symphony's that writes its target before the tracker is asked and may put the phase back:
  the record takes `phase` and is marked not settled in it (`t:phase_unsettled/0`), with the phase it held before. A
  record already not settled keeps the phase its first unsettled move started from.
  """
  @spec put_phase_ahead(t() | map(), String.t() | nil, DateTime.t()) :: t()
  def put_phase_ahead(record, phase, at \\ DateTime.utc_now()) do
    record = normalize(record)
    record |> put_phase(phase, at) |> Map.put(:phase_unsettled, record.phase_unsettled || %{before: record.phase})
  end

  @doc """
  Whether the record's phase is settled: no move that wrote it ahead of the tracker's answer still waits for that answer
  (`t:phase_unsettled/0`). Only a settled phase says where the ticket is for good.
  """
  @spec settled?(t() | map()) :: boolean()
  def settled?(record), do: record |> normalize() |> Map.fetch!(:phase_unsettled) |> is_nil()

  @doc """
  Sets the ticket's place in the dispatch queue (`sort_key`): a fractional sort key, or nil when
  the ticket is out of the queue. `SymphonyElixir.RunStore` gives it; nothing else should.
  """
  @spec put_sort_key(t() | map(), String.t() | nil) :: t()
  def put_sort_key(record, key) when is_nil(key) or is_binary(key) do
    record |> normalize() |> Map.put(:sort_key, sort_key(key))
  end

  @doc """
  Sets the tickets the ticket depends on (`depends_on`, `t:dependency/0`), one entry per ticket
  depended on: a later entry for the same ticket replaces the earlier one. `SymphonyElixir.RunStore`
  writes it; nothing else should.
  """
  @spec put_dependencies(t() | map(), [dependency()]) :: t()
  def put_dependencies(record, dependencies) when is_list(dependencies) do
    record |> normalize() |> Map.put(:depends_on, normalize_dependencies(dependencies))
  end

  @doc """
  Whether the ticket's record belongs in the dispatch queue: Symphony knows its identifier and phase,
  no webhook said it was removed, the by-id read found it, and its phase is not one of the terminal
  states (the tracker's default ones, `SymphonyElixir.Config.Schema.Tracker`: a write cannot read
  each repository's settings). A record that is not queued holds no sort key; one that is gets one.
  """
  @spec queued?(t() | map()) :: boolean()
  def queued?(record) do
    %{issue_identifier: identifier, phase: phase, removed_at: removed_at, not_found_at: not_found_at} =
      normalize(record)

    is_binary(identifier) and is_binary(phase) and is_nil(removed_at) and is_nil(not_found_at) and
      not MapSet.member?(@queue_terminal_phases, phase |> String.trim() |> String.downcase())
  end

  @doc """
  Records the phase a CI Fix ticket came from, so a mechanical repair can return it there. The
  origin is recorded when the ticket enters the CI Fix state (see `SymphonyElixir.CiFix`); a `nil`
  clears it.
  """
  @spec put_ci_fix_origin(t(), String.t() | nil, DateTime.t()) :: t()
  def put_ci_fix_origin(record, origin, at \\ DateTime.utc_now()) do
    record
    |> normalize()
    |> Map.put(:ci_fix_origin, normalize_string(origin))
    |> Map.put(:updated_at, at)
  end

  @doc "The phase the ticket's current CI Fix stay came from, or nil."
  @spec ci_fix_origin(t()) :: String.t() | nil
  def ci_fix_origin(record), do: record |> normalize() |> Map.fetch!(:ci_fix_origin)

  @doc """
  Records what the self-heal lane last did for the ticket: the broken component, the repo that owns
  the fix, the failure signature, the fix ticket it filed or reused and the retry count. A record
  with no `:component` clears it, which is how a healed ticket forgets the block.
  """
  @spec put_self_heal(t(), map(), DateTime.t()) :: t()
  def put_self_heal(record, attrs, at \\ DateTime.utc_now()) do
    record
    |> normalize()
    |> Map.put(:self_heal, self_heal_from(attrs, at))
    |> Map.put(:updated_at, at)
  end

  @doc "The ticket's self-heal bookkeeping, or nil when it has none."
  @spec self_heal(t()) :: self_heal() | nil
  def self_heal(record), do: record |> normalize() |> Map.fetch!(:self_heal)

  @doc """
  Drops the stale fix-ticket pointer from the ticket's self-heal bookkeeping, keeping the broken
  component, the failure signature and the retry count. The fix ticket a hold waited on has gone
  terminal, so it no longer owns the component; the signature stays so a block that recurs after the
  repair landed is compared against the failure the repair was for rather than judged as a first
  one. A record with no bookkeeping is unchanged.
  """
  @spec clear_fix_ticket(t(), DateTime.t()) :: t()
  def clear_fix_ticket(record, at \\ DateTime.utc_now()) do
    record
    |> normalize()
    |> Map.update!(:self_heal, &drop_fix_ticket/1)
    |> Map.put(:updated_at, at)
  end

  @doc "Upserts the CI state (`running` / `green` / `red`) of one PR head, newest first."
  @spec record_ci_state(t(), String.t() | nil, String.t(), DateTime.t()) :: t()
  def record_ci_state(record, head_sha, status, at \\ DateTime.utc_now()) do
    head_sha = normalize_string(head_sha)
    state = %{head_sha: head_sha, status: normalize_string(status) || "", updated_at: at}

    record
    |> normalize()
    |> Map.update!(:ci_states, fn states ->
      [state | Enum.reject(states, &(&1.head_sha == head_sha))] |> Enum.take(@max_ci_states)
    end)
    |> Map.put(:updated_at, at)
  end

  @doc """
  Upserts the CI state of one PR head with last-write-wins ordering: a write whose `at` is older
  than the entry the record already holds for that head is dropped (`:stale`), so a slow webhook
  delivery can't overwrite a newer poll. A write that repeats the held status is `:unchanged`; any
  other accepted write is `:changed`, which is what projects the ticket's CI label. `at` is the
  check's completion time (or the observation time when the read carries none).
  """
  @spec put_ci_state(t(), String.t() | nil, String.t(), DateTime.t()) ::
          {t(), :changed | :unchanged | :stale}
  def put_ci_state(record, head_sha, status, at) when is_struct(at, DateTime) do
    record = normalize(record)
    head_sha = normalize_string(head_sha)
    status = normalize_string(status) || ""

    case ci_state(record, head_sha) do
      %{updated_at: %DateTime{} = existing_at} = existing ->
        cond do
          DateTime.compare(at, existing_at) == :lt -> {record, :stale}
          existing.status == status -> {record, :unchanged}
          true -> {record_ci_state(record, head_sha, status, at), :changed}
        end

      _none ->
        {record_ci_state(record, head_sha, status, at), :changed}
    end
  end

  @doc """
  The ticket's current (newest) CI state, or nil before any was recorded. Entries are kept
  newest-first, so this is the state of the head the ticket is on now.
  """
  @spec current_ci_state(t()) :: ci_state() | nil
  def current_ci_state(record) do
    record |> normalize() |> Map.fetch!(:ci_states) |> List.first()
  end

  @doc "The record's CI state for `head_sha`, or nil."
  @spec ci_state(t(), String.t() | nil) :: ci_state() | nil
  def ci_state(record, head_sha) do
    head_sha = normalize_string(head_sha)

    record
    |> normalize()
    |> Map.fetch!(:ci_states)
    |> Enum.find(&(&1.head_sha == head_sha))
  end

  @doc """
  The ticket's signals, newest first, read from its event stream (`signals_in/1`). A record whose
  events can't be read has none.
  """
  @spec signals(map()) :: [signal()]
  def signals(record), do: record |> events([]) |> signals_in()

  @doc "The newest `limit` signals (`signals/1`), newest first, for prompt injection."
  @spec recent_signals(map(), non_neg_integer()) :: [signal()]
  def recent_signals(record, limit \\ 10) when is_integer(limit) and limit >= 0, do: record |> signals() |> Enum.take(limit)

  @doc """
  The signals `events` (oldest first) record, newest first: each event the machine or a person
  wrote whose payload names a `signal`, with the details it was recorded with (`signal_details`)
  and the event's time. An event recorded before signals carried their details reads them from its
  payload: its own fields, and the move a handoff's `phase.entered` was.
  """
  @spec signals_in([Event.t()]) :: [signal()]
  def signals_in(events) when is_list(events) do
    events
    |> Enum.flat_map(&signal_in/1)
    |> Enum.reverse()
  end

  @doc """
  The ticket's verdicts, newest first, read from its event stream (`verdicts_in/1`). A record whose
  events can't be read has none.
  """
  @spec verdicts(map()) :: [verdict()]
  def verdicts(record), do: record |> events(types: ["verdict.recorded"]) |> verdicts_in()

  @doc "Whether the newest QA verdict on `head` is a `fail`: its findings are the next run's to answer."
  @spec qa_failed?(map(), String.t() | nil) :: boolean()
  def qa_failed?(record, head) do
    is_binary(head) and match?(%{outcome: "fail"}, record |> verdicts() |> Enum.find(&(&1.kind == "qa" and &1.head_sha == head)))
  end

  @doc """
  The verdicts `events` (oldest first) record, newest first: each machine `verdict.recorded` of a
  verdict (`SymphonyElixir.TicketSignals.record_verdict/7`), bound to the head it judged, with the
  details it carries (none for one recorded before verdicts carried them), and the findings it
  carries in the typed shape (`SymphonyElixir.TicketEvents.VerdictFacts`): a code review's
  `findings` (read from `details` for a verdict stored before they were typed) and QA's
  `qa_findings`. A `verdict.recorded` a
  signal records (`fix verdict`, or a `plan verdict` recorded before plans were groomed) is that signal's (`signals_in/1`), not a
  verdict here.
  """
  @spec verdicts_in([Event.t()]) :: [verdict()]
  def verdicts_in(events) when is_list(events) do
    events
    |> Enum.filter(&verdict_event?/1)
    |> Enum.map(fn %Event{payload: payload, at: at} ->
      %{
        kind: map_string(payload, :kind) || "",
        head_sha: map_string(payload, :head),
        outcome: map_string(payload, :outcome) || "",
        recorded_at: at,
        details: map_or_empty(Map.get(payload, :details)),
        findings: VerdictFacts.findings(payload),
        qa_findings: VerdictFacts.qa_findings(payload)
      }
    end)
    |> Enum.reverse()
  end

  @doc """
  The events of `events` (oldest first) after the newest `run.ended` of a coding run (a kind a host
  runs, `SymphonyElixir.RunKind.host_kinds/0`: implementation, rework, CI Fix, Review Feedback),
  oldest first: what happened to the ticket's current change, whatever head the pull request
  moved to since (a merge of the base branch is no change of its own). All of `events` when no such
  run ended.
  """
  @spec events_since_coding_run_in([Event.t()]) :: [Event.t()]
  def events_since_coding_run_in(events) when is_list(events) do
    events
    |> Enum.reverse()
    |> Enum.take_while(&(not coding_run_ended?(&1)))
    |> Enum.reverse()
  end

  @doc """
  The `qa` verdicts on the ticket's current change that reached no result (`blocked` or
  `inconclusive`), newest first, back to the newest one that did (a pass, a fail, a skip): the
  verdicts `events` (oldest first) record since the newest coding run ended
  (`events_since_coding_run_in/1`), on any head. A block on CI (its `component` `ci`) is passed
  over: CI's state is the PR watcher's, so it spends no QA attempt.
  """
  @spec qa_verdicts_without_result_in([Event.t()]) :: [verdict()]
  def qa_verdicts_without_result_in(events) when is_list(events) do
    events
    |> events_since_coding_run_in()
    |> verdicts_in()
    |> Enum.filter(&(&1.kind == "qa" and map_string(&1.details, :component) != "ci"))
    |> Enum.take_while(&(&1.outcome in ["blocked", "inconclusive"]))
  end

  defp coding_run_ended?(%Event{type: "run.ended", payload: payload}),
    do: map_string(payload, :run_kind) in Enum.map(SymphonyElixir.RunKind.coding_kinds(), &Atom.to_string/1)

  defp coding_run_ended?(_event), do: false

  @doc """
  The runs dispatched since the ticket last made progress, newest first, read from its event stream
  (`dispatches_in/1`). A record whose events can't be read lists none, so a store error never stops
  a dispatch.
  """
  @spec dispatches(map()) :: [dispatch()]
  def dispatches(record), do: record |> events(types: @dispatch_types) |> dispatches_in()

  @doc """
  The ticket's CI Fix runs, oldest first, read from its event stream (`fix_runs_in/1`). A record
  whose events can't be read lists none.
  """
  @spec fix_runs(map()) :: [SymphonyElixir.PrWatch.Attempts.fix_run()]
  def fix_runs(record), do: record |> events(types: ["run.started", "run.ended"]) |> fix_runs_in()

  @doc """
  The CI Fix runs `events` (oldest first) hold, oldest first: each `run.started` of kind `ci_fix`
  with the head it started on and when, whether a `run.ended` names it and whether that end counts
  (`counted: false` is a run a usage limit, an unreachable model API or a CI wait stopped). A run
  Symphony's restart cut short has no end.
  """
  @spec fix_runs_in([Event.t()]) :: [SymphonyElixir.PrWatch.Attempts.fix_run()]
  def fix_runs_in(events) when is_list(events) do
    ends = for %Event{type: "run.ended", payload: payload} <- events, into: %{}, do: {map_string(payload, :run_id), Map.get(payload, :counted) != false}

    for %Event{type: "run.started", payload: payload, at: %DateTime{} = at} <- events, map_string(payload, :run_kind) == "ci_fix" do
      run_id = map_string(payload, :run_id)
      %{run_id: run_id, head: map_string(payload, :head), at: at, ended: Map.has_key?(ends, run_id), counted: Map.get(ends, run_id, false)}
    end
  end

  @pushes ["attempt.pushed", "git.pushed"]

  @doc "The types of the events `branch_head_in/2` reads."
  @spec branch_head_events() :: [String.t()]
  def branch_head_events, do: ["run.started", "run.ended" | @pushes]

  @doc """
  The head the ticket's branch is on, from its `events` (oldest first) and `observed`, the head the
  CI watcher read last (nil when it read none): the watcher may not have read the last push yet. The
  head of the last push (`attempt.pushed`, `git.pushed`) holds, unless the watcher read one the events
  up to that push don't name: that is a commit that reached the branch since, a person's or an update
  from the base branch. `observed` when the events hold no push.
  """
  @spec branch_head_in([Event.t()], String.t() | nil) :: String.t() | nil
  def branch_head_in(events, observed) when is_list(events) do
    case Enum.split_while(Enum.reverse(events), &(&1.type not in @pushes)) do
      {_since, [push | _before] = until_push} ->
        known = [nil | Enum.map(until_push, &map_string(&1.payload, :head))]
        if observed in known, do: map_string(push.payload, :head), else: observed

      {_events, []} ->
        observed
    end
  end

  @doc """
  The runs `events` (oldest first) dispatched since the ticket last made progress, newest first, at
  most #{@max_dispatches}: each `run.started`, with how its `run.ended` says it ended (its exit and
  the PR head it left; nil while it runs). A run that ended `counted: false` (stopped by a usage
  limit, say) is dropped, so it never counts towards a loop. A verdict (`verdicts_in/1`) and a lifted
  pause reason (`pause.reason_cleared`, `pause.cleared`) are progress: the runs before them are not
  listed.
  """
  @spec dispatches_in([Event.t()]) :: [dispatch()]
  def dispatches_in(events) when is_list(events) do
    events
    |> Enum.reduce([], &dispatch_step/2)
    |> Enum.take(@max_dispatches)
  end

  @doc """
  What a record from before the event stream existed kept in its `signals`, `verdicts` and
  `dispatches`, each newest first, for the ledger's backfill to convert
  (`SymphonyElixir.TicketEvents.Backfill`); empty lists when it kept none or the backfill dropped
  them.
  """
  @spec legacy_history(map()) :: legacy_history()
  def legacy_history(record) when is_map(record) do
    case normalize(record).legacy_history do
      %{} = history -> history
      nil -> %{signals: [], verdicts: [], dispatches: []}
    end
  end

  # A record this release wrote carries `legacy_history` (nil once the backfill dropped it, or when
  # it kept none); one from before it carries its old fields instead, which become its history.
  defp carried_history(record) do
    history = if Map.has_key?(record, :legacy_history), do: Map.get(record, :legacy_history), else: Map.take(record, [:signals, :verdicts, :dispatches])
    legacy_history_from(history)
  end

  defp legacy_history_from(%{} = history) do
    normalized = %{
      signals: normalize_signals(Map.get(history, :signals)),
      verdicts: normalize_verdicts(Map.get(history, :verdicts)),
      dispatches: normalize_dispatches(Map.get(history, :dispatches))
    }

    if normalized == %{signals: [], verdicts: [], dispatches: []}, do: nil, else: normalized
  end

  defp legacy_history_from(_history), do: nil

  # A store that can't be read (`{:error, reason}`) reads as no events.
  defp events(%{issue_id: issue_id}, opts) when is_binary(issue_id) do
    events = TicketEvents.query(issue_id, [limit: :all] ++ opts)
    if is_list(events), do: events, else: []
  end

  defp events(_record, _opts), do: []

  defp signal_in(%Event{actor: %{kind: kind}, payload: %{signal: name} = payload, at: at} = event)
       when kind in [:machine, :person] and is_binary(name) do
    details =
      case Map.get(payload, :signal_details) do
        %{} = details -> details
        _none -> legacy_details(event.type, payload)
      end

    [%{name: name, details: details, at: at}]
  end

  defp signal_in(_event), do: []

  defp legacy_details(type, payload) do
    details = Map.drop(payload, [:signal, :signal_details, :attempt])
    if type == "phase.entered" and payload.signal == "handoff", do: Map.put(details, :move, true), else: details
  end

  defp verdict_event?(%Event{type: "verdict.recorded", actor: %{kind: :machine}, payload: payload}), do: not Map.has_key?(payload, :signal)
  defp verdict_event?(_event), do: false

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_value), do: %{}

  defp dispatch_step(%Event{type: "run.started", payload: payload, at: at}, dispatches) do
    dispatch = %{
      kind: map_string(payload, :run_kind) || "",
      run_id: map_string(payload, :run_id),
      state: map_string(payload, :state),
      head: map_string(payload, :head),
      at: at,
      outcome: nil
    }

    [dispatch | dispatches]
  end

  defp dispatch_step(%Event{type: "run.ended", payload: payload, at: at}, dispatches) do
    run_id = map_string(payload, :run_id)

    if Map.get(payload, :counted) == false,
      do: Enum.reject(dispatches, &(&1.run_id == run_id)),
      else: Enum.map(dispatches, &if(&1.run_id == run_id, do: %{&1 | outcome: dispatch_outcome(payload, at)}, else: &1))
  end

  defp dispatch_step(%Event{type: type} = event, dispatches) do
    if verdict_event?(event) or type in @progress_types, do: [], else: dispatches
  end

  defp dispatch_outcome(payload, at), do: %{exit: map_string(payload, :exit) || "", head: map_string(payload, :head), at: at}

  defp normalize_pr_watch(%{facts: %PrDecision.Facts{} = facts} = watch) do
    %{
      facts: facts,
      pr_url: map_string(watch, :pr_url),
      head_sha: map_string(watch, :head_sha),
      source: if(Map.get(watch, :source) == :webhook, do: :webhook, else: :poll),
      read_at: map_datetime(watch, :read_at),
      delivered_at: map_datetime(watch, :delivered_at),
      read_ci: read_ci(Map.get(watch, :read_ci)),
      base_ref: map_string(watch, :base_ref),
      github: normalize_github(Map.get(watch, :github)),
      rate_limit: normalize_rate_limit(Map.get(watch, :rate_limit)),
      landing: normalize_landing(Map.get(watch, :landing)),
      stay: stay(Map.get(watch, :stay)),
      decision: map_decision(watch),
      applied: maps(Map.get(watch, :applied)),
      attempts: Attempts.normalize(Map.get(watch, :attempts)),
      fix: normalize_fix(Map.get(watch, :fix)),
      links: maps(Map.get(watch, :links)),
      actions: watch |> Map.get(:actions) |> maps() |> Enum.take(5),
      silent: normalize_silent(Map.get(watch, :silent)),
      protected_files: normalize_protected_files(Map.get(watch, :protected_files)),
      head_failure: map_or_nil(Map.get(watch, :head_failure)),
      upkeep_failure: normalize_upkeep_failure(Map.get(watch, :upkeep_failure)),
      stale_checks_noted: Map.get(watch, :stale_checks_noted)
    }
  end

  defp normalize_pr_watch(_watch), do: nil

  defp keep_pull_request(record, %{pull_request: %{} = pull_request}), do: Map.put(record, :pull_request, pull_request)
  defp keep_pull_request(record, _watch), do: record

  defp normalize_pull_request(%{} = pull_request), do: pull_request
  defp normalize_pull_request(_pull_request), do: nil

  defp normalize_protected_files(%{paths: paths} = files) when is_list(paths),
    do: %{head_sha: map_string(files, :head_sha), paths: Enum.filter(paths, &is_binary/1)}

  defp normalize_protected_files(_files), do: nil

  defp normalize_upkeep_failure(%{rule: rule, kind: kind, error: error} = failure) when is_binary(rule) and is_atom(kind) and is_binary(error) do
    %{rule: rule, kind: kind, head_sha: map_string(failure, :head_sha), error: error, at: map_datetime(failure, :at)}
  end

  defp normalize_upkeep_failure(_failure), do: nil

  defp normalize_silent(%{since: %DateTime{}, ticks: ticks, reason: reason} = silent) when is_integer(ticks) and ticks > 0 and is_binary(reason),
    do: %{since: silent.since, ticks: ticks, bound: map_string(silent, :bound), reason: reason}

  defp normalize_silent(_silent), do: nil

  defp stay(stay) when stay in [:in_progress, :code_review, :qa, :rework, :ci_fix, :merging], do: stay
  defp stay(_stay), do: nil

  defp normalize_fix(%{} = fix), do: %{ci_failure: map_or_nil(Map.get(fix, :ci_failure)), pr_conflict: map_or_nil(Map.get(fix, :pr_conflict))}
  defp normalize_fix(_fix), do: %{ci_failure: nil, pr_conflict: nil}

  defp map_or_nil(%{} = map), do: map
  defp map_or_nil(_value), do: nil

  defp read_ci(ci) when ci in [:pending, :green, :none, :red, :required_missing], do: ci
  defp read_ci(_ci), do: nil

  defp normalize_github({:rate_limited, reset_at}), do: {:rate_limited, datetime(reset_at)}
  defp normalize_github(_github), do: :ok

  defp normalize_rate_limit(%{} = limit) do
    remaining = Map.get(limit, :remaining)
    total = Map.get(limit, :limit)

    %{
      remaining: if(is_integer(remaining) and remaining >= 0, do: remaining),
      limit: if(is_integer(total) and total > 0, do: total),
      reset_at: map_datetime(limit, :reset_at)
    }
  end

  defp normalize_rate_limit(_limit), do: nil

  defp normalize_landing(%{state_since: %DateTime{} = since, progress_at: %DateTime{} = progress_at} = landing) do
    %{
      state: map_string(landing, :state),
      head_sha: map_string(landing, :head_sha),
      state_since: since,
      progress_at: progress_at,
      files: string_list_or_nil(Map.get(landing, :files)),
      waits_for: map_or_nil(Map.get(landing, :waits_for)),
      waits_since: map_datetime(landing, :waits_since)
    }
  end

  defp normalize_landing(_landing), do: nil

  defp string_list_or_nil(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp string_list_or_nil(_list), do: nil

  defp maps(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp maps(_list), do: []

  defp datetime(%DateTime{} = datetime), do: datetime
  defp datetime(_value), do: nil

  defp normalize_verdicts(verdicts) when is_list(verdicts), do: Enum.flat_map(verdicts, &normalize_verdict/1)

  defp normalize_verdicts(_verdicts), do: []

  defp normalize_verdict(%{kind: kind} = verdict) when is_binary(kind) do
    [
      %{
        kind: kind,
        head_sha: map_string(verdict, :head_sha),
        outcome: map_string(verdict, :outcome) || "",
        recorded_at: map_datetime(verdict, :recorded_at),
        details: verdict_details(Map.get(verdict, :details))
      }
    ]
  end

  defp normalize_verdict(_verdict), do: []

  # Verdicts recorded before verdicts carried details have none.
  defp verdict_details(details) when is_map(details), do: details
  defp verdict_details(_details), do: %{}

  defp normalize_ci_states(states) when is_list(states) do
    states
    |> Enum.flat_map(&normalize_ci_state/1)
    |> Enum.take(@max_ci_states)
  end

  defp normalize_ci_states(_states), do: []

  defp normalize_ci_state(%{head_sha: head_sha} = state) when is_binary(head_sha) or is_nil(head_sha) do
    [
      %{
        head_sha: normalize_string(head_sha),
        status: map_string(state, :status) || "",
        updated_at: map_datetime(state, :updated_at)
      }
    ]
  end

  defp normalize_ci_state(_state), do: []

  defp normalize_signals(signals) when is_list(signals), do: Enum.flat_map(signals, &normalize_signal/1)

  defp normalize_signals(_signals), do: []

  defp normalize_signal(%{name: name} = signal) when is_binary(name) do
    [%{name: name, details: Map.new(Map.get(signal, :details) || %{}), at: map_datetime(signal, :at)}]
  end

  defp normalize_signal(_signal), do: []

  defp normalize_path_unlocks(unlocks) when is_list(unlocks) do
    for %{id: id} = unlock <- unlocks, is_binary(id) do
      %{id: id, run_id: map_string(unlock, :run_id), at: map_datetime(unlock, :at)}
    end
  end

  defp normalize_path_unlocks(_unlocks), do: []

  # Each key once, at its first place.
  defp normalize_decisions(decisions) when is_list(decisions) do
    decisions
    |> Enum.flat_map(&normalize_decision/1)
    |> Enum.uniq_by(& &1.key)
  end

  defp normalize_decisions(_decisions), do: []

  defp normalize_decision(%{key: key} = decision) when is_binary(key) and key != "" do
    normalized = %{
      key: key,
      date: normalize_date(Map.get(decision, :date)),
      title: text(decision, :title),
      question: text(decision, :question),
      answer: text(decision, :answer),
      scope: text(decision, :scope)
    }

    case decision |> Map.get(:unlocks) |> List.wrap() |> Enum.filter(&is_binary/1) do
      [] -> [normalized]
      unlocks -> [Map.put(normalized, :unlocks, unlocks)]
    end
  end

  defp normalize_decision(_decision), do: []

  defp normalize_date(%Date{} = date), do: date
  defp normalize_date(date) when is_binary(date), do: date
  defp normalize_date(_date), do: ""

  defp text(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) -> value
      _value -> ""
    end
  end

  defp normalize_dispatches(dispatches) when is_list(dispatches), do: Enum.flat_map(dispatches, &normalize_dispatch/1)

  defp normalize_dispatches(_dispatches), do: []

  defp normalize_dispatch(%{kind: kind} = dispatch) when is_binary(kind) do
    [
      %{
        kind: kind,
        run_id: map_string(dispatch, :run_id),
        state: map_string(dispatch, :state),
        head: map_string(dispatch, :head),
        at: map_datetime(dispatch, :at),
        outcome: normalize_dispatch_outcome(Map.get(dispatch, :outcome))
      }
    ]
  end

  defp normalize_dispatch(_dispatch), do: []

  defp normalize_dispatch_outcome(%{} = outcome),
    do: %{exit: map_string(outcome, :exit) || "", head: map_string(outcome, :head), at: map_datetime(outcome, :at)}

  defp normalize_dispatch_outcome(_outcome), do: nil

  # Self-heal bookkeeping keeps only a non-blank component: anything else is no bookkeeping at all.
  defp normalize_self_heal(attrs) when is_map(attrs), do: self_heal_from(attrs, map_datetime(attrs, :at))

  defp normalize_self_heal(_attrs), do: nil

  # A record with no bookkeeping has no fix ticket to drop.
  defp drop_fix_ticket(nil), do: nil
  defp drop_fix_ticket(self_heal), do: Map.put(self_heal, :fix_ticket, nil)

  defp self_heal_from(attrs, at) do
    case normalize_string(Map.get(attrs, :component)) do
      nil ->
        nil

      component ->
        %{
          component: component,
          scope: map_string(attrs, :scope),
          signature: map_string(attrs, :signature) || "",
          fix_ticket: map_string(attrs, :fix_ticket),
          attempts: normalize_attempts(Map.get(attrs, :attempts)),
          at: at
        }
    end
  end

  defp normalize_attempts(value) when is_integer(value) and value >= 0, do: value
  defp normalize_attempts(_value), do: 0

  defp map_decision(attrs) do
    case Map.get(attrs, :decision) do
      decision when is_map(decision) -> Map.new(decision)
      _decision -> nil
    end
  end

  # A record kept from before the Needs Decision hold was retired may hold one carrying a question
  # asked before questions said whether a request comment shows them (`request: nil`): that one did,
  # so it reads as asked with a request. The hold itself is dropped: the question is the truth.
  defp carried_requests(questions, holds) when is_list(holds) do
    carried = for %{decision: %{question_id: id}} <- holds, is_binary(id), do: id
    Enum.map(questions, &if(&1.id in carried and &1.request == nil, do: %{&1 | request: true}, else: &1))
  end

  defp carried_requests(questions, _holds), do: questions

  defp normalize_event_seq(seq) when is_integer(seq) and seq >= 0, do: seq
  defp normalize_event_seq(_seq), do: 0

  defp map_string(map, key), do: normalize_string(Map.get(map, key))

  defp string_list(list) when is_list(list), do: list |> Enum.map(&normalize_string/1) |> Enum.reject(&is_nil/1)
  defp string_list(_list), do: []

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_value), do: nil

  defp sort_key(key) do
    if SortKey.valid?(key), do: key
  end

  defp slot_number(number) when is_integer(number) and number > 0, do: number
  defp slot_number(_number), do: nil

  @dependency_kinds [:done, :released]

  # One entry per ticket depended on, in the order they were added; a later entry for the same
  # ticket replaces the earlier one in its place. An entry without an id or a known kind is dropped.
  defp normalize_dependencies(entries) when is_list(entries) do
    entries
    |> Enum.flat_map(&dependency/1)
    |> Enum.reduce([], &put_dependency_entry/2)
  end

  defp normalize_dependencies(_entries), do: []

  defp put_dependency_entry(%{issue_id: id} = entry, acc) do
    if Enum.any?(acc, &(&1.issue_id == id)),
      do: Enum.map(acc, &replace_dependency_entry(&1, entry)),
      else: acc ++ [entry]
  end

  defp replace_dependency_entry(%{issue_id: id}, %{issue_id: id} = entry), do: entry
  defp replace_dependency_entry(existing, _entry), do: existing

  defp dependency(%{issue_id: id, kind: kind} = entry) when kind in @dependency_kinds do
    case normalize_string(id) do
      nil -> []
      id -> [%{issue_id: id, identifier: map_string(entry, :identifier), kind: kind}]
    end
  end

  defp dependency(_entry), do: []

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_value), do: nil

  defp normalize_looked(looked) when is_map(looked) do
    for {person, %DateTime{} = at} <- looked, is_binary(person), into: %{}, do: {person, at}
  end

  defp normalize_looked(_looked), do: %{}

  defp map_datetime(map, key) do
    case Map.get(map, key) do
      %DateTime{} = datetime -> datetime
      _datetime -> nil
    end
  end
end
