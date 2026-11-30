defmodule SymphonyElixir.TicketEvents.EchoCleanupTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketEvents.{EchoCleanup, Event}

  @repo_key "echo-repo"
  @at ~U[2026-11-20 09:00:00.000000Z]

  # The run store, with the failures a test asks for in its process.
  defmodule Store do
    @moduledoc false
    alias SymphonyElixir.RunStore

    def get_marker(name), do: fail(:get_marker) || if(Process.get(:ignore_marker), do: nil, else: RunStore.get_marker(name))
    def put_marker(name, at), do: RunStore.put_marker(name, at)
    def list_all_ticket_states, do: fail(:list_all_ticket_states) || RunStore.list_all_ticket_states()
    def list_ticket_events(issue_id, opts), do: fail(:list_ticket_events) || RunStore.list_ticket_events(issue_id, opts)
    def delete_ticket_events(issue_id, ids), do: fail(:delete_ticket_events) || RunStore.delete_ticket_events(issue_id, ids)

    defp fail(name), do: if(name in Process.get(:fail, []), do: {:error, {:failed, name}})
  end

  setup do
    :ok = RunStore.clear()
    :ok
  end

  # An event as an older Symphony stored it, written to the store as it is: the cleanup reads the
  # stored rows, whatever the event types accept today.
  defp stored!(issue_id, type, payload, opts \\ []) do
    minutes = System.unique_integer([:positive, :monotonic])
    at = DateTime.add(@at, minutes, :second)
    actor = Keyword.get(opts, :actor, %{kind: :machine})
    event = %Event{id: Event.ulid(at), at: at, type: type, payload: payload, actor: actor, parent: opts[:parent], run_id: opts[:run_id]}
    {:ok, stored} = RunStore.append_ticket_event(%{event | repo_key: @repo_key, issue_id: issue_id})
    stored
  end

  defp person, do: %{kind: :person, name: "the Director"}

  defp ticket!(issue_id, identifier), do: :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: issue_id, issue_identifier: identifier})

  defp events(issue_id), do: RunStore.list_ticket_events(issue_id, [])

  describe "run/1" do
    test "deletes every echo of a Linear description on every ticket, with what hangs only on it, once" do
      ticket!("issue-a", "ECHO-1")
      ticket!("issue-b", "ECHO-2")
      ticket!("issue-c", "ECHO-3")

      # Ticket A: two echoes (atom and string keys), a reply under each, a reply under a reply, and a read of one.
      ask = stored!("issue-a", "ask.recorded", %{text: "Ship it.", source: "linear"})
      echo = stored!("issue-a", "message.sent", %{text: "## Ask\n\nShip it.", source: "linear_description"}, actor: person())
      reply = stored!("issue-a", "conductor.update", %{junction: "message", text: "Nothing new."}, parent: echo.id)
      nested = stored!("issue-a", "conductor.steer", %{text: "Steered."}, parent: reply.id)
      read = stored!("issue-a", "message.read", %{message_id: echo.id, run_id: "run-1"}, run_id: "run-1")
      string_echo = stored!("issue-a", "message.sent", %{"text" => "## Ask", "source" => "linear_description"}, actor: person())
      string_read = stored!("issue-a", "message.read", %{"message_id" => string_echo.id, "run_id" => "run-2"}, run_id: "run-2")
      said = stored!("issue-a", "message.sent", %{text: "Keep the old style."}, actor: person())
      answer = stored!("issue-a", "conductor.update", %{junction: "message", text: "Kept."}, parent: said.id)
      said_read = stored!("issue-a", "message.read", %{message_id: said.id, run_id: "run-1"}, run_id: "run-1")
      started = stored!("issue-a", "run.started", %{run_id: "run-1", run_kind: "implementation"}, run_id: "run-1")

      # Ticket B: one echo among other events.
      b_echo = stored!("issue-b", "message.sent", %{text: "## Ask", source: "linear_description"}, actor: person())
      b_note = stored!("issue-b", "note", %{text: "QA waits."})
      b_said = stored!("issue-b", "message.sent", %{text: "Hurry."}, actor: person())

      # Ticket C: no echo at all.
      c_note = stored!("issue-c", "note", %{text: "Nothing to clean."})

      kept_a = Enum.map([ask, said, answer, said_read, started], & &1.id)
      before_a = events("issue-a")
      before_b = events("issue-b")
      before_c = events("issue-c")

      assert EchoCleanup.run(store: Store) == {:ok, 7}

      # Every other event stays as it was stored, with its id and seq.
      assert events("issue-a") == Enum.filter(before_a, &(&1.id in kept_a))
      assert Enum.map(events("issue-a"), &{&1.id, &1.seq}) == Enum.map([ask, said, answer, said_read, started], &{&1.id, &1.seq})
      refute Enum.any?(events("issue-a"), &(&1.id in [echo.id, reply.id, nested.id, read.id, string_echo.id, string_read.id]))
      assert events("issue-b") == Enum.filter(before_b, &(&1.id in [b_note.id, b_said.id]))
      refute b_echo.id in Enum.map(events("issue-b"), & &1.id)
      assert events("issue-c") == before_c
      assert Enum.map(before_c, & &1.id) == [c_note.id]

      # The marker is set: a second start does nothing, and a pass past it deletes nothing more.
      assert %DateTime{} = RunStore.get_marker(EchoCleanup.marker())
      assert EchoCleanup.run(store: Store) == :done
      assert EchoCleanup.run() == :done

      Process.put(:ignore_marker, true)
      assert EchoCleanup.run(store: Store) == {:ok, 0}
      assert events("issue-a") == Enum.filter(before_a, &(&1.id in kept_a))
      assert Enum.map(events("issue-b"), & &1.id) == [b_note.id, b_said.id]
    end

    test "a store that can't be read or written leaves the marker unset, for the next start" do
      ticket!("issue-a", "ECHO-1")
      echo = stored!("issue-a", "message.sent", %{text: "## Ask", source: "linear_description"}, actor: person())

      for failure <- [:get_marker, :list_all_ticket_states, :list_ticket_events, :delete_ticket_events] do
        Process.put(:fail, [failure])
        log = capture_log(fn -> assert EchoCleanup.run(store: Store) == {:error, {:failed, failure}} end)
        if failure in [:list_ticket_events, :delete_ticket_events], do: assert(log =~ "Could not delete the events")
      end

      Process.put(:fail, [])
      assert RunStore.get_marker(EchoCleanup.marker()) == nil
      assert echo.id in Enum.map(events("issue-a"), & &1.id)
    end
  end

  describe "RunStore.delete_ticket_events/2" do
    test "deletes only the named events of the ticket, and nothing for no id" do
      ticket!("issue-a", "ECHO-1")
      first = stored!("issue-a", "note", %{text: "One."})
      second = stored!("issue-a", "note", %{text: "Two."})

      assert RunStore.delete_ticket_events("issue-a", []) == :ok
      assert RunStore.delete_ticket_events("issue-a", [first.id, "no-such-id"]) == :ok
      assert Enum.map(events("issue-a"), & &1.id) == [second.id]
    end
  end
end
