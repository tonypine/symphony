defmodule SymphonyElixir.Conductor.InheritedTraceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Conductor.InheritedTrace
  alias SymphonyElixir.{RunStore, TicketEvents, TicketPlan}

  @moduletag :tmp_dir

  setup %{tmp_dir: checkout} do
    n = System.unique_integer([:positive])
    repo = "inherited-#{n}"
    parent = %{repo_key: repo, issue_id: "parent-#{n}", issue_identifier: "PAR-#{n}", phase: "Waiting on sub-tickets", title: "Filters"}
    child = %{parent | issue_id: "child-#{n}", issue_identifier: "CHI-#{n}", phase: "Todo", title: "The list"}
    child = Map.put(child, :parent, %{identifier: parent.issue_identifier})
    for record <- [parent, child], do: :ok = RunStore.put_ticket_state(record)

    git!(checkout, ~w(init -q -b main))
    %{checkout: checkout, parent: parent, child: child, commit: commit!(checkout, %{"lib/list.ex" => "list", "lib/api.ex" => "api"})}
  end

  defp git!(checkout, args) do
    {out, 0} = System.cmd("git", ["-C", checkout | args])
    String.trim(out)
  end

  defp commit!(checkout, files) do
    for {path, text} <- files do
      File.mkdir_p!(checkout |> Path.join(path) |> Path.dirname())
      File.write!(Path.join(checkout, path), text)
    end

    git!(checkout, ~w(add .))
    git!(checkout, ~w(-c user.name=t -c user.email=t@e commit -q -m change))
    git!(checkout, ~w(rev-parse HEAD))
  end

  # The parent's split, traced at `commit`: one segment of its first sub-ticket's, and `owned` ones of the child's.
  defp traced!(ctx, owned, attrs) do
    entries = [%{key: "s1", title: "The API", ask: "Add it."}, %{key: "s2", title: "The list", ask: "Read it."}]
    planned = %{reason: "Grooming", by: "grooming", shape: "split", layers: [], summary: "Two.", text: "Both."}
    plan = Map.merge(planned, %{checks: [], size: %{tokens: 1, runs: 1}, sub_tickets: entries})
    {:ok, draft} = TicketPlan.draft(ctx.parent.repo_key, ctx.parent.issue_id, Map.put(plan, :began_at, "2026-12-25T09:00:00Z"), [])
    {:ok, _plan} = TicketPlan.write(ctx.parent.repo_key, ctx.parent.issue_id, plan)

    part = %{name: "A part", where: "app", exists: "partly", evidence: "read", tested_by: "a test"}
    segments = for {id, owner, files} <- [{"p1", "s1", ["lib/api.ex"]} | for({id, files} <- owned, do: {id, "s2", files})], do: part |> Map.merge(%{id: id, owner: owner}) |> with_files(files)
    traced = Map.merge(%{draft_id: draft.id, segments: segments, gaps: [], earlier: []}, attrs)
    {:ok, _traced} = TicketEvents.record(ctx.parent.repo_key, ctx.parent.issue_id, "plan.traced", traced)
  end

  defp with_files(segment, nil), do: segment
  defp with_files(segment, files), do: Map.put(segment, :files, files)

  defp read_again(record, checkout), do: for(%{"id" => id, "read_again" => again?} <- InheritedTrace.segments(record, checkout), do: {id, again?})

  test "on the code the parent's trace read, the sub-ticket's own segments stand, but for one a gap was found on", ctx do
    gap = %{id: "g1", segment: "p3", missing: "x", would_cause: "x", suggested_fix: "x", severity: "minor", needs_director: false}
    traced!(ctx, [{"p2", nil}, {"p3", ["lib/list.ex"]}], %{commit: ctx.commit, gaps: [gap]})

    assert [%{"id" => "p2", "evidence" => "read"} = segment, %{"id" => "p3"}] = InheritedTrace.segments(ctx.child, ctx.checkout)
    # Who makes it and what tests it were said in the parent's terms.
    refute Map.has_key?(segment, "owner") or Map.has_key?(segment, "tested_by")
    assert read_again(ctx.child, ctx.checkout) == [{"p2", false}, {"p3", true}]
  end

  test "on later code, one stands only when none of the files it names changed", ctx do
    traced!(ctx, [{"p2", ["lib/list.ex"]}, {"p3", ["lib/api.ex"]}, {"p4", ["lib/"]}, {"p5", nil}, {"p6", ["ui"]}], %{commit: ctx.commit})
    commit!(ctx.checkout, %{"lib/api.ex" => "api with a filter"})
    assert read_again(ctx.child, ctx.checkout) == [{"p2", false}, {"p3", true}, {"p4", true}, {"p5", true}, {"p6", false}]
  end

  test "all are read again when the two cannot be compared", ctx do
    traced!(ctx, [{"p2", ["lib/list.ex"]}], %{commit: String.duplicate("a", 40)})
    log = capture_log(fn -> assert read_again(ctx.child, ctx.checkout) == [{"p2", true}] end)
    assert log =~ "issue_id=#{ctx.child.issue_id}"
    assert log =~ "git could not compare it with the workspace (exit 128: fatal: bad object"

    # No workspace, another repository, and a trace of a build that kept no commit.
    assert read_again(ctx.child, nil) == [{"p2", true}]
    assert InheritedTrace.commit(nil) == nil
    assert InheritedTrace.commit(Path.join(ctx.checkout, "none")) == nil
    traced!(ctx, [{"p2", ["lib/list.ex"]}], %{commit: ctx.commit})
    elsewhere = %{ctx.child | repo_key: ctx.child.repo_key <> "-other"}
    assert read_again(elsewhere, ctx.checkout) == [{"p2", true}]
    traced!(ctx, [{"p2", ["lib/list.ex"]}], %{})
    assert read_again(ctx.child, ctx.checkout) == [{"p2", true}]
  end

  test "a ticket no traced split made has none", ctx do
    assert InheritedTrace.segments(ctx.child, ctx.checkout) == []
    assert InheritedTrace.segments(ctx.parent, ctx.checkout) == []
    traced!(ctx, [], %{commit: ctx.commit})
    assert InheritedTrace.segments(ctx.child, ctx.checkout) == []
  end
end
