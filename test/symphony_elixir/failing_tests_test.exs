defmodule SymphonyElixir.FailingTestsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.{FailingTests, Pauses, RunStore, TicketState}

  @test_name "src/list.test.ts > adds a listing"
  @seen %{name: @test_name, file: "src/list.test.ts", job: "checks"}
  @now ~U[2026-12-24 18:00:00Z]

  setup do
    n = System.unique_integer([:positive])
    %{repo: "failing-tests-#{n}", n: n}
  end

  # A ticket's record in `phase`, and its identifier.
  defp ticket!(ctx, name, phase, attrs \\ %{}) do
    identifier = "FT-#{:erlang.phash2({ctx.n, name})}"
    issue_id = "issue-#{identifier}"
    :ok = RunStore.put_ticket_state(TicketState.new(ctx.repo, issue_id, Map.merge(%{issue_identifier: identifier, phase: phase}, attrs)))
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
    identifier
  end

  defp opts(at \\ @now), do: [now: at, terminal_states: ["Done", "Canceled"]]
  defp days(count), do: DateTime.add(@now, count, :day)
  defp red(identifier), do: %{identifier: identifier, pr_url: "https://github.com/acme/app/pull/1", head_sha: "head-1"}
  defp flaked!(ctx, on, head, at \\ @now), do: :ok = FailingTests.flaked(ctx.repo, [@seen], %{on: on, head_sha: head}, opts(at))
  defp known(ctx, asking, at \\ @now), do: FailingTests.known_flake(ctx.repo, [@test_name], asking, opts(at))

  test "a flake is counted once per commit, with where and since when it was seen", ctx do
    assert FailingTests.list(ctx.repo, opts()) == []
    refute FailingTests.any_flake?(ctx.repo, opts())
    flaked!(ctx, "A-1", "head-1")
    flaked!(ctx, "A-1", "head-1", days(1))
    assert %{seen: 1, since: "2026-12-24", words: "a test known to fail now and then: #{@test_name}, seen once, on 2026-12-24"} = known(ctx, "A-2")

    flaked!(ctx, :base, "head-2", days(2))
    assert FailingTests.any_flake?(ctx.repo, opts())
    assert %{seen: 2, words: words, ticket: nil, ticket_waits: false, tests: [@test_name]} = known(ctx, "A-2")
    assert words == "a test known to fail now and then: #{@test_name}, seen 2 times since 2026-12-24"
    assert [%{file: "src/list.test.ts", job: "checks", flakes: %{seen_on: ["main", "A-1"]}}] = FailingTests.list(ctx.repo, opts())
  end

  test "a test seen to only on the asking ticket, or one of several not known to, is no known flake", ctx do
    flaked!(ctx, "A-1", "head-1")
    assert known(ctx, "A-1") == nil
    assert FailingTests.known_flake(ctx.repo, [@test_name, "another"], "A-2", opts()) == nil
    assert FailingTests.known_flake(ctx.repo, [], "A-2", opts()) == nil

    :ok = FailingTests.flaked(ctx.repo, [%{name: "another"}], %{on: "A-1", head_sha: "head-1"}, opts())
    assert %{words: words, tests: [_one, _two]} = FailingTests.known_flake(ctx.repo, [@test_name, "another"], "A-2", opts())
    assert words =~ "(1 more failed with it, each known to as well)"
  end

  test "a flake not seen for 14 days is forgotten, and its record with it unless a ticket owns the test", ctx do
    assert FailingTests.forget_after_days() == 14
    flaked!(ctx, "A-1", "head-1")
    assert known(ctx, "A-2", days(14))
    assert known(ctx, "A-2", days(15)) == nil
    assert FailingTests.list(ctx.repo, opts(days(15))) == []

    owner = ticket!(ctx, "owner", "Todo")
    :ok = FailingTests.filed(ctx.repo, [@seen], owner, opts())
    assert [%{ticket: ^owner, flakes: nil}] = FailingTests.list(ctx.repo, opts(days(15)))
  end

  test "it is forgotten once the ticket that owns the test is done, and kept when that ticket is cancelled", ctx do
    owner = ticket!(ctx, "owner", "Todo")
    flaked!(ctx, "A-1", "head-1")
    :ok = FailingTests.filed(ctx.repo, [@seen], owner, opts())
    :ok = FailingTests.filed(ctx.repo, [@seen], "A-9", opts())
    assert %{ticket: ^owner} = known(ctx, "A-2")
    # The ticket filed for the test is not told to wait for itself.
    assert known(ctx, owner) == nil

    ticket!(ctx, "owner", "Canceled")
    assert %{ticket: nil} = known(ctx, "A-2")
    ticket!(ctx, "owner", "Done")
    assert known(ctx, "A-2") == nil
  end

  test "it is forgotten once the ticket whose pull request fixed the test is done; a sighting after that is new", ctx do
    fixer = ticket!(ctx, "fixer", "QA")
    flaked!(ctx, "A-1", "head-1")
    :ok = FailingTests.fixed(ctx.repo, @seen, "issue-fixer", %{identifier: fixer, pr_url: nil, commit: "abc123", at: @now}, opts())
    assert known(ctx, "A-2")
    assert known(ctx, fixer) == nil

    ticket!(ctx, "fixer", "Done")
    assert known(ctx, "A-2") == nil
    flaked!(ctx, "A-3", "head-3", days(1))
    assert [%{fixed_by: nil, flakes: %{count: 1}}] = FailingTests.list(ctx.repo, opts(days(1)))
  end

  test "the ticket that owns the test is said to wait when it can't go on before the asking one", ctx do
    asking = ticket!(ctx, "asking", "QA")
    middle = ticket!(ctx, "middle", "Todo")
    owner = ticket!(ctx, "owner", "Todo")
    # It waits on `middle` twice over: itself, and through another ticket.
    other = ticket!(ctx, "other", "Todo")

    for {waiting, on} <- [{owner, other}, {owner, middle}, {other, middle}],
        do: :ok = RunStore.add_dependency("issue-" <> waiting, "issue-" <> on, :done)

    assert {:ok, _pause} = Pauses.set({:ticket, ctx.repo, "issue-" <> middle}, Pauses.ticket_reason(:fix_ticket, asking))
    flaked!(ctx, "A-1", "head-1")
    :ok = FailingTests.filed(ctx.repo, [@seen], owner, opts())
    assert %{ticket_waits: true} = known(ctx, asking)
    assert %{ticket_waits: false} = known(ctx, "A-2")

    # A ticket Symphony holds no record of waits for none.
    :ok = FailingTests.flaked(ctx.repo, [%{name: "unknown owner"}], %{on: "A-1", head_sha: "head-1"}, opts())
    :ok = FailingTests.filed(ctx.repo, [%{name: "unknown owner"}], "A-404", opts())
    assert %{ticket: "A-404", ticket_waits: false} = FailingTests.known_flake(ctx.repo, ["unknown owner"], asking, opts())
  end

  test "a CI Fix run is told of the flake, the ticket that owns the test and the pull request that fixed it, never of itself", ctx do
    owner = ticket!(ctx, "owner", "Todo")
    fixer = ticket!(ctx, "fixer", "QA")
    assert FailingTests.fix_run_lines(ctx.repo, [], "A-2", opts()) == []
    flaked!(ctx, "A-1", "head-1")
    :ok = FailingTests.filed(ctx.repo, [@seen], owner, opts())
    fix = %{identifier: fixer, pr_url: "https://github.com/acme/app/pull/52", commit: "abc123", at: @now}
    :ok = FailingTests.fixed(ctx.repo, @seen, "issue-" <> fixer, fix, opts())

    assert FailingTests.fix_run_lines(ctx.repo, [@test_name], "A-2", opts()) == [
             "#{@test_name}: known to fail now and then, seen once, on 2026-12-24.",
             "#{@test_name}: #{owner} was filed for this test.",
             "#{@test_name}: fixed by #{fixer} in commit abc123 of https://github.com/acme/app/pull/52."
           ]

    :ok = FailingTests.fixed(ctx.repo, @seen, "issue-" <> fixer, %{fix | pr_url: nil}, opts())
    assert List.last(FailingTests.fix_run_lines(ctx.repo, [@test_name], owner, opts())) == "#{@test_name}: fixed by #{fixer} in commit abc123."
    assert length(FailingTests.fix_run_lines(ctx.repo, [@test_name], owner, opts())) == 2
    assert length(FailingTests.fix_run_lines(ctx.repo, [@test_name], fixer, opts())) == 2
    assert FailingTests.fix_run_lines(ctx.repo, ["another"], "A-2", opts()) == []
  end

  test "the Conductor of the ticket it fails on, of the one filed for it and of the one that fixed it read it; no other does", ctx do
    red_on = ticket!(ctx, "red", "CI Fix")
    owner = ticket!(ctx, "owner", "Todo")
    facts = fn identifier -> FailingTests.facts(ctx.repo, %{issue_id: "issue-" <> identifier, issue_identifier: identifier}, opts()) end

    :ok = FailingTests.failed(ctx.repo, [@seen], "issue-" <> red_on, red(red_on), opts())
    failing = %{ticket: red_on, pull_request: red(red_on).pr_url, commit: "head-1", since: "2026-12-24T18:00:00Z"}
    assert facts.(red_on) == [%{test: @test_name, file: "src/list.test.ts", job: "checks", failing_on: [failing]}]

    for {step, words} <- [rerun: "a rerun of the check", ci_fix: "a CI Fix run"] do
      :ok = FailingTests.acting(ctx.repo, "issue-" <> red_on, step, opts())
      assert [%{failing_on: [%{under_way: ^words}]}] = facts.(red_on)
    end

    :ok = FailingTests.filed(ctx.repo, [@seen], owner, opts())
    assert [%{ticket: ^owner, failing_on: [%{under_way: "a CI Fix run"}]}] = facts.(owner)

    flaked!(ctx, "A-1", "head-0")
    :ok = FailingTests.fixed(ctx.repo, @seen, "issue-" <> red_on, %{identifier: red_on, pr_url: nil, commit: "abc123", at: @now}, opts())
    assert [%{fixed_by: %{ticket: ^red_on, commit: "abc123"}} = fact] = facts.(owner)
    assert fact.fails_now_and_then == %{seen: 1, since: "2026-12-24", last: "2026-12-24"}
    refute Map.has_key?(fact, :failing_on)
    assert facts.(red_on) == facts.(owner)

    assert facts.("A-7") == []
  end

  test "a test that passed, or whose ticket is over, is no longer red there", ctx do
    red_on = ticket!(ctx, "red", "QA")
    reds = fn -> for %{reds: reds} <- FailingTests.list(ctx.repo, opts()), {id, _red} <- reds, do: id end
    :ok = FailingTests.failed(ctx.repo, [@seen], "issue-" <> red_on, red(red_on), opts())
    :ok = FailingTests.failed(ctx.repo, [@seen], "issue-other", red("OTHER-1"), opts())
    assert Enum.sort(reds.()) == Enum.sort(["issue-" <> red_on, "issue-other"])
    :ok = FailingTests.passed(ctx.repo, [@seen], "issue-other", opts())
    assert reds.() == ["issue-" <> red_on]
    ticket!(ctx, "red", "Done")
    assert reds.() == []
  end

  test "a repository keeps its newest 200 tests", ctx do
    for {tests, at} <- [{1..150, @now}, {151..210, days(1)}],
        do: :ok = FailingTests.flaked(ctx.repo, Enum.map(tests, &%{name: "test #{&1}"}), %{on: :base, head_sha: "head"}, opts(at))

    kept = FailingTests.list(ctx.repo, opts(days(1)))
    assert length(kept) == 200
    assert kept |> Enum.take(60) |> Enum.map(& &1.test) |> Enum.sort() == Enum.sort(for n <- 151..210, do: "test #{n}")
  end

  # A store that is down: it reads and writes nothing.
  defmodule DownStore do
    def get_github_updates(_key), do: {:error, :down}
    def update_github_updates(_key, _fun), do: {:error, :down}
    def list_all_ticket_states, do: {:error, :down}
  end

  # A test's record whose step is noted between its read and its write, by when it passed.
  defmodule ClearedStore do
    def list_all_ticket_states, do: []
    def get_github_updates(_key), do: %{"t" => %{record() | reds: %{"i" => %{identifier: "A-1", pr_url: nil, head_sha: "h", at: ~U[2026-12-24 18:00:00Z], step: nil}}}}

    def update_github_updates(_key, fun) do
      send(self(), {:written, fun.(%{"t" => record()})})
      :ok
    end

    defp record, do: %{test: "t", file: nil, job: nil, flakes: nil, reds: %{}, ticket: nil, fixed_by: nil, last_at: ~U[2026-12-24 18:00:00Z]}
  end

  test "a store that can't be written is said in the log; a step for a test that passed meanwhile is dropped", ctx do
    down = [run_store: DownStore] ++ opts()
    assert FailingTests.list(ctx.repo, down) == []
    assert capture_log(fn -> assert :ok = FailingTests.filed(ctx.repo, [@seen], "A-1", down) end) =~ "Could not record the failing tests of #{ctx.repo}: :down"

    assert :ok = FailingTests.acting(ctx.repo, "i", :rerun, [run_store: ClearedStore] ++ opts())
    assert_received {:written, %{"t" => %{reds: reds}}}
    assert reds == %{}
  end
end
