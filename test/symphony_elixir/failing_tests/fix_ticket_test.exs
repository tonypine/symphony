defmodule SymphonyElixir.FailingTests.FixTicketTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{FailingTests, Pauses, TicketEvents, TicketPullRequest, TicketState}
  alias SymphonyElixir.FailingTests.FixTicket

  @now ~U[2026-12-24 18:00:00Z]
  @one "src/list.test.ts > adds a listing"
  @two "src/list.test.ts > removes a listing"
  @pr_url "https://github.com/acme/app/pull/52"

  defmodule Fixer do
    def create(attrs, _opts) do
      send(self(), {:create, attrs})
      Process.get(:create_result, {:ok, %{identifier: "FT-900", url: nil}})
    end
  end

  setup do
    n = System.unique_integer([:positive])
    repo = "fix-ticket-#{n}"
    on_exit(fn -> RunStore.put_github_updates({:failing_tests, repo}, %{}) end)
    %{repo: repo, n: n, issue: %Issue{id: "issue-red-#{n}", identifier: "FT-1", title: "Red", repo_key: repo}}
  end

  defp opts, do: [now: @now, terminal_states: ["Done", "Canceled"], fixer: Fixer]
  defp read(tests), do: %{pr_url: @pr_url, head_sha: "abcdef1234", failure: %{check: "checks", error: "expected 1"}, known_flake: %{tests: tests}}
  defp rule_actions(issue_id), do: for(%{payload: payload} <- TicketEvents.query(issue_id, types: ["rule.action"]), do: Map.take(payload, [:rule, :action, :text, :filed]))

  defp record!(ctx, identifier, phase) do
    issue_id = "issue-#{identifier}-#{ctx.n}"
    :ok = RunStore.put_ticket_state(TicketState.new(ctx.repo, issue_id, %{issue_identifier: identifier, phase: phase, title: "Flaky test in CI", phase_owner: :symphony}))
    on_exit(fn -> RunStore.delete_ticket_state(issue_id) end)
    issue_id
  end

  # `tests` owned by the ticket Symphony filed for them, each fixed by the pull request `url`.
  defp fixed!(ctx, tests, ticket, url, filed \\ [flake_ticket: true]) do
    :ok = FailingTests.filed(ctx.repo, Enum.map(tests, &%{name: &1}), ticket, filed ++ opts())

    for test <- tests, url != nil do
      :ok = FailingTests.fixed(ctx.repo, %{name: test}, "issue-fixer", %{identifier: "FT-2", pr_url: url, commit: "abc123", at: @now}, opts())
    end
  end

  defp merged!(ctx, url, issue_id \\ "issue-fixer") do
    :ok = TicketPullRequest.record_created(ctx.repo, issue_id, url, "auto/FT-2")
    :ok = TicketPullRequest.mark_finished(ctx.repo, url, "merged")
  end

  defp cancel_opts(answer \\ {:ok, %{}}) do
    test_pid = self()
    [cancel: fn identifier, reason -> send(test_pid, {:cancel, identifier, reason}) && answer end] ++ opts()
  end

  test "the tests no open ticket owns get one ticket, once, and the pull request's ticket does not wait for it", ctx do
    assert :ok = FixTicket.file(ctx.repo, ctx.issue, read([@one]), opts())
    assert_received {:create, %{title: "Flaky test in CI: " <> @one, description: description} = attrs}
    assert attrs.scope == ctx.repo
    refute Map.has_key?(attrs, :parent_id)
    assert description =~ "- `#{@one}`\n\nThis test fails now and then"
    assert description =~ "- Pull request: #{@pr_url} at `abcdef1`, of FT-1\n- Check: `checks`\n- Error: expected 1"
    assert description =~ "No other ticket waits on this one."
    assert [%{ticket: "FT-900", flake_ticket?: true}] = FailingTests.list(ctx.repo, opts())
    assert [%{rule: "Flaky tests", action: "filed_ticket", filed: "FT-900", text: "Filed FT-900 to fix a test that fails now and then: " <> @one}] = rule_actions(ctx.issue.id)
    assert {:ok, nil} = Pauses.get({:ticket, ctx.repo, ctx.issue.id})

    # On another pull request the test has its ticket already; only the ones without get one, together.
    assert :ok = FixTicket.file(ctx.repo, ctx.issue, read([@one]), opts())
    refute_received {:create, _attrs}
    Process.put(:create_result, {:ok, %{identifier: "FT-901", url: nil}})
    assert :ok = FixTicket.file(ctx.repo, ctx.issue, read([@one, @two, "third"]), opts())
    assert_received {:create, %{title: "Flaky tests in CI: " <> _tests = title, description: "- `" <> @two <> "`\n- `third`\n\nThese tests fail now and then" <> _more}}
    assert title == "Flaky tests in CI: #{@two} and 1 more"
    assert ctx.repo |> FailingTests.list(opts()) |> Map.new(&{&1.test, &1.ticket}) == %{@one => "FT-900", @two => "FT-901", "third" => "FT-901"}
  end

  test "a ticket that could not be filed is said on the pull request's ticket, and tried again next time", ctx do
    Process.put(:create_result, {:error, :linear_down})
    log = capture_log(fn -> assert :ok = FixTicket.file(ctx.repo, ctx.issue, read([@one]), opts()) end)
    assert log =~ "Could not file the ticket of a flaky test issue_id=#{ctx.issue.id}"
    assert [%{action: "other", text: "Could not file a ticket for a test that fails now and then: " <> _why}] = rule_actions(ctx.issue.id)
    assert FailingTests.list(ctx.repo, opts()) == []
  end

  test "once the pull requests that fixed its tests merged, the ticket Symphony filed is cancelled with who fixed them", ctx do
    record!(ctx, "FT-900", "Todo")
    fixed!(ctx, [@one, @two], "FT-900", @pr_url)
    assert :ok = FixTicket.cancel_fixed(ctx.repo, cancel_opts())
    refute_receive {:cancel, _identifier, _reason}, 50

    merged!(ctx, @pr_url)
    assert :ok = FixTicket.cancel_fixed(ctx.repo, cancel_opts())
    assert_receive {:cancel, "FT-900", reason}

    fix = &"FT-2 fixed #{&1} in commit abc123 of #{@pr_url}"
    assert reason == "Symphony filed this ticket for a test that failed now and then, and the test is fixed: #{fix.(@one)}; #{fix.(@two)}, which merged."
  end

  test "a ticket with a test left to fix, one that started or has a pull request, and one Symphony did not file for a flake stay", ctx do
    merged!(ctx, @pr_url)
    record!(ctx, "FT-901", "Todo")
    fixed!(ctx, [@one], "FT-901", @pr_url)
    fixed!(ctx, [@two], "FT-901", nil)
    record!(ctx, "FT-902", "In Progress")
    fixed!(ctx, ["started"], "FT-902", @pr_url)
    :ok = TicketPullRequest.record_created(ctx.repo, record!(ctx, "FT-903", "Todo"), "https://github.com/acme/app/pull/60", "auto/FT-903")
    fixed!(ctx, ["put back"], "FT-903", @pr_url)
    record!(ctx, "FT-904", "Todo")
    fixed!(ctx, ["the Conductor's"], "FT-904", @pr_url, [])

    assert :ok = FixTicket.cancel_fixed(ctx.repo, cancel_opts())
    refute_receive {:cancel, _identifier, _reason}, 50
  end

  test "a cancel that is refused is said on that ticket, and tried again at the next merge", ctx do
    issue_id = record!(ctx, "FT-900", "Backlog")
    fixed!(ctx, [@one], "FT-900", @pr_url)
    merged!(ctx, @pr_url)

    log =
      capture_log(fn ->
        assert :ok = FixTicket.cancel_fixed(ctx.repo, cancel_opts({:error, "FT-9 depends on it"}))
        eventually(fn -> rule_actions(issue_id) != [] end)
      end)

    assert log =~ "issue_identifier=FT-900: FT-9 depends on it"
    assert [%{action: "other", text: "Its test is fixed, but Symphony could not cancel this ticket: FT-9 depends on it"}] = rule_actions(issue_id)
    assert_received {:cancel, "FT-900", _reason}

    unanswered = [cancel: fn _identifier, _reason -> exit(:timeout) end] ++ opts()

    capture_log(fn ->
      assert :ok = FixTicket.cancel_fixed(ctx.repo, unanswered)
      eventually(fn -> length(rule_actions(issue_id)) == 2 end)
    end)

    assert :ok = FixTicket.cancel_fixed(ctx.repo, cancel_opts())
    assert_receive {:cancel, "FT-900", _reason}
  end

  test "the cancel is Symphony's own, on the ticket's record and its events", ctx do
    issue_id = record!(ctx, "FT-900", "Todo")
    fixed!(ctx, [@one], "FT-900", @pr_url)
    merged!(ctx, @pr_url)

    capture_log(fn ->
      assert :ok = FixTicket.cancel_fixed(ctx.repo, opts())
      eventually(fn -> TicketEvents.query(issue_id, types: ["ticket.cancelled"]) != [] end)
    end)

    assert %{phase: "Canceled"} = RunStore.get_ticket_state(issue_id)
    assert [%{actor: %{kind: :machine}, payload: %{from: "Todo", to: "Canceled", note: "Symphony filed this ticket" <> _why}}] = TicketEvents.query(issue_id, types: ["ticket.cancelled"])
  end
end
