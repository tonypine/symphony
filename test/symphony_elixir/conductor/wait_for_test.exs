defmodule SymphonyElixir.Conductor.WaitForTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Conductor.WaitFor
  alias SymphonyElixir.Dispatch.DependsOn

  @reason "It reads their tables."

  setup do
    repo_key = "waits-#{System.unique_integer([:positive])}"

    ticket = fn name, attrs ->
      id = "issue-#{name}-#{repo_key}"
      record = %{repo_key: repo_key, issue_id: id, issue_identifier: "#{name}-#{repo_key}", title: name, phase: "Todo"}
      :ok = RunStore.put_ticket_state(Map.merge(record, attrs))
      %{id: id, identifier: record.issue_identifier}
    end

    %{repo_key: repo_key, ticket: ticket}
  end

  defp store(ctx, ticket, on), do: WaitFor.store(ctx.repo_key, ticket.id, %{tickets: Enum.map(on, & &1.identifier), reason: @reason}, "conductor-run")

  test "a ticket may wait for the open tickets of its repository, but for itself and the ones it is a part of", ctx do
    parent = ctx.ticket.("PARENT", %{phase: "Waiting on sub-tickets"})
    own = ctx.ticket.("OWN", %{parent: %{id: parent.id, identifier: parent.identifier}})
    open = ctx.ticket.("OPEN", %{phase: "QA"})
    for {name, phase} <- [{"DONE", "Done"}, {"GONE", "Canceled"}, {"LATER", "Backlog"}], do: ctx.ticket.(name, %{phase: phase})
    _elsewhere = ctx.ticket.("ELSEWHERE", %{repo_key: "other-#{ctx.repo_key}"})

    assert WaitFor.open_tickets(ctx.repo_key, own.id) == [%{identifier: open.identifier, title: "OPEN", stage: "QA"}]
    assert %{waits: [], refused: [why]} = store(ctx, own, [parent])
    assert why =~ "this ticket is a part of it"
  end

  test "a wait that closes a circle is refused, with the others kept", ctx do
    own = ctx.ticket.("OWN", %{})
    waiting = ctx.ticket.("WAITING", %{})
    open = ctx.ticket.("OPEN", %{})
    assert %{waits: [_own], refused: []} = store(ctx, waiting, [own])

    assert %{waits: [waits], refused: [refused]} = store(ctx, own, [waiting, open])
    assert waits == open.identifier
    assert refused == "the wait for #{waiting.identifier} was not set: it waits for this ticket"
    assert DependsOn.open_identifiers(own.id) == [open.identifier]
  end

  test "a ticket Symphony holds no record of waits for nothing", ctx do
    open = ctx.ticket.("OPEN", %{})
    assert %{waits: [], refused: [refused]} = store(ctx, %{id: "issue-none"}, [open])
    assert refused =~ "ticket state not found"
  end
end
