defmodule SymphonyElixir.TicketEvents.RepeatedRemovalsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.{Event, RepeatedRemovals}
  alias SymphonyElixir.WorkspaceRebuild

  @repo_key "removals-repo"
  @at ~U[2026-12-01 09:00:00.000000Z]

  # The run store, with the failures a test asks for in its process.
  defmodule Store do
    @moduledoc false
    alias SymphonyElixir.RunStore

    def get_marker(name), do: fail(:get_marker) || RunStore.get_marker(name)
    def put_marker(name, at), do: RunStore.put_marker(name, at)
    def list_all_ticket_states, do: fail(:list_all_ticket_states) || RunStore.list_all_ticket_states()
    def delete_repeated_workspace_removals(issue_id), do: fail(:delete) || RunStore.delete_repeated_workspace_removals(issue_id)

    defp fail(name), do: if(name in Process.get(:fail, []), do: {:error, {:failed, name}})
  end

  setup do
    :ok = RunStore.clear()
    :ok
  end

  # An event as an older Symphony stored it, written to the store as it is.
  defp stored!(issue_id, type, payload) do
    at = DateTime.add(@at, System.unique_integer([:positive, :monotonic]), :second)
    event = %Event{id: Event.ulid(at), at: at, type: type, payload: payload, actor: %{kind: :machine}, repo_key: @repo_key, issue_id: issue_id}
    {:ok, stored} = RunStore.append_ticket_event(event)
    stored
  end

  defp removed!(issue_id, reason), do: stored!(issue_id, "workspace.removed", %{reason: reason})

  defp ticket!(issue_id), do: :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: issue_id, issue_identifier: issue_id})

  defp events(issue_id), do: RunStore.list_ticket_events(issue_id, [])

  describe "run/1" do
    test "keeps the first of each run of removals with one reason, and every other event, once" do
      ticket!("ended")
      ticket!("quiet")

      note = stored!("ended", "note", %{text: "Shipped."})
      first = removed!("ended", "terminal")
      for _start <- 1..40, do: removed!("ended", "terminal")
      collected = removed!("ended", "age_gc")
      removed!("ended", "age_gc")
      again = removed!("ended", "terminal")
      later = stored!("ended", "note", %{text: "Reopened."})
      after_note = stored!("ended", "workspace.removed", %{"reason" => "terminal"})
      stored!("ended", "workspace.removed", %{"reason" => "terminal"})
      only = removed!("quiet", "terminal")

      assert RepeatedRemovals.run(store: Store) == {:ok, 42}

      assert events("ended") == [note, first, collected, again, later, after_note]
      assert events("quiet") == [only]

      assert %DateTime{} = RunStore.get_marker(RepeatedRemovals.marker())
      removed!("quiet", "terminal")
      assert RepeatedRemovals.run(store: Store) == :done
      assert RepeatedRemovals.run() == :done
      assert length(events("quiet")) == 2
    end

    test "a ticket whose delete fails leaves the marker unset, and a store that cannot be read is the error" do
      ticket!("ended")
      removed!("ended", "terminal")
      removed!("ended", "terminal")

      Process.put(:fail, [:delete])
      assert capture_log(fn -> assert RepeatedRemovals.run(store: Store) == {:error, {:failed, :delete}} end) =~ "Could not delete the repeated workspace.removed events of 1 ticket(s)"
      assert RunStore.get_marker(RepeatedRemovals.marker()) == nil

      Process.put(:fail, [:list_all_ticket_states])
      assert RepeatedRemovals.run(store: Store) == {:error, {:failed, :list_all_ticket_states}}
      Process.put(:fail, [:get_marker])
      assert RepeatedRemovals.run(store: Store) == {:error, {:failed, :get_marker}}

      Process.put(:fail, [])
      assert capture_log([level: :info], fn -> assert RepeatedRemovals.run(store: Store) == {:ok, 1} end) =~ "Deleted 1 repeated workspace.removed event(s)"
      assert RepeatedRemovals.run(store: Store) == :done
    end
  end

  describe "start/1" do
    test "runs in a task, unless the ledger's backfill is off or the supervisor is gone" do
      ticket!("ended")
      removed!("ended", "terminal")
      removed!("ended", "terminal")

      assert RepeatedRemovals.start() == :disabled

      assert {:ok, pid} = RepeatedRemovals.start(enabled: true)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
      assert [_one] = events("ended")

      assert capture_log(fn -> assert {:error, _reason} = RepeatedRemovals.start(enabled: true, supervisor: :no_such_supervisor) end) =~
               "Failed to start the cleanup of repeated workspace.removed events"
    end
  end

  describe "a removal recorded again" do
    test "is written once while nothing else is written on the ticket, and again after something is" do
      ticket!("ended")

      :ok = WorkspaceRebuild.record_removal(@repo_key, "ended", :terminal)
      :ok = WorkspaceRebuild.record_removal(@repo_key, "ended", :terminal)
      :ok = WorkspaceRebuild.record_removal(@repo_key, "ended", "terminal")
      assert [%{payload: %{reason: "terminal"}}] = TicketEvents.query("ended", types: ["workspace.removed"])

      :ok = WorkspaceRebuild.record_removal(@repo_key, "ended", :age_gc)
      :ok = WorkspaceRebuild.record_removal(@repo_key, "ended", :age_gc)
      {:ok, _note} = TicketEvents.record(@repo_key, "ended", "note", %{text: "Reopened."})
      :ok = WorkspaceRebuild.record_removal(@repo_key, "ended", :age_gc)

      assert ["terminal", "age_gc", "age_gc"] = "ended" |> TicketEvents.query(types: ["workspace.removed"]) |> Enum.map(& &1.payload.reason)
      assert %Event{type: "workspace.removed", seq: 4} = RunStore.last_ticket_event("ended")
      assert RunStore.last_ticket_event("no-such-ticket") == nil
    end
  end
end
