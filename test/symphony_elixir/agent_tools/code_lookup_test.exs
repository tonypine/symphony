defmodule SymphonyElixir.AgentTools.CodeLookupTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.CodeLookup
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{TicketEvents, TicketPullRequest}

  @repo_key "default"
  @issue_id "issue-code-lookup"
  @git_env [{"GIT_AUTHOR_NAME", "t"}, {"GIT_AUTHOR_EMAIL", "t@t"}, {"GIT_COMMITTER_NAME", "t"}, {"GIT_COMMITTER_EMAIL", "t@t"}]

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "code-lookup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    origin = Path.join(root, "origin.git")
    source = Path.join(root, "source")
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["init", "-q", "-b", "main", source])
    git!(source, ["remote", "add", "origin", origin])

    write!(source, "lib/queue.ex", "defmodule Queue do\n  # no job queue here\n  def push(item), do: item\nend\n")
    write!(source, "lib/ledger.ex", Enum.map_join(1..200, "\n", &"line #{&1}") <> "\n")
    write!(source, "README.md", "# app\n" <> String.duplicate("x", 400) <> "\n")
    File.write!(Path.join(source, "logo.png"), <<137, 80, 78, 71, 0, 1, 2>>)
    write!(source, "notes/a:b.md", "queue: none\n")
    git!(source, ["add", "."])
    git!(source, ["commit", "-q", "-m", "base"])
    git!(source, ["push", "-q", "-u", "origin", "main"])

    write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: source, workspace_strategy: "worktree")
    :ok = put_ticket_record(@issue_id, @repo_key)

    %{source: source}
  end

  defp write!(dir, path, text) do
    File.mkdir_p!(Path.dirname(Path.join(dir, path)))
    File.write!(Path.join(dir, path), text)
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
    output
  end

  defp session(extra \\ []) do
    [issue_id: @issue_id, run_id: "conductor-1", run_kind: "conductor", tool_scope: :conductor, workspace: System.tmp_dir!()]
    |> Keyword.merge(extra)
  end

  defp call(tool, args, opts \\ session()) do
    response = DynamicTool.execute(tool, args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  defp looked(run_id \\ "conductor-1") do
    @issue_id |> TicketEvents.query(types: ["code.looked"], limit: :all) |> Enum.filter(&(&1.run_id == run_id))
  end

  describe "the tools" do
    test "a Conductor turn has them beside its read tools, and no verdict; no other scope does" do
      names = Enum.map(DynamicTool.tool_specs(:conductor), & &1["name"])
      assert "code_search" in names and "code_read" in names
      assert "ticket_events" in names and "github_get_pull_request" in names
      refute "review_verdict" in names

      for scope <- [nil, :read_only, :qa] do
        refute "code_search" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"]), inspect(scope)
      end
    end

    test "another scope is refused, and a Conductor turn is refused a tool outside its scope" do
      assert {false, %{"error" => %{"code" => "tool_scope_rejected", "message" => message}}} =
               call("code_search", %{"pattern" => "Queue"}, session(tool_scope: :read_only))

      assert message =~ "the Conductor's look at the code"

      assert {false, %{"error" => %{"code" => "tool_scope_rejected", "scope" => "conductor"}}} =
               call("linear_update_state", %{"state_name_or_id" => "Done"}, session())

      assert looked() == []
    end

    test "each takes only its own arguments" do
      assert CodeLookup.tool_arguments() == %{"code_search" => ["pattern", "path"], "code_read" => ["path", "from_line", "to_line"]}
      assert {false, %{"error" => %{"code" => "unexpected_arguments", "arguments" => ["pattern"]}}} = call("code_read", %{"path" => "README.md", "pattern" => "x"})
    end

    test "each names the lookup limit in its description" do
      for spec <- CodeLookup.tool_specs(), do: assert(spec["description"] =~ "one of the 5 code lookups of this turn")
    end
  end

  describe "code_search" do
    test "finds the matching lines at the base branch and records the lookup" do
      assert {true, result} = call("code_search", %{"pattern" => "job queue|def push", "path" => "lib"})

      assert result["ref"] == "origin/main"
      assert result["lookups_left"] == 4
      assert result["matches"] == [%{"file" => "lib/queue.ex", "line" => 2, "text" => "  # no job queue here"}, %{"file" => "lib/queue.ex", "line" => 3, "text" => "  def push(item), do: item"}]

      assert [%{payload: payload, id: id}] = looked()
      assert result["recorded"] == id
      assert payload == %{tool: "code_search", pattern: "job queue|def push", path: "lib", found: 2, ref: "origin/main"}
    end

    test "reads the ticket's branch while its pull request is open", %{source: source} do
      git!(source, ["checkout", "-q", "-b", "tp-1-work"])
      write!(source, "lib/jobs.ex", "defmodule Jobs do\nend\n")
      git!(source, ["add", "."])
      git!(source, ["commit", "-q", "-m", "work"])
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: "https://github.com/o/r/pull/1", branch: "tp-1-work"})

      assert {true, %{"ref" => "tp-1-work", "matches" => [%{"file" => "lib/jobs.ex"}]}} = call("code_search", %{"pattern" => "Jobs"})

      TicketPullRequest.mark_finished(@repo_key, "https://github.com/o/r/pull/1", "merged")
      assert {true, %{"ref" => "origin/main", "matches" => []}} = call("code_search", %{"pattern" => "Jobs"})
    end

    test "reads a file whose name holds a colon" do
      assert {true, %{"matches" => [%{"file" => "notes/a:b.md", "line" => 1, "text" => "queue: none"}]}} = call("code_search", %{"pattern" => "none"})
    end

    test "says how many more matches there are, and cuts a long line" do
      assert {true, result} = call("code_search", %{"pattern" => "^line"})
      assert length(result["matches"]) == 30
      assert result["more_matches"] == "and 170 more: narrow the pattern or the path"

      assert {true, %{"matches" => [%{"text" => text}]}} = call("code_search", %{"pattern" => "xxxx"})
      assert String.length(text) == 301 and String.ends_with?(text, "…")
    end

    test "a pattern git can't read is refused with git's words" do
      assert {false, %{"error" => %{"reason" => "bad_pattern", "message" => message}}} = call("code_search", %{"pattern" => "("})
      assert message =~ "git could not search for this pattern"
      assert looked() == []
    end

    test "a bad argument is refused before any read, and records nothing" do
      bad = [%{"pattern" => ""}, %{"pattern" => String.duplicate("a", 201)}, %{"pattern" => "a", "path" => "../etc"}]
      bad = bad ++ [%{"pattern" => "a", "path" => ":(top)"}, %{"pattern" => "a", "path" => 1}]

      for args <- bad do
        assert {false, %{"error" => %{"reason" => reason}}} = call("code_search", args)
        assert reason in ["invalid_pattern", "invalid_path"], inspect(args)
      end

      assert looked() == []
    end
  end

  describe "code_read" do
    test "reads numbered lines, at most 150, and says what is left" do
      assert {true, result} = call("code_read", %{"path" => "lib/ledger.ex", "from_line" => 10})

      assert %{"kind" => "file", "total_lines" => 200, "from_line" => 10, "to_line" => 159, "ref" => "origin/main", "lookups_left" => 4} = result
      assert hd(result["lines"]) == "10: line 10"
      assert length(result["lines"]) == 150
      assert result["more"] == "Lines 160 to 200 are left: read them in another lookup."

      assert {true, %{"lines" => ["3: line 3", "4: line 4"]} = short} = call("code_read", %{"path" => "./lib/ledger.ex", "from_line" => 3, "to_line" => 4})
      refute Map.has_key?(short, "more")

      assert [%{payload: %{tool: "code_read", path: "lib/ledger.ex", from_line: 10, to_line: 159, found: 150}}, second] = looked()
      assert %{from_line: 3, to_line: 4, found: 2} = second.payload
    end

    test "lists a folder, and the root with no path" do
      assert {true, %{"kind" => "folder", "entries" => ["ledger.ex", "queue.ex"]}} = call("code_read", %{"path" => "lib/"})
      assert {true, %{"kind" => "folder", "entries" => entries}} = call("code_read", %{"path" => ""})
      assert entries == ["README.md", "lib", "logo.png", "notes"]
      assert {true, %{"kind" => "folder"}} = call("code_read", %{})
    end

    test "a missing path, a binary file and lines past the end each count as a lookup" do
      assert {true, %{"found" => false, "message" => "No file or folder `lib/none.ex` at origin/main."}} = call("code_read", %{"path" => "lib/none.ex"})
      assert {true, %{"binary" => true, "lines" => []}} = call("code_read", %{"path" => "logo.png"})
      assert {true, %{"lines" => [], "total_lines" => 4} = past} = call("code_read", %{"path" => "lib/queue.ex", "from_line" => 9})
      refute Map.has_key?(past, "from_line")

      assert length(looked()) == 3
    end

    test "bad line numbers are refused" do
      for args <- [%{"path" => "a", "from_line" => 0}, %{"path" => "a", "from_line" => "1"}, %{"path" => "a", "from_line" => 5, "to_line" => 4}] do
        assert {false, %{"error" => %{"reason" => "invalid_lines"}}} = call("code_read", args), inspect(args)
      end
    end
  end

  test "a turn makes at most 5 lookups, counted from the record; another turn's do not count" do
    {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "code.looked", %{tool: "code_read", ref: "origin/main", found: 1}, actor: {:agent, "conductor-0", "conductor"})

    for left <- 4..0//-1, do: assert({true, %{"lookups_left" => ^left}} = call("code_read", %{"path" => "README.md"}))

    assert {false, %{"error" => %{"reason" => "limit_reached", "message" => message}}} = call("code_search", %{"pattern" => "x"})
    assert message == "This turn already made its 5 code lookups. Answer from what you have, and say what you could not check."
    assert length(looked()) == 5
  end

  test "a repository with no git source, or none of the refs, is refused", %{source: source} do
    git!(source, ["update-ref", "-d", "refs/remotes/origin/main"])
    assert {false, %{"error" => %{"reason" => "no_ref", "message" => "None of origin/main is in Symphony's copy of the repository."}}} = call("code_search", %{"pattern" => "x"})

    write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: Path.join(source, "missing"))
    assert {false, %{"error" => %{"reason" => "no_repository"}}} = call("code_read", %{"path" => "README.md"})

    write_workflow_file!(Workflow.workflow_file_path())
    assert {false, %{"error" => %{"reason" => "no_repository"}}} = call("code_read", %{"path" => "README.md"})
    assert looked() == []
  end

  test "a session whose ticket has no record is refused" do
    assert {false, %{"error" => %{"reason" => "no_repo"}}} = call("code_search", %{"pattern" => "x"}, session(issue_id: "issue-unknown"))
  end

  test "a lookup the store refuses to record still answers" do
    assert {true, result} = call("code_read", %{"path" => "README.md"}, session(run_kind: "implementation"))
    refute Map.has_key?(result, "recorded")
    assert looked() == []
  end
end
