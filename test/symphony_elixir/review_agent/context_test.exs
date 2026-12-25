defmodule SymphonyElixir.ReviewAgent.ContextTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.ReviewAgent.Context
  alias SymphonyElixir.TicketEvents

  setup do
    :ok = RunStore.clear()
    :ok
  end

  describe "build/5" do
    test "names every changed file with its stat and the command that reads the diff, and carries no line of it" do
      repo = changed_repo!("feature.txt", Enum.map_join(1..180, "\n", &"line #{&1}"))
      File.write!(Path.join(repo, "feature_test.txt"), "covers the feature\n")
      git!(repo, ["add", "feature_test.txt"])
      git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD~1"])
      File.write!(Path.join(repo, "mix.lock"), "locked\n")
      git!(repo, ["add", "mix.lock"])
      git!(repo, ["commit", "-m", "chore: lock"])

      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))

      assert source.changed_paths == ["feature.txt", "feature_test.txt", "mix.lock"]
      [sections, _rest] = String.split(source.rendered, "\n\nAdjacent source/test context:", parts: 2)

      assert sections == """
             The diff is not in this prompt. Read all of it with this command, from the repository's root:
             git diff origin/main..HEAD
             One file of it: git diff origin/main..HEAD -- <path>
             Base commit: origin/main

             Commit subjects and bodies:
             feat: change feature.txt
             \x1e
             chore: lock
             \x1e

             Changed file inventory:
             status\tpath\tstat\tclassification
             A\tfeature.txt\t+180 -0\tsource
             A\tfeature_test.txt\t+1 -0\tsource
             A\tmix.lock\t+1 -0\tlock\
             """

      # The diff stays on the source, for the checks Symphony makes itself.
      assert %{patch: patch} = hd(source.changed_file_inventory)
      assert patch =~ "+line 180"
    end

    test "names the same-name tests the change does not touch, by path" do
      repo = changed_repo!("lib/feature.ex", "one\n")

      for path <- ["test/feature_test.exs", "test/other_test.exs"] do
        File.mkdir_p!(Path.join(repo, "test"))
        File.write!(Path.join(repo, path), "a line of #{path}\n")
        git!(repo, ["add", path])
      end

      git!(repo, ["commit", "-m", "test: cover"])
      git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
      File.write!(Path.join(repo, "lib/feature.ex"), "two\n")
      git!(repo, ["commit", "-am", "fix: feature"])

      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))
      assert source.context_pack.adjacent_context.same_name_tests == ["test/feature_test.exs"]
      assert source.rendered =~ "Same-name tests this change does not touch:\ntest/feature_test.exs\n\nCall-site lookup:\n(none)"
    end

    test "takes the validation evidence from the evidence, test runs, steps, notes and proved checks on the ticket's record" do
      repo = changed_repo!("feature.txt", "ok\n")
      agent = {:agent, "run-ctx", "implementation"}
      head = "0123456789abcdef0123456789abcdef01234567"

      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "step.completed", %{step_id: "code", title: "Write the code", mode: "delegated", outcome: "passed"}, actor: agent, head_sha: head)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "tests.ran", %{passed: 12, failed: 0, skipped: 1}, actor: agent, head_sha: head)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "tests.ran", %{passed: 3, failed: 1}, actor: agent)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "tests.ran", %{passed: 0, failed: 1, command_errors: ["exunit: the tests did not run (exit status 1)", "boom"]}, actor: agent)

      {:ok, _} =
        TicketEvents.record("ctx-repo", "issue-context", "tests.ran", %{passed: 2, failed: 0, coverage_gap: ["App 50.00%", "1 module below 100%"], failed_then_skipped: ["test/a_test.exs: adds"]},
          actor: agent
        )

      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "evidence", %{caption: "The page renders.", proof: %{step: 2, test: "page_test.exs"}}, actor: agent, head_sha: head)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "evidence", %{caption: "A screenshot."}, actor: agent)

      {:ok, _} =
        TicketEvents.record("ctx-repo", "issue-context", "step.completed", %{step_id: "tests", title: "Run the tests", mode: "delegated", outcome: "skipped", reason: "No tests changed."},
          actor: agent
        )

      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "note", %{text: "Kept the old read for the registry."}, actor: agent)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "note", %{text: "Main fails a flaky test.", tag: "base_fault"}, actor: agent, head_sha: head)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "check.proved", %{check_id: "c1", by: "test", test: "page_test.exs"}, actor: agent, head_sha: head)
      {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "check.proved", %{check_id: "c2", by: "qa"}, actor: agent)

      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))

      assert source.rendered =~ "Validation evidence (the ticket's record: evidence, test runs, steps, notes and proved checks, oldest first):"
      assert source.rendered =~ "<ticket_validation_evidence>"
      assert source.rendered =~ "- Step Write the code: passed [head 01234567]"
      assert source.rendered =~ "- Tests ran: 12 passed, 0 failed, 1 skipped [head 01234567]"
      assert source.rendered =~ "- Tests ran: 3 passed, 1 failed\n"
      assert source.rendered =~ "- Tests ran: 0 passed, 1 failed. A test command did not pass: exunit: the tests did not run (exit status 1)\n"
      assert source.rendered =~ "- Tests ran: 2 passed, 0 failed. The coverage check of what changed failed: 1 module below 100%. Failed earlier in the round and skipped now: test/a_test.exs: adds\n"
      assert source.rendered =~ "- Evidence: The page renders. (proves step 2 with page_test.exs) [head 01234567]"
      assert source.rendered =~ "- Evidence: A screenshot.\n"
      assert source.rendered =~ "- Step Run the tests: skipped (No tests changed.)"
      assert source.rendered =~ "- Note: Kept the old read for the registry.\n"
      assert source.rendered =~ "- Note (base_fault): Main fails a flaky test. [head 01234567]"
      assert source.rendered =~ "- Check c1 proved by test: page_test.exs [head 01234567]"
      assert source.rendered =~ "- Check c2 proved by qa\n"
      assert length(source.context_pack.validation_evidence.items) == 12
    end

    test "cuts the oldest evidence, never the newest, and gives a broken command one line" do
      repo = changed_repo!("feature.txt", "ok\n")
      record = fn payload -> {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "tests.ran", payload, actor: {:agent, "run-ctx", "implementation"}) end
      errors = ["exunit: the tests did not run (exit status 1)" | List.duplicate(String.duplicate("<", 490), 19)]
      for _run <- 1..5, do: record.(%{passed: 0, failed: 1, command_errors: errors})

      record.(%{passed: 2, failed: 0, skipped: 1, failed_then_skipped: ["test/a_test.exs: adds"]})
      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))
      assert length(source.context_pack.validation_evidence.items) == 6
      refute source.rendered =~ "&lt;&lt;"
      refute source.rendered =~ "older left out"

      # Long ones, each longer still as the prompt writes it, fill the block.
      note = fn number -> "#{number} " <> String.duplicate("<", 990) end
      for number <- 1..12, do: {:ok, _} = TicketEvents.record("ctx-repo", "issue-context", "note", %{text: note.(number)}, actor: {:agent, "run-ctx", "implementation"})
      record.(%{passed: 2, failed: 0, skipped: 1, failed_then_skipped: ["test/z_test.exs: last"]})

      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))
      assert source.rendered =~ "- Tests ran: 2 passed, 0 failed, 1 skipped. Failed earlier in the round and skipped now: test/z_test.exs: last\n"
      assert source.rendered =~ "- Note: 12 &lt;"
      refute source.rendered =~ "- Note: 1 &lt;"
      refute source.rendered =~ "test/a_test.exs: adds"
      shown = length(source.context_pack.validation_evidence.items)
      assert shown in 4..6
      assert source.rendered =~ "(#{19 - shown} older left out)\n"
    end

    test "says which proofs no longer count, since their check is open again" do
      repo = changed_repo!("feature.txt", "ok\n")
      check = %{id: "c1", kind: "outcome", statement: "The page renders.", type: "test", proof: "test"}
      size = %{tokens: 1, runs: 1}
      plan = %{reason: "Groomed.", by: "grooming", shape: "single", layers: [], summary: "s", text: "t", checks: [check], size: size}
      {:ok, _} = SymphonyElixir.TicketPlan.write("ctx-repo", "issue-context", plan)
      {:ok, _} = SymphonyElixir.TicketChecks.prove("ctx-repo", "issue-context", %{check_id: "c1", by: "test", test: "page_test.exs"})

      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))
      assert source.rendered =~ "- Check c1 proved by test: page_test.exs\n"

      walked = Map.merge(check, %{type: "qa_step", proof: "qa", action: "Open it", expect: "The page"})
      {:ok, _} = SymphonyElixir.TicketPlan.write("ctx-repo", "issue-context", %{plan | checks: [walked]}, change_outcomes: true)
      assert {:ok, source} = Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))
      assert source.rendered =~ "- Check c1 proved by test: page_test.exs (no longer counts: the check is open again)\n"
    end

    test "says no validation evidence is recorded when the ticket's record holds none" do
      repo = changed_repo!("feature.txt", "ok\n")

      assert {:ok, source} = Context.build(%{issue() | id: nil}, repo, "origin/main..HEAD", [], git_fun(repo))

      assert source.rendered =~ "Validation evidence (the ticket's record):\n(none recorded)"
      assert length(source.context_pack.validation_evidence.items) == 0
    end

    test "propagates git_fun errors" do
      failing_git = fn _args -> {:error, :boom} end

      assert {:error, :boom} =
               Context.build(issue(), "/tmp/anywhere", "origin/main..HEAD", [], failing_git)
    end

    test "returns the cited range from every evidence source without shelling out again" do
      repo = changed_repo!("feature.txt", "quoted context line\n")

      assert {:ok, source} =
               Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))

      assert {:ok, %{path: "feature.txt", cited: cited, lines: lines}} =
               Context.grounding_evidence(source, " feature.txt ", {1, 1})

      assert [%{line_range: {1, 1}, text: "quoted context line", source: :diff}, %{source: :file} | _adjacent] = cited
      assert {1, "quoted context line"} in lines

      assert {:error, {:file_not_in_review_context, "missing.txt"}} =
               Context.grounding_evidence(source, "missing.txt", {1, 1})

      assert {:error, {:file_not_in_review_context, "missing.txt"}} =
               Context.grounding_evidence(Map.delete(source, :head_file), "missing.txt", {1, 1})

      too_large = Map.put(source, :head_file, fn _path -> {:ok, String.duplicate("x", 200_001)} end)
      assert {:error, {:file_not_in_review_context, "big.txt"}} = Context.grounding_evidence(too_large, "big.txt", {1, 1})

      assert {:error, :absolute_file_not_allowed} = Context.grounding_evidence(source, "/etc/passwd", {1, 1})
      assert {:error, :invalid_file} = Context.grounding_evidence(source, " ", {1, 1})
      assert {:error, :invalid_line_range} = Context.grounding_evidence(source, "feature.txt", {2, 1})
    end

    test "returns full changed file evidence when a line range extends beyond the diff hunk" do
      original = numbered_lines(1..100)
      modified = numbered_lines(1..49) <> "changed line 50\n" <> numbered_lines(51..100)
      repo = changed_existing_repo!("feature.txt", original, modified)

      assert {:ok, source} =
               Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))

      assert {:ok, %{cited: [%{line_range: {10, 90}, source: :file, text: text}], lines: lines}} =
               Context.grounding_evidence(source, "feature.txt", {10, 90})

      assert text =~ "line 10"
      assert text =~ "changed line 50"
      assert text =~ "line 90"
      assert length(lines) == 101
    end

    test "returns no evidence for a changed path with no diff, file or window lines" do
      assert {:ok, %{path: "notes.txt", cited: [], lines: []}} =
               Context.grounding_evidence(%{changed_paths: ["notes.txt"]}, "notes.txt", {1, 1})
    end

    test "merges diff and adjacent window lines when the full file is not available" do
      original = numbered_lines(1..100)
      modified = numbered_lines(1..49) <> "changed line 50\n" <> numbered_lines(51..100)
      repo = changed_existing_repo!("feature.txt", original, modified)

      assert {:ok, source} =
               Context.build(issue(), repo, "origin/main..HEAD", [], git_fun(repo))

      source = Map.put(source, :file_contents, %{})

      assert {:ok, %{cited: [%{source: :diff}, %{source: :adjacent_context}], lines: lines}} =
               Context.grounding_evidence(source, "feature.txt", {50, 50})

      numbers = Enum.map(lines, &elem(&1, 0))
      assert {50, "changed line 50"} in lines
      assert Enum.min(numbers) == 44
      assert Enum.max(numbers) == 57

      assert {:ok, %{cited: [], lines: ^lines}} = Context.grounding_evidence(source, "feature.txt", {90, 95})
    end
  end

  defp issue do
    %Issue{
      id: "issue-context",
      identifier: "MT-CTX",
      title: "Add a context test",
      description: """
      ## Problem

      Cover the renamed module.

      ## Acceptance criteria

      - Build a structured source pack.
      """
    }
  end

  defp git_fun(repo) do
    fn args ->
      case System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) do
        {output, 0} -> {:ok, output}
        {output, status} -> {:error, {:git_failed, status, output}}
      end
    end
  end

  defp changed_repo!(path, contents) do
    repo =
      Path.join(
        System.tmp_dir!(),
        "symphony-review-agent-context-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(repo)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(repo) end)

    init_repo!(repo)

    full_path = Path.join(repo, path)
    File.mkdir_p!(Path.dirname(full_path))
    File.write!(full_path, contents)
    git!(repo, ["add", path])
    git!(repo, ["commit", "-m", "feat: change #{path}"])

    repo
  end

  defp changed_existing_repo!(path, original, modified) do
    repo =
      Path.join(
        System.tmp_dir!(),
        "symphony-review-agent-context-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(repo)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(repo) end)

    init_repo!(repo)

    full_path = Path.join(repo, path)
    File.mkdir_p!(Path.dirname(full_path))
    File.write!(full_path, original)
    git!(repo, ["add", path])
    git!(repo, ["commit", "-m", "feat: add #{path}"])
    git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])

    File.write!(full_path, modified)
    git!(repo, ["add", path])
    git!(repo, ["commit", "-m", "fix: update #{path}"])

    repo
  end

  defp numbered_lines(range), do: Enum.map_join(range, "", &"line #{&1}\n")

  defp init_repo!(repo) do
    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.name", "Test User"])
    git!(repo, ["config", "user.email", "test@example.com"])
    File.write!(Path.join(repo, "README.md"), "# test\n")
    git!(repo, ["add", "README.md"])
    git!(repo, ["commit", "-m", "initial"])
    git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
  end

  defp git!(repo, args) do
    case System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> flunk("git #{Enum.join(args, " ")} failed (#{status}): #{output}")
    end
  end
end
