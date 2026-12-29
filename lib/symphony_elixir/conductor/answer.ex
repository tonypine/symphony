defmodule SymphonyElixir.Conductor.Answer do
  @moduledoc """
  The Conductor's answer (`SymphonyElixir.Conductor`), read from its turn's text and checked against
  its schema: one JSON object with

    * `instructions`: what the next run should focus on, a string cut to 3,000 characters, or
      null when the next run needs no direction (a blank string reads as null);
    * `update`: for the person, markdown in the Conductor's own voice, a string of at most 1,200
      characters, or null (a blank string reads
      as null);
    * `refs`: the ids of the events the update rests on (optional; only ids the facts carry are kept);
    * `ask_person`: null, or a question to the person: `title`, `question`, `why`, `if_unanswered`,
      `recommendation_reason` and two to four `options`, each with a `label`, an `effect`,
      `recommended` and the `action` Symphony takes when it is picked, one of `actions/0`
      (`rework` with its `finding`, cut to 600 characters). A question with an option whose action
      is missing or not one of them is dropped and logged, and the rest of the answer is kept: the
      turn records its message without the question. An option may name the checks its pick waives
      (`waives`) and the protected paths it lets the ticket change (`unlocks`,
      `SymphonyElixir.PathUnlock`): one that is not protected refuses the answer, naming the list;
    * `steer` (a watch turn's, `SymphonyElixir.Conductor.Watch`): null, or guidance for the running
      run: `message` (at most 1,500 characters) and `when` (`next_turn` or `now`);
    * `blocks` (optional): at most 3 message blocks to pick, each `{"type": ...}` with the facts it
      points at (`steps`, `evidence`, `budget`, `path`, `attempts`, `compare`, `findings`, `epic`;
      `SymphonyElixir.Conductor.Blocks` resolves them); an unknown or malformed entry is dropped, and
      never fails the answer;
    * `stop` (a watch turn's): null, or `{"reason": ...}` to end the running run;
    * `route` (`route: true`, which `SymphonyElixir.Conductor` passes at every turn): null, `{"to": "rerun"}` (QA runs
      again on the same change, or the stage whose run changed nothing), `{"to": "rework", "finding": ...}` (the ticket goes to Rework with
      the finding: what must change so QA can prove the step, a non-blank string cut to 600
      characters) or a `ticket` route (below). `route: :ticket` reads a `ticket` route only and
      `route: false` none;
    * a `ticket` route, `{"to": "ticket", "relation": "blocks" | "follow_up", "repo": ..., "title":
      ..., "problem": ..., "wanted": ..., "acceptance": [...], "walkthrough": [...], "evidence":
      [<event id>, ...], "existing": <identifier>, "failing_tests": [<a test's name>, ...]}`: a ticket Symphony files for a problem that is
      not the current ticket's to solve (`SymphonyElixir.Conductor.Filing`). It is read as given,
      each text trimmed (a blank or non-string one reads as nil) and the lists kept to their
      non-blank strings; `Filing` refuses one missing a section or naming a repo Symphony does not
      manage, and the turn records its message without it, so a malformed ticket route never
      refuses the answer;
    * `plan` (the Grooming turn's, `plan: true`): the ticket's plan, as `plan.written` holds it
      (`SymphonyElixir.TicketPlan`) but for what Symphony fills in (`version`, `reason`, `by`):
      `shape` (`single` or `split`), `layers` (the names of `layers/0` it gives, each once: a name
      outside it is dropped, `engine` reads as `logic`, its older name, and a missing or empty
      list reads as none, so layers never refuse a plan), `summary` (for a person,
      cut to 600 characters), `text` (for agents, at most 20,000), `checks` (at least one, at most 30,
      and at least one of kind `outcome`), `size` (`tokens` and `runs`, whole numbers) and, for a
      split, `sub_tickets` (at least one, at most 12). A check holds a `kind` (`outcome` or `evidence`), a
      `statement` (at most 600) and its `type`, one of `SymphonyElixir.CheckType.types/0` (`test`,
      `qa_step`, `design_match`, `removed`), which fixes how it is proved: the stored check's
      `proof` is the type's (`SymphonyElixir.CheckType.proof/1`). A `removed` check also gives
      the text to `search` for (one line, at most 200) and may give the repo-relative `path` to
      search under; a `qa_step` check
      also the `action` and what to `expect`, and any check may say the app state it `needs` (stored as its `state`; each
      at most 400), the `size` it is walked at (`normal`, `wide`) and a Gallery `story`. A check that
      stands, named by its `id`, may leave out the `search`, the `action` and the `expect`:
      `SymphonyElixir.TicketPlan.write/4` carries the stored ones. A `qa_step` check also says, in fixed shapes read as data, where it is
      walked, `setting`: `{"source": "fixture" | "live", "fixture": <the repo-relative path of the
      fixture directory, only with "fixture">, "place": <where the walk starts: `{"name": <a place the
      check's client declares on the map>, "params": {<its params, texts by name>}}`; whether the client
      has it is `SymphonyElixir.TicketPlan.write/4`'s to check>, or, of a client that declares none, optionally "page": <where the walk starts: `{"view": <a page of
      the window, by the name or title `SymphonyElixir.QaPages.named/1` reads, stored as
      its name>}`, `{"ticket": <a ticket's identifier, stored upper case>}`, or both, a ticket's
      page over a page; free text is refused>, "window":
      {"width": .., "height": ..} (whole px, 320 to 8192), "appearance": "light" | "dark"}`
      (either left out passes here: `SymphonyElixir.TicketPlan.write/4`, which reads the map, refuses
      it of an app that has one, naming what it declares), and the state it is walked
      on, `walked_on`: 1 to 20 `{"path": <repo-relative path of a seed or fixture file or
      directory>, "holds": "present" | "added"}` (`added`: the change adds that state). A
      repo-relative path is not absolute and holds no `~`, `./` or `..`; only its shape is checked.
      Grooming's answer (`qa_setting: true`) must give both on every `qa_step` check, any other turn's on
      a check with no `id`; one given in another shape is refused, with the field's path
      (`plan.checks[2].setting.appearance`). Other types carry neither. A `qa_step` check may also
      name the client of the repository's map it drives (`part`, a string) and the `platform` it is
      driven on (`web`, `ios`, `android`, `macos`, `windows` or `linux`; another value is refused);
      whether the map holds them is `SymphonyElixir.TicketPlan.write/4`'s to check. The plan may
      name the `parts` of the map it touches (the strings it lists, each once; left out, the plan
      keeps the ones before it) and its `limits`: at most 10, each a `statement` of what cannot be
      proved before the delivery and `because` (each at most 600 characters, refused otherwise). A sub-ticket
      holds a `title` (cut to 120) and an `ask` (at most 20,000), the sibling keys it waits `after`,
      a `repo`, and the `identifier` of a sub-ticket the ticket already has, which is adopted
      instead of created. A check keeps the `id` it gives and is left without one otherwise:
      `SymphonyElixir.TicketPlan.write/4` names the checks. One with an `id` needs only its `type`:
      that function carries what it leaves out. Everything wrong with a plan is said in one refusal. A sub-ticket with no `key` gets
      `s<its place>`. With a question (`ask_person`) the plan is left unread: the person answers
      first. A Grooming answer holds a plan or a question; one with neither is refused, and so is
      a plan that misses this shape. Its `instructions` may be null.
    * `plan_change` (`last_draft:`, a Grooming turn's), in place of `plan`: what changes in the last draft
      (`SymphonyElixir.Conductor.PlanChange`). The whole plan it makes is read as a `plan` is and is
      the answer's `plan`; one that cannot be made, or that comes beside a `plan`, is refused.

    * `done` and `tree` (a turn's on a ticket with sub-tickets, `tree: true`: every turn on such a
      ticket but Grooming, whatever its junction, `SymphonyElixir.Conductor.Tree`): `done` is `true`
      when the final check found the whole ticket done, anything else reads as `false`; `tree` lists
      at most 10 operations on the sub-tickets, each `{"op": ...}` with the `reason` it is made for
      (required, cut to 1,000 characters): `add` (a new sub-ticket: `title`, `ask`, the identifiers
      of the sub-tickets it waits `after`, a `repo`, the sub-ticket it goes `before` in the queue and
      a `key` later operations may name it by), `cancel` (`ticket`, a sub-ticket's identifier),
      `rewrite` (`ticket`, its new `ask`, and `stop: true` to stop its run first), `stop`
      (`ticket`), `reorder` (`ticket` and where it goes among its siblings: `before` another one, or
      `to` `first` or `last`) and `depend` (`ticket` and the complete list of siblings it waits
      `after`, `[]` for none). An operation that misses its shape refuses the answer, and so do more
      than 10: carrying out the rest would leave a split half made, and the turn would tell the
      person of sub-tickets that don't exist. The refusal names every operation at fault. Such a
      turn's `instructions` may be null.
    * `plan` outside Grooming (`sub_tickets: :kept`): the sub-tickets are Symphony's to keep, so the
      plan needs no `sub_tickets`, whatever its shape. When it lists them anyway they are read as
      the same intent as `tree` (`SymphonyElixir.Conductor.Tree.intent/2`, and on a ticket with no
      sub-tickets `SymphonyElixir.Conductor.Tree.split_plan/2`): an entry with an
      `identifier` keeps that sub-ticket, with a new `ask` when it gives one, and the `after` it
      gives; one with no `identifier` is a new sub-ticket and needs a `title` and an `ask` (else the
      answer is refused with what to write instead); the order of the entries is the order wanted.
      The `key` is only there when the entry gives one: it may be that of a sub-ticket the plan has.

    * a turn's that answers a person's message (`message: true`, the `message` junction): `update`
      is the reply and must be there; `ask` is `true` when the message changes what is asked
      (anything else reads as `false`, and so does `true` beside a question), and then the new
      `plan` must come in the same answer, with the `reason` it changed for (cut to 1,000
      characters); `ask: true` with no plan is refused. `resume` is `true` when the message is the
      person's answer, in their own words, to the question the ticket is held on and says to run
      the ticket again where it stands (anything else reads as `false`, and so does `true` beside a
      question; `SymphonyElixir.Conductor.Message.settle/5`). `message: :reply` (a finished ticket's) reads the reply
      and no `ask`. `plan: :optional` reads a plan when the
      answer holds one (`child_message`). Its `instructions` may be null;
    * `new_ticket` (`new_ticket: true`, a message on a finished ticket): null, or the ticket to
      create for what the message asks: a `title` (cut to 120), an `ask` (at most 20,000) and
      optionally a `repo`. One that misses its shape is dropped and logged;
    * `waive` (`waive: true`): the checks of the plan nobody can prove the way the plan says, each
      `{"check_id": ..., "reason": ...}` (the reason cut to 1,000 characters); an entry that misses
      its shape is dropped and logged.

    * `services` (every turn's): null or left out, which changes nothing, or the whole list of the
      services the ticket's runs start with (`SymphonyElixir.TicketServices`), each a name (the
      manifest's, a known one such as `redis`, or a Docker Hub image): the strings it holds,
      trimmed, each once, at most #{8}. An empty list attaches none; anything but a list reads as
      null.

    * `answers` (`gap_answers: true`, Grooming's): what the plan answers to each major gap of the
      last trace of its draft, each `{"gap": <the gap's id>, "answer": ...}` (the answer at most 3,000
      characters); an entry that misses its shape is dropped.

    * `items` (`items: true`, every turn's): the points a later run of the ticket must answer
      (`SymphonyElixir.TicketItems`), at most #{10}, each `{"run_kind": ..., "text": ...}`: the run
      kind that answers it (`implementation`, `rework`, `code_review`, `qa`) and the point (at most
      1,000 characters, never cut: a longer one refuses the answer). Symphony records each on the
      ticket, and the run fetches it with a tool, so a point a review or QA must answer goes here,
      never in `instructions`. An entry that misses its shape is dropped and logged.

    * `prove` (`prove: true`, every turn's): the open checks of the plan that a QA pass's
      own record already proves, each `{"check_id": ..., "evidence": ..., "details": ...}`: the id
      of the QA run's event it rests on (a step's `evidence` or `step.completed`) and, optionally,
      what it shows (cut to 1,000 characters). `SymphonyElixir.Conductor` records each as
      `check.proved`, by QA or by design as the plan proves the check, only when the event is a QA
      run's; a waiver is never a proof. An entry that misses its shape is dropped and logged.

    * `settle` (`settle: true`, every turn's): the open questions on the ticket that something
      else answered (a blocking ticket that ended fixed the fault it stopped on), each
      `{"question_id": ..., "reason": ...}` (the reason cut to 1,000 characters), so nobody needs to
      answer them (`SymphonyElixir.Questions.settle/4`); an entry that misses its shape is dropped
      and logged.

    * `hold` (`hold: true`, every turn's): null, or
      `{"reason": ...}` to hold the ticket's merge, when the pull request is about to merge work
      that is not what is asked now (the plan changed under it, a check is open). The reason, a
      non-blank string cut to 1,000 characters, becomes the next run's instructions, so an answer
      that holds may leave `instructions` null. One that misses its shape is dropped and logged,
      and never fails the answer.

    * `move` (every turn's, at every junction): null, or `{"stage": ..., "reason": ...}` to move the
      ticket to that stage, which `SymphonyElixir.Conductor` makes through a person's free move
      (`SymphonyElixir.DirectorMoves`), with its guards. The stage is trimmed and the reason, a
      non-blank string, cut to 1,000 characters. A move that misses its shape (not an object, a
      blank or missing stage or reason) is refused with why, as a malformed `route` is, since it
      decides a move.

    * `wait_for` (every turn's, at every junction): null, or `{"tickets": [...], "reason": ...}` to
      make the ticket wait for other tickets, by identifier, until they are done
      (`SymphonyElixir.Conductor.WaitFor`): the identifiers trimmed, each once, and the reason, a
      non-blank string, cut to 1,000 characters. One that misses its shape is refused with why.
      Beside it Grooming's `plan` is not read and may be null: the ticket is planned once those
      tickets are done.

  A text an agent builds from or Symphony matches (a plan's `text`, its checks, a sub-ticket's `ask`
  and `key`, a new ticket's `ask`, the `answers` to a trace's gaps) is never cut: one over its limit
  refuses the answer, with the field and the limit, so the turn writes it again (a `tree` operation
  is left out instead, as one that misses its shape is). Any other text longer than its limit is cut
  to it at a sentence or word boundary (`Facts.fit/2`) and logged. Besides, only an answer that is
  not readable (not JSON, a wrong type, a blank required text) is refused.

  A watch turn (`watch: true`) may leave `instructions` null. An answer that misses the schema is
  refused with why, in plain words: a malformed `route` too, since it decides a move.
  """

  require Logger

  alias SymphonyElixir.AgentSandboxConfig
  alias SymphonyElixir.CheckType
  alias SymphonyElixir.Conductor.Facts
  alias SymphonyElixir.Conductor.PlanChange
  alias SymphonyElixir.PathUnlock
  alias SymphonyElixir.QaPages
  alias SymphonyElixir.ReviewAgent
  alias SymphonyElixir.TicketItems
  alias SymphonyElixir.TicketPlan
  alias SymphonyElixir.TicketServices

  @instructions_max 3_000
  @update_max 1_200
  @finding_max 600
  @steer_max 1_500
  @title_max 120
  @blocks_max 3
  @evidence_max 4
  @compare_text_max 80
  @question_fields ~w(title question why if_unanswered recommendation_reason)
  @actions ~w(continue rerun rework back_to_review accept_without_qa cancel)
  @ticket_title_max 120
  @ticket_text_max 2_000
  @ticket_items_max 12
  @ticket_item_max 500
  @plan_shapes ~w(single split)
  @plan_layers ~w(screen gallery api logic config tests tooling docs)
  # Names a plan may still give and what each reads as: `engine` was `logic`'s name.
  @older_layers %{"engine" => "logic"}
  @plan_summary_max 600
  @max_parts TicketPlan.max_parts()
  @plan_text_max 20_000
  @check_kinds ~w(outcome evidence)
  @check_search_max 200
  @check_sizes ~w(normal wide)
  @check_statement_max 600
  @check_walk_max 400
  # What a check may say besides its statement, and how long each may be.
  @check_texts [id: 20, action: @check_walk_max, expect: @check_walk_max, story: 200]
  # A QA check's `setting`: a committed fixture directory or Symphony's live server.
  @setting_sources ~w(fixture live)
  # Whether the seed and fixtures hold a state a QA check is walked on (`present`), or the change adds it (`added`).
  @walked_on_holds ~w(present added)
  @walked_on_max 20
  @limits_max 10
  @part_max 100
  @platforms ~w(web ios android macos windows linux)
  # What a QA check's setting may hold: the appearances, and a window's side in px.
  @appearances ~w(light dark)
  @least_window_side 320
  @most_window_side 8192
  @path_max 300
  @path_rule ~s[ (not absolute, and no "~", "./" or ".." in it)]
  @placed_why %{
    "setting" => "where it is walked: its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`",
    "walked_on" => "the state it is walked on: each seed or fixture path and what it `holds`"
  }
  # Far over what a real sub-ticket is asked: the whole ask is what its runs build from.
  @sub_ticket_ask_max 20_000
  @id_max 20
  @operations ~w(add cancel rewrite stop reorder depend)
  @places ~w(first last)
  @operations_max 10
  @reason_max 1_000
  @max_gap_answers 100
  @gap_answer_max 3_000
  @waivers_max 20
  @items_max 10
  @item_text_max 1_000

  @type t :: %{
          instructions: String.t() | nil,
          update: String.t() | nil,
          refs: [String.t()],
          ask_person: map() | nil,
          steer: %{message: String.t(), when: String.t()} | nil,
          stop: %{reason: String.t()} | nil,
          blocks: [map()],
          route: %{to: String.t()} | %{to: String.t(), finding: String.t()} | ticket_route() | nil,
          plan: plan() | nil,
          done: boolean(),
          tree: [operation()],
          ask: boolean(),
          new_ticket: new_ticket() | nil,
          waive: [%{check_id: String.t(), reason: String.t()}],
          refuse_waiver: [%{check_id: String.t(), reason: String.t()}],
          settle: [%{question_id: String.t(), reason: String.t()}],
          services: [String.t()] | nil,
          answers: [%{gap: String.t(), answer: String.t()}],
          items: [%{run_kind: String.t(), text: String.t()}],
          prove: [proof()],
          hold: %{reason: String.t()} | nil,
          move: %{stage: String.t(), reason: String.t()} | nil,
          wait_for: %{tickets: [String.t()], reason: String.t()} | nil,
          resume: boolean()
        }

  @typedoc "The ticket a message on a finished ticket asks for: its title, its ask and, optionally, its repo."
  # A check the turn proved from the record, with the event it rests on.
  @type proof :: %{
          required(:check_id) => String.t(),
          required(:evidence) => String.t(),
          optional(:details) => String.t()
        }

  @type new_ticket :: %{required(:title) => String.t(), required(:ask) => String.t(), optional(:repo) => String.t()}

  @typedoc """
  One operation on a ticket's sub-tickets (see the module doc): its `op`, its `reason`, and what the
  op takes (`title`, `ask`, `after`, `repo`, `before` and `key`; or `ticket`, and for a `rewrite` its
  `ask` and `stop`, for a `reorder` its `before` or `to`, for a `depend` its `after`).
  """
  @type operation :: %{required(:op) => String.t(), required(:reason) => String.t(), optional(atom()) => term()}

  @typedoc """
  A plan as the answer gave it (see the module doc), its keys as `plan.written` names them;
  `SymphonyElixir.TicketPlan.write/4` records it.
  """
  @type plan :: %{
          required(:shape) => String.t(),
          required(:layers) => [String.t()],
          required(:summary) => String.t(),
          required(:text) => String.t(),
          required(:checks) => [map()],
          required(:size) => %{tokens: non_neg_integer(), runs: non_neg_integer()},
          optional(:sub_tickets) => [map()],
          optional(:reason) => String.t(),
          optional(:parts) => [String.t()],
          optional(:limits) => [%{statement: String.t(), because: String.t()}]
        }

  @typedoc "A `ticket` route as the answer gave it (see the module doc); `SymphonyElixir.Conductor.Filing` checks it."
  @type ticket_route :: %{
          to: String.t(),
          relation: String.t() | nil,
          repo: String.t() | nil,
          title: String.t() | nil,
          problem: String.t() | nil,
          wanted: String.t() | nil,
          acceptance: [String.t()],
          walkthrough: [String.t()],
          evidence: [String.t()],
          existing: String.t() | nil,
          failing_tests: [String.t()]
        }

  @typedoc """
  What picking a question's option makes Symphony do (`SymphonyElixir.Conductor`): `continue` clears
  the pause only, `rerun` runs the stage again, `rework` moves the ticket to Rework with the
  option's finding, `back_to_review` sends the pull request back to Code Review as it is (in Rework
  only: no rework run starts), `accept_without_qa` records QA's `skip` verdict and moves it to
  Merging (in QA only), `cancel` cancels it.
  """
  @type action :: String.t()

  @doc "The actions a question's option may name, the closed list Symphony acts on."
  @spec actions() :: [action()]
  def actions, do: @actions

  @doc """
  The layers a plan may name, the list the Grooming facts offer. A plan's other names are dropped
  (`engine` reads as `logic`), and a plan may name none.
  """
  @spec layers() :: [String.t()]
  def layers, do: @plan_layers

  @doc "The most characters `instructions` may hold."
  @spec instructions_max() :: pos_integer()
  def instructions_max, do: @instructions_max

  @doc "The most characters `update` may hold."
  @spec update_max() :: pos_integer()
  def update_max, do: @update_max

  @doc """
  The answer among `texts` (the turn's text candidates, most specific first): the first JSON object
  in them that meets the schema, else the first refusal.
  """
  @spec read([String.t()], keyword()) :: {:ok, t()} | {:error, String.t()}
  def read(texts, opts \\ []) when is_list(texts) do
    texts
    |> Enum.flat_map(&ReviewAgent.json_object_candidates/1)
    |> Enum.reduce_while({:error, "the answer holds no JSON object"}, fn candidate, error ->
      case parse(candidate, opts) do
        {:ok, answer} -> {:halt, {:ok, answer}}
        {:error, _reason} = refused -> {:cont, first_error(error, refused)}
      end
    end)
  end

  defp first_error({:error, "the answer holds no JSON object"}, refused), do: refused
  defp first_error(error, _refused), do: error

  @doc """
  Checks one JSON object's text against the schema; `watch: true` for a watch turn's, `route: true`
  for a turn's at `after_qa_blocked`, whose every route is read, `route: :ticket` for a turn's
  at a junction whose `ticket` route only is read, `plan: true` for the Grooming turn's, whose
  `plan` is read, and `tree: true` for a turn's on a ticket with sub-tickets, whose `done` and
  `tree` are read; `message: true` for a turn's that answers a person's message, `plan: :optional`,
  `sub_tickets: :kept`, `qa_setting: true` and `last_draft: <the draft a `plan_change` changes, as decoded JSON, nil for
  none>` (Grooming's), `new_ticket: true`, `waive: true`, `refuse_waiver: true`, `prove: true`, `settle: true`, `items: true` and `hold: true` as the module doc says.
  """
  @spec parse(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def parse(text, opts \\ []) when is_binary(text) do
    with {:ok, %{} = answer} <- decode(text),
         {:ok, read} <- answer |> reads(opts) |> all_read() do
      unread = Map.new(~w(instructions update ask_person steer stop route move wait_for plan new_ticket)a, &{&1, nil})
      message? = Keyword.get(opts, :message, false) == true and is_nil(Map.get(read, :ask_person))

      flags = %{
        ask: message? and Map.get(answer, "ask") == true,
        resume: message? and Map.get(answer, "resume") == true,
        blocks: blocks(Map.get(answer, "blocks"))
      }

      {:ok, unread |> Map.merge(read) |> Map.merge(flags) |> Map.merge(extras(answer, opts))}
    end
  end

  # Each field that can refuse the answer, read on its own, so a refusal names them all.
  defp reads(answer, opts) do
    message = Keyword.get(opts, :message, false)
    asked = ask_person(Map.get(answer, "ask_person"))
    waits = wait_for(Map.get(answer, "wait_for"))

    [
      instructions: instructions(Map.get(answer, "instructions")),
      update: update(Map.get(answer, "update"), message != false),
      refs: refs(Map.get(answer, "refs")),
      ask_person: asked,
      steer: steer(Map.get(answer, "steer")),
      stop: stop(Map.get(answer, "stop")),
      route: route(Map.get(answer, "route"), Keyword.get(opts, :route, false)),
      move: move(Map.get(answer, "move")),
      wait_for: waits,
      answers: if(Keyword.get(opts, :gap_answers, false), do: gap_answers(Map.get(answer, "answers")), else: {:ok, []}),
      items: if(Keyword.get(opts, :items, false), do: items(Map.get(answer, "items")), else: {:ok, []}),
      new_ticket: if(Keyword.get(opts, :new_ticket, false), do: new_ticket(Map.get(answer, "new_ticket")), else: {:ok, nil}),
      tree: if(Keyword.get(opts, :tree, false), do: operations(Map.get(answer, "tree")), else: {:ok, []}),
      plan: if(waits_unplanned?(waits, opts), do: {:ok, nil}, else: answered_plan(answer, asked, opts))
    ]
  end

  # Grooming plans on the code the tickets it waits for leave, so not before they are done.
  defp waits_unplanned?({:ok, nil}, _opts), do: false
  defp waits_unplanned?(_waits, opts), do: Keyword.get(opts, :plan, false) == true

  # A question, one Symphony cannot read included, leaves the plan unread: the person answers first.
  defp answered_plan(_answer, {:error, _why}, _opts), do: {:ok, nil}

  defp answered_plan(answer, {:ok, ask_person}, opts) do
    asks? = Keyword.get(opts, :message, false) == true and Map.get(answer, "ask") == true and is_nil(ask_person)
    read_plan = {Keyword.get(opts, :sub_tickets, :required), Keyword.get(opts, :qa_setting, false)}

    with {:ok, plan} <- whole_plan(answer, ask_person, opts),
         do: plan(plan, plan_read(Keyword.get(opts, :plan, false), asks?, answer), ask_person, read_plan)
  end

  # The plan the answer gives, or the one its `plan_change` makes of the last draft.
  defp whole_plan(%{"plan_change" => %{} = change} = answer, nil, opts) do
    cond do
      not Keyword.has_key?(opts, :last_draft) -> {:ok, Map.get(answer, "plan")}
      is_map(Map.get(answer, "plan")) -> {:error, "the answer holds a `plan` and a `plan_change`: give one of them"}
      true -> PlanChange.apply_to(change, Keyword.fetch!(opts, :last_draft))
    end
  end

  defp whole_plan(answer, _ask_person, _opts), do: {:ok, Map.get(answer, "plan")}

  # What only some turns' answers are read for: the final check's `done`, the waivers, the hold.
  defp extras(answer, opts) do
    tree? = Keyword.get(opts, :tree, false)

    %{
      done: tree? and Map.get(answer, "done") == true,
      waive: if(Keyword.get(opts, :waive, false), do: waivers(Map.get(answer, "waive"), "waive"), else: []),
      refuse_waiver: if(Keyword.get(opts, :refuse_waiver, false), do: waivers(Map.get(answer, "refuse_waiver"), "refuse_waiver"), else: []),
      settle: if(Keyword.get(opts, :settle, false), do: settlements(Map.get(answer, "settle")), else: []),
      prove: if(Keyword.get(opts, :prove, false), do: proofs(Map.get(answer, "prove")), else: []),
      services: services(Map.get(answer, "services")),
      hold: if(Keyword.get(opts, :hold, false), do: hold(Map.get(answer, "hold")))
    }
  end

  # What the plan answers to each gap of the last trace. One that misses its shape is dropped.
  defp gap_answers(answers) when is_list(answers) and length(answers) > @max_gap_answers,
    do: {:error, "`answers` lists #{length(answers)} entries, and an answer holds at most #{@max_gap_answers}"}

  defp gap_answers(answers) when is_list(answers) do
    all_listed(for %{} = answer <- answers, do: gap_answer(answer))
  end

  defp gap_answers(_none), do: {:ok, []}

  defp gap_answer(answer) do
    case whole_texts(answer, [gap: @id_max, answer: @gap_answer_max], "answers") do
      {:ok, %{gap: _gap, answer: _text}} = read -> read
      {:ok, _malformed} -> {:ok, nil}
      {:error, _why} = refused -> refused
    end
  end

  # The points a later run must answer (`SymphonyElixir.TicketItems`), each for one run kind. One
  # that names no run kind it may be for, or no text, is dropped; a text over its limit refuses the
  # answer, as a later run works from it.
  defp items(items) when is_list(items) and length(items) > @items_max,
    do: {:error, "`items` lists #{length(items)} entries, and an answer holds at most #{@items_max}"}

  defp items(items) when is_list(items) do
    items
    |> Enum.with_index(1)
    |> Enum.map(fn {item, place} -> item(item, "items[#{place}]") || {:ok, List.first(kept(nil, "items[#{place}]"))} end)
    |> all_listed()
  end

  defp items(_none), do: {:ok, []}

  defp item(%{"run_kind" => run_kind} = item, where) when is_binary(run_kind) do
    with true <- run_kind in TicketItems.run_kinds(),
         {:ok, %{text: text}} <- whole_texts(item, [text: @item_text_max], where) do
      {:ok, %{run_kind: run_kind, text: text}}
    else
      {:error, _why} = refused -> refused
      _malformed -> nil
    end
  end

  defp item(_item, _where), do: nil

  # The services the ticket's runs start with: the names of a list, nil for anything else.
  defp services(services) when is_list(services), do: services |> names() |> Enum.take(TicketServices.max())
  defp services(_none), do: nil

  # The merge the turn holds, with why; one that misses its shape is dropped.
  defp hold(nil), do: nil

  defp hold(%{} = hold) do
    case optional_text(hold, "reason", @reason_max, "hold") do
      reason when is_binary(reason) -> %{reason: reason}
      _blank -> dropped_hold()
    end
  end

  defp hold(_hold), do: dropped_hold()

  defp dropped_hold do
    Logger.warning("Conductor answer's `hold` was dropped: it needs a `reason`")
    nil
  end

  # How the plan is read: the Grooming turn's must be there (`true`), a message that changes the ask
  # must bring one (`:ask`), and where one is optional it is read when the answer holds one.
  defp plan_read(true, _asks?, _answer), do: true
  defp plan_read(_opt, true, _answer), do: :ask
  defp plan_read(:optional, _asks?, %{"plan" => %{}}), do: true
  defp plan_read(_opt, _asks?, _answer), do: false

  # The ticket a message on a finished ticket asks for; one that misses its shape is dropped.
  defp new_ticket(nil), do: {:ok, nil}

  defp new_ticket(%{} = ticket) do
    with title when is_binary(title) <- optional_text(ticket, "title", @ticket_title_max, "new_ticket"),
         {:ok, ask} when is_binary(ask) <- whole_text(ticket, "ask", @sub_ticket_ask_max, "new_ticket") do
      {:ok, put_text(%{title: title, ask: ask}, :repo, ticket, 200, "new_ticket")}
    else
      {:error, _why} = refused -> refused
      _malformed -> dropped_new_ticket()
    end
  end

  defp new_ticket(_ticket), do: dropped_new_ticket()

  defp dropped_new_ticket do
    Logger.warning("Conductor answer's `new_ticket` was dropped: it needs a `title` and an `ask`")
    {:ok, nil}
  end

  # The waivers, or refusals to waive, that are well formed, one per check; the rest are dropped one
  # by one and logged.
  defp waivers(waivers, field) when is_list(waivers) do
    waivers
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {waiver, place} -> waiver |> waiver("#{field}[#{place}]") |> kept("#{field}[#{place}]") end)
    |> Enum.uniq_by(& &1.check_id)
    |> Enum.take(@waivers_max)
  end

  defp waivers(_waivers, _field), do: []

  defp waiver(%{} = waiver, where) do
    with check_id when is_binary(check_id) <- optional_text(waiver, "check_id", @id_max, where),
         reason when is_binary(reason) <- optional_text(waiver, "reason", @reason_max, where) do
      %{check_id: check_id, reason: reason}
    end
  end

  defp waiver(_waiver, _where), do: nil

  # The questions the turn settles, one entry per question; the rest are dropped one by one and logged.
  defp settlements(settlements) when is_list(settlements) do
    settlements
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {settlement, place} -> settlement |> settlement("settle[#{place}]") |> kept("settle[#{place}]") end)
    |> Enum.uniq_by(& &1.question_id)
    |> Enum.take(@waivers_max)
  end

  defp settlements(_settlements), do: []

  defp settlement(%{} = settlement, where) do
    with id when is_binary(id) <- optional_text(settlement, "question_id", 64, where),
         reason when is_binary(reason) <- optional_text(settlement, "reason", @reason_max, where) do
      %{question_id: id, reason: reason}
    end
  end

  defp settlement(_settlement, _where), do: nil
  # The proofs that are well formed, one per check; the rest are dropped one by one and logged.
  defp proofs(proofs) when is_list(proofs) do
    proofs
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {proof, place} -> proof |> proof("prove[#{place}]") |> kept("prove[#{place}]") end)
    |> Enum.uniq_by(& &1.check_id)
    |> Enum.take(@waivers_max)
  end

  defp proofs(_proofs), do: []

  defp proof(%{} = proof, where) do
    with check_id when is_binary(check_id) <- optional_text(proof, "check_id", @id_max, where),
         evidence when is_binary(evidence) <- optional_text(proof, "evidence", 200, where) do
      put_text(%{check_id: check_id, evidence: evidence}, :details, proof, @reason_max, where)
    end
  end

  defp proof(_proof, _where), do: nil

  defp kept(nil, where) do
    Logger.warning("Conductor answer's `#{where}` was dropped: it misses its shape or its reason")
    []
  end

  defp kept(entry, _where), do: [entry]

  # The operations, all or none: one that can't be read refuses the answer, which goes back to the
  # Conductor naming each one at fault.
  defp operations(operations) when is_list(operations) and length(operations) > @operations_max,
    do: {:error, "`tree` lists #{length(operations)} operations, and an answer holds at most #{@operations_max}"}

  defp operations(operations) when is_list(operations) do
    read = operations |> Enum.with_index(1) |> Enum.map(fn {operation, place} -> {operation(operation, "tree[#{place}]"), place} end)

    case for {{:error, why}, place} <- read, do: "`tree[#{place}]`: #{why}" do
      [] -> {:ok, for({{:ok, operation}, _place} <- read, do: operation)}
      refused -> {:error, Enum.join(refused, "; ")}
    end
  end

  defp operations(nil), do: {:ok, []}
  defp operations(_operations), do: {:error, "`tree` must be a list of operations"}

  defp operation(%{"op" => op} = operation, where) when op in @operations do
    with {:reason, reason} when is_binary(reason) <- {:reason, optional_text(operation, "reason", @reason_max, where)},
         {:ok, read} <- operation(op, operation, where) do
      {:ok, Map.merge(read, %{op: op, reason: reason})}
    else
      {:reason, nil} -> {:error, "it needs a `reason`, a non-blank string"}
      {:error, _why} = refused -> refused
    end
  end

  defp operation(%{} = operation, _where), do: {:error, "`op` must be one of #{Enum.join(@operations, ", ")}, not #{inspect(Map.get(operation, "op"))}"}
  defp operation(_operation, _where), do: {:error, "an operation must be an object"}

  defp operation("add", operation, where) do
    with {:ok, title} <- needed(operation, "title", @ticket_title_max, where, "an `add` needs a `title` and an `ask`"),
         {:ok, ask} <- needed_ask(operation, where, "an `add` needs a `title` and an `ask`") do
      %{title: title, ask: ask, after: names(Map.get(operation, "after"))}
      |> put_text(:repo, operation, 200, where)
      |> put_text(:before, operation, 50, where)
      |> put_text(:key, operation, @id_max, where)
      |> then(&{:ok, &1})
    end
  end

  defp operation("rewrite", operation, where) do
    with {:ok, ticket} <- needed(operation, "ticket", 50, where, "a `rewrite` needs the `ticket` and its new `ask`"),
         {:ok, ask} <- needed_ask(operation, where, "a `rewrite` needs the `ticket` and its new `ask`") do
      {:ok, %{ticket: ticket, ask: ask, stop: Map.get(operation, "stop") == true}}
    end
  end

  defp operation("reorder", operation, where) do
    with {:ok, ticket} <- needed(operation, "ticket", 50, where, "a `reorder` needs the `ticket` it moves") do
      case {optional_text(operation, "before", 50, where), Map.get(operation, "to")} do
        {before, nil} when is_binary(before) -> {:ok, %{ticket: ticket, before: before}}
        {nil, place} when place in @places -> {:ok, %{ticket: ticket, to: place}}
        _neither -> {:error, ~s[a `reorder` needs either `before`, the sub-ticket it goes in front of, or `to`, "first" or "last", not both]}
      end
    end
  end

  defp operation("depend", operation, where) do
    with {:ok, ticket} <- needed(operation, "ticket", 50, where, "a `depend` needs the `ticket` and the list it waits `after`") do
      case Map.get(operation, "after") do
        waits when is_list(waits) -> {:ok, %{ticket: ticket, after: names(waits)}}
        _missing -> {:error, "a `depend` needs `after`: the complete list of sub-tickets it waits on, `[]` for none"}
      end
    end
  end

  defp operation(_cancel_or_stop, operation, where) do
    with {:ok, ticket} <- needed(operation, "ticket", 50, where, "it needs the `ticket` it is about"), do: {:ok, %{ticket: ticket}}
  end

  defp needed(map, field, max, where, why) do
    case optional_text(map, field, max, where) do
      nil -> {:error, why}
      text -> {:ok, text}
    end
  end

  defp needed_ask(operation, where, why) do
    with {:ok, nil} <- whole_text(operation, "ask", @sub_ticket_ask_max, where), do: {:error, why}
  end

  # The names a list gives, each trimmed once; anything but a non-blank string is dropped.
  defp names(names), do: for(name <- List.wrap(names), is_binary(name), String.trim(name) != "", uniq: true, do: String.trim(name))

  # Read only for the Grooming turn, and only when it asked nothing: a question leaves the plan to
  # the turn that reads the person's answer.
  defp plan(_plan, false = _read?, _ask_person, _sub_tickets), do: {:ok, nil}
  defp plan(_plan, true, %{} = _ask_person, _sub_tickets), do: {:ok, nil}
  defp plan(nil, true, nil, _sub_tickets), do: {:error, "the answer holds neither a `plan` nor a question (`ask_person`)"}
  defp plan(plan, :ask, nil, _sub_tickets) when not is_map(plan), do: {:error, "`ask` is true, so the answer must hold the new `plan`"}

  defp plan(%{} = plan, _read, nil, {mode, qa_setting?}) do
    reads = [
      shape: one_of(plan, "shape", @plan_shapes, "plan"),
      summary: required_text(plan, "summary", @plan_summary_max, "plan"),
      text: required_whole(plan, "text", @plan_text_max, "plan"),
      checks: entries(Map.get(plan, "checks"), "plan.checks", TicketPlan.max_checks(), &check(&1, &2, qa_setting?)),
      size: plan_size(Map.get(plan, "size")),
      limits: limits(Map.get(plan, "limits")),
      outcome: with_outcome(Map.get(plan, "checks")),
      parts: plan_parts(Map.get(plan, "parts")),
      sub_tickets: sub_tickets(Map.get(plan, "sub_tickets"), plan_shape(plan), mode, qa_setting?)
    ]

    with {:ok, read} <- all_read(reads) do
      {:ok, read |> Map.put(:layers, plan_layers(Map.get(plan, "layers"))) |> put_text(:reason, plan, @reason_max, "plan")}
    end
  end

  defp plan(_plan, true, nil, _sub_tickets), do: {:error, "`plan` must be an object"}

  # The parts of the map the plan touches, each once, no more than a plan names.
  defp plan_parts(parts) when is_list(parts) do
    case names(parts) do
      names when length(names) > @max_parts -> {:error, "`plan.parts` lists #{length(names)} parts, and a plan names at most #{TicketPlan.max_parts()}"}
      names -> {:ok, names}
    end
  end

  defp plan_parts(_none), do: {:ok, nil}

  # Layers only add QA to work a person sees, so they never refuse a plan: unknown names are dropped.
  defp plan_layers(layers) when is_list(layers) do
    layers |> Enum.map(&Map.get(@older_layers, &1, &1)) |> Enum.filter(&(&1 in @plan_layers)) |> Enum.uniq()
  end

  defp plan_layers(_layers), do: []

  # What the plan states cannot be proved before its delivery, each with why. Left out, a later
  # version keeps the ones before it (`SymphonyElixir.TicketPlan.write/4`).
  defp limits(nil), do: {:ok, nil}
  defp limits([]), do: {:ok, []}

  defp limits(limits) when is_list(limits) and length(limits) <= @limits_max do
    limits
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {limit, place}, {:ok, read} ->
      case limit(limit, "plan.limits[#{place}]") do
        {:ok, limit} -> {:cont, {:ok, read ++ [limit]}}
        {:error, _why} = refused -> {:halt, refused}
      end
    end)
  end

  defp limits(_limits), do: {:error, "`plan.limits` must list at most #{@limits_max} limits, each with its `statement` and `because`"}

  defp limit(%{} = limit, where) do
    with {:ok, statement} <- required_whole(limit, "statement", @check_statement_max, where),
         {:ok, because} <- required_whole(limit, "because", @check_statement_max, where),
         do: {:ok, %{statement: statement, because: because}}
  end

  defp limit(_limit, where), do: {:error, "`#{where}` must be an object with its `statement` and `because`"}

  # The shape the sub-tickets are read by: the plan's, or what listing them says when it names none.
  defp plan_shape(%{"shape" => shape}) when shape in @plan_shapes, do: shape
  defp plan_shape(%{"sub_tickets" => [_ | _]}), do: "split"
  defp plan_shape(_plan), do: "single"

  # A check kept by its `id` may leave out its kind: `SymphonyElixir.TicketPlan.write/4` then knows it.
  defp with_outcome([_ | _] = checks) do
    if Enum.any?(checks, &(not is_map(&1) or &1["kind"] not in @check_kinds or &1["kind"] == "outcome")),
      do: {:ok, nil},
      else: {:error, "`plan.checks` holds no check of kind `outcome`"}
  end

  defp with_outcome(_none), do: {:ok, nil}

  defp plan_size(%{"tokens" => tokens, "runs" => runs}) when is_integer(tokens) and tokens >= 0 and is_integer(runs) and runs >= 0,
    do: {:ok, %{tokens: tokens, runs: runs}}

  defp plan_size(_size), do: {:error, "`plan.size` must hold `tokens` and `runs`, both whole numbers"}

  # Every field Symphony cannot take is named at once, so one more answer can put them all right.
  defp check(%{} = check, place, qa_setting?) do
    where = "plan.checks[#{place}]"
    type = Map.get(check, "type")
    kept? = kept?(check)

    reads = [
      kind: if(kept? and is_nil(Map.get(check, "kind")), do: {:ok, nil}, else: one_of(check, "kind", @check_kinds, where)),
      statement: check_statement(check, where, kept?),
      type: one_of(check, "type", CheckType.types(), where),
      texts: whole_texts(check, @check_texts, where),
      state: whole_text(check, "needs", @check_walk_max, where),
      walked: walkable(check, type, where),
      searched: searched(check, type, where),
      placed: placed(check, type, where, qa_setting? or not kept?),
      driven: driven(check, type, where)
    ]

    with {:ok, read} <- all_read(reads) do
      %{type: type, proof: CheckType.proof(type)}
      |> Map.merge(Map.take(read, [:kind, :statement, :state]))
      |> Map.merge(read.searched)
      |> Map.merge(read.placed)
      |> Map.merge(read.driven)
      |> Map.merge(read.texts)
      |> put_present(:size, if(Map.get(check, "size") in @check_sizes, do: Map.get(check, "size")))
      |> then(&{:ok, &1})
    end
  end

  defp check(_check, place, _qa_setting?), do: {:error, "`plan.checks[#{place}]` must be an object"}

  defp check_statement(check, where, true), do: whole_text(check, "statement", @check_statement_max, where)
  defp check_statement(check, where, false), do: required_whole(check, "statement", @check_statement_max, where)

  # A check that stands is named by its `id` and may leave out what does not change:
  # `SymphonyElixir.TicketPlan.write/4` carries the stored fields, and refuses the plan when there
  # are none to carry.
  defp kept?(check), do: is_binary(Map.get(check, "id")) and String.trim(check["id"]) != ""

  # A QA check is walked: it says what to do and what to expect.
  defp walkable(check, "qa_step", where) do
    missing = if kept?(check), do: [], else: Enum.reject(["action", "expect"], &(optional_text(check, &1, @check_walk_max, where) != nil))

    if missing == [],
      do: {:ok, nil},
      else: {:error, Enum.map_join(missing, "; ", &"`#{where}.#{&1}` must be a non-blank string: a `qa_step` check says what to do and what to expect")}
  end

  defp walkable(_check, _type, _where), do: {:ok, nil}

  # A `removed` check names what Symphony searches the repository for, one line of literal text,
  # and may name the path it searches under. One that stands may leave out the text (`kept?/1`).
  defp searched(check, "removed", where) do
    search = if kept?(check) and is_nil(check["search"]), do: {:ok, nil}, else: search_line(check, where)
    all_read(search: search, path: search_path(Map.get(check, "path"), where))
  end

  defp searched(_check, _type, _where), do: {:ok, %{}}

  defp search_line(check, where) do
    with {:ok, search} <- whole_text(check, "search", @check_search_max, where) do
      if is_nil(search) or String.contains?(search, ["\n", "\r"]),
        do: {:error, "`#{where}.search` must be one line of text: a `removed` check names what Symphony searches the repository for"},
        else: {:ok, search}
    end
  end

  defp search_path(nil, _where), do: {:ok, nil}

  defp search_path(path, where) do
    with :error <- repo_path(path), do: {:error, "`#{where}.path` must be the repo-relative path Symphony searches under" <> @path_rule}
  end

  # The client of the map a QA check drives (`part`) and its `platform`, as given: whether the map
  # holds them is `SymphonyElixir.TicketPlan.write/4`'s to check.
  defp driven(check, "qa_step", where) do
    all_read(part: whole_text(check, "part", @part_max, where), platform: platform(Map.get(check, "platform"), where))
  end

  defp driven(_check, _type, _where), do: {:ok, %{}}

  defp platform(nil, _where), do: {:ok, nil}
  defp platform(platform, _where) when platform in @platforms, do: {:ok, platform}
  defp platform(_platform, where), do: {:error, "`#{where}.platform` must be one of #{Enum.join(@platforms, ", ")}"}

  # Where a QA check is walked (`setting`) and the state it is walked on (`walked_on`), in fixed
  # shapes a reader takes as data. Grooming (`qa_setting?`) and a new check must give both; a later
  # turn may leave them out of a check it keeps (`SymphonyElixir.TicketPlan.write/4` carries the stored ones).
  # A field given is checked whatever the turn, and other kinds carry neither.
  defp placed(check, "qa_step", where, qa_setting?), do: placed(check, where, qa_setting?)
  # A design check may say where its screen is drawn, and never has to.
  defp placed(check, "design_match", where, _qa_setting?), do: placed(check, where, false)
  defp placed(_check, _type, _where, _qa_setting?), do: {:ok, %{}}

  defp placed(check, where, required?) do
    all_read(
      setting: given(check, "setting", where, required?, &setting/2),
      walked_on: given(check, "walked_on", where, required?, &walked_on/2)
    )
  end

  defp given(check, field, where, required?, read) do
    case Map.get(check, field) do
      nil when required? -> {:error, "`#{where}.#{field}` is missing: a `qa_step` check says #{@placed_why[field]}"}
      nil -> {:ok, nil}
      value -> read.(value, "#{where}.#{field}")
    end
  end

  defp setting(%{} = setting, where) do
    source = one_of(setting, "source", @setting_sources, where)

    all_read(
      source: source,
      fixture: with({:ok, source} <- source, do: fixture(source, Map.get(setting, "fixture"), where)),
      place: place(setting, where),
      page: page(setting, where),
      window: window(Map.get(setting, "window"), "#{where}.window"),
      appearance: appearance(setting, where)
    )
  end

  defp setting(_setting, where), do: {:error, "`#{where}` must be an object: its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`"}

  # Where the walk starts: a place the client declares, by name, with its params, else a page. Only
  # the shape is read here; the map says which places there are.
  defp place(%{"place" => place, "page" => page}, where) when not is_nil(place) and not is_nil(page),
    do: {:error, "`#{where}` names a `place` and a `page`: a walk starts from one, the `place`"}

  defp place(%{"place" => %{"name" => name} = place}, where) when is_binary(name) do
    params = place["params"] || %{}

    if Map.keys(place) -- ["name", "params"] == [] and String.trim(name) != "" and is_map(params) and Enum.all?(params, fn {_name, value} -> is_binary(value) end),
      do: {:ok, put_present(%{name: name}, :params, if(params != %{}, do: params))},
      else: {:error, place_shape(where)}
  end

  defp place(%{"place" => place}, where) when not is_nil(place), do: {:error, place_shape(where)}
  defp place(_setting, _where), do: {:ok, nil}

  defp place_shape(where), do: ~s[`#{where}.place` must be {"name": <a place of the check's client>, "params": {<its params, each a text, by name>}}]

  defp page(%{"place" => place}, _where) when not is_nil(place), do: {:ok, nil}
  # With neither, the walk starts on the app's first page.
  defp page(%{"page" => page}, where) when not is_nil(page), do: start(page, "#{where}.page")
  defp page(_setting, _where), do: {:ok, nil}

  # Where the walk starts, as data: a page of the window (`view`), a ticket's page (`ticket`), or
  # a ticket's page over a page (both). Free text is not read here: a stored plan's is
  # (`SymphonyElixir.QaPages.start/1`).
  defp start(%{} = page, where) when map_size(page) > 0 do
    with [] <- Map.keys(page) -- ["view", "ticket"],
         {:ok, view} <- start_view(Map.get(page, "view")),
         {:ok, ticket} <- start_ticket(Map.get(page, "ticket")),
         start when map_size(start) > 0 <- %{} |> put_present(:view, view) |> put_present(:ticket, ticket) do
      {:ok, start}
    else
      _other -> start(nil, where)
    end
  end

  defp start(_page, where) do
    {:error,
     ~s[`#{where}` must name where the walk starts, as data: {"view": <a page of the window: #{QaPages.listing()}>}, ] <>
       ~s[{"ticket": <the identifier of the ticket whose page the check is about, such as "SHOP-410">}, or both for a ticket's page over a page. ] <>
       "An app that has no such page takes no `page`: the walk starts on its first page, and the `action` says the way"}
  end

  defp start_view(nil), do: {:ok, nil}

  defp start_view(view) when is_binary(view) do
    case QaPages.named(view) do
      {:ok, %{name: name}} -> {:ok, name}
      :error -> :error
    end
  end

  defp start_view(_view), do: :error

  defp start_ticket(nil), do: {:ok, nil}

  defp start_ticket(ticket) when is_binary(ticket) do
    if QaPages.ticket?(String.trim(ticket)), do: {:ok, ticket |> String.trim() |> String.upcase()}, else: :error
  end

  defp start_ticket(_ticket), do: :error

  defp fixture("live", nil, _where), do: {:ok, nil}
  defp fixture("live", _fixture, where), do: {:error, ~s[`#{where}.fixture` must be left out: the `source` is "live", a server and no fixture]}

  defp fixture("fixture", fixture, where) do
    case repo_path(fixture) do
      {:ok, path} -> {:ok, path}
      :error -> {:error, ~s[`#{where}.fixture` must be the repo-relative path of the fixture directory, since the `source` is "fixture"] <> @path_rule}
    end
  end

  defp appearance(%{"appearance" => appearance} = setting, where) when not is_nil(appearance), do: one_of(setting, "appearance", @appearances, where)
  defp appearance(_setting, _where), do: {:ok, nil}

  # A kept check's window may come back with the `name` Symphony stored it under, which it names again.
  defp window(nil, _where), do: {:ok, nil}
  defp window(%{"name" => _name} = window, where), do: window |> Map.delete("name") |> window(where)

  defp window(%{"width" => width, "height" => height} = window, where) when map_size(window) == 2 do
    case Enum.find([{"width", width}, {"height", height}], fn {_side, length} -> not window_side?(length) end) do
      nil ->
        {:ok, %{width: width, height: height}}

      {side, _length} ->
        {:error, "`#{where}.#{side}` must be a whole number of px from #{@least_window_side} to #{@most_window_side}"}
    end
  end

  defp window(_window, where), do: {:error, "`#{where}` must be an object holding the `width` and the `height`, in px"}

  defp window_side?(length), do: is_integer(length) and length in @least_window_side..@most_window_side

  defp walked_on([_ | _] = entries, where) when length(entries) > @walked_on_max,
    do: {:error, "`#{where}` lists #{length(entries)} entries, and a check holds at most #{@walked_on_max}"}

  defp walked_on([_ | _] = entries, where) do
    entries
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {entry, place}, {:ok, acc} ->
      case walked_on_entry(entry, "#{where}[#{place}]") do
        {:ok, read} -> {:cont, {:ok, [read | acc]}}
        {:error, _why} = refused -> {:halt, refused}
      end
    end)
    |> then(fn
      {:ok, read} -> {:ok, Enum.reverse(read)}
      refused -> refused
    end)
  end

  defp walked_on(_entries, where), do: {:error, "`#{where}` must list at least one `{\"path\": ..., \"holds\": ...}`: the state the check is walked on"}

  defp walked_on_entry(%{} = entry, where) do
    with {:ok, holds} <- one_of(entry, "holds", @walked_on_holds, where) do
      case repo_path(Map.get(entry, "path")) do
        {:ok, path} -> {:ok, %{path: path, holds: holds}}
        :error -> {:error, "`#{where}.path` must be the repo-relative path of a seed or fixture file or directory" <> @path_rule}
      end
    end
  end

  defp walked_on_entry(_entry, where), do: {:error, "`#{where}` must be an object: its `path` and what it `holds`"}

  # A path inside the repository, as written from its root: never absolute, never `~`, `./` or `..`.
  defp repo_path(path) when is_binary(path) do
    path = String.trim(path)
    segments = String.split(path, "/")

    cond do
      path == "" or String.length(path) > @path_max -> :error
      String.starts_with?(path, ["/", "~", "./", "\\"]) -> :error
      ".." in segments or String.contains?(path, "\\") -> :error
      true -> {:ok, path}
    end
  end

  defp repo_path(_path), do: :error

  # Outside Grooming the sub-tickets are Symphony's to keep: none need be listed, and the ones
  # listed are read as what the turn wants of them (`kept_entry/2`).
  defp sub_tickets(entries, _shape, :kept, _qa_setting?) when entries in [nil, []], do: {:ok, nil}
  defp sub_tickets(entries, _shape, :kept, _qa_setting?), do: entries(entries, "plan.sub_tickets", TicketPlan.max_sub_tickets(), &kept_entry/2)
  defp sub_tickets(_entries, "single", :required, _qa_setting?), do: {:ok, nil}
  defp sub_tickets(entries, "split", :required, qa_setting?), do: entries(entries, "plan.sub_tickets", TicketPlan.max_sub_tickets(), &sub_ticket(&1, &2, qa_setting?))

  # An entry that names a sub-ticket the ticket has keeps it (with a new `ask` when it gives one);
  # one that names none is a new sub-ticket, which needs a title and an ask.
  defp kept_entry(%{} = entry, place) do
    where = "plan.sub_tickets[#{place}]"
    title = optional_text(entry, "title", @ticket_title_max, where)

    with {:ok, ask} <- whole_text(entry, "ask", @sub_ticket_ask_max, where),
         {:ok, key} <- whole_text(entry, "key", @id_max, where),
         do: kept_entry(entry, where, %{key: key, title: title, ask: ask})
  end

  defp kept_entry(_entry, place), do: {:error, "`plan.sub_tickets[#{place}]` must be an object"}

  defp kept_entry(entry, where, %{key: key, title: title, ask: ask}) do
    case optional_text(entry, "identifier", 50, where) do
      nil when is_nil(title) or is_nil(ask) ->
        {:error,
         "`#{where}` names no `identifier`, so it would be a new sub-ticket, and a new one needs a `title` and an `ask`. " <>
           "Name the sub-ticket it is by its `identifier`, give it a `title` and an `ask`, or leave `plan.sub_tickets` out " <>
           "and change the sub-tickets with `tree` operations"}

      identifier ->
        %{}
        |> put_present(:key, key)
        |> put_present(:identifier, identifier)
        |> put_present(:title, title)
        |> put_present(:ask, ask)
        |> put_present(:after, if(Map.has_key?(entry, "after"), do: names(Map.get(entry, "after"))))
        |> put_text(:repo, entry, 200, where)
        |> then(&{:ok, &1})
    end
  end

  defp sub_ticket(%{} = entry, place, qa_setting?) do
    where = "plan.sub_tickets[#{place}]"

    with {:ok, title} <- required_text(entry, "title", @ticket_title_max, where),
         {:ok, ask} <- required_whole(entry, "ask", @sub_ticket_ask_max, where),
         {:ok, key} <- key(entry, place, where),
         {:ok, plan} <- sub_ticket_plan(entry, where, qa_setting?) do
      %{key: key, title: title, ask: ask, after: names(Map.get(entry, "after"))}
      |> put_present(:plan, plan)
      |> put_text(:repo, entry, 200, where)
      |> put_text(:identifier, entry, 50, where)
      |> then(&{:ok, &1})
    end
  end

  defp sub_ticket(_entry, place, _qa_setting?), do: {:error, "`plan.sub_tickets[#{place}]` must be an object"}

  # The plan of a new sub-ticket, read as the ticket's own is; one that is adopted keeps what it has.
  defp sub_ticket_plan(%{"plan" => %{"shape" => "split"}}, where, _qa_setting?),
    do: {:error, "`#{where}.plan` is a split: leave the `plan` of a sub-ticket that must be split out, and its own Grooming splits it"}

  defp sub_ticket_plan(%{"plan" => %{} = plan} = entry, where, qa_setting?) do
    case {optional_text(entry, "identifier", 50, where), plan |> Map.put("shape", "single") |> plan(true, nil, {:required, qa_setting?})} do
      {identifier, _plan} when is_binary(identifier) -> {:ok, nil}
      {nil, {:ok, read}} -> {:ok, read |> put_present(:services, services(Map.get(plan, "services"))) |> Map.reject(fn {name, value} -> name == :reason or is_nil(value) end)}
      {nil, {:error, why}} -> {:error, "in `#{where}.plan`: #{why}"}
    end
  end

  defp sub_ticket_plan(entry, where, _qa_setting?) do
    if is_nil(Map.get(entry, "plan")), do: {:ok, nil}, else: {:error, "`#{where}.plan` must be an object"}
  end

  # A list of 1 to `max` entries whose every entry reads (`read.(entry, its place)`), else the first refusal.
  defp entries([_ | _] = entries, where, max, _read) when length(entries) > max,
    do: {:error, "`#{where}` lists #{length(entries)} entries, and a plan holds at most #{max}"}

  defp entries([_ | _] = entries, _where, _max, read) do
    entries
    |> Enum.with_index(1)
    |> Enum.map(fn {entry, place} -> read.(entry, place) end)
    |> all_listed()
  end

  defp entries(_entries, where, _max, _read), do: {:error, "`#{where}` must list at least one entry"}

  # What each read of a list gave, in order, without the ones that gave nothing, or every reason one was refused.
  defp all_listed(reads) do
    with {:ok, read} <- reads |> Enum.with_index(fn read, place -> {place, read} end) |> all_read(),
         do: {:ok, read |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))}
  end

  # What each read gave, under its name, without the ones that gave nothing; or every reason one
  # was refused, each once, in the order read.
  defp all_read(reads) do
    case for({_name, {:error, why}} <- reads, do: why) do
      [] -> {:ok, for({name, {:ok, value}} <- reads, not is_nil(value), into: %{}, do: {name, value})}
      reasons -> {:error, reasons |> Enum.uniq() |> Enum.join("; ")}
    end
  end

  # The key the sub-ticket entry gives, else its place's (`s2`).
  defp key(entry, place, where) do
    with {:ok, nil} <- whole_text(entry, "key", @id_max, where), do: {:ok, "s#{place}"}
  end

  defp one_of(map, field, allowed, where) do
    value = Map.get(map, field)
    if value in allowed, do: {:ok, value}, else: {:error, "`#{where}.#{field}` must be one of #{Enum.join(allowed, ", ")}"}
  end

  defp required_text(map, field, max, where) do
    case optional_text(map, field, max, where) do
      nil -> {:error, "`#{where}.#{field}` must be a non-blank string"}
      text -> {:ok, text}
    end
  end

  defp required_whole(map, field, max, where) do
    with {:ok, nil} <- whole_text(map, field, max, where), do: {:error, "`#{where}.#{field}` must be a non-blank string"}
  end

  # The texts `fields` name (each with its limit) that the map holds, under their names.
  defp whole_texts(map, fields, where), do: all_read(for {field, max} <- fields, do: {field, whole_text(map, Atom.to_string(field), max, where)})

  # A text an agent builds from or Symphony matches: over its limit it is refused, never cut.
  defp whole_text(map, field, max, where) do
    text = with text when is_binary(text) <- Map.get(map, field), do: String.trim(text)

    cond do
      not is_binary(text) or text == "" -> {:ok, nil}
      String.length(text) > max -> {:error, "`#{where}.#{field}` holds #{String.length(text)} characters, and it may hold at most #{max} (#{String.length(text) - max} too many): nothing of it is cut"}
      true -> {:ok, text}
    end
  end

  defp optional_text(map, field, max, where) do
    case Map.get(map, field) do
      text when is_binary(text) -> if String.trim(text) == "", do: nil, else: fit(String.trim(text), max, "#{where}.#{field}")
      _missing -> nil
    end
  end

  defp put_text(entry, key, source, max, where), do: put_present(entry, key, optional_text(source, Atom.to_string(key), max, where))

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, %{} = answer} -> {:ok, answer}
      {:ok, _other} -> {:error, "the answer is not a JSON object"}
      {:error, _reason} -> {:error, "the answer is not valid JSON"}
    end
  end

  # Written only when the next run needs direction: null or a blank string reads as none.
  defp instructions(nil), do: {:ok, nil}

  defp instructions(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:ok, nil}
      text -> {:ok, fit(text, @instructions_max, "instructions")}
    end
  end

  defp instructions(_text), do: {:error, "`instructions` must be a string or null"}

  defp steer(nil), do: {:ok, nil}

  defp steer(%{"message" => message, "when" => moment}) when is_binary(message) and moment in ["next_turn", "now"] do
    message = String.trim(message)

    if message == "", do: {:error, "`steer.message` is blank"}, else: {:ok, %{message: fit(message, @steer_max, "steer.message"), when: moment}}
  end

  defp steer(_steer), do: {:error, "`steer` must be null or hold a `message` and `when` (`next_turn` or `now`)"}

  defp stop(nil), do: {:ok, nil}
  defp stop(%{"reason" => reason}) when is_binary(reason) and reason != "", do: {:ok, %{reason: String.trim(reason)}}
  defp stop(_stop), do: {:error, "`stop` must be null or hold a `reason`"}

  # Read only where Symphony takes a route; anywhere else the field is ignored. Where only a ticket
  # route is taken, any other route is ignored too.
  defp route(_route, false = _read?), do: {:ok, nil}
  defp route(nil, _read), do: {:ok, nil}
  defp route(%{"to" => "ticket"} = route, _read), do: {:ok, ticket_route(route)}
  defp route(_route, :ticket), do: {:ok, nil}
  defp route(%{"to" => "rerun"} = route, true) when map_size(route) == 1, do: {:ok, %{to: "rerun"}}

  defp route(%{"to" => "rework", "finding" => finding} = route, true) when is_binary(finding) and map_size(route) == 2 do
    finding = String.trim(finding)

    if finding == "",
      do: {:error, "`route.finding` is blank"},
      else: {:ok, %{to: "rework", finding: fit(finding, @finding_max, "route.finding")}}
  end

  defp route(_route, true),
    do: {:error, "`route` must be null, `{\"to\": \"rerun\"}`, `{\"to\": \"rework\", \"finding\": ...}` or `{\"to\": \"ticket\", ...}`"}

  # The stage the turn moves the ticket to, read at every junction: a move decides where the ticket
  # goes, so one that misses its shape refuses the answer.
  defp move(nil), do: {:ok, nil}

  defp move(%{"stage" => stage, "reason" => reason}) when is_binary(stage) and is_binary(reason) do
    cond do
      String.trim(stage) == "" -> {:error, "`move.stage` is blank"}
      String.trim(reason) == "" -> {:error, "`move.reason` is blank"}
      true -> {:ok, %{stage: String.trim(stage), reason: fit(String.trim(reason), @reason_max, "move.reason")}}
    end
  end

  defp move(_move), do: {:error, "`move` must be null or `{\"stage\": ..., \"reason\": ...}`, both strings"}

  # The tickets the ticket waits for, read at every junction. As a move, it decides whether the
  # ticket goes on, so one that misses its shape refuses the answer.
  defp wait_for(nil), do: {:ok, nil}

  defp wait_for(%{"tickets" => tickets, "reason" => reason}) when is_list(tickets) and is_binary(reason) do
    cond do
      names(tickets) == [] -> {:error, "`wait_for.tickets` names no ticket"}
      String.trim(reason) == "" -> {:error, "`wait_for.reason` is blank"}
      true -> {:ok, %{tickets: names(tickets), reason: fit(String.trim(reason), @reason_max, "wait_for.reason")}}
    end
  end

  defp wait_for(_wait), do: {:error, "`wait_for` must be null or `{\"tickets\": [\"<identifier>\", ...], \"reason\": ...}`"}

  # Read as given: `Filing` names what a ticket route misses, so the turn's message is still kept.
  defp ticket_route(route) do
    %{
      to: "ticket",
      relation: ticket_text(route, "relation", 40),
      repo: ticket_text(route, "repo", 200),
      title: ticket_text(route, "title", @ticket_title_max),
      problem: ticket_text(route, "problem", @ticket_text_max),
      wanted: ticket_text(route, "wanted", @ticket_text_max),
      acceptance: ticket_items(route, "acceptance", @ticket_item_max),
      walkthrough: ticket_items(route, "walkthrough", @ticket_item_max),
      evidence: ticket_items(route, "evidence", 200),
      existing: ticket_text(route, "existing", 40),
      failing_tests: ticket_items(route, "failing_tests", 1_000)
    }
  end

  defp ticket_text(route, field, max) do
    case Map.get(route, field) do
      text when is_binary(text) -> if String.trim(text) == "", do: nil, else: fit(String.trim(text), max, "route.#{field}")
      _missing -> nil
    end
  end

  defp ticket_items(route, field, max) do
    case Map.get(route, field) do
      items when is_list(items) ->
        items
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
        |> Enum.map(&fit(String.trim(&1), max, "route.#{field}"))
        |> Enum.uniq()
        |> Enum.take(@ticket_items_max)

      _missing ->
        []
    end
  end

  # A reply to a person's message must be there.
  defp update(text, true = _required?) do
    case update(text) do
      {:ok, nil} -> {:error, "`update` must hold the reply to the person's message"}
      read -> read
    end
  end

  defp update(text, false), do: update(text)

  defp update(nil), do: {:ok, nil}

  defp update(text) when is_binary(text) do
    text = String.trim(text)

    if text == "", do: {:ok, nil}, else: {:ok, fit(text, @update_max, "update")}
  end

  defp update(_text), do: {:error, "`update` must be a string or null"}

  # The picks that are well formed, the first three; the rest are dropped one by one.
  defp blocks(picks) when is_list(picks), do: picks |> Enum.flat_map(&block/1) |> Enum.take(@blocks_max)
  defp blocks(_picks), do: []

  defp block(%{"type" => type} = pick) when type in ["budget", "path", "findings", "epic"],
    do: if(map_size(pick) == 1, do: [%{type: type}], else: [])

  defp block(%{"type" => "steps"} = pick), do: with_run(pick, "steps", [])

  defp block(%{"type" => "attempts", "step_id" => step_id} = pick) when is_binary(step_id) and step_id != "",
    do: with_run(Map.delete(pick, "step_id"), "attempts", step_id: step_id)

  defp block(%{"type" => "evidence", "refs" => refs} = pick) when is_list(refs) and refs != [] and map_size(pick) == 2 do
    if length(refs) <= @evidence_max and Enum.all?(refs, &id?/1), do: [%{type: "evidence", refs: Enum.uniq(refs)}], else: []
  end

  defp block(%{"type" => "compare", "expected" => expected, "actual" => actual} = pick) when map_size(pick) == 3 do
    with {:ok, expected} <- side(expected),
         {:ok, actual} <- side(actual) do
      [%{type: "compare", expected: expected, actual: actual}]
    else
      :error -> []
    end
  end

  defp block(_pick), do: []

  # `steps` and `attempts` take an optional `run_id`, and nothing else.
  defp with_run(pick, type, fields) do
    case Map.delete(pick, "type") do
      empty when map_size(empty) == 0 -> [Map.merge(%{type: type}, Map.new(fields))]
      %{"run_id" => run_id} = only when map_size(only) == 1 -> if id?(run_id), do: [Map.merge(%{type: type, run_id: run_id}, Map.new(fields))], else: []
      _extra -> []
    end
  end

  defp side(%{"text" => text} = side) when is_binary(text) and map_size(side) == 1 do
    text = String.trim(text)
    if text != "" and String.length(text) <= @compare_text_max, do: {:ok, %{text: text}}, else: :error
  end

  defp side(%{"ref" => ref} = side) when map_size(side) == 1, do: if(id?(ref), do: {:ok, %{ref: ref}}, else: :error)
  defp side(_side), do: :error

  defp id?(value), do: is_binary(value) and value != ""

  defp refs(nil), do: {:ok, []}

  defp refs(refs) when is_list(refs) do
    if Enum.all?(refs, &is_binary/1), do: {:ok, Enum.uniq(refs)}, else: {:error, "`refs` must list event ids"}
  end

  defp refs(_refs), do: {:error, "`refs` must list event ids"}

  defp ask_person(nil), do: {:ok, nil}

  defp ask_person(%{} = ask) do
    with {:ok, fields} <- question_fields(ask),
         {:ok, options} <- options(Map.get(ask, "options")) do
      case actioned(options, Map.get(ask, "options")) do
        {:ok, options} ->
          {:ok, Map.put(fields, :options, options)}

        {:error, why} ->
          Logger.warning("Conductor answer's question #{inspect(fields.title)} was dropped: #{why}")
          {:ok, nil}
      end
    end
  end

  defp ask_person(_ask), do: {:error, "`ask_person` must be an object or null"}

  defp question_fields(ask) do
    Enum.reduce_while(@question_fields, {:ok, %{}}, fn field, {:ok, fields} ->
      case Map.get(ask, field) do
        value when is_binary(value) and value != "" -> {:cont, {:ok, Map.put(fields, String.to_existing_atom(field), question_text(field, value))}}
        _missing -> {:halt, {:error, "`ask_person.#{field}` must be a non-blank string"}}
      end
    end)
  end

  defp question_text("title", value), do: fit(value, @title_max, "ask_person.title")
  defp question_text(_field, value), do: value

  # A text no agent builds a plan from is cut, not refused: the answer is still worth recording.
  defp fit(text, max, field) do
    fitted = Facts.fit(text, max)
    if fitted != text, do: Logger.warning("Conductor answer's `#{field}` was #{String.length(text)} characters; cut to #{max}")
    fitted
  end

  defp options(options) when is_list(options) and length(options) in 2..4 do
    Enum.reduce_while(options, {:ok, []}, fn
      %{"label" => label, "effect" => effect} = option, {:ok, acc} when is_binary(label) and is_binary(effect) ->
        waives = for id <- List.wrap(Map.get(option, "waives")), is_binary(id), do: id
        unlocks = List.wrap(Map.get(option, "unlocks"))
        asked = %{label: label, effect: effect, recommended: Map.get(option, "recommended") == true}

        case PathUnlock.unprotected(unlocks) do
          [] ->
            asked = asked |> put_listed(:waives, waives) |> put_listed(:unlocks, PathUnlock.protected(unlocks))
            {:cont, {:ok, acc ++ [asked]}}

          unprotected ->
            {:halt, {:error, unprotected_unlocks(unprotected)}}
        end

      _option, _acc ->
        {:halt, {:error, "each of `ask_person.options` needs a `label` and an `effect`"}}
    end)
  end

  defp options(_options), do: {:error, "`ask_person.options` must list two to four options"}

  defp put_listed(option, _field, []), do: option
  defp put_listed(option, field, listed), do: Map.put(option, field, listed)

  defp unprotected_unlocks(paths) do
    "`ask_person.options.unlocks` names paths that are not protected: #{Enum.map_join(paths, ", ", &inspect/1)}. It may only name " <>
      "the protected paths: #{Enum.join(AgentSandboxConfig.workspace_protected_paths(), ", ")}, or one path inside " <>
      "#{Enum.join(AgentSandboxConfig.file_grant_folders(), ", ")}"
  end

  # Each option's action, from the closed list Symphony acts on; one it can't act on drops the question.
  defp actioned(options, raw) do
    Enum.zip(options, raw)
    |> Enum.reduce_while({:ok, []}, fn {option, raw_option}, {:ok, acc} ->
      case action(Map.get(raw_option, "action"), Map.get(raw_option, "finding")) do
        {:ok, action} -> {:cont, {:ok, acc ++ [Map.merge(option, action)]}}
        {:error, why} -> {:halt, {:error, "option #{inspect(option.label)} #{why}"}}
      end
    end)
  end

  defp action("rework", finding) when is_binary(finding) do
    case String.trim(finding) do
      "" -> {:error, "sends the ticket to Rework with a blank `finding`"}
      finding -> {:ok, %{action: "rework", finding: fit(finding, @finding_max, "ask_person.options.finding")}}
    end
  end

  defp action("rework", _finding), do: {:error, "sends the ticket to Rework without a `finding`"}
  defp action(action, _finding) when action in @actions, do: {:ok, %{action: action}}
  defp action(action, _finding), do: {:error, "names the action #{inspect(action)}, not one of #{Enum.join(@actions, ", ")}"}
end
