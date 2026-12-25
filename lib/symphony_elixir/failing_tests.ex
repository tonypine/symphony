defmodule SymphonyElixir.FailingTests do
  @moduledoc """
  What Symphony knows of each test that fails in a repository's CI, one record per test
  (`t:failing_test/0`), so no run and no ticket finds out again what another one already knows:

    * **where it is red now** (`reds`): each ticket whose pull request it fails on, and what is under way
      there (`step`: the rerun, a CI Fix run);
    * **whether it fails now and then** (`flakes`): it failed on a commit and passed on the same commit when
      run again. How many times, since when, on which commits last, and on which tickets (`"main"` for a run on the base branch);
    * **the ticket that owns it** (`ticket`): the one filed for it, by the Conductor (`ticket.filed` with its
      `failing_tests`), by a red workflow on `main` (`SymphonyElixir.MainWorkflows`) or by the PR watcher (R19d);
    * **the change that fixed it** (`fixed_by`): the commit of a pull request that changed the test's file, after
      which its job passed.

  The PR watcher feeds it from its reads (`SymphonyElixir.PrWatch.TestResults`), and so do the runs on `main` and
  the epic review's rerun. It is read by the watcher's rules (`known_flake/4`: R22, R19d), by the CI Fix run's
  prompt (`fix_run_lines/4`) and by the Conductor's facts (`facts/3`). A test is known by the name GitHub or
  its runner gives it (`SymphonyElixir.GitHub.FailedTests`).

  The memory is bounded. A flake not seen for 14 days is forgotten: a repository of a few pull requests a day
  runs its CI some hundreds of times in that time, so a test that still fails now and then has been seen again,
  and one that was repaired without Symphony knowing stops being an excuse for a red check. It is forgotten at once when the
  ticket that owns it is done, or the ticket whose pull request fixed it. A record with neither a sighting in that time nor an open ticket is dropped, and
  a repository keeps its newest 200.
  """

  require Logger

  alias SymphonyElixir.{Config, RunStore, TicketState}

  @key :failing_tests
  @forget_after_days 14
  @most_kept 200
  @base "main"
  @cancelled ["canceled", "cancelled", "duplicate"]

  @typedoc "A failed test as it is reported: its name, and its file and CI job when known."
  @type sighting :: %{
          required(:name) => String.t(),
          optional(:file) => String.t() | nil,
          optional(:job) => String.t() | nil
        }

  @typedoc "What is under way on a pull request for a test that fails on it."
  @type step :: :rerun | :ci_fix

  @typedoc "A ticket whose pull request the test fails on."
  @type red :: %{
          identifier: String.t(),
          pr_url: String.t() | nil,
          head_sha: String.t(),
          at: DateTime.t(),
          step: step() | nil
        }

  @typedoc "The pull request a test fails on: its ticket's identifier, its URL and head."
  @type red_on :: %{identifier: String.t(), pr_url: String.t() | nil, head_sha: String.t()}

  @typedoc "Where a flake was seen: on a ticket (its identifier) or on the base branch (`:base`), and the commit."
  @type seen :: %{on: String.t() | :base, head_sha: String.t()}

  @type flakes :: %{
          count: pos_integer(),
          first_at: DateTime.t(),
          last_at: DateTime.t(),
          last_head: String.t(),
          seen_on: [String.t()]
        }

  @type fix :: %{identifier: String.t(), pr_url: String.t() | nil, commit: String.t(), at: DateTime.t()}

  @type failing_test :: %{
          test: String.t(),
          file: String.t() | nil,
          job: String.t() | nil,
          flakes: flakes() | nil,
          reds: %{optional(String.t()) => red()},
          ticket: String.t() | nil,
          fixed_by: fix() | nil,
          last_at: DateTime.t()
        }

  @typedoc """
  A failure whose every test is known to fail now and then: the tests, the first one's sightings and since when, all of it in words
  (`a test known to fail now and then: <test>, seen 3 times since 2026-12-20`), the open
  ticket that owns one of them (that test is then the first), and whether that ticket itself waits for the asking one.
  """
  @type known_flake :: %{
          tests: [String.t()],
          seen: pos_integer(),
          since: String.t(),
          words: String.t(),
          ticket: String.t() | nil,
          ticket_waits: boolean()
        }

  @typedoc "`:run_store`, `:now` and `:terminal_states`, for tests."
  @type opts :: keyword()

  @doc "How long a flake is remembered after it was last seen, in days."
  @spec forget_after_days() :: pos_integer()
  def forget_after_days, do: @forget_after_days

  @doc "Records that `tests` fail on the pull request `red` names, of the ticket `issue_id`."
  @spec failed(String.t(), [sighting()], String.t(), red_on(), opts()) :: :ok
  def failed(repo_key, tests, issue_id, red, opts \\ []) do
    now = now(opts)
    red = Map.merge(red, %{at: now, step: nil})
    change(repo_key, tests, opts, &%{&1 | reds: Map.put(&1.reds, issue_id, red), last_at: now})
  end

  @doc "Records what is under way on the ticket `issue_id` for the tests that fail on its pull request."
  @spec acting(String.t(), String.t(), step(), opts()) :: :ok
  def acting(repo_key, issue_id, step, opts \\ []) do
    tests = for %{reds: %{^issue_id => _red}} = test <- list(repo_key, opts), do: %{name: test.test}
    change(repo_key, tests, opts, &put_step(&1, issue_id, step))
  end

  defp put_step(%{reds: reds} = test, issue_id, step) do
    case reds do
      %{^issue_id => red} -> %{test | reds: %{reds | issue_id => %{red | step: step}}}
      _cleared -> test
    end
  end

  @doc "Records that `tests` no longer fail on the pull request of the ticket `issue_id`."
  @spec passed(String.t(), [sighting()], String.t(), opts()) :: :ok
  def passed(repo_key, tests, issue_id, opts \\ []), do: change(repo_key, tests, opts, &%{&1 | reds: Map.delete(&1.reds, issue_id)})

  @doc """
  Records that `tests` failed and then passed on the same commit, where `seen` says. The same commit counts once.
  """
  @spec flaked(String.t(), [sighting()], seen(), opts()) :: :ok
  def flaked(repo_key, tests, %{on: on, head_sha: head}, opts \\ []) do
    now = now(opts)
    where = if on == :base, do: @base, else: on
    phases = phases(opts)

    change(repo_key, tests, opts, fn test ->
      %{test | flakes: seen_again(test.flakes, where, head, now), fixed_by: fix_to_land(test.fixed_by, phases, opts), last_at: now}
    end)
  end

  defp seen_again(nil, where, head, now), do: %{count: 1, first_at: now, last_at: now, last_head: head, seen_on: [where]}
  defp seen_again(%{last_head: head} = flakes, _where, head, _now), do: flakes

  defp seen_again(flakes, where, head, now),
    do: %{flakes | count: flakes.count + 1, last_at: now, last_head: head, seen_on: Enum.uniq([where | flakes.seen_on])}

  # A test seen failing again once its fix landed was not fixed by it.
  defp fix_to_land(nil, _phases, _opts), do: nil
  defp fix_to_land(fix, phases, opts), do: if(landed?(fix.identifier, phases, opts), do: nil, else: fix)

  @doc "Records the commit of a pull request that changed `test` and after which its job passed."
  @spec fixed(String.t(), sighting(), String.t(), fix(), opts()) :: :ok
  def fixed(repo_key, test, issue_id, fix, opts \\ []) do
    change(repo_key, [test], opts, &%{&1 | fixed_by: fix, reds: Map.delete(&1.reds, issue_id), last_at: now(opts)})
  end

  @doc "Records that the ticket `identifier` was filed for `tests`. A test an open ticket owns already keeps that one."
  @spec filed(String.t(), [sighting()], String.t(), opts()) :: :ok
  def filed(repo_key, tests, identifier, opts \\ []), do: change(repo_key, tests, opts, &%{&1 | ticket: &1.ticket || identifier, last_at: now(opts)})

  @doc "The repository's failing tests, the newest first."
  @spec list(String.t(), opts()) :: [failing_test()]
  def list(repo_key, opts \\ []) do
    case store(opts).get_github_updates(key(repo_key)) do
      %{} = tests when map_size(tests) > 0 -> tests |> settle(phases(opts), opts) |> Map.values() |> Enum.sort_by(& &1.last_at, {:desc, DateTime})
      _none -> []
    end
  end

  @doc "Whether a test of the repository is known to fail now and then."
  @spec any_flake?(String.t(), opts()) :: boolean()
  def any_flake?(repo_key, opts \\ []), do: repo_key |> list(opts) |> Enum.any?(&(&1.flakes != nil))

  @doc """
  What is known when each of the tests named `names`, all that failed on the pull request of the ticket `identifier`, fails now
  and then; nil otherwise. A test seen to only on that ticket's own pull request is not known to: the change may have made it so. Neither is one that
  ticket was filed for, or already changed.
  """
  @spec known_flake(String.t(), [String.t()], String.t(), opts()) :: known_flake() | nil
  def known_flake(repo_key, names, identifier, opts \\ []) do
    known = repo_key |> list(opts) |> Map.new(&{&1.test, &1})
    tests = for name <- names, test = known[name], flakes_elsewhere?(test, identifier), do: test

    if tests != [] and length(tests) == length(names) do
      [first | _rest] = tests = Enum.sort_by(tests, &is_nil(&1.ticket))

      %{
        tests: Enum.map(tests, & &1.test),
        seen: first.flakes.count,
        since: date(first.flakes.first_at),
        words: describe_flake(tests),
        ticket: first.ticket,
        ticket_waits: first.ticket != nil and waits_for?(first.ticket, identifier, opts)
      }
    end
  end

  defp flakes_elsewhere?(%{flakes: %{seen_on: seen_on}} = test, identifier),
    do: Enum.any?(seen_on, &(&1 != identifier)) and test.ticket != identifier and not match?(%{identifier: ^identifier}, test.fixed_by)

  defp flakes_elsewhere?(_test, _identifier), do: false

  # Whether the ticket `waiting` can't go on before `identifier` does, by the tickets it depends on or is paused on.
  defp waits_for?(waiting, identifier, opts) do
    records = Map.new(records(opts), &{&1.issue_identifier, &1})
    reaches?([waiting], identifier, records, MapSet.new())
  end

  defp reaches?([], _identifier, _records, _seen), do: false
  defp reaches?([identifier | _rest], identifier, _records, _seen), do: true

  defp reaches?([next | rest], identifier, records, seen) do
    if MapSet.member?(seen, next),
      do: reaches?(rest, identifier, records, seen),
      else: reaches?(awaited(records[next], records) ++ rest, identifier, records, MapSet.put(seen, next))
  end

  defp awaited(nil, _records), do: []

  defp awaited(record, records) do
    ids = Map.new(records, fn {identifier, %{issue_id: id}} -> {id, identifier} end)
    depended = for entry <- record.depends_on, do: entry.identifier || ids[entry.issue_id]
    paused = for %{kind: :ticket, waits_on: %{identifier: on}} <- (record.pause && record.pause.reasons) || [], do: on
    depended ++ paused
  end

  defp describe_flake([first | more]) do
    others = if more == [], do: "", else: " (#{length(more)} more failed with it, each known to as well)"
    "a test known to fail now and then: #{first.test}, #{seen_since(first.flakes.count, date(first.flakes.first_at))}#{others}"
  end

  defp seen_since(1, since), do: "seen once, on #{since}"
  defp seen_since(count, since), do: "seen #{count} times since #{since}"

  @doc """
  What a CI Fix run of the ticket `identifier` is told of the tests named `names` that failed: the ticket
  filed for one, that it fails now and then, the pull request of another ticket that fixed it. One line for each fact, none when nothing is known.
  """
  @spec fix_run_lines(String.t(), [String.t()], String.t(), opts()) :: [String.t()]
  def fix_run_lines(repo_key, names, identifier, opts \\ []) do
    known = if names == [], do: [], else: list(repo_key, opts)
    for test <- known, test.test in names, line <- [flake_line(test), ticket_line(test, identifier), fix_line(test, identifier)], line != nil, do: line
  end

  defp flake_line(%{flakes: nil}), do: nil
  defp flake_line(%{flakes: flakes, test: test}), do: "#{test}: known to fail now and then, #{seen_since(flakes.count, date(flakes.first_at))}."

  defp ticket_line(%{ticket: ticket, test: test}, identifier) when is_binary(ticket) and ticket != identifier, do: "#{test}: #{ticket} was filed for this test."
  defp ticket_line(_test, _identifier), do: nil

  defp fix_line(%{fixed_by: %{identifier: by} = fix, test: test}, identifier) when by != identifier,
    do: "#{test}: fixed by #{by} in commit #{fix.commit}#{if fix.pr_url, do: " of #{fix.pr_url}"}."

  defp fix_line(_test, _identifier), do: nil

  @doc """
  What the Conductor reads of the failing tests that concern the ticket `issue_id` (`identifier`): those that
  fail on its pull request, those it was filed for and those it fixed.
  """
  @spec facts(String.t() | nil, %{issue_id: String.t(), issue_identifier: String.t() | nil}, opts()) :: [map()]
  def facts(repo_key, %{issue_id: issue_id, issue_identifier: identifier}, opts \\ []) do
    for test <- list(repo_key, opts), concerns?(test, issue_id, identifier), do: fact(test)
  end

  defp concerns?(test, issue_id, identifier),
    do: is_map_key(test.reds, issue_id) or (identifier != nil and (test.ticket == identifier or match?(%{identifier: ^identifier}, test.fixed_by)))

  defp fact(test) do
    %{
      test: test.test,
      file: test.file,
      job: test.job,
      fails_now_and_then: flake_fact(test.flakes),
      failing_on: Enum.map(Map.values(test.reds), &red_fact/1),
      ticket: test.ticket,
      fixed_by: fix_fact(test.fixed_by)
    }
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  defp flake_fact(nil), do: nil
  defp flake_fact(flakes), do: %{seen: flakes.count, since: date(flakes.first_at), last: date(flakes.last_at)}

  defp red_fact(red) do
    %{ticket: red.identifier, pull_request: red.pr_url, commit: red.head_sha, since: DateTime.to_iso8601(red.at), under_way: under_way(red.step)}
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp under_way(:rerun), do: "a rerun of the check"
  defp under_way(:ci_fix), do: "a CI Fix run"
  defp under_way(nil), do: nil

  defp fix_fact(nil), do: nil
  defp fix_fact(fix), do: %{ticket: fix.identifier, pull_request: fix.pr_url, commit: fix.commit, at: DateTime.to_iso8601(fix.at)}

  defp date(at), do: at |> DateTime.to_date() |> Date.to_iso8601()

  # The store.

  defp change(_repo_key, [], _opts, _fun), do: :ok

  defp change(repo_key, tests, opts, fun) do
    phases = phases(opts)

    update = fn stored ->
      kept = settle(stored || %{}, phases, opts)

      tests
      |> Enum.reduce(kept, fn test, kept -> Map.put(kept, test.name, kept |> Map.get(test.name, new(test, opts)) |> placed(test) |> fun.()) end)
      |> newest()
    end

    with {:error, reason} <- store(opts).update_github_updates(key(repo_key), update),
         do: Logger.warning("Could not record the failing tests of #{repo_key}: #{inspect(reason)}")

    :ok
  end

  defp new(test, opts), do: %{test: test.name, file: nil, job: nil, flakes: nil, reds: %{}, ticket: nil, fixed_by: nil, last_at: now(opts)}
  defp placed(record, test), do: %{record | file: test[:file] || record.file, job: test[:job] || record.job}

  defp newest(tests) when map_size(tests) <= @most_kept, do: tests
  defp newest(tests), do: tests |> Enum.sort_by(fn {_name, test} -> test.last_at end, {:desc, DateTime}) |> Enum.take(@most_kept) |> Map.new()

  # The records as they stand now: what is forgotten or over is left out, as the moduledoc says.
  defp settle(tests, phases, opts) do
    oldest = DateTime.add(now(opts), -@forget_after_days, :day)

    for {name, test} <- tests, test = current(test, phases, oldest, opts), test.ticket != nil or not before?(test.last_at, oldest), into: %{}, do: {name, test}
  end

  defp current(test, phases, oldest, opts) do
    fixed? = landed?(test.ticket, phases, opts) or (test.fixed_by != nil and landed?(test.fixed_by.identifier, phases, opts))
    forgotten? = fixed? or (test.flakes != nil and before?(test.flakes.last_at, oldest))

    %{
      test
      | flakes: if(forgotten?, do: nil, else: test.flakes),
        reds: Map.reject(test.reds, fn {_issue_id, red} -> ended?(red.identifier, phases, opts) end),
        ticket: if(ended?(test.ticket, phases, opts), do: nil, else: test.ticket)
    }
  end

  defp before?(at, oldest), do: DateTime.compare(at, oldest) == :lt

  defp ended?(identifier, phases, opts), do: normalize(phases[identifier]) in terminal_states(opts)
  defp landed?(identifier, phases, opts), do: ended?(identifier, phases, opts) and normalize(phases[identifier]) not in @cancelled

  defp phases(opts), do: Map.new(records(opts), &{&1.issue_identifier, &1.phase})

  # A store that can't be read lists no ticket: each reads as open.
  defp records(opts) do
    case store(opts).list_all_ticket_states() do
      records when is_list(records) -> Enum.map(records, &TicketState.normalize/1)
      {:error, _reason} -> []
    end
  end

  defp terminal_states(opts), do: opts |> Keyword.get_lazy(:terminal_states, fn -> Config.settings!().tracker.terminal_states end) |> Enum.map(&normalize/1)
  defp normalize(state) when is_binary(state), do: state |> String.trim() |> String.downcase()
  defp normalize(_state), do: nil

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
  defp store(opts), do: Keyword.get(opts, :run_store, RunStore)
  defp key(repo_key), do: {@key, repo_key}
end
