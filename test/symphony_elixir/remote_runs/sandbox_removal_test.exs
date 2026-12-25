defmodule SymphonyElixir.RemoteRuns.SandboxRemovalTest do
  # Which sandbox on a host is garbage, and its removal (SymphonyElixir.RemoteRuns.SandboxRemoval): the decision as a
  # unit, then with real hosts in the infrastructure store, the ticket's events and record, and the command stream a
  # host's agent would read.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{HostDispatchDouble, Infrastructure, TicketEvents, TicketSignals}
  alias SymphonyElixir.Infrastructure.{CommandStream, Host, Store}
  alias SymphonyElixir.RemoteRuns.{Dispatcher, FinishedPullRequestRun, Placement, SandboxRemoval, SavedWork}

  @repo "default"

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "sandbox-removal-#{System.unique_integer([:positive])}")
    Application.put_env(:symphony_elixir, :saved_work_root, root)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :saved_work_root)
      File.rm_rf(root)
      RunStore.clear()
    end)

    %{saved_work_root: root}
  end

  describe "decide/2, for a ticket's sandbox on host A" do
    @at ~U[2026-12-22 10:00:00Z]
    @later DateTime.add(@at, 30, :second)

    defp event(type, run_id, host_id \\ nil, more \\ %{}) do
      payload = Map.merge(if(host_id, do: %{run_id: run_id, host_id: host_id}, else: %{run_id: run_id}), more)
      %{type: type, payload: payload, run_id: run_id, at: @at}
    end

    defp facts(events, more \\ %{}), do: Map.merge(%{ended?: false, events: events, kept: [], commands: %{}}, more)
    defp on_a(more \\ %{}), do: Map.merge(%{host_id: "A", run_id: nil, listed_at: nil, own?: false}, more)
    defp removal(run_id, standing), do: %{commands: %{{"A", run_id} => standing}}

    test "an open ticket's sandbox is never garbage: on its latest host, and on a host it left, whatever its later runs did" do
      assert SandboxRemoval.decide(on_a(), facts([event("run.dispatched", "r1", "A"), event("run.finished", "r1")])) == :keep

      # It went on on another host of the same system, and that run finished: the sandbox it left may hold the only
      # copy of work that run never had.
      elsewhere = [event("run.dispatched", "r1", "A"), event("run.finished", "r1"), event("run.dispatched", "r2", "B"), event("run.finished", "r2")]
      assert SandboxRemoval.decide(on_a(), facts(elsewhere)) == :keep
      assert SandboxRemoval.decide(on_a(%{run_id: "r1", listed_at: @later}), facts(elsewhere)) == :keep

      lost = [event("run.dispatched", "r1", "A"), event("run.dispatched", "r2", "B"), event("run.finished", "r2", nil, %{outcome: "lost", ended_because: "start_declined"})]
      assert SandboxRemoval.decide(on_a(), facts(lost)) == :keep
    end

    test "a ticket in a terminal state with no run spec kept leaves garbage, by the run its host reports, else the latest sent there" do
      events = [event("run.dispatched", "r1", "A"), event("run.finished", "r1")]
      assert SandboxRemoval.decide(on_a(), facts(events, %{ended?: true})) == {:remove, "r1", :ticket_ended}
      assert SandboxRemoval.decide(on_a(%{run_id: "r0"}), facts(events, %{ended?: true})) == {:remove, "r0", :ticket_ended}

      # A run that only saved the work there is its latest too.
      saved = events ++ [event("work.save_asked", "save-1", "A")]
      assert SandboxRemoval.decide(on_a(), facts(saved, %{ended?: true})) == {:remove, "save-1", :ticket_ended}

      # A run the host declined because it was full never went into the sandbox.
      declined = events ++ [event("run.dispatched", "r2", "A"), event("run.finished", "r2", nil, %{ended_because: "host_full"})]
      assert SandboxRemoval.decide(on_a(), facts(declined, %{ended?: true})) == {:remove, "r1", :ticket_ended}
    end

    test "a run spec Symphony keeps is never garbage: on A whatever the ticket's state, anywhere while the ticket ends" do
      events = [event("run.dispatched", "r1", "A"), event("run.dispatched", "r2", "B"), event("run.finished", "r2")]
      assert SandboxRemoval.decide(on_a(), facts(events, %{ended?: true, kept: [%{run_id: "r1", host_id: "A"}]})) == :keep
      # The merging grace: the ticket is Done while a run of it still goes on B.
      assert SandboxRemoval.decide(on_a(), facts(events, %{ended?: true, kept: [%{run_id: "r3", host_id: "B"}]})) == :keep
    end

    test "a removal decided is over unless its host lists the sandbox since; then its command says what is left to do" do
      removed = [event("run.dispatched", "r1", "A"), event("run.removed", "r1", "A")]
      listed = on_a(%{run_id: "r1", listed_at: @later})

      # Not listed since, by a report or at all: the removal is on its way.
      assert SandboxRemoval.decide(on_a(%{run_id: "r1", listed_at: @at}), facts(removed, %{ended?: true})) == :keep
      assert SandboxRemoval.decide(on_a(), facts(removed, %{ended?: true})) == :keep

      # It waits for the host's agent: nothing more is sent.
      assert SandboxRemoval.decide(listed, facts(removed, removal("r1", :pending))) == :keep
      # The command stream lost it (Symphony restarted): it is sent again. One it does not know is lost too.
      assert SandboxRemoval.decide(listed, facts(removed, removal("r1", :lost))) == {:remove, "r1", :remove_lost}
      assert SandboxRemoval.decide(listed, facts(removed)) == {:remove, "r1", :remove_lost}
      # The agent acked it and lists the sandbox with the same run. The first report since the ack may be older than
      # the removal, and proves nothing: it is noted. A later one says the host did not do what it acked.
      assert SandboxRemoval.decide(listed, facts(removed, removal("r1", {:acked, nil}))) == {:listed_after_ack, "r1"}
      assert SandboxRemoval.decide(listed, facts(removed, removal("r1", {:acked, @later}))) == {:listed_after_ack, "r1"}
      assert SandboxRemoval.decide(listed, facts(removed, removal("r1", {:acked, @at}))) == {:not_removed, "r1"}
    end

    test "a removal decided for the ticket's end is carried no further once the ticket is open again" do
      ended = [event("run.dispatched", "r1", "A"), event("run.dispatched", "r2", "A"), event("run.removed", "r2", "A", %{reason: "ticket_ended"})]
      listed = on_a(%{run_id: "r2", listed_at: @later})

      # Reopened: the saved work was forgotten at the end, so the sandbox may hold the only copy. Lost, acked with the
      # same run or with another, it stays.
      assert SandboxRemoval.decide(listed, facts(ended)) == :keep
      assert SandboxRemoval.decide(listed, facts(ended, removal("r2", {:acked, @at}))) == :keep
      assert SandboxRemoval.decide(on_a(%{run_id: "r1", listed_at: @later}), facts(ended, removal("r2", {:acked, nil}))) == :keep
      # Ended again, its removal is taken up where it stood.
      assert SandboxRemoval.decide(listed, facts(ended, %{ended?: true})) == {:remove, "r2", :remove_lost}

      # Start over's removal, and one recorded before the reason was kept, stand whatever the ticket's state.
      for removed <- [event("run.removed", "r2", "A", %{reason: "start_over"}), event("run.removed", "r2", "A")] do
        assert SandboxRemoval.decide(listed, facts([event("run.dispatched", "r2", "A"), removed])) == {:remove, "r2", :remove_lost}
      end
    end

    test "at Symphony's start a removal whose command the restart lost is sent again, whenever the stored report came" do
      removed = [event("run.dispatched", "r1", "A"), event("run.removed", "r1", "A", %{reason: "ticket_ended"})]
      stored = on_a(%{run_id: "r1", listed_at: DateTime.add(@at, -30, :second)})

      assert SandboxRemoval.decide(stored, facts(removed, %{ended?: true})) == :keep
      assert SandboxRemoval.decide(stored, facts(removed, %{ended?: true, at_start?: true})) == {:remove, "r1", :remove_lost}
      # One that still waits, or that the agent acked, is as it was; a sandbox no report lists has nothing sent.
      assert SandboxRemoval.decide(stored, facts(removed, Map.merge(removal("r1", :pending), %{ended?: true, at_start?: true}))) == :keep
      assert SandboxRemoval.decide(stored, facts(removed, Map.merge(removal("r1", {:acked, nil}), %{ended?: true, at_start?: true}))) == :keep
      assert SandboxRemoval.decide(on_a(), facts(removed, %{ended?: true, at_start?: true})) == :keep
    end

    test "a host that acked a removal and lists the sandbox with another run gets that run's removal, once" do
      removed = [event("run.dispatched", "r1", "A"), event("run.dispatched", "r2", "A"), event("run.removed", "r1", "A")]
      with_another = on_a(%{run_id: "r2", listed_at: @later})

      assert SandboxRemoval.decide(with_another, facts(removed, removal("r1", {:acked, nil}))) == {:remove, "r2", :another_run}

      # Its own removal is the one that stands then, and is answered as any: once acked, the host is at fault.
      both = removed ++ [event("run.removed", "r2", "A")]
      commands = %{commands: %{{"A", "r1"} => {:acked, nil}, {"A", "r2"} => :pending}}
      assert SandboxRemoval.decide(with_another, facts(both, commands)) == :keep
      assert SandboxRemoval.decide(with_another, facts(both, %{commands: %{{"A", "r1"} => {:acked, nil}, {"A", "r2"} => {:acked, @at}}})) == {:not_removed, "r2"}

      # A host that reports no run for the sandbox: the runs sent there are named one by one, newest first.
      unreported = on_a(%{listed_at: @later})
      latest_removed = [event("run.dispatched", "r1", "A"), event("run.dispatched", "r2", "A"), event("run.removed", "r2", "A")]
      assert SandboxRemoval.decide(unreported, facts(latest_removed, removal("r2", {:acked, nil}))) == {:remove, "r1", :another_run}
      none_left = latest_removed ++ [event("run.removed", "r1", "A")]
      assert SandboxRemoval.decide(unreported, facts(none_left, %{commands: %{{"A", "r1"} => {:acked, @at}, {"A", "r2"} => {:acked, @at}}})) == {:not_removed, "r1"}
    end

    test "a run sent to the host since a removal made the sandbox anew: the removal is history" do
      again = [event("run.dispatched", "r1", "A"), event("run.removed", "r1", "A"), event("run.dispatched", "r2", "A")]
      listed = on_a(%{run_id: "r2", listed_at: @later})

      assert SandboxRemoval.decide(listed, facts(again, removal("r1", {:acked, nil}))) == :keep
      assert SandboxRemoval.decide(listed, facts(again, Map.put(removal("r1", {:acked, nil}), :ended?, true))) == {:remove, "r2", :ticket_ended}
    end

    test "what a full host's decline recorded is no removal of the sandbox" do
      declined = [event("run.dispatched", "r1", "A"), event("run.dispatched", "r2", "A"), event("run.removed", "r2", "A"), event("run.finished", "r2", nil, %{ended_because: "host_full"})]
      listed = on_a(%{listed_at: @later})

      assert SandboxRemoval.decide(listed, facts(declined)) == :keep
      assert SandboxRemoval.decide(listed, facts(declined, %{ended?: true})) == {:remove, "r1", :ticket_ended}
    end

    test "a host the ticket's events never sent a run to, and that reports none, has nothing to remove" do
      assert SandboxRemoval.decide(on_a(), facts([event("run.dispatched", "r1", "B")], %{ended?: true})) == :keep
    end
  end

  describe "decide/2, for a pull request's own sandbox" do
    defp own(run_id, listed_at \\ nil), do: %{host_id: "A", run_id: run_id, listed_at: listed_at, own?: true}

    test "it is garbage once its run finished and its spec is gone; its removal is answered as a ticket's" do
      going = [event("run.dispatched", "pr-1", "A")]
      assert SandboxRemoval.decide(own("pr-1"), facts(going)) == :keep
      assert SandboxRemoval.decide(own("pr-1"), facts(going ++ [event("run.finished", "pr-1")], %{kept: [%{run_id: "pr-1", host_id: "A"}]})) == :keep
      assert SandboxRemoval.decide(own("pr-1"), facts(going ++ [event("run.finished", "pr-1")])) == {:remove, "pr-1", :run_ended}

      removed = going ++ [event("run.finished", "pr-1"), event("run.removed", "pr-1", "A")]
      assert SandboxRemoval.decide(own("pr-1", @at), facts(removed)) == :keep
      assert SandboxRemoval.decide(own("pr-1", @later), facts(removed, removal("pr-1", :pending))) == :keep
      assert SandboxRemoval.decide(own("pr-1", @later), facts(removed, removal("pr-1", :lost))) == {:remove, "pr-1", :remove_lost}
      assert SandboxRemoval.decide(own("pr-1", @later), facts(removed, removal("pr-1", {:acked, nil}))) == {:listed_after_ack, "pr-1"}
      assert SandboxRemoval.decide(own("pr-1", @later), facts(removed, removal("pr-1", {:acked, @at}))) == {:not_removed, "pr-1"}
    end
  end

  describe "a host's report" do
    test "that lists an ended ticket's sandbox has it stopped and removed, once", %{saved_work_root: root} do
      host = host!("linux")
      ended!("t1")
      dispatched!("t1", "t1-10-1", host)
      finished!("t1", "t1-10-1")
      saved!(root, "t1")

      report!(host, sandboxes: ["default-t1"], runs: [gone("t1-10-1")])

      assert [{"run.stop", "t1-10-1"}, {"run.remove", "t1-10-1"}] = commands(host)
      assert [%{payload: %{run_id: "t1-10-1", host_id: ^host, reason: "ticket_ended"}}] = TicketEvents.query("t1", types: ["run.removed"])
      assert SavedWork.latest(@repo, "t1") == nil

      # The command still waits for the agent: a second report that lists it sends and records nothing.
      log = capture_log([level: :info], fn -> report!(host, sandboxes: ["default-t1"], runs: [gone("t1-10-1")]) end)
      refute log =~ "Removed the sandbox of t1"
      assert length(commands(host)) == 2
      assert length(TicketEvents.query("t1", types: ["run.removed"])) == 1

      # Removed: the host lists it no more, and nothing is sent.
      ack_all!(host)
      report!(host, sandboxes: [], runs: [])
      assert commands(host) == []
      assert not_removed(host) == []
    end

    test "sends again a removal the command stream lost, and nothing while it waits" do
      host = host!("linux")
      ended!("t14")
      dispatched!("t14", "t14-10-1", host)
      report!(host, sandboxes: ["default-t14"], runs: [gone("t14-10-1")])
      assert [{"run.stop", "t14-10-1"}, {"run.remove", "t14-10-1"}] = commands(host)

      # Symphony restarted: the stream holds neither command, and the agent never acked the removal.
      :ok = CommandStream.withdraw(host, "run.stop")
      :ok = CommandStream.withdraw(host, "run.remove")
      assert CommandStream.removal(host, "t14-10-1") == :lost

      report!(host, sandboxes: ["default-t14"], runs: [gone("t14-10-1")])
      assert [{"run.stop", "t14-10-1"}, {"run.remove", "t14-10-1"}] = commands(host)
      assert length(TicketEvents.query("t14", types: ["run.removed"])) == 1
      assert not_removed(host) == []
    end

    test "that was read before the agent removed the sandbox, and comes after its ack, records no fault of the host" do
      host = host!("linux")
      ended!("t22")
      dispatched!("t22", "t22-10-1", host)
      report!(host, sandboxes: ["default-t22"], runs: [gone("t22-10-1")])
      ack_all!(host)

      # The agent read its sandboxes, removed this one and acked; the report it had read comes now, and the next one
      # no longer lists it.
      capture_log(fn -> report!(host, sandboxes: ["default-t22"], runs: [gone("t22-10-1")]) end)
      report!(host, sandboxes: [], runs: [])

      assert not_removed(host) == []
      assert commands(host) == []
    end

    test "from a host that acked the removal and still lists the sandbox with the same run records the host's fault once, and sends nothing again" do
      host = host!("linux")
      ended!("t15")
      dispatched!("t15", "t15-10-1", host)
      report!(host, sandboxes: ["default-t15"], runs: [gone("t15-10-1")])
      ack_all!(host)

      # The first report since the ack may have been read before the agent removed the sandbox: it proves nothing.
      log = capture_log(fn -> report!(host, sandboxes: ["default-t15"], runs: [gone("t15-10-1")]) end)
      refute log =~ "took the removal"
      assert not_removed(host) == []
      assert {:acked, %DateTime{}} = CommandStream.removal(host, "t15-10-1")

      log = capture_log(fn -> report!(host, sandboxes: ["default-t15"], runs: [gone("t15-10-1")]) end)
      assert log =~ "Host #{host} took the removal of sandbox default-t15 and still lists it run_id=t15-10-1"
      assert commands(host) == []
      assert [%{payload: %{host_id: ^host, sandbox: "default-t15", run_id: "t15-10-1"}}] = not_removed(host)

      # Every later report that lists it: nothing sent, nothing recorded, nothing logged.
      log = capture_log(fn -> report!(host, sandboxes: ["default-t15"], runs: [gone("t15-10-1")]) end)
      refute log =~ "took the removal"
      assert commands(host) == []
      assert length(not_removed(host)) == 1
      assert length(TicketEvents.query("t15", types: ["run.removed"])) == 1
    end

    test "from a host that acked the removal and lists the sandbox with another run sends that run's removal, once" do
      host = host!("linux")
      ended!("t16")
      dispatched!("t16", "t16-10-1", host)
      dispatched!("t16", "t16-20-1", host)
      # The host's report was of the older run: its removal is acked without doing anything.
      report!(host, sandboxes: ["default-t16"], runs: [gone("t16-10-1")])
      assert [{"run.stop", "t16-10-1"}, {"run.remove", "t16-10-1"}] = commands(host)
      ack_all!(host)

      report!(host, sandboxes: ["default-t16"], runs: [gone("t16-20-1")])
      assert [{"run.stop", "t16-20-1"}, {"run.remove", "t16-20-1"}] = commands(host)
      assert ["t16-10-1", "t16-20-1"] = "t16" |> TicketEvents.query(types: ["run.removed"]) |> Enum.map(& &1.payload.run_id)

      # While it waits nothing is sent; acked and listed still, it is the host's fault, and nothing is sent again.
      report!(host, sandboxes: ["default-t16"], runs: [gone("t16-20-1")])
      assert length(commands(host)) == 2
      ack_all!(host)
      report!(host, sandboxes: ["default-t16"], runs: [gone("t16-20-1")])
      assert not_removed(host) == []
      capture_log(fn -> report!(host, sandboxes: ["default-t16"], runs: [gone("t16-20-1")]) end)
      assert commands(host) == []
      assert [%{payload: %{run_id: "t16-20-1"}}] = not_removed(host)
    end

    test "leaves the sandbox of a ticket reopened since its end where it is, though its removal was lost; ended again, it goes" do
      host = host!("linux")
      ended!("t23")
      dispatched!("t23", "t23-10-1", host)
      report!(host, sandboxes: ["default-t23"], runs: [gone("t23-10-1")])
      # Symphony restarted before the agent took the removal, and a person moved the ticket back.
      :ok = CommandStream.withdraw(host, "run.stop")
      :ok = CommandStream.withdraw(host, "run.remove")
      :ok = TicketSignals.record_phase(@repo, "t23", "In Progress")

      report!(host, sandboxes: ["default-t23"], runs: [gone("t23-10-1")])
      assert commands(host) == []
      assert length(TicketEvents.query("t23", types: ["run.removed"])) == 1

      :ok = TicketSignals.record_phase(@repo, "t23", "Done")
      report!(host, sandboxes: ["default-t23"], runs: [gone("t23-10-1")])
      assert [{"run.stop", "t23-10-1"}, {"run.remove", "t23-10-1"}] = commands(host)
    end

    test "leaves a ticket whose terminal phase is not settled as open: nothing is removed, nothing forgotten", %{saved_work_root: root} do
      host = host!("linux")
      open!("t24")
      dispatched!("t24", "t24-10-1", host)
      saved!(root, "t24")
      # A mover wrote Done ahead of the tracker's answer, which has not come.
      :ok = TicketSignals.record_phase_ahead(@repo, "t24", "Done")

      report!(host, sandboxes: ["default-t24"], runs: [gone("t24-10-1")])
      assert SandboxRemoval.after_ticket_ended(@repo, "t24") == :ok
      assert SandboxRemoval.reconcile() == :ok
      assert commands(host) == []
      assert %{"run_id" => "t24-10-1"} = SavedWork.latest(@repo, "t24")

      :ok = TicketSignals.settle_phase(@repo, "t24")
      report!(host, sandboxes: ["default-t24"], runs: [gone("t24-10-1")])
      assert [{"run.stop", "t24-10-1"}, {"run.remove", "t24-10-1"}] = commands(host)
      assert SavedWork.latest(@repo, "t24") == nil
    end

    test "whose removal raises is taken all the same, and the next report decides again" do
      host = host!("linux")
      ended!("t25")
      dispatched!("t25", "t25-10-1", host)

      log = capture_log(fn -> command_stream_down(fn -> report!(host, sandboxes: ["default-t25"], runs: [gone("t25-10-1")]) end) end)
      assert log =~ "Sandbox default-t25 on host #{host} was left as it is: the removal failed:"
      assert TicketEvents.query("t25", types: ["run.removed"]) == []

      report!(host, sandboxes: ["default-t25"], runs: [gone("t25-10-1")])
      assert [{"run.stop", "t25-10-1"}, {"run.remove", "t25-10-1"}] = commands(host)
    end

    test "leaves the sandboxes of an open ticket where they are, on the host it left too", %{saved_work_root: root} do
      old = host!("linux")
      new = host!("linux")
      open!("t2")
      dispatched!("t2", "t2-10-1", old)
      finished!("t2", "t2-10-1")
      dispatched!("t2", "t2-20-1", new)
      finished!("t2", "t2-20-1")
      saved!(root, "t2")

      report!(new, sandboxes: ["default-t2"], runs: [gone("t2-20-1")])
      report!(old, sandboxes: ["default-t2"], runs: [gone("t2-10-1")])

      assert commands(old) == []
      assert commands(new) == []
      assert TicketEvents.query("t2", types: ["run.removed"]) == []
      assert %{"run_id" => "t2-10-1"} = SavedWork.latest(@repo, "t2")
    end

    test "that lists an ended ticket's sandbox removes the ticket's sandbox from its other hosts too, and forgets its saved work only once every removal was sent",
         %{saved_work_root: root} do
      listing = host!("linux")
      other = host!("macos")
      ended!("t17")
      dispatched!("t17", "t17-10-1", listing)
      dispatched!("t17", "t17-20-1", other)
      saved!(root, "t17")
      reported = Enum.find(Infrastructure.list_hosts(), &(&1.id == listing))
      stored = put_in(reported, [:last_report, "capacity", "sandboxes"], ["default-t17"])
      :ok = store_host!(stored)

      # A removal can't be recorded: the save stays for the report that sends every one.
      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)
      capture_log(fn -> assert SandboxRemoval.after_host_report(stored, DateTime.utc_now()) == :ok end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
      assert %{"run_id" => "t17-10-1"} = SavedWork.latest(@repo, "t17")

      report!(listing, sandboxes: ["default-t17"], runs: [gone("t17-10-1")])
      assert [{"run.stop", "t17-10-1"}, {"run.remove", "t17-10-1"}] = commands(listing)
      assert [{"run.stop", "t17-20-1"}, {"run.remove", "t17-20-1"}] = commands(other)
      assert SavedWork.latest(@repo, "t17") == nil
    end

    test "leaves alone a sandbox Symphony does not know, and one whose ticket it keeps a run spec for" do
      host = host!("linux")
      ended!("t3")
      dispatched!("t3", "t3-10-1", host)
      :ok = RunStore.put_run_spec("t3-10-1", %{run_id: "t3-10-1", host_id: host, ticket: %{repo_key: @repo, issue_id: "t3"}})
      # Another repository's ticket of the same id, another Symphony's ticket, a pull request's run nobody recorded,
      # and a name that is no sandbox of Symphony's.
      :ok = put_ticket_record("t4", "another")

      listed = ["default-t3", "default-t4", "default-nobody", "elsewhere-t9", "run-pr-default-9-10-1", "run-odd"]
      report!(host, sandboxes: listed, runs: [%{run_id: "t3-10-1", starting: false, runner_gone: false}])
      assert commands(host) == []
    end

    test "does nothing, and says why, when the ticket's record, its events or the runs kept can't be read" do
      host = host!("linux")
      ended!("t5")
      dispatched!("t5", "t5-10-1", host)
      report!(host, sandboxes: ["default-t5"], runs: [gone("t5-10-1")])
      assert [{"run.stop", "t5-10-1"}, {"run.remove", "t5-10-1"}] = commands(host)
      ack_all!(host)
      reported = Enum.find(Infrastructure.list_hosts(), &(&1.id == host))
      listing = fn -> SandboxRemoval.after_host_report(reported, DateTime.add(DateTime.utc_now(), 60, :second)) end

      log = capture_log(fn -> run_specs_unreadable(listing) end)
      assert log =~ "Sandbox default-t5 on host #{host} was left as it is: ticket t5: the runs Symphony keeps could not be read"

      log = capture_log(fn -> run_store_table_unreadable(:symphony_run_store_ticket_events, listing) end)
      assert log =~ "Sandbox default-t5 on host #{host} was left as it is: ticket t5: its events could not be read"

      log = capture_log(fn -> run_store_table_unreadable(:symphony_run_store_ticket_index, listing) end)
      assert log =~ "The sandboxes of ticket t5 were left as they are: its record could not be read"

      assert commands(host) == []
      assert length(TicketEvents.query("t5", types: ["run.removed"])) == 1
    end

    test "answers the removal of a pull request's own sandbox that its host still lists" do
      host = host!("linux")
      run_id = "pr-default-7-10-1"
      spec = %{run_id: run_id, host_id: host, subject: %{type: "pull_request"}, ticket: %{repo_key: @repo, issue_id: "pr:default:7"}}
      :ok = RunStore.put_run_spec(run_id, spec)
      dispatched!("pr:default:7", run_id, host)
      finished!("pr:default:7", run_id)

      # Its run's end removes it: the run's spec is gone with it.
      assert Dispatcher.remove_pull_request_sandbox(spec) == :ok
      assert [{"run.stop", ^run_id}, {"run.remove", ^run_id}] = commands(host)
      assert RunStore.get_run_spec(run_id) == nil
      assert FinishedPullRequestRun.pull_request_url(%{repository: "acme/web", number: 7}) =~ "acme/web"

      # The command never reached the host: it is sent again.
      :ok = CommandStream.withdraw(host, "run.stop")
      :ok = CommandStream.withdraw(host, "run.remove")
      report!(host, sandboxes: ["run-" <> run_id], runs: [gone(run_id)])
      assert [{"run.stop", ^run_id}, {"run.remove", ^run_id}] = commands(host)
      assert length(TicketEvents.query("pr:default:7", types: ["run.removed"])) == 1

      # The agent took it, and still lists the sandbox: the host's fault, told once.
      ack_all!(host)
      report!(host, sandboxes: ["run-" <> run_id], runs: [gone(run_id)])
      capture_log(fn -> report!(host, sandboxes: ["run-" <> run_id], runs: [gone(run_id)]) end)
      assert commands(host) == []
      assert [%{payload: %{sandbox: "run-pr-default-7-10-1", run_id: ^run_id}}] = not_removed(host)
      assert [%{payload: %{reason: "run_ended"}}] = TicketEvents.query("pr:default:7", types: ["run.removed"])
    end

    test "whose own removal was missed goes at its host's next report, for its run's end" do
      host = host!("linux")
      dispatched!("pr:default:8", "pr-default-8-10-1", host)
      finished!("pr:default:8", "pr-default-8-10-1")

      report!(host, sandboxes: ["run-pr-default-8-10-1"], runs: [gone("pr-default-8-10-1")])

      assert [{"run.stop", "pr-default-8-10-1"}, {"run.remove", "pr-default-8-10-1"}] = commands(host)
      assert [%{payload: %{reason: "run_ended"}}] = TicketEvents.query("pr:default:8", types: ["run.removed"])
    end
  end

  describe "a ticket's end" do
    test "takes its sandboxes from both hosts it ran on, and its saved work, once its mover says the move was made", %{saved_work_root: root} do
      linux = host!("linux")
      mac = host!("macos")
      open!("t6")
      dispatched!("t6", "t6-10-1", linux)
      finished!("t6", "t6-10-1")
      dispatched!("t6", "t6-20-1", mac)
      finished!("t6", "t6-20-1")
      saved!(root, "t6")
      # The Linux host lists the sandbox; the Mac has not reported since the run, and the events place it there.
      report!(linux, sandboxes: ["default-t6"], runs: [gone("t6-10-1")])
      assert commands(linux) == []

      # The record's phase written ahead of the tracker's answer ends nothing: a mover may put it back.
      :ok = TicketSignals.record_phase(@repo, "t6", "Done")
      assert commands(linux) == [] and commands(mac) == []
      assert %{"run_id" => "t6-10-1"} = SavedWork.latest(@repo, "t6")

      assert SandboxRemoval.after_phase_entered(@repo, "t6", "Done") == :ok

      assert [{"run.stop", "t6-10-1"}, {"run.remove", "t6-10-1"}] = commands(linux)
      assert [{"run.stop", "t6-20-1"}, {"run.remove", "t6-20-1"}] = commands(mac)
      assert ["t6-10-1", "t6-20-1"] = "t6" |> TicketEvents.query(types: ["run.removed"]) |> Enum.map(& &1.payload.run_id) |> Enum.sort()
      assert SavedWork.latest(@repo, "t6") == nil
    end

    test "is read from its record: a phase that ends nothing, an open record and a ticket of no repository lose nothing", %{saved_work_root: root} do
      host = host!("linux")
      open!("t7")
      dispatched!("t7", "t7-10-1", host)
      saved!(root, "t7")

      :ok = TicketSignals.record_phase(@repo, "t7", "In Review")
      assert SandboxRemoval.after_phase_entered(@repo, "t7", "In Review") == :ok
      # The tracker shows a terminal state the record does not hold (a hand move there): the ticket is open.
      assert SandboxRemoval.after_phase_entered(@repo, "t7", "Done") == :ok
      assert SandboxRemoval.after_ticket_ended(@repo, "t7") == :ok
      assert SandboxRemoval.after_ticket_ended(@repo, "nobody") == :ok
      assert SandboxRemoval.after_phase_entered(nil, "t7", "Done") == :ok

      # A repository Symphony does not have, whose terminal states it can't read, ends none of its tickets.
      :ok = put_ticket_record("t7b", "no-such-repository")
      dispatched!("t7b", "t7b-10-1", host)
      :ok = TicketSignals.record_phase("no-such-repository", "t7b", "Done")
      assert SandboxRemoval.after_phase_entered("no-such-repository", "t7b", "Done") == :ok

      assert commands(host) == []
      assert TicketEvents.query("t7", types: ["run.removed"]) == []
      assert %{"run_id" => "t7-10-1"} = SavedWork.latest(@repo, "t7")
    end

    test "keeps the sandboxes and the saved work while Symphony keeps a run spec of the ticket, and takes them when that run ends", %{saved_work_root: root} do
      host = host!("linux")
      ended!("t8")
      dispatched!("t8", "t8-10-1", host)
      :ok = RunStore.put_run_spec("t8-10-1", %{run_id: "t8-10-1", host_id: host, ticket: %{repo_key: @repo, issue_id: "t8"}})
      saved!(root, "t8")

      assert SandboxRemoval.after_ticket_ended(@repo, "t8") == :ok
      assert commands(host) == []
      assert %{"run_id" => "t8-10-1"} = SavedWork.latest(@repo, "t8")

      # The run's end is when Symphony knows nothing goes on from them: no report of the host is waited for.
      assert Dispatcher.finish("t8-10-1") == :ok
      assert [{"run.stop", "t8-10-1"}, {"run.remove", "t8-10-1"}] = commands(host)
      assert SavedWork.latest(@repo, "t8") == nil
    end

    test "after its last kept run forgets its saved work though no host holds a sandbox of it any more", %{saved_work_root: root} do
      ended!("t18")
      :ok = RunStore.put_run_spec("t18-10-1", %{run_id: "t18-10-1", host_id: nil, ticket: %{repo_key: @repo, issue_id: "t18"}})
      saved!(root, "t18")

      assert Dispatcher.finish("t18-10-1") == :ok
      assert SavedWork.latest(@repo, "t18") == nil

      # The end of an open ticket's run takes nothing.
      open!("t19")
      :ok = RunStore.put_run_spec("t19-10-1", %{run_id: "t19-10-1", host_id: nil, ticket: %{repo_key: @repo, issue_id: "t19"}})
      saved!(root, "t19")
      assert Dispatcher.finish("t19-10-1") == :ok
      assert %{"run_id" => "t19-10-1"} = SavedWork.latest(@repo, "t19")
    end

    test "of a run that was lost first has its agent's session saved from the sandbox, whose removal comes with that run's end" do
      host = host!("linux")
      ended!("t40")
      :ok = RunStore.update_ticket_state("t40", %{issue_identifier: "SY-40"})
      dispatched!("t40", "t40-10-1", host)
      session!("t40", "t40-10-1", "s-1")
      finished!("t40", "t40-10-1")

      # The host has no place for the run now: the sandbox stays, and the next report asks again.
      HostDispatchDouble.answer({:held, :no_free_slot})
      log = capture_log(fn -> report!(host, sandboxes: ["default-t40"], runs: [gone("t40-10-1")]) end)
      assert_received {:save_asked, _held, _ticket, ^host}
      assert log =~ "The sandbox of ended ticket t40 on host #{host} stays until its agent's session is kept"
      assert commands(host) == []

      HostDispatchDouble.answer(:placed)
      report!(host, sandboxes: ["default-t40"], runs: [gone("t40-10-1")])
      assert_received {:save_asked, save_run, %{identifier: "SY-40"}, ^host}
      report!(host, sandboxes: ["default-t40"], runs: [gone("t40-10-1")])
      refute_received {:save_asked, _again, _ticket, _host}
      assert commands(host) == []

      # It sent the session, and its end takes the sandbox.
      sent = %{run_id: save_run, kind: "transcript", data: %{"session_id" => "s-1", "run_ids" => ["t40-10-1"], "part" => 1, "parts" => 1}}
      {:ok, _event} = TicketEvents.record(@repo, "t40", "agent.event", sent, run_id: save_run)
      assert Dispatcher.finish(save_run) == :ok
      assert [{"run.stop", _run}, {"run.remove", _same_run}] = commands(host)
      assert notes("t40") == []
    end

    test "names on the ticket a session its sandbox did not hold either, and one of a sandbox its host no longer lists" do
      host = host!("linux")
      ended!("t41")
      dispatched!("t41", "t41-10-1", host)
      session!("t41", "t41-10-1", "s-1")
      finished!("t41", "t41-10-1")
      report!(host, sandboxes: ["default-t41"], runs: [gone("t41-10-1")])
      assert_received {:save_asked, save_run, %{identifier: "t41"}, ^host}

      {:ok, _event} = TicketEvents.record(@repo, "t41", "work.save_failed", %{run_id: save_run, error: "No clone."}, run_id: save_run)
      assert Dispatcher.finish(save_run) == :ok
      assert [{"run.stop", _run}, {"run.remove", _same_run}] = commands(host)
      assert notes("t41") == ["The agent's session s-1 (run t41-10-1) was never sent to Symphony, and its sandbox on host #{host} is removed."]

      ended!("t42")
      dispatched!("t42", "t42-10-1", host)
      session!("t42", "t42-10-1", "s-2")
      finished!("t42", "t42-10-1")
      assert SandboxRemoval.after_ticket_ended(@repo, "t42") == :ok
      refute_received {:save_asked, _run, _ticket, _host}
      assert ["The agent's session s-2 (run t42-10-1) was never sent" <> _rest] = notes("t42")
    end

    test "keeps the saved work, saying why, while a session in it can't be put on the ticket", %{saved_work_root: root} do
      ended!("t43")
      saved!(root, "t43")
      File.write!(Path.join([root, @repo, "t43", "t43-10-1", "session.jsonl"]), "{}\n")
      ended = fn -> SandboxRemoval.after_ticket_ended(@repo, "t43") end

      log = capture_log(fn -> run_store_table_unreadable(Infrastructure.Secret.table(), ended) end)
      assert log =~ "A session in the saved work of ticket t43 is not on it yet: the agent's session run t43-10-1 saved"
      assert log =~ "The saved work of ended ticket t43 was not removed:"
      assert %{"run_id" => "t43-10-1"} = SavedWork.latest(@repo, "t43")

      assert ended.() == :ok
      assert SavedWork.latest(@repo, "t43") == nil
      assert [%{payload: %{kind: "transcript"}, artifacts: [_id]}] = TicketEvents.query("t43", types: ["agent.event"])
    end

    test "says what it could not read, and what it could not record, and goes on" do
      host = host!("linux")
      ended!("t9")
      dispatched!("t9", "t9-10-1", host)
      ended = fn -> SandboxRemoval.after_ticket_ended(@repo, "t9") end

      log = capture_log(fn -> run_store_table_unreadable(:symphony_run_store_ticket_index, ended) end)
      assert log =~ "The sandboxes of ticket t9 were left as they are: its record could not be read"

      log = capture_log(fn -> run_specs_unreadable(ended) end)
      assert log =~ "The sandboxes of ended ticket t9 were left as they are: the runs Symphony keeps could not be read"

      log = capture_log(fn -> run_store_table_unreadable(:symphony_infrastructure_hosts, ended) end)
      assert log =~ "The sandboxes of ended ticket t9 were left as they are: the hosts could not be read"
      assert commands(host) == []

      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)
      log = capture_log(fn -> assert ended.() == :ok end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)

      assert log =~ "The sandbox of t9 on host #{host} was not removed run_id=t9-10-1"
      assert log =~ "The sandboxes of ended ticket t9 were left as they are: a removal was not sent"
    end

    test "says when the saved work could not be removed", %{saved_work_root: root} do
      ended!("t10")
      File.mkdir_p!(Path.join([root, @repo]))
      File.write!(Path.join([root, @repo, "t10"]), "not a folder")
      File.chmod!(Path.join(root, @repo), 0o500)
      on_exit(fn -> File.chmod(Path.join(root, @repo), 0o700) end)

      log = capture_log(fn -> assert SandboxRemoval.after_ticket_ended(@repo, "t10") == :ok end)
      assert log =~ "The saved work of ended ticket t10 was not removed:"
    end
  end

  describe "Start over" do
    test "removes the ticket's sandbox from both hosts, whatever run is kept, and forgets its saved work only once both removals were sent",
         %{saved_work_root: root} do
      linux = host!("linux")
      mac = host!("macos")
      open!("t11")
      dispatched!("t11", "t11-10-1", linux)
      dispatched!("t11", "t11-20-1", mac)
      :ok = RunStore.put_run_spec("t11-20-1", %{run_id: "t11-20-1", host_id: mac, ticket: %{repo_key: @repo, issue_id: "t11"}})
      saved!(root, "t11")

      # The second removal can't be recorded: Start over did not happen, and the save stays.
      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)
      capture_log(fn -> assert {:error, _reason} = Dispatcher.remove_sandbox(%{repo_key: @repo, issue_id: "t11"}) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
      assert %{"run_id" => "t11-10-1"} = SavedWork.latest(@repo, "t11")

      assert Dispatcher.remove_sandbox(%{repo_key: @repo, issue_id: "t11"}) == :ok

      assert [{"run.stop", "t11-10-1"}, {"run.remove", "t11-10-1"}] = commands(linux)
      assert [{"run.stop", "t11-20-1"}, {"run.remove", "t11-20-1"}] = commands(mac)
      assert ["t11-10-1", "t11-20-1"] = "t11" |> TicketEvents.query(types: ["run.removed"]) |> Enum.map(& &1.payload.run_id) |> Enum.sort()
      assert RunStore.get_run_spec("t11-20-1") == nil
      assert SavedWork.latest(@repo, "t11") == nil

      # A reopened ticket's next run is placed afresh, and its sandbox there is its own again.
      dispatched!("t11", "t11-30-1", linux)
      report!(linux, sandboxes: ["default-t11"], runs: [gone("t11-30-1")])
      assert length(commands(linux)) == 2
    end

    test "names the run the host reported and the run Symphony keeps there, so a run sent since the host's last report is ended too" do
      host = host!("linux")
      open!("t20")
      dispatched!("t20", "t20-10-1", host)
      report!(host, sandboxes: ["default-t20"], runs: [gone("t20-10-1")])
      # A run sent to the host since: its agent holds it as the sandbox's latest before the removal reaches it.
      dispatched!("t20", "t20-20-1", host)
      :ok = RunStore.put_run_spec("t20-20-1", %{run_id: "t20-20-1", host_id: host, ticket: %{repo_key: @repo, issue_id: "t20"}})

      assert SandboxRemoval.remove_from_every_host(%{repo_key: @repo, issue_id: "t20"}) == :ok

      assert [{"run.stop", "t20-10-1"}, {"run.remove", "t20-10-1"}, {"run.stop", "t20-20-1"}, {"run.remove", "t20-20-1"}] = commands(host)
      assert RunStore.get_run_spec("t20-20-1") == nil
      assert Placement.sandbox("t20") == nil
    end

    test "names the last run sent to the host too, which may have finished since the host's last report" do
      host = host!("linux")
      open!("t26")
      dispatched!("t26", "t26-10-1", host)
      report!(host, sandboxes: ["default-t26"], runs: [gone("t26-10-1")])
      # A run went back there and finished before the host's next report: its agent holds it as the sandbox's latest,
      # and Symphony keeps no spec of it.
      dispatched!("t26", "t26-20-1", host)
      finished!("t26", "t26-20-1")

      assert SandboxRemoval.remove_from_every_host(%{repo_key: @repo, issue_id: "t26"}) == :ok

      assert [{"run.stop", "t26-10-1"}, {"run.remove", "t26-10-1"}, {"run.stop", "t26-20-1"}, {"run.remove", "t26-20-1"}] = commands(host)
      assert Placement.sandbox("t26") == nil
      assert ["start_over", "start_over"] = "t26" |> TicketEvents.query(types: ["run.removed"]) |> Enum.map(& &1.payload.reason)

      # Pressed again once the host listed the sandbox since and the commands were lost: they are sent again, and the
      # removals the ticket holds are recorded no second time.
      report!(host, sandboxes: ["default-t26"], runs: [gone("t26-20-1")])
      :ok = CommandStream.withdraw(host, "run.stop")
      :ok = CommandStream.withdraw(host, "run.remove")
      assert SandboxRemoval.remove_from_every_host(%{repo_key: @repo, issue_id: "t26"}) == :ok
      assert [{"run.stop", "t26-20-1"}, {"run.remove", "t26-20-1"}] = commands(host)
      assert length(TicketEvents.query("t26", types: ["run.removed"])) == 2
    end

    test "pressed again asks nothing more of a host whose removal already stands" do
      host = host!("linux")
      open!("t27")
      dispatched!("t27", "t27-10-1", host)
      finished!("t27", "t27-10-1")
      start_over = fn -> SandboxRemoval.remove_from_every_host(%{repo_key: @repo, issue_id: "t27"}) end

      assert start_over.() == :ok
      assert [{"run.stop", "t27-10-1"}, {"run.remove", "t27-10-1"}] = asked = commands(host)
      assert start_over.() == :ok
      assert commands(host) == asked
      assert length(TicketEvents.query("t27", types: ["run.removed"])) == 1
    end

    test "that can't read where the ticket's sandboxes are removes nothing and says why" do
      open!("t12")
      start_over = fn -> SandboxRemoval.remove_from_every_host(%{repo_key: @repo, issue_id: "t12"}) end
      assert {:error, {:run_specs, _reason}} = run_specs_unreadable(start_over)
    end
  end

  describe "a person's deletion of a ticket's VM on one host" do
    defp find_host(id), do: Enum.find(Infrastructure.list_hosts(), &(&1.id == id))
    defp reasons(issue_id), do: issue_id |> TicketEvents.query(types: ["run.removed"]) |> Enum.map(& &1.payload.reason)

    test "removes the open ticket's sandbox there, for the run reported and the last one sent, and nothing of it elsewhere", %{saved_work_root: root} do
      mac = host!("macos")
      other = host!("macos")
      open!("t30")
      dispatched!("t30", "t30-10-1", other)
      dispatched!("t30", "t30-20-1", mac)
      report!(mac, sandboxes: ["default-t30"], runs: [gone("t30-20-1")])
      dispatched!("t30", "t30-30-1", mac)
      finished!("t30", "t30-30-1")
      saved!(root, "t30")

      assert SandboxRemoval.remove_from_host("default-t30", find_host(mac)) == :ok
      asked = [{"run.stop", "t30-20-1"}, {"run.remove", "t30-20-1"}, {"run.stop", "t30-30-1"}, {"run.remove", "t30-30-1"}]
      assert commands(mac) == asked
      assert commands(other) == []
      assert reasons("t30") == ["vm_deleted", "vm_deleted"]
      assert %{"run_id" => "t30-10-1"} = SavedWork.latest(@repo, "t30")

      # Lost with a restart of Symphony, the host's next report has it asked again, though the ticket is open.
      :ok = CommandStream.withdraw(mac, "run.stop")
      :ok = CommandStream.withdraw(mac, "run.remove")
      report!(mac, sandboxes: ["default-t30"], runs: [gone("t30-30-1")])
      assert {"run.remove", "t30-30-1"} in commands(mac)

      # Asked again by the person, both go out again and are recorded once.
      assert SandboxRemoval.remove_from_host("default-t30", find_host(mac)) == :ok
      assert length(reasons("t30")) == 2
    end

    test "of a pull request's run names that run alone" do
      mac = host!("macos")
      assert SandboxRemoval.remove_from_host("run-pr-default-7-10-1", find_host(mac)) == :ok
      assert commands(mac) == [{"run.stop", "pr-default-7-10-1"}, {"run.remove", "pr-default-7-10-1"}]
    end

    test "says why when it can't: a name it does not know, no run known there, what it can't read" do
      mac = host!("macos")
      open!("t31")
      assert SandboxRemoval.remove_from_host("elsewhere-9", find_host(mac)) == {:error, :unknown_ticket}
      assert SandboxRemoval.remove_from_host("default-t31", find_host(mac)) == {:error, :no_run_known}
      remove = fn -> SandboxRemoval.remove_from_host("default-t31", find_host(mac)) end
      assert {:error, {:run_specs, _reason}} = run_specs_unreadable(remove)
      assert commands(mac) == []
    end

    test "a sandbox's name gives its ticket or its pull request" do
      open!("t32")
      :ok = RunStore.update_ticket_state("t32", %{issue_identifier: "SY-32", title: "The run queue"})
      assert SandboxRemoval.find_ticket("default-t32") == %{repo_key: @repo, issue_id: "t32", identifier: "SY-32", title: "The run queue"}
      assert SandboxRemoval.find_ticket("run-pr-default-7-10-1") == %{repo_key: @repo, issue_id: "pr:default:7", identifier: "default #7", title: nil}
      for unknown <- ["default-none", "elsewhere-t32", "run-odd"], do: assert(SandboxRemoval.find_ticket(unknown) == nil)
    end
  end

  describe "Symphony's start" do
    test "checks each host's stored last report, in a task of its own, and passes over a host that never reported" do
      host = host!("linux")
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: _unreported}} = Infrastructure.enrol_host(token, %{name: "new-#{System.unique_integer([:positive])}", agent_version: "0.1.4"})
      open!("t13")
      dispatched!("t13", "t13-10-1", host)
      report!(host, sandboxes: ["default-t13"], runs: [gone("t13-10-1")])
      # It ended while Symphony was down: nothing of it was removed, and the stored report lists its sandbox.
      :ok = TicketSignals.record_phase(@repo, "t13", "Done")
      assert commands(host) == []

      # While the hosts can't be read it checks none.
      assert run_store_table_unreadable(:symphony_infrastructure_hosts, &SandboxRemoval.reconcile/0) == :ok
      assert commands(host) == []

      assert await_tasks(fn -> SandboxRemoval.start_reconcile() end) == :ok
      assert [{"run.stop", "t13-10-1"}, {"run.remove", "t13-10-1"}] = commands(host)
    end

    test "sends again a removal recorded before the restart that lost its command, from the stored report", %{saved_work_root: root} do
      host = host!("linux")
      ended!("t27")
      dispatched!("t27", "t27-10-1", host)
      report!(host, sandboxes: ["default-t27"], runs: [gone("t27-10-1")])
      assert [{"run.stop", "t27-10-1"}, {"run.remove", "t27-10-1"}] = commands(host)
      # Symphony restarted: the stream holds neither command, and the stored report is older than the removal.
      :ok = CommandStream.withdraw(host, "run.stop")
      :ok = CommandStream.withdraw(host, "run.remove")

      assert SandboxRemoval.reconcile() == :ok

      assert [{"run.stop", "t27-10-1"}, {"run.remove", "t27-10-1"}] = commands(host)
      assert length(TicketEvents.query("t27", types: ["run.removed"])) == 1

      # The saved work of an ended ticket whose trigger was missed, and that no host lists: forgotten. An open
      # ticket's, and a folder that is no repository's, stay.
      ended!("t28")
      open!("t29")
      saved!(root, "t28")
      saved!(root, "t29")
      File.mkdir_p!(Path.join(root, ".receiving"))

      assert SavedWork.list_tickets() |> Enum.sort() == [%{repo_key: @repo, issue_id: "t28"}, %{repo_key: @repo, issue_id: "t29"}]
      assert SandboxRemoval.reconcile() == :ok

      assert SavedWork.latest(@repo, "t28") == nil
      assert %{"run_id" => "t29-10-1"} = SavedWork.latest(@repo, "t29")
    end

    test "is one of the checks the orchestrator runs when it starts" do
      host = host!("linux")
      open!("t21")
      dispatched!("t21", "t21-10-1", host)
      report!(host, sandboxes: ["default-t21"], runs: [gone("t21-10-1")])
      :ok = TicketSignals.record_phase(@repo, "t21", "Done")
      # Another ticket's move to Done was cut by the stop before the tracker answered: it is settled at the start.
      mac = host!("macos")
      open!("t30")
      dispatched!("t30", "t30-10-1", mac)
      :ok = TicketSignals.record_phase_ahead(@repo, "t30", "Done")
      report!(mac, sandboxes: ["default-t30"], runs: [gone("t30-10-1")])
      assert commands(host) == []
      assert commands(mac) == []

      name = Module.concat(__MODULE__, :StartingOrchestrator)
      {:ok, pid} = await_tasks(fn -> Orchestrator.start_link(name: name) end)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      assert [{"run.stop", "t21-10-1"}, {"run.remove", "t21-10-1"}] = commands(host)
      assert %{phase: "Done", phase_unsettled: nil} = RunStore.get_ticket_state("t30")
      assert [{"run.stop", "t30-10-1"}, {"run.remove", "t30-10-1"}] = commands(mac)
    end
  end

  # What `start` answers, once every task it started in Symphony's task supervisor has ended.
  defp await_tasks(start) do
    before = Task.Supervisor.children(SymphonyElixir.TaskSupervisor)
    answer = start.()

    for pid <- Task.Supervisor.children(SymphonyElixir.TaskSupervisor) -- before do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 30_000
    end

    answer
  end

  defp not_removed(host_id) do
    for %{type: "infrastructure.sandbox_not_removed", payload: %{host_id: ^host_id}} = event <- Infrastructure.events(), do: event
  end

  # The host as given, stored in place of its record.
  defp store_host!(host) do
    {:ok, _host, []} =
      Store.write(fn ->
        with {:ok, stored} <- Store.update(Host, host.id, %{last_report: host.last_report}, DateTime.utc_now()), do: {:ok, stored, []}
      end)

    :ok
  end

  defp host!(host_kind) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "host-#{System.unique_integer([:positive])}", agent_version: "0.1.4"})
    report!(host.id, host_kind: host_kind)
    host.id
  end

  defp report!(host_id, facts) do
    kind = Keyword.get_lazy(facts, :host_kind, fn -> Enum.find(Infrastructure.list_hosts(), &(&1.id == host_id)).last_report["capacity"]["host_kind"] end)
    sandboxes = Keyword.get(facts, :sandboxes, [])
    capacity = %{host_kind: kind, slots_total: 2, slots_used: 0, sandboxes: sandboxes, places_by_runs: true}
    {:ok, _host} = Infrastructure.report_host(host_id, %{status: "live", services: %{}, machine: %{}, capacity: capacity, runs: Keyword.get(facts, :runs, [])})
  end

  defp gone(run_id), do: %{run_id: run_id, starting: false, runner_gone: true}

  # The commands that wait for the host's agent, in the order they were sent.
  defp commands(host_id) do
    {:ok, pending} = CommandStream.connect(host_id, nil)
    :ok = CommandStream.disconnect(host_id)
    for command <- pending, do: {command.type, command.run_id}
  end

  defp ack_all!(host_id) do
    {:ok, pending} = CommandStream.connect(host_id, nil)
    :ok = CommandStream.disconnect(host_id)
    for %{id: id} <- pending, do: {:ok, _command} = CommandStream.ack(host_id, id)
  end

  defp open!(issue_id), do: :ok = put_ticket_record(issue_id, @repo)

  defp ended!(issue_id) do
    open!(issue_id)
    :ok = TicketSignals.record_phase(@repo, issue_id, "Done")
  end

  defp dispatched!(issue_id, run_id, host_id) do
    {:ok, _event} = TicketEvents.record(repo_of(issue_id), issue_id, "run.dispatched", %{run_id: run_id, host_id: host_id, kind: "implementation"}, run_id: run_id)
  end

  defp finished!(issue_id, run_id) do
    {:ok, _event} = TicketEvents.record(repo_of(issue_id), issue_id, "run.finished", %{run_id: run_id, outcome: "passed"}, run_id: run_id)
  end

  defp session!(issue_id, run_id, session_id) do
    {:ok, _event} = TicketEvents.record(@repo, issue_id, "agent.event", %{run_id: run_id, kind: "session", data: %{"session_id" => session_id}}, run_id: run_id)
  end

  defp notes(issue_id), do: for(%{payload: %{text: text}} <- TicketEvents.query(issue_id, types: ["note"]), do: text)

  defp repo_of(_issue_id), do: @repo

  defp saved!(root, issue_id) do
    folder = Path.join([root, @repo, issue_id, "#{issue_id}-10-1"])
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "saved.json"), Jason.encode!(%{run_id: "#{issue_id}-10-1", host_kind: "linux", pieces: []}))
  end
end
