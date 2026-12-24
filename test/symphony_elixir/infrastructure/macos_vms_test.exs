defmodule SymphonyElixir.Infrastructure.MacosVmsTest do
  # The VMs a Mac makes on demand, as its agent reports them and a person deletes them
  # (SymphonyElixir.Infrastructure.MacosVms).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DirectorMoves, Infrastructure, Questions, TicketEvents}
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, Host, MacosVms, Runner, Store}
  alias SymphonyElixir.RemoteRuns.{Control, Placement, Places}

  @made_at "2026-12-24T02:49:10Z"
  @ticket_vm %{
    "name" => "symphony-ticket-default-t1",
    "kind" => "ticket",
    "key" => "default-t1",
    "state" => "on",
    "since" => "2026-12-24T02:51:02Z",
    "made_at" => @made_at,
    "cpu" => 6,
    "memory_mb" => 8192,
    "disk_gb" => 79
  }
  @job_vm %{"name" => "symphony-job-web", "kind" => "job", "key" => "web", "state" => "on", "since" => "2026-12-24T02:51:02Z", "made_at" => @made_at, "cpu" => 8, "memory_mb" => 6144}
  @image %{"reference" => "macos@sha256:71", "macos_version" => "26.2", "xcode_version" => "26.6", "disk_gb" => 77, "copy" => %{"state" => "ready"}}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    mac = Entity.new(Host, %{name: "example-mac", kind: "machine", agent_arch: "darwin-arm64", provider_account_id: "pac_owned", enrolled_at: @made_at}, DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, mac), []} end)
    :ok = put_ticket_record("t1", "default")
    :ok = RunStore.update_ticket_state("t1", %{issue_identifier: "SY-140", title: "The run queue"})
    report!(mac, %{"macos_vms" => [@job_vm, @ticket_vm], "macos_image" => @image})
    {:ok, []} = CommandStream.connect(mac.id, nil)
    %{mac: mac}
  end

  defp report!(mac, said) do
    capacity = %{"host_kind" => "macos", "slots_total" => 2, "slots_used" => 0, "sandboxes" => ["default-t1"], "places_by_runs" => true}
    {:ok, _} = Infrastructure.report_host(mac.id, Map.merge(%{"status" => "live", "machine" => %{"vcpu" => 12, "ram_gb" => 32}, "agent_arch" => "darwin-arm64", "capacity" => capacity}, said))
  end

  defp get(%{id: id}), do: Store.read(fn -> Store.get(Host, id) end)
  defp set!(mac, changes), do: {:ok, _, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, mac.id, changes, DateTime.utc_now()), do: {:ok, host, []}) end)
  defp view(mac, name), do: Enum.find(MacosVms.views(get(mac)), &(&1.name == name))
  defp dispatched!(mac, run_id), do: {:ok, _} = TicketEvents.record("default", "t1", "run.dispatched", %{run_id: run_id, host_id: mac.id, kind: "implementation"}, run_id: run_id)
  defp delete(mac, vm, confirmed \\ nil), do: DirectorMoves.delete_macos_vm(mac.id, vm["name"], by: "Tony", confirmed: confirmed || view(mac, vm["name"]).delete.digest)
  defp vms_events, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.macos_vms_changed"))

  defp commands do
    receive do
      {CommandStream, :command, command} -> [command | commands()]
    after
      30 -> []
    end
  end

  # What a VM's Delete is refused with, the same read as asked.
  defp refused(mac, vm) do
    assert %{refused: sentence, message: "", digest: ""} = view(mac, vm["name"]).delete
    assert {:error, {:delete_refused, ^sentence} = reason} = DirectorMoves.delete_macos_vm(mac.id, vm["name"], by: "Tony", confirmed: "")
    assert Infrastructure.refusal_message(reason) == sentence
    sentence
  end

  describe "what a Mac's agent reports" do
    test "is read with each VM's ticket or repository, ticket VMs first, and the image they are made from", %{mac: mac} do
      assert [ticket, job] = MacosVms.views(get(mac))
      assert %{kind: "ticket", state: "on", since: "2026-12-24T02:51:02Z", repository: "default"} = ticket
      assert %{cpu: 6, memory_mb: 8192, disk_gb: 79, failed: nil, deleting: nil} = ticket
      assert ticket.ticket == %{issue_id: "t1", identifier: "SY-140", title: "The run queue"}
      assert %{title: "Delete SY-140's VM on example-mac?", message: "What SY-140 did in it and never pushed is deleted with it.", refused: nil} = ticket.delete
      assert %{kind: "job", repository: "web", ticket: nil, disk_gb: nil} = job
      assert %{title: "Delete web's job VM on example-mac?", message: "", refused: nil} = job.delete
      assert %{"macos_version" => "26.2", "xcode_version" => "26.6", "copy" => %{"state" => "ready", "failed" => nil}} = MacosVms.image(get(mac))
    end

    test "that does not read is left out, and an agent from before it lists none", %{mac: mac} do
      odd = [Map.delete(@job_vm, "key"), %{@job_vm | "kind" => "host"}, %{@job_vm | "state" => "melted"}, "nonsense", Map.merge(@job_vm, %{"cpu" => "8", "memory_mb" => 0, "failed" => ""})]
      assert MacosVms.read_report(odd) == [Map.drop(@job_vm, ["cpu", "memory_mb"])]
      assert MacosVms.read_report("nonsense") == nil

      unread = [nil, %{}, %{@image | "reference" => ""}, %{@image | "copy" => %{"state" => "melted"}}]
      for image <- unread, do: assert(MacosVms.read_image(image) == nil)

      missing = %{"reference" => "macos@sha256:71", "disk_gb" => 0, "copy" => %{"state" => "failed", "failed" => "the disk is full"}}
      assert %{"macos_version" => nil, "disk_gb" => nil, "copy" => %{"state" => "failed", "failed" => "the disk is full"}} = MacosVms.read_image(missing)

      report!(mac, %{})
      assert {MacosVms.views(get(mac)), MacosVms.image(get(mac))} == {nil, nil}
      assert {:error, {:delete_refused, "The agent on example-mac is being updated: try again in a few minutes."}} = DirectorMoves.delete_macos_vm(mac.id, "symphony-job-web", by: "Tony")
    end

    test "is an event when a VM or the image changed, and not when a disk grew", %{mac: mac} do
      assert length(vms_events()) == 1
      report!(mac, %{"macos_vms" => [%{@job_vm | "state" => "on"} |> Map.put("disk_gb", 90), @ticket_vm], "macos_image" => @image})
      assert length(vms_events()) == 1
      report!(mac, %{"macos_vms" => [%{@job_vm | "state" => "off"}, @ticket_vm], "macos_image" => @image})
      assert length(vms_events()) == 2
      report!(mac, %{"macos_vms" => [%{@job_vm | "state" => "off"}, @ticket_vm], "macos_image" => %{@image | "copy" => %{"state" => "making"}}})
      assert length(vms_events()) == 3
    end
  end

  test "what ticket VMs are made with is said once the Mac's agent takes it, not while an earlier one runs", %{mac: mac} do
    assert Infrastructure.ticket_vm_settings(mac.id) == nil
    report!(mac, %{"deletes_vms" => true})
    assert Infrastructure.ticket_vm_settings(mac.id) == %{"cpu" => 6, "memory_mb" => 8192}
    set!(mac, %{ticket_vm: %{"cpu" => 4, "memory_mb" => 12_288}})
    assert Infrastructure.ticket_vm_settings(mac.id) == %{"cpu" => 4, "memory_mb" => 12_288}
    assert Infrastructure.ticket_vm_settings("hst_none") == nil
  end

  describe "a person's Delete of a ticket's VM" do
    test "takes the ticket's sandbox on that Mac alone, an open ticket's too, and the row says so until it is gone", %{mac: mac} do
      dispatched!(mac, "t1-10-1")
      assert {:error, {:delete_changed, %{digest: digest}}} = DirectorMoves.delete_macos_vm(mac.id, @ticket_vm["name"], by: "Tony", confirmed: "old")
      assert commands() == []
      assert {:ok, _} = delete(mac, @ticket_vm, digest)
      assert [%{type: "run.stop", run_id: "t1-10-1"}, %{type: "run.remove", run_id: "t1-10-1"}] = commands()
      assert [%{payload: %{reason: "vm_deleted"}}] = TicketEvents.query("t1", types: ["run.removed"])
      assert %{deleting: %{"by" => "Tony", "at" => _at}, failed: nil} = view(mac, @ticket_vm["name"])
      assert refused(mac, @ticket_vm) == "It is being deleted."

      titles = Enum.map(Infrastructure.events(), & &1.summary.title)
      for title <- ["The Director deleted a VM of a Mac", "Delete of a Mac's VM asked by you"], do: assert(title in titles)

      report!(mac, %{"macos_vms" => [@job_vm]})
      assert view(mac, @ticket_vm["name"]) == nil
      assert get(mac).macos_vm_deletes == nil
    end

    test "is refused while a run is in it, about to be, or paused on a question", %{mac: mac} do
      {:ok, host_id, _system} = Placement.pick_in_order(%{repo_key: "default", issue_id: "t1"}, [{:macos, %{}}], reserve_for: "t1-10-1")
      assert host_id == mac.id
      assert refused(mac, @ticket_vm) == "A run is about to start in it: delete it once the run ended."
      :ok = Places.release("t1-10-1")

      spec = %{run_id: "t1-10-1", host_id: mac.id, ticket: %{repo_key: "default", issue_id: "t1"}}
      :ok = RunStore.put_run_spec("t1-10-1", spec)
      assert refused(mac, @ticket_vm) == "A run of SY-140 is in it: delete it once the run ended."

      request = %{
        title: "Which queue?",
        question: "Which queue does the ticket mean?",
        why: "There are two queues and the ticket names neither.",
        if_unanswered: "The ticket waits.",
        recommendation_reason: "It is the one on Home.",
        options: [
          %{label: "Home's", effect: "The queue on Home changes.", recommended: true, tradeoffs: [%{kind: "cost", text: "The other stays."}]},
          %{label: "The ticket's", effect: "The queue on the ticket changes.", recommended: false, tradeoffs: [%{kind: "cost", text: "Home stays."}]}
        ]
      }

      {:ok, _question} = Questions.ask({:ticket, "default", "t1"}, request, asked_by: %{kind: :run, name: "The run", run_id: "t1-10-1"})
      assert refused(mac, @ticket_vm) == "SY-140 waits in it for an answer: delete it once it was answered and the run ended."

      unread = "Symphony could not read its runs, so it can't tell whether one is in it."
      assert run_specs_unreadable(fn -> refused(mac, @ticket_vm) end) == unread

      # Its run on another host is no run in it.
      :ok = RunStore.put_run_spec("t1-10-1", %{spec | host_id: "hst_other"})
      assert view(mac, @ticket_vm["name"]).delete.refused == nil
      assert commands() == []
    end

    test "is refused for a ticket Symphony does not know, for a VM the Mac did not report, and while the Mac is offline", %{mac: mac} do
      unknown = %{@ticket_vm | "name" => "symphony-ticket-other-9", "key" => "other-9"}
      report!(mac, %{"macos_vms" => [unknown, @job_vm]})
      assert refused(mac, unknown) == "Symphony has no record of the ticket it was made for, so it leaves it alone."
      assert %{ticket: nil, repository: nil, delete: %{title: "Delete other-9's VM on example-mac?"}} = view(mac, unknown["name"])

      assert {:error, {:unknown_vm, "symphony-host"} = reason} = DirectorMoves.delete_macos_vm(mac.id, "symphony-host", by: "Tony")
      assert Infrastructure.refusal_message(reason) == "This Mac has no such VM."
      assert {:error, {:unknown_host, "hst_none"}} = DirectorMoves.delete_macos_vm("hst_none", "symphony-host", by: "Tony")

      set!(mac, %{last_reported_at: "2026-12-01T00:00:00Z"})
      assert refused(mac, @job_vm) == "example-mac is offline: delete it once it reports."
    end

    test "of a pull request's run names the pull request, and is refused while that run is in it", %{mac: mac} do
      vm = %{@ticket_vm | "name" => "symphony-ticket-run-pr-default-7-10-1", "key" => "run-pr-default-7-10-1"}
      report!(mac, %{"macos_vms" => [vm]})
      assert %{ticket: %{identifier: "default #7", title: nil}, repository: "default", delete: %{refused: nil}} = view(mac, vm["name"])
      :ok = RunStore.put_run_spec("pr-default-7-10-1", %{run_id: "pr-default-7-10-1", host_id: mac.id, ticket: %{repo_key: "default", issue_id: "pr:default:7"}})
      assert refused(mac, vm) == "A run of default #7 is in it: delete it once the run ended."
    end

    test "that can't be asked of the Mac says why on the VM, and can be asked again", %{mac: mac} do
      # Nothing says which run its sandbox is of.
      assert {:ok, _} = delete(mac, @ticket_vm)
      assert %{failed: "Symphony could not ask the Mac for it: it knows no run that went into it.", delete: %{refused: nil}} = view(mac, @ticket_vm["name"])
      dispatched!(mac, "t1-10-1")
      assert {:ok, _} = delete(mac, @ticket_vm)
      assert %{failed: nil, deleting: %{"by" => "Tony"}} = view(mac, @ticket_vm["name"])
      assert [%{type: "run.stop"}, %{type: "run.remove"}] = commands()
    end
  end

  describe "a person's Delete of a job VM" do
    test "is asked of the Mac's agent, by the time the VM was made at, until the Mac has it no more", %{mac: mac} do
      mac_id = mac.id
      assert {:ok, %{id: ^mac_id}} = delete(mac, @job_vm)
      command = %{type: "job_vm.delete", host_id: mac.id, name: "symphony-job-web", repository: "web", made_at: @made_at}
      assert [sent] = commands()
      assert Map.delete(sent, :id) == command

      # Lost with a restart of Symphony or of the agent: asked again when the stream connects.
      {:ok, _} = CommandStream.ack(mac.id, sent.id)
      {:ok, _} = Control.connect(mac.id, nil)
      assert [%{type: "job_vm.delete", made_at: @made_at} = again] = commands()
      {:ok, _} = CommandStream.ack(mac.id, again.id)

      # A report that says nothing of its VMs settles nothing.
      report!(mac, %{})
      assert is_map_key(get(mac).macos_vm_deletes, "symphony-job-web")
      # The next job made one of the same name: it is another VM, which nobody asked to delete.
      report!(mac, %{"macos_vms" => [%{@job_vm | "made_at" => "2026-12-24T04:00:00Z"}]})
      assert get(mac).macos_vm_deletes == nil
      assert %{deleting: nil, delete: %{refused: nil}} = view(mac, "symphony-job-web")
      {:ok, _} = Control.connect(mac.id, nil)
      assert commands() == []
      assert MacosVms.resend_deletes("hst_none") == :ok
    end

    test "that the Mac declines says so on the VM in its words, and can be asked again", %{mac: mac} do
      {:ok, _} = delete(mac, @job_vm)
      [%{id: id}] = commands()
      {:ok, _} = Control.decline(mac.id, id, "A GitHub job runs in it, or is about to.")
      assert %{failed: "A GitHub job runs in it, or is about to.", delete: %{refused: nil}} = view(mac, @job_vm["name"])
      assert "A Mac's VM was not deleted" in Enum.map(Infrastructure.events(), & &1.summary.title)
      {:ok, _} = Control.connect(mac.id, nil)
      assert commands() == []
      assert {:ok, _} = delete(mac, @job_vm)
      assert [%{type: "job_vm.delete"}] = commands()

      # Declined once it is gone, there is nothing to say it of.
      report!(mac, %{"macos_vms" => []})
      before = length(vms_events())
      assert MacosVms.delete_declined(mac.id, @job_vm["name"], "late", DateTime.utc_now()) == :ok
      assert length(vms_events()) == before
    end

    test "of an agent's that names no time is still the one it reports", %{mac: mac} do
      older = Map.delete(@job_vm, "made_at")
      report!(mac, %{"macos_vms" => [older]})
      assert {:ok, _} = delete(mac, older)
      assert [%{type: "job_vm.delete", made_at: nil}] = commands()
      assert %{deleting: %{"by" => "Tony"}} = view(mac, older["name"])
    end

    test "is refused while a runner is in it, or can't be known not to be", %{mac: mac} do
      :ok = Runners.start(mac.id, %{key: "other", github: "acme/other"}, ["symphony-macos"], DateTime.utc_now())
      assert view(mac, @job_vm["name"]).delete.refused == nil
      :ok = Runners.start(mac.id, %{key: "web", github: "acme/web"}, ["symphony-macos"], DateTime.utc_now())
      _started = commands()
      assert refused(mac, @job_vm) == "A GitHub runner waits in it for its job: delete it once it ended."

      [runner] = Store.read(fn -> Enum.filter(Store.all(Runner), &(&1.repository_id == "web")) end)
      {:ok, _, []} = Store.write(fn -> with({:ok, row} <- Store.update(Runner, runner.id, %{took_job_at: @made_at}, DateTime.utc_now()), do: {:ok, row, []}) end)
      assert refused(mac, @job_vm) == "A GitHub job runs in it: delete it once the job ended."

      capture_log(fn -> send(self(), {:read, run_store_table_unreadable(Runner.table(), fn -> refused(mac, @job_vm) end)}) end)
      assert_received {:read, "Symphony could not read its GitHub runners, so it can't tell whether a job runs in it."}
      assert commands() == []
    end
  end
end
