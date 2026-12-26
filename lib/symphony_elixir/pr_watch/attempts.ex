defmodule SymphonyElixir.PrWatch.Attempts do
  @moduledoc """
  What the PR and CI watcher counts per ticket, kept on its record (`TicketState.pr_watch`) from one
  tick to the next, and the facts it feeds `SymphonyElixir.PrDecision.decide/1`.

  Two counts of CI Fix runs, which never spend each other's kind. A count is spent when a fix run
  ends, never when the ticket moves: the fix the watcher decides is `pending` (`pending/5`) until
  the ticket's ledger shows a CI Fix run that started after the decision and ended, counted
  (`run.started`, `run.ended`; `observe/4` reads them as the ticket's `fix_runs`). A run cut short
  (a usage limit, a restart, a pause with the run never started) spends nothing, and the fix stays
  pending on the head, so its run is started again.

    * **red**: a CI Fix run for a red head (`R21`). It is held against
      `pull_requests.checks.max_fix_attempts` (default 10): a backstop, not a budget (D15). Reaching
      it files a fix ticket for CI (`R20`). The count restarts when that fix ticket's `Blocked` hold
      clears, so the head gets CI Fix runs again.
    * **conflict**: a CI Fix run for a conflict with the base branch (`R14`), against a fixed
      #{SymphonyElixir.PrDecision.max_conflict_attempts()}.

  Both reset only when the PR is green **and** conflict-free: a conflicting PR keeps its last green
  checks, because GitHub doesn't run its workflows while it conflicts, so a green read alone says
  nothing about the conflict.

  It also keeps the heads whose failed checks were rerun once (`rerun_done`), with the checks each
  rerun named, so a rerun whose checks dropped out of the rollup reads as running rather than green
  (`rerun_pending?/2`); the current head's cancelled runs Symphony reran (`cancels`, R19): per
  workflow run, how many times and which cancelled jobs each rerun answered, so every new
  cancellation of a run is rerun once, a second workflow's as much as the first's, until the run
  reaches `SymphonyElixir.PrDecision.max_cancel_reruns/0` and R19a asks a person, whose answer is kept
  on the head too; each red run's failing check and first error line (`fix_failures`, the fix
  ticket's evidence); the fix ticket a backstop filed; since when a `Merging` head has been
  blocked by branch protection on green checks (`landing_timed_out`); the fix decided and not yet
  run to its end (`pending`: its head, cause and since when, `pending?/3`); the head an update-branch
  moved past, whose runs are cancelled once the head moves on; and the last head Symphony knows it
  put there in a `Merging` stay (`trusted_head`): the head the stay began on, one a run left, or
  the one an update-branch made. Any other head in `Merging` is a person's push (`head_origin`). And
  the head read red on the base branch too (`base_held`, R23), until its branch is updated from the
  base: once the base is green, R20a takes the base's fix in on it instead of a rerun and CI Fix.

  Since GitHub shows Symphony's pushes and a person's under the same account, the head's author
  can't tell them apart; where the head came from can.

  Two more things, for the CI cases a plain read can't settle (D3, D15 (c)):

    * **A check that never reports** (`unreported`): since when the head has waited on a check the
      base branch requires, or on its first check at all while the base has workflows. Until
      `merging_wait_timeout_ms` passes (`pull_requests.checks.landing_wait_timeout_ms`), the head
      reads as running (`settle/4`); past it, a required check reads `required_missing` (R17 asks a
      person) and a head with no check at all reads as having none. The person's answer is kept on
      the head: `proceed` waives the missing checks for that head only, `rework` asks nothing more
      on it, a rerun restarts the wait.
    * **The same failure again** (`streak`): each red CI Fix run's failure, from the last green head
      on. The current head's failure (`failure`: the failed check and the first line of its error,
      read once per head) counts the runs before it, on earlier heads, that failed the same way
      (`same_failure_streak`): 3 in a row reaches the red backstop. The signature is the self-heal
      lane's own (`signature/1`), so the lane compares like with like after a fix lands.

  And the tests that failed on the ticket's pull request and have not passed since (`red_tests`, each with the
  head it last failed on), over its reruns and new heads, so the read where a test's job passes tells a flake from a fix
  (`SymphonyElixir.PrWatch.TestResults`). And the head each test first failed on on the pull request
  (`first_red_heads`), kept once it passes: a test that fails for the first time, and is not known to fail
  now and then, goes to CI Fix with no rerun (`new_test_failure`), as soon as its job ends
  (`act_before_run_ends/3`). Once that CI Fix run ended on the same head, having changed nothing, the head is
  rerun as any failure is, so a test that then passes is learnt as one that fails now and then.

  Everything here is pure: the caller passes the read and the clock.
  """

  alias SymphonyElixir.PrDecision.Facts

  @typedoc "The `pull_requests.checks` settings the facts read."
  @type ci_settings :: %{flaky_retry: boolean(), merging_wait_timeout_ms: pos_integer()}

  @typedoc "Since when the head has been blocked by branch protection on green checks."
  @type blocked :: %{head_sha: String.t() | nil, since: DateTime.t()}

  @typedoc """
  Since when the head has waited on a check that never reported, the question R17 asked about it
  (its title, and how many decisions with that title the ticket held before), and the answer.
  """
  @type unreported :: %{
          head_sha: String.t() | nil,
          since: DateTime.t(),
          asked: %{title: String.t(), prior: non_neg_integer()} | nil,
          answer: :proceed | :rework | nil
        }

  @typedoc """
  One cancelled workflow run of the head Symphony reran: how many times, the cancelled jobs those
  reruns answered (a rerun's new attempt cancelled again has new job ids), and the checks the last
  rerun named.
  """
  @type cancelled_run :: %{reruns: non_neg_integer(), jobs: [String.t()], checks: [String.t()]}

  @typedoc """
  The head's cancelled runs Symphony reran, by run id, the question R19a asked about them (its
  title, and how many decisions with that title the ticket held before), and the person's answer.
  """
  @type cancels :: %{
          head_sha: String.t() | nil,
          runs: %{optional(String.t()) => cancelled_run()},
          asked: %{title: String.t(), prior: non_neg_integer()} | nil,
          answer: :wait | nil
        }

  @typedoc """
  The question R19c asked about the jobs of a head that failed for Symphony's runner: GitHub's ids of
  the jobs, its title and how many decisions with that title the ticket held before. Kept until it is
  answered, or the head no longer waits on one of the jobs.
  """
  @type runner_question :: %{head_sha: String.t(), jobs: [pos_integer()], title: String.t(), prior: non_neg_integer()}

  @typedoc "A test that failed on the pull request: its name, file and CI job, and the head it last failed on."
  @type red_test :: %{name: String.t(), file: String.t() | nil, job: String.t() | nil, head_sha: String.t()}

  @type t :: %{
          red_tests: [red_test()],
          first_red_heads: %{optional(String.t()) => String.t()},
          red: non_neg_integer(),
          conflict: non_neg_integer(),
          reruns: %{optional(String.t()) => [String.t()]},
          cancels: cancels() | nil,
          runner_question: runner_question() | nil,
          fix_failures: [Facts.failure()],
          streak: [Facts.failure()],
          failure: Facts.failure() | nil,
          unreported: unreported() | nil,
          fix_ticket: String.t() | nil,
          blocked: blocked() | nil,
          updated_from: String.t() | nil,
          base_held: String.t() | nil,
          trusted_head: String.t() | nil,
          head_origin: :symphony | :person,
          pending: pending() | nil
        }

  @typedoc """
  A CI Fix the watcher decided whose run has not ended yet: the head and cause it was decided for,
  since when (nil for one a record from before TP-1518 kept, which matches a run on its head), the red
  head's failure the run spends as evidence once it ends, and whether the count was already spent at
  the move (`prepaid`, such an older record's), which the first read gives back unless its run ended.
  """
  @type pending :: %{
          head_sha: String.t() | nil,
          cause: :red | :conflict,
          since: DateTime.t() | nil,
          failure: Facts.failure() | nil,
          prepaid: boolean()
        }

  @typedoc """
  One CI Fix run of the ticket, as its ledger has it (`SymphonyElixir.TicketState.fix_runs/1`): its
  id, the head it started on, when it started, whether it ended and whether its end counts (a usage
  limit, an unreachable model API or a CI wait ends a run uncounted).
  """
  @type fix_run :: %{
          run_id: String.t() | nil,
          head: String.t() | nil,
          at: DateTime.t(),
          ended: boolean(),
          counted: boolean()
        }

  @conflict_free [:clean, :behind, :unstable, :blocked]
  @green [:green, :none]

  @doc "No attempts spent."
  @spec new() :: t()
  def new do
    %{
      red_tests: [],
      first_red_heads: %{},
      red: 0,
      conflict: 0,
      reruns: %{},
      cancels: nil,
      runner_question: nil,
      fix_failures: [],
      streak: [],
      failure: nil,
      unreported: nil,
      fix_ticket: nil,
      blocked: nil,
      updated_from: nil,
      base_held: nil,
      trusted_head: nil,
      head_origin: :symphony,
      pending: nil
    }
  end

  @doc "The attempts a record kept, with defaults for what it lacks; anything else is `new/0`."
  @spec normalize(term()) :: t()
  def normalize(%{} = attempts) do
    %{
      red_tests: red_tests(Map.get(attempts, :red_tests)),
      first_red_heads: first_red_heads(Map.get(attempts, :first_red_heads)),
      red: count(Map.get(attempts, :red)),
      conflict: count(Map.get(attempts, :conflict)),
      reruns: reruns(Map.get(attempts, :reruns)),
      cancels: cancels(Map.get(attempts, :cancels)),
      runner_question: runner_question(Map.get(attempts, :runner_question)),
      fix_failures: failures(Map.get(attempts, :fix_failures)),
      streak: failures(Map.get(attempts, :streak)),
      failure: attempts |> Map.get(:failure) |> head_failure(),
      unreported: unreported(Map.get(attempts, :unreported)),
      fix_ticket: string(Map.get(attempts, :fix_ticket)),
      blocked: blocked(Map.get(attempts, :blocked)),
      updated_from: string(Map.get(attempts, :updated_from)),
      base_held: string(Map.get(attempts, :base_held)),
      trusted_head: string(Map.get(attempts, :trusted_head)),
      head_origin: if(Map.get(attempts, :head_origin) == :person, do: :person, else: :symphony),
      pending: pending_of(attempts)
    }
  end

  def normalize(_attempts), do: new()

  @doc "The facts these attempts fill, as `SymphonyElixir.PrWatch.Fetch.facts/2` takes them from the ticket."
  @spec fact_keys() :: [atom()]
  def fact_keys, do: [:red_attempts, :conflict_attempts, :rerun_done, :new_test_failure, :base_held, :cancel_reruns, :same_failure_streak, :fix_failures, :landing_timed_out, :head_origin]

  @doc """
  The attempts after this tick's `read` of the PR (nil when the ticket has none), before deciding.
  `ticket` gives the phase, hold and run, whether this tick begins a new stay in the phase
  (`new_stay`), the heads the ticket's runs left (`run_heads`) and its CI Fix runs (`fix_runs`). A
  pending fix whose run ended, counted, spends its count; one a record from before kept with its
  count spent at the move gives it back while its run never ended. A fix ticket whose hold cleared
  restarts the red count; a green, conflict-free PR resets both counts; a green head breaks the
  same-failure streak; the merge-wait clock runs while a `Merging` head is blocked by branch
  protection on green checks, and the unreported-check clock while the head waits on a check that
  never reported (`read.ci` `required_missing`, or `awaiting_checks`); a `Merging` head Symphony
  didn't put there is a person's. Only the current head's rerun and failure (`read.failure`) are
  kept.
  """
  @spec observe(t(), map() | nil, map(), DateTime.t()) :: t()
  def observe(attempts, read, ticket, %DateTime{} = now) do
    attempts
    |> normalize()
    |> settle_pending(ticket)
    |> restart_after_fix_ticket(ticket)
    |> reset_when_settled(read)
    |> clock(read, ticket, now)
    |> unreported_clock(read, now)
    |> break_streak(read)
    |> keep_head_failure(read)
    |> keep_head_reruns(read)
    |> keep_base_held(read)
    |> keep_head_cancels(read)
    |> keep_cancel_question(read)
    |> keep_runner_question(read)
    |> head_origin(read, ticket)
  end

  # Outside `Merging`, or with no head read, every head is Symphony's. A run's head, the stay's
  # first head and the head an update-branch made are trusted; another one is a person's push.
  defp head_origin(attempts, %{head_sha: head}, %{phase: :merging} = ticket) when is_binary(head) do
    cond do
      Map.get(ticket, :new_stay, false) or is_nil(attempts.trusted_head) -> trust(attempts, head)
      head == attempts.trusted_head -> %{attempts | head_origin: :symphony}
      Map.get(ticket, :run) == :active or head in Map.get(ticket, :run_heads, []) -> trust(attempts, head)
      attempts.updated_from == attempts.trusted_head -> trust(attempts, head)
      true -> %{attempts | head_origin: :person}
    end
  end

  defp head_origin(attempts, _read, _ticket), do: %{attempts | trusted_head: nil, head_origin: :symphony}

  # The pending fix's run ended, counted: it spends its count (an older record's was spent at the
  # move). An older record's fix whose run never ended gives its count back and waits for its run.
  defp settle_pending(%{pending: %{} = pending} = attempts, ticket) do
    cond do
      Enum.any?(Map.get(ticket, :fix_runs, []), &ended_for?(&1, pending)) and pending.prepaid -> %{attempts | pending: nil}
      Enum.any?(Map.get(ticket, :fix_runs, []), &ended_for?(&1, pending)) -> %{spent(attempts, pending.cause, pending.failure) | pending: nil}
      pending.prepaid -> %{refund(attempts, pending.cause) | pending: %{pending | prepaid: false}}
      true -> attempts
    end
  end

  defp settle_pending(attempts, _ticket), do: attempts

  defp ended_for?(%{ended: true, counted: true, at: %DateTime{} = at}, %{since: %DateTime{} = since}), do: DateTime.compare(at, since) != :lt
  defp ended_for?(%{ended: true, counted: true, head: head}, %{since: nil, head_sha: head}) when is_binary(head), do: true
  defp ended_for?(_run, _pending), do: false

  defp refund(attempts, :conflict), do: %{attempts | conflict: max(attempts.conflict - 1, 0)}

  defp refund(attempts, :red) do
    %{attempts | red: max(attempts.red - 1, 0), fix_failures: Enum.drop(attempts.fix_failures, -1), streak: Enum.drop(attempts.streak, -1)}
  end

  defp trust(attempts, head), do: %{attempts | trusted_head: head, head_origin: :symphony}

  defp restart_after_fix_ticket(%{fix_ticket: identifier} = attempts, %{hold: hold}) when is_binary(identifier) and hold != :blocked,
    do: restart_red(attempts)

  defp restart_after_fix_ticket(attempts, _ticket), do: attempts

  defp reset_when_settled(attempts, %{pr: :open, ci: ci, mergeable: mergeable}) when ci in @green and mergeable in @conflict_free,
    do: %{attempts | red: 0, conflict: 0, fix_failures: [], streak: [], pending: nil}

  defp reset_when_settled(attempts, _read), do: attempts

  defp clock(attempts, %{mergeable: :blocked, ci: ci, head_sha: head}, %{phase: :merging}, now) when ci in @green do
    case attempts.blocked do
      %{head_sha: ^head} -> attempts
      _other -> %{attempts | blocked: %{head_sha: head, since: now}}
    end
  end

  defp clock(attempts, _read, _ticket, _now), do: %{attempts | blocked: nil}

  defp unreported_clock(attempts, %{head_sha: head} = read, now) do
    if Map.get(read, :ci) == :required_missing or Map.get(read, :awaiting_checks) == true do
      case attempts.unreported do
        %{head_sha: ^head} -> attempts
        _other -> %{attempts | unreported: %{head_sha: head, since: now, asked: nil, answer: nil}}
      end
    else
      %{attempts | unreported: nil}
    end
  end

  defp unreported_clock(attempts, _read, _now), do: %{attempts | unreported: nil}

  defp break_streak(attempts, %{ci: ci}) when ci in @green, do: %{attempts | streak: []}
  defp break_streak(attempts, _read), do: attempts

  # The read's failure when it has one (`SymphonyElixir.PrWatch.Fetch.failure/3`), else the one kept
  # for its head.
  defp keep_head_failure(attempts, %{head_sha: head} = read) when is_binary(head) do
    case Map.get(read, :failure) || attempts.failure do
      %{head_sha: ^head} = failure -> %{attempts | failure: failure}
      _other -> %{attempts | failure: nil}
    end
  end

  defp keep_head_failure(attempts, _read), do: %{attempts | failure: nil}

  defp keep_head_reruns(attempts, %{head_sha: head}) when is_binary(head), do: %{attempts | reruns: Map.take(attempts.reruns, [head])}
  defp keep_head_reruns(attempts, _read), do: %{attempts | reruns: %{}}

  # A head read red on the base too (R23) is marked, and the mark stays on that head until its branch
  # moves on, or GitHub can't update its branch from the base (`base_taken/1`).
  defp keep_base_held(attempts, %{head_sha: head, ci: :red, red_kind: :also_red_on_base}) when is_binary(head), do: %{attempts | base_held: head}
  defp keep_base_held(%{base_held: head} = attempts, %{head_sha: head}) when is_binary(head), do: attempts
  defp keep_base_held(attempts, _read), do: %{attempts | base_held: nil}

  # R19a's open question is moot once the head is no longer red for a cancelled run: someone had it run again.
  defp keep_cancel_question(%{cancels: %{asked: %{}, answer: nil} = cancels} = attempts, read) when not is_map_key(read, :red_kind) or read.ci != :red or read.red_kind != :cancelled,
    do: %{attempts | cancels: %{cancels | asked: nil}}

  defp keep_cancel_question(attempts, _read), do: attempts

  defp keep_head_cancels(%{cancels: %{head_sha: head}} = attempts, %{head_sha: head}) when is_binary(head), do: attempts
  defp keep_head_cancels(attempts, _read), do: %{attempts | cancels: nil}

  defp keep_runner_question(attempts, read), do: if(asks_about_runner?(attempts, read), do: attempts, else: %{attempts | runner_question: nil})

  @doc """
  The facts for `decide/1`: the counts, whether the head's failed checks were rerun already (always,
  with `flaky_retry` off, but on a known flake (`read.flake`), which is always rerun), whether its failure is
  new tests' (`new_test_failure`), the reruns already spent on the head's newly cancelled runs
  (`cancel_reruns/2`), the same-failure streak, the fix runs' failures, and whether the merge
  wait (`timeout_ms`) passed.
  """
  @spec facts(t(), map() | nil, ci_settings(), DateTime.t()) :: map()
  def facts(attempts, read, settings, %DateTime{} = now) do
    attempts = normalize(attempts)

    %{
      red_attempts: attempts.red,
      conflict_attempts: attempts.conflict,
      rerun_done: rerun_done?(attempts, read, settings),
      new_test_failure: new_test_failure?(attempts, read),
      base_held: base_held?(attempts, read),
      cancel_reruns: cancel_reruns(attempts, read),
      same_failure_streak: same_failure_streak(attempts, read),
      fix_failures: attempts.fix_failures,
      landing_timed_out: timed_out?(attempts.blocked, now, settings.merging_wait_timeout_ms),
      head_origin: attempts.head_origin
    }
  end

  @doc """
  The read of a head whose failed check's workflow run is still going, as a plain failure once nothing
  waits for that run: its failed jobs' logs name the tests that failed, it is not red on the base branch
  too, and CI Fix comes next with no rerun to wait for (it was rerun, or its tests are new failures). A CI
  Fix already pending on the head keeps it one. Any other read is returned as it is. `attempts` are the
  ones `observe/4` returned for this read.
  """
  @spec act_before_run_ends(map() | nil, t(), ci_settings()) :: map() | nil
  def act_before_run_ends(%{ci: :red, red_kind: :run_in_progress, base_red: nil, head_sha: head} = read, attempts, settings) do
    attempts = normalize(attempts)
    named? = failed_tests(attempts, head) != []

    if new_test_failure?(attempts, read) or (named? and rerun_done?(attempts, read, settings)),
      do: %{read | red_kind: :failure},
      else: read
  end

  def act_before_run_ends(read, _attempts, _settings), do: read

  # A CI Fix pending on the head answers the failure it was decided on, whatever else fails until its run ends.
  defp new_test_failure?(attempts, %{ci: :red, head_sha: head} = read) when is_binary(head) do
    tests = failed_tests(attempts, head)
    fixed_on_head? = Enum.any?(attempts.fix_failures, &(&1.head_sha == head))

    pending?(attempts, head, :red) or
      (tests != [] and not fixed_on_head? and not Map.get(read, :flake_among_tests, false) and
         Enum.all?(tests, &(Map.get(attempts.first_red_heads, &1.name) == head)))
  end

  defp new_test_failure?(_attempts, _read), do: false

  defp failed_tests(%{failure: %{head_sha: head, tests: tests}}, head), do: tests
  defp failed_tests(_attempts, _head), do: []

  defp rerun_done?(attempts, read, settings), do: rerun?(attempts, read) or (not settings.flaky_retry and not match?(%{flake: :known}, read))

  defp rerun?(attempts, %{head_sha: head}) when is_binary(head), do: Map.has_key?(attempts.reruns, head)
  defp rerun?(_attempts, _read), do: false

  defp base_held?(%{base_held: head}, %{head_sha: head}) when is_binary(head), do: true
  defp base_held?(_attempts, _read), do: false

  defp timed_out?(%{since: since}, now, timeout_ms), do: DateTime.diff(now, since, :millisecond) >= timeout_ms
  defp timed_out?(nil, _now, _timeout_ms), do: false

  # The fix runs before the current head's failure, on earlier heads, that failed the same way, in a
  # row back from the last one.
  defp same_failure_streak(%{failure: %{head_sha: head} = failure} = attempts, %{head_sha: head}) when is_binary(head) do
    signature = signature(failure)

    attempts.streak
    |> Enum.reject(&(Map.get(&1, :head_sha) == head))
    |> Enum.reverse()
    |> Enum.take_while(&(signature(&1) == signature))
    |> length()
  end

  defp same_failure_streak(_attempts, _read), do: 0

  @doc """
  The read as the facts see it once the unreported-check wait is applied (`timeout_ms`, the
  `merging_wait_timeout_ms` setting): a required check that hasn't reported reads as running until
  the wait passes, unless the person waived it for this head (green) or sent the ticket to Rework
  over it (running: the rework run fixes the workflow); a head with no check at all while the base
  has workflows reads as having no CI (`no_ci: :not_reported`) once the wait passed. Any other read
  is returned as it is.
  """
  @spec settle(map() | nil, t(), pos_integer(), DateTime.t()) :: map() | nil
  def settle(%{ci: :required_missing, head_sha: head} = read, attempts, timeout_ms, %DateTime{} = now) do
    case head_clock(attempts, head) do
      %{answer: :proceed} -> %{read | ci: :green}
      %{answer: nil} = unreported -> if timed_out?(unreported, now, timeout_ms), do: read, else: %{read | ci: :pending}
      # Sent to Rework over it, or no clock on the head yet.
      _rework_or_none -> %{read | ci: :pending}
    end
  end

  def settle(%{awaiting_checks: true, head_sha: head} = read, attempts, timeout_ms, %DateTime{} = now) do
    if timed_out?(head_clock(attempts, head), now, timeout_ms),
      do: Map.merge(read, %{ci: :none, no_ci: :not_reported}),
      else: read
  end

  def settle(read, _attempts, _timeout_ms, _now), do: read

  defp head_clock(attempts, head) do
    case normalize(attempts).unreported do
      %{head_sha: ^head} = unreported -> unreported
      _other -> nil
    end
  end

  @doc """
  Records that R17 asked a person about the check `head` waits on: the question's `title`, and how
  many recorded decisions with that title the ticket held before (`prior`), so only a newer one
  answers it (`answer/3`).
  """
  @spec asked(t(), String.t() | nil, String.t(), non_neg_integer()) :: t()
  def asked(attempts, head, title, prior) do
    attempts = normalize(attempts)

    case head_clock(attempts, head) do
      nil -> attempts
      unreported -> %{attempts | unreported: %{unreported | asked: %{title: title, prior: prior}}}
    end
  end

  @doc """
  The question R17 asked about the current head and not yet answered, or nil: what `answer/3` looks
  for among the ticket's recorded decisions.
  """
  @spec open_question(t()) :: %{title: String.t(), prior: non_neg_integer()} | nil
  def open_question(attempts) do
    case normalize(attempts).unreported do
      %{asked: %{} = asked, answer: nil} -> asked
      _none -> nil
    end
  end

  @doc """
  Records the person's answer to R17 on the current head: `:proceed` waives the missing checks for
  that head, `:rework` asks nothing more on it (the move to Rework is the hold's), and `:rerun` (or
  an answer that picks no option) restarts the wait at `now`, so the question can come again.
  """
  @spec answer(t(), :proceed | :rework | :rerun | :other, DateTime.t()) :: t()
  def answer(attempts, pick, %DateTime{} = now) do
    attempts = normalize(attempts)

    case attempts.unreported do
      nil -> attempts
      unreported when pick in [:proceed, :rework] -> %{attempts | unreported: %{unreported | answer: pick}}
      unreported -> %{attempts | unreported: %{unreported | since: now, asked: nil, answer: nil}}
    end
  end

  @doc """
  The cause the red backstop hands the self-heal lane for `failure` (`SymphonyElixir.PrDecision.Apply`):
  the failed check and the first line of its error.
  """
  @spec cause(Facts.failure()) :: {:ci_check_failed, String.t(), String.t()}
  def cause(%{check: check} = failure), do: {:ci_check_failed, check, Map.get(failure, :error) || ""}

  @doc """
  A failure's signature: `SymphonyElixir.SelfHeal.signature/1` of the outcome the red backstop
  builds from it, so the streak and the self-heal lane read the same failure the same way.
  """
  @spec signature(Facts.failure()) :: String.t()
  def signature(failure), do: SymphonyElixir.SelfHeal.signature(%{cause: cause(failure)})

  @doc """
  Whether a rerun of the head's failed checks has not reported yet: GitHub drops the rerun checks
  from the rollup until its new attempt queues them, so the head would read green on the checks
  that passed. True while a check the rerun named is missing from the read.
  """
  @spec rerun_pending?(t(), map() | nil) :: boolean()
  def rerun_pending?(attempts, %{head_sha: head, check_names: names}) when is_binary(head) and is_list(names) do
    attempts = normalize(attempts)
    rerun = Map.get(attempts.reruns, head, []) ++ cancel_rerun_checks(attempts.cancels, head)
    Enum.any?(rerun, &(&1 not in names))
  end

  def rerun_pending?(_attempts, _read), do: false

  defp cancel_rerun_checks(%{head_sha: head, runs: runs}, head), do: Enum.flat_map(Map.values(runs), & &1.checks)
  defp cancel_rerun_checks(_cancels, _head), do: []

  @doc """
  The cancelled checks of `read`'s head (its failed checks GitHub cancelled) whose cancellation
  Symphony hasn't rerun yet: a run never rerun, or one whose rerun was cancelled again, which gives
  its jobs new ids. A check with no job id is known by its name.
  """
  @spec new_cancellations(t(), map() | nil) :: [map()]
  def new_cancellations(attempts, %{head_sha: head} = read) when is_binary(head) do
    runs = head_cancels(normalize(attempts), head).runs

    for check <- Map.get(read, :failed_checks, []), cancelled?(check), job_key(check) not in Map.get(runs, run_key(check), %{jobs: []}).jobs, do: check
  end

  def new_cancellations(_attempts, _read), do: []

  @doc """
  The reruns already spent on the head's newly cancelled runs (`new_cancellations/2`): the fewest
  of any of them, so a run still under the bound is rerun before a person is asked about one past
  it. 0 when no cancellation is new: what was cancelled is rerunning.
  """
  @spec cancel_reruns(t(), map() | nil) :: non_neg_integer()
  def cancel_reruns(attempts, %{head_sha: head} = read) when is_binary(head) do
    attempts = normalize(attempts)
    runs = head_cancels(attempts, head).runs

    case new_cancellations(attempts, read) do
      [] -> 0
      checks -> checks |> Enum.map(&Map.get(runs, run_key(&1), %{reruns: 0}).reruns) |> Enum.min()
    end
  end

  def cancel_reruns(_attempts, _read), do: 0

  @doc """
  The newly cancelled checks of the head whose run has had fewer than `max` reruns: the ones R19
  reruns now.
  """
  @spec cancels_due(t(), map() | nil, non_neg_integer()) :: [map()]
  def cancels_due(attempts, read, max) do
    attempts = normalize(attempts)
    runs = head_cancels(attempts, Map.get(read || %{}, :head_sha)).runs
    Enum.filter(new_cancellations(attempts, read), &(Map.get(runs, run_key(&1), %{reruns: 0}).reruns < max))
  end

  @doc """
  Records that the cancelled `checks` of `head` were rerun: one more rerun for each of their runs,
  answering the jobs they name. It spends no CI Fix attempt and doesn't mark the head's failed checks
  rerun (`rerun_done` is R22's).
  """
  @spec cancel_rerun(t(), String.t() | nil, [map()]) :: t()
  def cancel_rerun(attempts, head, checks) when is_binary(head) do
    attempts = normalize(attempts)
    cancels = head_cancels(attempts, head)

    runs =
      checks
      |> Enum.group_by(&run_key/1)
      |> Enum.reduce(cancels.runs, fn {run, run_checks}, runs ->
        known = Map.get(runs, run, %{reruns: 0, jobs: [], checks: []})
        names = for %{name: name} <- run_checks, is_binary(name), do: name
        Map.put(runs, run, %{reruns: known.reruns + 1, jobs: Enum.uniq(known.jobs ++ Enum.map(run_checks, &job_key/1)), checks: Enum.uniq(names)})
      end)

    %{attempts | cancels: %{cancels | runs: runs}}
  end

  def cancel_rerun(attempts, _head, _checks), do: normalize(attempts)

  @doc """
  Records that R19a asked a person about the cancelled checks of `head`: the question's `title`, and
  how many recorded decisions with that title the ticket held before (`prior`), so only a newer one
  answers it.
  """
  @spec cancel_asked(t(), String.t() | nil, String.t(), non_neg_integer()) :: t()
  def cancel_asked(attempts, head, title, prior) when is_binary(head) do
    attempts = normalize(attempts)
    %{attempts | cancels: %{head_cancels(attempts, head) | asked: %{title: title, prior: prior}, answer: nil}}
  end

  def cancel_asked(attempts, _head, _title, _prior), do: normalize(attempts)

  @doc "The question R19a asked about the current head and not yet answered, or nil."
  @spec cancel_question(t()) :: %{title: String.t(), prior: non_neg_integer()} | nil
  def cancel_question(attempts) do
    case normalize(attempts).cancels do
      %{asked: %{} = asked, answer: nil} -> asked
      _none -> nil
    end
  end

  @doc """
  Records the person's answer to R19a: `:rerun` starts every cancelled run's count again, so R19
  reruns the check and the bound applies afresh; `:wait` (or an answer that picks no option) leaves
  the runs as they are, and nothing more is asked on the head.
  """
  @spec cancel_answer(t(), :rerun | :wait | :other) :: t()
  def cancel_answer(attempts, pick) do
    case normalize(attempts) do
      %{cancels: nil} = attempts ->
        attempts

      %{cancels: cancels} = attempts when pick == :rerun ->
        runs = Map.new(cancels.runs, fn {run, known} -> {run, %{known | reruns: 0}} end)
        %{attempts | cancels: %{cancels | runs: runs, asked: nil, answer: nil}}

      %{cancels: cancels} = attempts ->
        %{attempts | cancels: %{cancels | answer: :wait}}
    end
  end

  @doc """
  Records that R19c asked a person about the jobs of `read` that failed for Symphony's runner: the
  question's `title`, and how many recorded decisions with that title the ticket held before (`prior`).
  """
  @spec runner_asked(t(), map(), String.t(), non_neg_integer()) :: t()
  def runner_asked(attempts, read, title, prior) do
    question = %{head_sha: read.head_sha, jobs: Enum.map(read.not_rerun_jobs, & &1.job_id), title: title, prior: prior}
    %{normalize(attempts) | runner_question: question}
  end

  @doc "Whether the question R19c asked, not answered yet, is about each job that failed for its runner and alone holds the head of `read`."
  @spec asks_about_runner?(t(), map() | nil) :: boolean()
  def asks_about_runner?(attempts, %{head_sha: head, red_kind: :runner_failure, not_rerun_jobs: [_ | _] = jobs}) do
    case normalize(attempts).runner_question do
      %{head_sha: ^head, jobs: asked} -> Enum.all?(jobs, &(&1.job_id in asked))
      _none -> false
    end
  end

  def asks_about_runner?(_attempts, _read), do: false

  @doc "The attempts once R19c's question was answered."
  @spec runner_answered(t()) :: t()
  def runner_answered(attempts), do: %{normalize(attempts) | runner_question: nil}

  defp head_cancels(%{cancels: %{head_sha: head} = cancels}, head), do: cancels
  defp head_cancels(_attempts, head), do: %{head_sha: head, runs: %{}, asked: nil, answer: nil}

  defp cancelled?(check), do: Map.get(check, :conclusion) == "CANCELLED"

  # A run by its id; a check outside GitHub Actions by its name.
  defp run_key(check), do: string(Map.get(check, :run_id)) || "check:#{Map.get(check, :name)}"

  # A cancelled job by its id: a rerun's attempt gives its jobs new ones.
  defp job_key(check) do
    case Map.get(check, :job_id) do
      id when is_integer(id) -> Integer.to_string(id)
      id when is_binary(id) and id != "" -> id
      _none -> "check:#{Map.get(check, :name)}"
    end
  end

  @doc """
  Records that the failed `checks` of `head` were rerun. The head's failure is read again once the
  rerun failed too: the rerun's log is the one its next fix run reads.
  """
  @spec rerun(t(), String.t() | nil, [String.t()]) :: t()
  def rerun(attempts, head, checks) when is_binary(head), do: %{normalize(attempts) | reruns: %{head => Enum.filter(checks, &is_binary/1)}, failure: nil}
  def rerun(attempts, _head, _checks), do: normalize(attempts)

  @doc """
  Spends one CI Fix run of `kind`. A red run records its failure (the failing check, the first line
  of its error and the head) as the fix ticket's evidence and in the same-failure streak.
  """
  @spec spend(t(), :red | :conflict, Facts.failure() | nil) :: t()
  def spend(attempts, kind, failure \\ nil), do: spent(normalize(attempts), kind, failure)

  defp spent(attempts, :red, failure) do
    %{attempts | red: attempts.red + 1, fix_failures: attempts.fix_failures ++ List.wrap(failure), streak: attempts.streak ++ List.wrap(failure)}
  end

  defp spent(attempts, :conflict, _failure), do: %{attempts | conflict: attempts.conflict + 1}

  @doc """
  Records that a CI Fix for `cause` was decided on `head` at `now`, with the red head's `failure` its
  run spends as evidence: it spends nothing yet. The count is spent once a CI Fix run that started
  after it ends, counted (`observe/4`). A fix already pending for the same head and cause keeps
  since when it is.
  """
  @spec pending(t(), String.t() | nil, :red | :conflict, Facts.failure() | nil, DateTime.t()) :: t()
  def pending(attempts, head, cause, failure, %DateTime{} = now) do
    case normalize(attempts) do
      %{pending: %{head_sha: ^head, cause: ^cause}} = attempts -> attempts
      attempts -> %{attempts | pending: %{head_sha: head, cause: cause, since: now, failure: failure && Map.drop(failure, [:tests, :job_ids]), prepaid: false}}
    end
  end

  @doc """
  Whether a CI Fix run among `fix_runs` (`SymphonyElixir.TicketState.fix_runs/1`) already ended for the
  fix still pending: the decision it was sent on is then older than its end, and the next read settles it.
  """
  @spec pending_run_ended?(t(), [fix_run()]) :: boolean()
  def pending_run_ended?(attempts, fix_runs) do
    pending = normalize(attempts).pending
    pending != nil and Enum.any?(fix_runs, &ended_for?(&1, pending))
  end

  @doc "Whether a CI Fix for `cause` is pending on `head`: decided, and its run has not ended."
  @spec pending?(t(), String.t() | nil, :red | :conflict) :: boolean()
  def pending?(attempts, head, cause), do: match?(%{head_sha: ^head, cause: ^cause}, normalize(attempts).pending)

  @doc "Records the fix ticket the red backstop waits on; its hold clearing restarts the red count."
  @spec filed(t(), String.t() | nil) :: t()
  def filed(attempts, identifier), do: %{normalize(attempts) | fix_ticket: string(identifier)}

  @doc "Records the tests that failed on the pull request and have not passed since."
  @spec put_red_tests(t(), [red_test()]) :: t()
  def put_red_tests(attempts, tests), do: %{normalize(attempts) | red_tests: tests}

  @doc "Records the head of `read` for each of its failed tests that had not failed on the pull request before."
  @spec put_first_red_heads(t(), map()) :: t()
  def put_first_red_heads(attempts, %{failure: %{tests: [_ | _] = tests}, head_sha: head}) do
    attempts = normalize(attempts)
    %{attempts | first_red_heads: Map.merge(Map.new(tests, &{&1.name, head}), attempts.first_red_heads)}
  end

  def put_first_red_heads(attempts, _read), do: normalize(attempts)

  @doc "Restarts the red count and forgets the fix ticket: the head gets CI Fix runs again."
  @spec restart_red(t()) :: t()
  def restart_red(attempts), do: %{normalize(attempts) | red: 0, fix_failures: [], streak: [], fix_ticket: nil}

  @doc "Restarts the conflict count, once a wait that stepped behind competing PRs (R15) is over."
  @spec restart_conflict(t()) :: t()
  def restart_conflict(attempts), do: %{normalize(attempts) | conflict: 0}

  @doc """
  Clears the mark of a head read red on the base too: GitHub could not update its branch from the
  base (R20a), so the head's red is read as a plain failure from here on (R22, R21). An update GitHub
  took keeps the mark until the head moves on, so the old head is never rerun meanwhile.
  """
  @spec base_taken(t()) :: t()
  def base_taken(attempts), do: %{normalize(attempts) | base_held: nil}

  @doc "Records the head an update-branch moved past, or clears it (nil)."
  @spec updated_from(t(), String.t() | nil) :: t()
  def updated_from(attempts, head), do: %{normalize(attempts) | updated_from: string(head)}

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_value), do: 0

  defp reruns(%{} = reruns) do
    for {head, checks} <- reruns, is_binary(head), is_list(checks), into: %{}, do: {head, Enum.filter(checks, &is_binary/1)}
  end

  defp reruns(_reruns), do: %{}

  defp cancels(%{runs: %{} = runs} = cancels) do
    %{
      head_sha: string(Map.get(cancels, :head_sha)),
      runs: for({run, %{} = known} <- runs, is_binary(run), into: %{}, do: {run, cancelled_run(known)}),
      asked: asked(Map.get(cancels, :asked)),
      answer: if(Map.get(cancels, :answer) == :wait, do: :wait)
    }
  end

  defp cancels(_cancels), do: nil

  defp cancelled_run(known) do
    %{reruns: count(Map.get(known, :reruns)), jobs: strings(Map.get(known, :jobs)), checks: strings(Map.get(known, :checks))}
  end

  defp strings(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp strings(_values), do: []

  defp failures(failures) when is_list(failures) do
    for %{check: check} = failure <- failures, is_binary(check) do
      %{check: check, error: string(Map.get(failure, :error)) || "", head_sha: string(Map.get(failure, :head_sha))}
    end
  end

  defp failures(_failures), do: []

  # The head's own failure keeps the tests that failed and the jobs it was read from.
  defp head_failure(failure) do
    case failure |> List.wrap() |> failures() do
      [read] -> read |> put_tests(failure) |> put_job_ids(failure)
      [] -> nil
    end
  end

  defp put_tests(read, %{tests: [_ | _] = tests}), do: Map.put(read, :tests, for(%{name: name} = test <- tests, is_binary(name), do: named_test(test)))
  defp put_tests(read, _failure), do: read

  defp put_job_ids(read, %{job_ids: ids}), do: Map.put(read, :job_ids, strings(ids))
  defp put_job_ids(read, _failure), do: read

  defp named_test(test), do: %{name: test.name, file: string(Map.get(test, :file)), job: string(Map.get(test, :job))}

  defp red_tests(tests) when is_list(tests) do
    for %{name: name, head_sha: head} = test <- tests, is_binary(name), is_binary(head), do: test |> named_test() |> Map.put(:head_sha, head)
  end

  defp red_tests(_tests), do: []

  defp first_red_heads(%{} = heads), do: for({name, head} <- heads, is_binary(name), is_binary(head), into: %{}, do: {name, head})
  defp first_red_heads(_heads), do: %{}

  # A record from before TP-1518 kept the fix it sent (`sent`), its count spent at the move.
  defp pending_of(attempts) do
    case {Map.get(attempts, :pending), Map.get(attempts, :sent)} do
      {%{cause: cause} = pending, _sent} when cause in [:red, :conflict] ->
        %{
          head_sha: string(Map.get(pending, :head_sha)),
          cause: cause,
          since: datetime(Map.get(pending, :since)),
          failure: pending |> Map.get(:failure) |> List.wrap() |> failures() |> List.first(),
          prepaid: Map.get(pending, :prepaid) == true
        }

      {nil, %{cause: cause} = sent} when cause in [:red, :conflict] ->
        %{head_sha: string(Map.get(sent, :head_sha)), cause: cause, since: nil, failure: nil, prepaid: true}

      _none ->
        nil
    end
  end

  defp datetime(%DateTime{} = at), do: at
  defp datetime(_at), do: nil

  defp unreported(%{since: %DateTime{} = since} = unreported) do
    %{
      head_sha: string(Map.get(unreported, :head_sha)),
      since: since,
      asked: asked(Map.get(unreported, :asked)),
      answer: if(Map.get(unreported, :answer) in [:proceed, :rework], do: Map.get(unreported, :answer))
    }
  end

  defp unreported(_unreported), do: nil

  defp runner_question(%{head_sha: head, jobs: jobs, title: title, prior: prior}), do: %{head_sha: head, jobs: jobs, title: title, prior: prior}
  defp runner_question(_none), do: nil

  defp asked(%{title: title} = asked) when is_binary(title), do: %{title: title, prior: count(Map.get(asked, :prior))}
  defp asked(_asked), do: nil

  defp blocked(%{since: %DateTime{} = since} = blocked), do: %{head_sha: string(Map.get(blocked, :head_sha)), since: since}
  defp blocked(_blocked), do: nil

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil
end
