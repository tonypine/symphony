defmodule SymphonyElixir.RemoteRuns.SavedWorkTest do
  # A ticket's work as Symphony keeps it (SymphonyElixir.RemoteRuns.SavedWork): pieces received with their
  # SHA-256, a save kept once its pieces bear it out, and put back by a run on a VM of the same system that
  # does not hold its sandbox.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Artifacts, Infrastructure, Paths, TicketEvents}
  alias SymphonyElixir.RemoteRuns.SavedWork

  @ticket %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "saved-work-#{System.unique_integer([:positive])}")
    Application.put_env(:symphony_elixir, :saved_work_root, root)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :saved_work_root)
      File.rm_rf(root)
      RunStore.clear()
    end)

    host = host!("linux-1", "linux", ["web-issue-2"])
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host, ticket: @ticket})
    %{root: root, host: host}
  end

  test "a piece is kept when its SHA-256 is the one sent, and a save once every piece it names is there", %{root: root, host: host} do
    assert :ok = put("run-1", "changes.patch", "diff\n")
    assert :ok = put("run-1", "session.jsonl", "{}\n")

    said = %{"branch" => "sy-1", "head" => "abc", "session_id" => "s-1", "pieces" => [piece("changes.patch", "diff\n"), piece("session.jsonl", "{}\n")]}
    assert :ok = SavedWork.keep("run-1", said)

    assert %{"run_id" => "run-1", "host_id" => ^host, "host_kind" => "linux", "branch" => "sy-1", "head" => "abc", "session_id" => "s-1", "pieces" => pieces} = SavedWork.latest("web", "issue-1")
    assert [%{"name" => "changes.patch", "bytes" => 5}, %{"name" => "session.jsonl", "bytes" => 3}] = pieces
    assert SavedWork.root() == root

    # The next run's save replaces it.
    :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: host, ticket: @ticket})
    assert :ok = SavedWork.keep("run-2", %{head: "def", pieces: []})
    assert %{"run_id" => "run-2", "host_kind" => "linux", "pieces" => []} = SavedWork.latest("web", "issue-1")
    refute File.exists?(Path.join([root, "web", "issue-1", "run-1"]))

    # A save from a host that is gone, or never said its system, could go back to no VM: it is refused, with why.
    :ok = RunStore.put_run_spec("run-3", %{run_id: "run-3", host_id: "gone", ticket: @ticket})
    assert SavedWork.keep("run-3", %{head: "ghi", pieces: []}) == {:error, "The host run run-3 was on is gone, or never said its system: its save could go back to no VM."}
    :ok = RunStore.put_run_spec("run-4", %{run_id: "run-4", ticket: @ticket})
    assert {:error, "The host run run-4 was on is gone" <> _rest} = SavedWork.keep("run-4", %{head: "ghi", pieces: []})

    # A host Symphony can't read is refused with the store's cause, never a crash.
    assert {:error, "Symphony could not read the host run run-2 was on: " <> _cause} =
             run_store_table_unreadable(Infrastructure.Host.table(), fn -> SavedWork.keep("run-2", %{head: "def", pieces: []}) end)

    assert %{"run_id" => "run-2"} = SavedWork.latest("web", "issue-1")
  end

  test "a piece or a save its pieces do not bear out is refused, with why" do
    file = received("tampered")
    assert SavedWork.put_piece("run-1", "changes.patch", file, String.duplicate("0", 64)) == {:error, :sha256_differs}
    refute File.exists?(file)
    assert SavedWork.put_piece("run-1", "../escape", received("x"), sha256("x")) == {:error, :unknown_piece}
    assert SavedWork.put_piece("run-none", "changes.patch", received("x"), sha256("x")) == {:error, :unknown_run}

    assert SavedWork.keep("run-none", %{}) == {:error, "Symphony has no ticket for run run-none."}
    assert SavedWork.keep("run-1", %{"pieces" => [%{"name" => "other"}]}) == {:error, ~s("other" is no piece of saved work.)}
    assert SavedWork.keep("run-1", %{"pieces" => [piece("changes.patch", "x")]}) == {:error, "changes.patch was never received."}

    :ok = put("run-1", "changes.patch", "diff\n")
    assert SavedWork.keep("run-1", %{"pieces" => [piece("changes.patch", "other")]}) == {:error, "changes.patch is not the piece the runner saved: its SHA-256 differs."}
    assert SavedWork.latest("web", "issue-1") == nil
  end

  test "a run on a VM of the same system that does not hold the ticket's sandbox puts its last save back", %{host: host} do
    :ok = put("run-1", "session.jsonl", "{}\n")
    :ok = SavedWork.keep("run-1", %{"head" => "abc", "session_id" => "s-1", "pieces" => [piece("session.jsonl", "{}\n")]})

    assert %{"run_id" => "run-1"} = SavedWork.for_run(@ticket, %{"sandboxes" => ["web-issue-2"]}, :linux, host)
    assert SavedWork.for_run(@ticket, %{"sandboxes" => ["web-issue-1"]}, :linux, host) == nil
    assert SavedWork.for_run(@ticket, %{"sandboxes" => []}, :macos, host) == nil
    # An agent that does not list its sandboxes: whether it holds the ticket's is not known.
    assert SavedWork.for_run(@ticket, %{}, :linux, host) == nil
    assert SavedWork.for_run(%{@ticket | issue_id: "issue-9"}, %{"sandboxes" => []}, :linux, host) == nil

    # The run that puts it back reads its pieces, and no other.
    saved = SavedWork.for_run(@ticket, Infrastructure.host_capacity(host), :linux, host)
    :ok = RunStore.put_run_spec("run-3", %{run_id: "run-3", ticket: @ticket, saved_work: saved})
    assert {:ok, path} = SavedWork.piece_path("run-3", "session.jsonl")
    assert File.read!(path) == "{}\n"
    assert SavedWork.piece_path("run-3", "changes.patch") == {:error, :none}
    assert SavedWork.piece_path("run-3", "other") == {:error, :unknown_piece}
    assert SavedWork.piece_path("run-1", "session.jsonl") == {:error, :none}
    assert SavedWork.piece_path("run-none", "session.jsonl") == {:error, :unknown_run}
  end

  test "a ticket that went from A to B and back to A goes on from B's save, over A's older sandbox", %{host: host_a} do
    host_b = host!("linux-2", "linux", ["web-issue-1"])
    :ok = RunStore.put_run_spec("run-b", %{run_id: "run-b", host_id: host_b, ticket: @ticket})
    :ok = put("run-b", "changes.patch", "diff\n")
    :ok = SavedWork.keep("run-b", %{"head" => "b", "pieces" => [piece("changes.patch", "diff\n")]})

    # A still lists the ticket's sandbox, from before the ticket went to B: B's save goes back over it.
    assert %{"run_id" => "run-b", "host_id" => ^host_b} = SavedWork.for_run(@ticket, %{"sandboxes" => ["web-issue-1"]}, :linux, host_a)
    # B's own sandbox holds that work already.
    assert SavedWork.for_run(@ticket, %{"sandboxes" => ["web-issue-1"]}, :linux, host_b) == nil
  end

  test "a save from before saves named their host is taken as the host's own sandbox's", %{root: root, host: host} do
    :ok = put("run-1", "changes.patch", "diff\n")
    :ok = SavedWork.keep("run-1", %{"head" => "abc", "pieces" => [piece("changes.patch", "diff\n")]})
    [manifest] = Path.wildcard(Path.join(root, "**/saved.json"))
    File.write!(manifest, manifest |> File.read!() |> Jason.decode!() |> Map.delete("host_id") |> Jason.encode!())

    assert SavedWork.for_run(@ticket, %{"sandboxes" => ["web-issue-1"]}, :linux, host) == nil
    assert %{"run_id" => "run-1"} = SavedWork.for_run(@ticket, %{"sandboxes" => []}, :linux, host)
  end

  test "a run's pieces together are kept up to the most, a piece sent again counting once" do
    Application.put_env(:symphony_elixir, :saved_work_max_bytes, 6)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_max_bytes) end)

    assert :ok = put("run-1", "changes.patch", "12345")
    assert :ok = put("run-1", "changes.patch", "123")
    file = received("1234")
    assert SavedWork.put_piece("run-1", "session.jsonl", file, sha256("1234")) == {:error, :save_too_large}
    refute File.exists?(file)
  end

  test "pieces of one run received at once are kept up to the most all the same" do
    Application.put_env(:symphony_elixir, :saved_work_max_bytes, 1_000_000)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_max_bytes) end)
    body = String.duplicate("x", 600_000)
    names = ~w(commits.bundle changes.patch untracked.tar session.jsonl memory.tar)
    files = Map.new(names, &{&1, received(body)})

    answers = names |> Task.async_stream(&SavedWork.put_piece("run-1", &1, files[&1], sha256(body)), max_concurrency: 5) |> Enum.map(fn {:ok, answer} -> answer end)

    assert Enum.count(answers, &(&1 == :ok)) == 1
    assert Enum.count(answers, &(&1 == {:error, :save_too_large})) == 4
  end

  test "pieces whose upload never ended are swept; one still being received stays", %{root: root} do
    cut_off = received("half")
    File.touch!(cut_off, System.os_time(:second) - 7_200)
    receiving = received("still coming")

    assert SavedWork.sweep_receiving() == :ok
    refute File.exists?(cut_off)
    assert File.exists?(receiving)

    # One that cannot be removed is logged, with why.
    File.touch!(receiving, System.os_time(:second) - 7_200)
    folder = Path.join(root, ".receiving")
    File.chmod!(folder, 0o500)
    on_exit(fn -> File.chmod(folder, 0o700) end)
    assert capture_log(fn -> assert SavedWork.sweep_receiving() == :ok end) =~ "Couldn't remove a piece of saved work never received whole at #{receiving}: permission denied"
    File.chmod!(folder, 0o700)

    # No folder: nothing to sweep.
    File.rm_rf!(root)
    assert SavedWork.sweep_receiving() == :ok
  end

  test "a ticket's saved work is forgotten, saying why when it cannot be", %{root: root} do
    :ok = put("run-1", "changes.patch", "diff\n")
    :ok = SavedWork.keep("run-1", %{"pieces" => [piece("changes.patch", "diff\n")]})

    File.chmod!(Path.join(root, "web"), 0o500)
    on_exit(fn -> File.chmod(Path.join(root, "web"), 0o700) end)
    assert {:error, message} = SavedWork.forget("web", "issue-1")
    assert message =~ "could not be removed: permission denied"
    File.chmod!(Path.join(root, "web"), 0o700)

    assert SavedWork.forget("web", "issue-1") == :ok
    assert SavedWork.latest("web", "issue-1") == nil
    assert SavedWork.forget("web", "issue-none") == :ok
  end

  test "the agent resumes its saved session, and starts a new one from the saved work and the record when there is none" do
    assert {:resume, "Its agent goes on in the session it had, from the saved session file."} =
             SavedWork.continuation(%{"session_id" => "s-1", "pieces" => [%{"name" => "session.jsonl"}]})

    assert {:new_session, "No session file was saved" <> _rest} = SavedWork.continuation(%{"session_id" => "s-1", "pieces" => []})
    assert {:new_session, "The run before it had no session" <> _rest} = SavedWork.continuation(%{"session_id" => nil, "pieces" => []})
  end

  describe "a session that is in the ticket's saved work only" do
    @session ~s({"type":"user","text":"token tok-123456"}\n)

    setup do
      File.rm_rf!(Paths.artifacts_dir())
      on_exit(fn -> File.rm_rf(Paths.artifacts_dir()) end)
    end

    defp session_reported!(run_id, session_id) do
      {:ok, _event} = TicketEvents.record("web", "issue-1", "agent.event", %{run_id: run_id, kind: "session", data: %{"session_id" => session_id}}, run_id: run_id)
    end

    defp ended!(run_id), do: {:ok, _event} = TicketEvents.record("web", "issue-1", "run.ended", %{run_id: run_id, exit: "ended"}, run_id: run_id)

    defp save!(run_id, session_id, contents) do
      :ok = put(run_id, "session.jsonl", contents)
      :ok = SavedWork.keep(run_id, %{"session_id" => session_id, "pieces" => [piece("session.jsonl", contents)]})
    end

    defp sessions_of(run_id) do
      [%{artifacts: artifacts}] = TicketEvents.query("issue-1", types: ["run.ended"], run_id: run_id, limit: :all)
      for id <- artifacts, {:ok, path} = Artifacts.path(id), do: File.read!(path)
    end

    defp notes, do: for(%{payload: %{text: text}} <- TicketEvents.query("issue-1", types: ["note"], limit: :all), do: text)

    test "is on its run's end, without the repository's secrets, before the saved work is forgotten" do
      {:ok, _id} = Infrastructure.put_secret("application_secret", "web/API_KEY", "tok-123456")
      session_reported!("run-1", "s-1")
      ended!("run-1")
      save!("run-1", "s-1", @session)

      assert SavedWork.forget("web", "issue-1") == :ok

      assert [kept] = sessions_of("run-1")
      assert Jason.decode!(kept) == %{"type" => "user", "text" => "token [redacted]"}
      assert SavedWork.list_tickets() == []
    end

    test "is on the ticket before the next run's save replaces it, whatever its runner said of the save", %{host: host} do
      # The runner was killed between its upload and its report: the save has no manifest.
      session_reported!("run-1", "s-1")
      ended!("run-1")
      :ok = put("run-1", "session.jsonl", ~s({"n":1}\n))

      :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: host, ticket: @ticket})
      assert SavedWork.keep("run-2", %{"pieces" => []}) == :ok

      assert sessions_of("run-1") == [~s({"n":1}\n)]
    end

    test "stays while it can't be put on the ticket, as no save to put back, and goes there at the next try", %{root: root, host: host} do
      session_reported!("run-1", "s-1")
      ended!("run-1")
      save!("run-1", "s-1", ~s({"n":1}\n))
      :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: host, ticket: @ticket})
      secrets_unreadable = &run_store_table_unreadable(Infrastructure.Secret.table(), &1)

      log = capture_log(fn -> assert secrets_unreadable.(fn -> SavedWork.keep("run-2", %{"pieces" => []}) end) == :ok end)
      assert log =~ "An older save of the ticket stays issue_id=issue-1 run_id=run-1: the agent's session run run-1 saved is not on the ticket yet"
      assert File.exists?(Path.join([root, "web", "issue-1", "run-1", "session.jsonl"]))
      assert %{"run_id" => "run-2"} = SavedWork.latest("web", "issue-1")

      capture_log(fn -> assert {:error, "the agent's session run run-1 saved" <> _why} = secrets_unreadable.(fn -> SavedWork.forget("web", "issue-1") end) end)
      assert sessions_of("run-1") == []

      assert SavedWork.forget("web", "issue-1") == :ok
      assert sessions_of("run-1") == [~s({"n":1}\n)]
    end

    test "that the ticket's ledger refuses is not removed, and the log says why" do
      save!("run-1", "s-1", ~s({"n":1}\n))
      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)
      log = capture_log(fn -> assert {:error, "the agent's session run run-1 saved" <> _why} = SavedWork.forget("web", "issue-1") end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)

      assert log =~ "The agent.event of an agent's session was not recorded on issue_id=issue-1"
      assert %{"run_id" => "run-1"} = SavedWork.latest("web", "issue-1")
    end

    test "that no run reported is the saving run's, and a file that holds no session is named on the ticket", %{host: host} do
      save!("run-1", "s-1", ~s({"n":1}\n))
      assert SavedWork.file_session("web", "issue-1", "run-1") == :ok
      assert [%{payload: %{data: %{"session_id" => "s-1", "run_ids" => ["run-1"], "part" => 1, "parts" => 1}}, artifacts: [_id]}] = TicketEvents.query("issue-1", types: ["agent.event"], limit: :all)
      # Kept once.
      assert SavedWork.file_session("web", "issue-1", "run-1") == :ok
      assert length(TicketEvents.query("issue-1", types: ["agent.event"], limit: :all)) == 1

      :ok = RunStore.put_run_spec("run-2", %{run_id: "run-2", host_id: host, session: %{resume_id: "s-2"}, ticket: @ticket})
      :ok = put("run-2", "session.jsonl", "no session\n")
      assert SavedWork.file_session("web", "issue-1", "run-2") == :ok
      assert notes() == ["The agent's session s-2 could not be kept: the file run run-2 saved of it holds no session."]
    end

    test "is left alone when its runner sent it, and goes on the ticket when its runner sent a part of it only" do
      session_reported!("run-1", "s-1")
      ended!("run-1")
      save!("run-1", "s-1", ~s({"n":1}\n))
      sent = %{run_id: "run-1", kind: "transcript", data: %{"session_id" => "s-1", "run_ids" => ["run-1"], "part" => 1, "parts" => 2}}
      {:ok, _event} = TicketEvents.record("web", "issue-1", "agent.event", sent, run_id: "run-1")

      assert SavedWork.file_session("web", "issue-1", "run-1") == :ok
      assert sessions_of("run-1") == [~s({"n":1}\n)]
    end
  end

  defp put(run_id, name, body), do: SavedWork.put_piece(run_id, name, received(body), sha256(body))

  defp received(body) do
    file = SavedWork.receiving_file()
    File.write!(file, body)
    file
  end

  defp piece(name, body), do: %{"name" => name, "sha256" => sha256(body)}

  defp sha256(body), do: :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

  defp host!(name, host_kind, sandboxes) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: name, agent_version: "0.1.4"})
    capacity = %{host_kind: host_kind, slots_total: 2, slots_used: 0, sandboxes: sandboxes}
    {:ok, _host} = Infrastructure.report_host(host.id, %{status: "live", services: %{}, machine: %{}, capacity: capacity})
    host.id
  end
end
