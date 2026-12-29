defmodule SymphonyElixir.PrDecision.Facts do
  @moduledoc """
  What the PR and CI watcher knows about one ticket's pull request, in normalised values only: no
  GitHub or Linear shapes. `SymphonyElixir.PrDecision.decide/1` reads nothing else.

  Two kinds of field:

  - **Decided on.** Each takes one value from `domains/0`. A fact that only means something under
    another one (the kind of red, the conflict count) names that condition there and keeps its
    default otherwise. `combinations/1` enumerates every combination, which is how the table test
    proves that every situation has exactly one rule.
  - **Carried.** Names and numbers the action quotes back (the PR number, the base branch, why a
    head reads as having no CI, the phase a CI Fix run returns to, the failing check, the checks
    that failed for Symphony's own runner and why, the evidence
    of each fix run, what a check red on the base too was compared with, the cancelled checks the
    base doesn't require that were set aside past their reruns). They never choose a rule.
    `ahead` and `competing` are both: a rule reads them only as empty or not, and the action names
    the PRs in them.

  A red head is a plain failure (`red_kind: :failure`) unless the facts classify it otherwise.
  `base_held` says that this head was read red on the base branch too (R23 held it) and its branch
  has not been updated from the base since: a failure on it now is the base's fix still to take in.
  `flake: :known` says that every test that failed is known to fail now and then in the repository, seen elsewhere than
  on this ticket (`SymphonyElixir.FailingTests`), so the failure is no reason to change this pull request; `known_flake` names the
  tests, since when and the ticket that owns one of them.
  `new_test_failure` says that the failure names the tests that failed, each failing for the first time on this pull request
  and none known to fail now and then in the repository, and that no CI Fix run has ended on the head
  (`SymphonyElixir.PrWatch.Attempts`): a rerun would only repeat it, so CI Fix starts without one.
  Limits and timeouts arrive as facts (`max_red_attempts`, `landing_timed_out`), so deciding reads
  no config and no clock.

  `review` says whether Code Review approved the head (`:approved`) or still has to judge it
  (`:pending`, the default): an approved head in Code Review is on its way to QA. In Rework it says
  whether a verdict that sends the code back stands on the head (`:changes_requested`: Code Review's
  changes, or a QA fail): that code is about to change, so CI's state decides nothing there.

  `merge_guard` says whether the ticket's plan lets its pull request go on to the merge (`:clear`,
  the default). `:open_checks`: a check of the current plan the next step owes is open (in Merging,
  or in CI Fix on the way back to it, any check; before
  it and in Rework, a `test` or `removed` check). `:rewritten`: a plan version was written after the newest
  coding run started, no steer delivered that version to the run, and it changed a check the code step
  owes (not one only QA proves), so the code and any approval of
  it are for an older plan. `:held`: the
  Conductor held the merge since that run (`SymphonyElixir.TicketJourney.outdated/1`).

  `conductor_turn` says whether the Conductor works on the ticket now, in a turn outside any run
  (`:active`; `:none` is the default): what it decides may send a ticket in Merging elsewhere, so none moves meanwhile.
  """

  @typedoc "The ticket's phase: one of the watched Linear states."
  @type phase :: :in_progress | :code_review | :qa | :rework | :ci_fix | :merging

  @typedoc "A PR that changes some of the same files, with its ticket when Symphony tracks it."
  @type competitor :: %{
          required(:files) => [String.t()],
          optional(:issue_id) => String.t() | nil,
          optional(:issue_identifier) => String.t() | nil,
          optional(:pr_number) => pos_integer() | nil,
          optional(:pr_url) => String.t() | nil,
          optional(:title) => String.t() | nil,
          optional(:head_sha) => String.t() | nil
        }

  @typedoc """
  One CI Fix run's failure: the check that failed, the first line of its error, and the head it
  failed on. The check and the error are its signature (`SymphonyElixir.PrWatch.Attempts.signature/1`).
  `job_ids` are the jobs whose logs it was read from.
  """
  @type failure :: %{
          required(:check) => String.t(),
          required(:error) => String.t(),
          optional(:tests) => [SymphonyElixir.FailingTests.sighting()],
          optional(:job_ids) => [String.t()],
          optional(:head_sha) => String.t() | nil
        }

  @typedoc "How a check red on the base too was compared: by its failing tests, or by its name only."
  @type base_basis :: :tests | :name

  @typedoc """
  What a check red on the base too was compared with: the check, the base's workflow run and the
  commit it ran on, and how they were compared.
  """
  @type base_red :: %{check: String.t() | nil, sha: String.t() | nil, run_id: String.t(), basis: base_basis()}

  @typedoc """
  The checks of the head that failed for Symphony's own runner, not for the code: their names, why in sentences (nil while the
  VM has not said how the runner ended), and why Symphony does not run them again, nil when it does
  (`SymphonyElixir.PrWatch.RunnerFailures`). With `red_kind: :runner_failure` they are not run again; else their rerun is
  still to report, and the head reads as pending.
  """
  @type runner_failure :: %{checks: [String.t()], reason: String.t() | nil, no_rerun: String.t() | nil}

  @type t :: %__MODULE__{
          phase: phase(),
          origin: :code_review | :qa | :rework | :merging | nil,
          github: :ok | :rate_limited,
          hold: :none | :question | :blocked,
          run: :none | :active,
          auto_merge: :off | :armed,
          pr: :missing | :open | :draft | :closed | :merged,
          pr_number: pos_integer() | nil,
          base: :ok | :changed,
          base_ref: String.t() | nil,
          head_origin: :symphony | :person,
          review_comments: :none | :unaddressed,
          review: :pending | :approved | :changes_requested,
          merge_guard: :clear | :open_checks | :rewritten | :held,
          conductor_turn: :none | :active,
          ci: :pending | :green | :none | :red | :required_missing,
          no_ci: :not_configured | :not_reported,
          missing_checks: [String.t()],
          running_checks: [String.t()],
          red_kind: :failure | :cancelled | :human_only | :also_red_on_base | :run_in_progress | :runner_failure,
          runner_failure: runner_failure() | nil,
          base_red: base_red() | nil,
          failing_check: String.t() | nil,
          set_aside: [String.t()],
          rerun_done: boolean(),
          new_test_failure: boolean(),
          base_held: boolean(),
          flake: :none | :known,
          known_flake: SymphonyElixir.FailingTests.known_flake() | nil,
          cancel_reruns: non_neg_integer(),
          red_attempts: non_neg_integer(),
          max_red_attempts: pos_integer(),
          same_failure_streak: non_neg_integer(),
          fix_failures: [failure()],
          mergeable: :clean | :behind | :dirty | :unstable | :blocked | :unknown,
          ahead: [competitor()],
          competing: [competitor()],
          conflict_attempts: non_neg_integer(),
          landing_timed_out: boolean()
        }

  @typedoc """
  The values one fact takes, and the condition under which it is enumerated: each fact named in it
  holding one of the values listed. Outside it the fact keeps its default.
  """
  @type domain :: {atom(), [term()]} | {atom(), [term()], [{atom(), [term()]}]}

  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct phase: :in_progress,
            origin: nil,
            github: :ok,
            hold: :none,
            run: :none,
            auto_merge: :off,
            pr: :open,
            pr_number: nil,
            base: :ok,
            base_ref: nil,
            head_origin: :symphony,
            review_comments: :none,
            review: :pending,
            merge_guard: :clear,
            conductor_turn: :none,
            ci: :pending,
            no_ci: :not_configured,
            missing_checks: [],
            running_checks: [],
            red_kind: :failure,
            runner_failure: nil,
            base_red: nil,
            failing_check: nil,
            set_aside: [],
            rerun_done: false,
            new_test_failure: false,
            base_held: false,
            flake: :none,
            known_flake: nil,
            cancel_reruns: 0,
            red_attempts: 0,
            max_red_attempts: 10,
            same_failure_streak: 0,
            fix_failures: [],
            mergeable: :unknown,
            ahead: [],
            competing: [],
            conflict_attempts: 0,
            landing_timed_out: false

  @phases [:in_progress, :code_review, :qa, :rework, :ci_fix, :merging]
  @with_pr [pr: [:open, :draft]]
  @red_failure [ci: [:red], red_kind: [:failure]]
  @guarded_phases [:code_review, :qa, :ci_fix, :merging]
  @guarded [phase: @guarded_phases, hold: [:none], run: [:none], pr: [:open], ci: [:green], mergeable: [:clean, :dirty]]
  # A placeholder competitor: a rule reads `ahead` and `competing` only as empty or not.
  @competitor %{issue_identifier: "TP-0", pr_number: 1, files: ["SPEC.md"]}

  # In enumeration order: a condition only names a fact listed before it. Each count lists the
  # value just under its limit and the limit itself (`max_red_attempts` is 10; conflicts stop at 3;
  # a cancelled run is rerun twice).
  @red_kinds [:failure, :cancelled, :human_only, :also_red_on_base, :run_in_progress, :runner_failure]
  @domains [
    {:phase, @phases},
    {:github, [:ok, :rate_limited]},
    {:hold, [:none, :question, :blocked]},
    {:run, [:none, :active]},
    {:auto_merge, [:off, :armed]},
    {:pr, [:missing, :open, :draft, :closed, :merged]},
    {:base, [:ok, :changed], @with_pr},
    {:head_origin, [:symphony, :person], @with_pr},
    {:review_comments, [:none, :unaddressed], @with_pr},
    {:review, [:pending, :approved], [phase: [:code_review], pr: [:open, :draft]]},
    {:review, [:pending, :changes_requested], [phase: [:rework], pr: [:open, :draft]]},
    {:ci, [:pending, :green, :none, :red, :required_missing], @with_pr},
    {:red_kind, @red_kinds, [ci: [:red]]},
    {:cancel_reruns, [1, 2], [ci: [:red], red_kind: [:cancelled]]},
    {:base_held, [false, true], @red_failure},
    {:flake, [:none, :known], @red_failure},
    {:rerun_done, [false, true], @red_failure},
    {:new_test_failure, [false, true], @red_failure ++ [flake: [:none], rerun_done: [false]]},
    {:red_attempts, [9, 10], @red_failure},
    {:same_failure_streak, [2, 3], @red_failure},
    {:mergeable, [:clean, :behind, :dirty, :unstable, :blocked, :unknown], @with_pr},
    {:ahead, [[], [@competitor]], [mergeable: [:dirty, :behind]]},
    {:conflict_attempts, [2, 3], [mergeable: [:dirty]]},
    {:competing, [[], [@competitor]], [mergeable: [:dirty]]},
    {:landing_timed_out, [false, true], [mergeable: [:blocked]]},
    # Enumerated, where the merge is next or carried on to, on one clean and one conflicting green PR with
    # no hold and no run: the rule that guards it reads nothing else. In Rework, where a held merge
    # sets the CI rules aside, on a clean PR whatever CI says.
    {:merge_guard, [:clear, :open_checks, :rewritten, :held], @guarded},
    {:merge_guard, [:clear, :held], [phase: [:rework], hold: [:none], run: [:none], pr: [:open], mergeable: [:clean]]},
    # Read in Merging alone, once no plan holds the merge: it comes before every rule that acts on the PR.
    {:conductor_turn, [:none, :active], [phase: [:merging], hold: [:none], run: [:none], pr: [:open]]}
  ]

  @doc "Builds facts from a map or keyword list; an unknown key raises."
  @spec new(map() | keyword()) :: t()
  def new(attrs \\ %{}), do: struct!(__MODULE__, attrs)

  @doc "Every watched phase, in workflow order."
  @spec phases() :: [phase()]
  def phases, do: @phases

  @doc "The values of every fact a rule decides on, with the condition each is enumerated under."
  @spec domains() :: [domain()]
  def domains, do: @domains

  @doc """
  Every combination of the values in `domains`, as facts, lazily. A conditional fact branches only
  where its condition holds.
  """
  @spec combinations([domain()]) :: Enumerable.t()
  def combinations(domains \\ @domains) do
    Enum.reduce(domains, [%__MODULE__{}], fn domain, acc -> Stream.flat_map(acc, &expand(&1, domain)) end)
  end

  defp expand(facts, {field, values}), do: Enum.map(values, &Map.put(facts, field, &1))

  defp expand(facts, {field, values, condition}) do
    if Enum.all?(condition, fn {on, allowed} -> Map.fetch!(facts, on) in allowed end), do: expand(facts, {field, values}), else: [facts]
  end
end
