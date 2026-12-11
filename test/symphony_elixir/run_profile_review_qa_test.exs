defmodule SymphonyElixir.RunProfileReviewQaTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TestSupport.ReviewTrace

  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.{ReviewAgent, RunKind}

  defp symphony(sections) do
    Map.merge(
      %{
        "issues" => %{"provider" => "memory"},
        "execution" => %{
          "harnesses" => %{"claude" => %{"command" => "claude --dangerously-skip-permissions", "small_model" => %{"anthropic" => "claude-haiku-4-5"}}}
        },
        "runs" => %{"default" => %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-opus-5-5"}},
        "repositories" => [%{"key" => "app", "workflow" => "WORKFLOW.md", "route" => %{"team" => "Test"}}]
      },
      sections
    )
  end

  defp error!(sections) do
    assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(symphony(sections))
    message
  end

  test "the retired auto_review android block is refused until the migration removes it" do
    assert error!(%{"auto_review" => %{"android" => %{"avd" => "Pixel_3a_API_34"}}}) =~ "auto_review.android"
  end

  test "RunKind.label/1 reads profiles and run records" do
    assert RunKind.label(%{kind: :qa, model: "m", effort: nil}) == "qa · m · default"
    assert RunKind.label(%{run_kind: "landing", model: nil, effort: "low"}) == "landing · default · low"
    assert RunKind.label(%{status: "success"}) == nil
    assert RunKind.label(nil) == nil
  end

  describe "argv" do
    setup do
      test_root = Path.join(System.tmp_dir!(), "symphony-review-qa-profile-#{System.unique_integer([:positive])}")
      workspace_root = Path.join(test_root, "workspaces")
      fake_claude = Path.join(test_root, "fake-claude")
      argv_trace = Path.join(test_root, "argv.trace")
      File.mkdir_p!(workspace_root)
      on_exit(fn -> File.rm_rf(test_root) end)

      %{test_root: test_root, workspace_root: workspace_root, fake_claude: fake_claude, argv_trace: argv_trace}
    end

    # A Claude stand-in that records its argv and answers with `answer` as the turn result.
    defp write_fake_claude!(ctx, answer) do
      assistant = Jason.encode!(%{type: "assistant", message: %{content: [%{type: "text", text: answer}]}})

      result =
        Jason.encode!(%{type: "result", subtype: "success", is_error: false, num_turns: 1, session_id: "sess-profile"})

      File.write!(ctx.fake_claude, """
      #!/bin/sh
      cat > /dev/null
      printf '%s\\n' "$*" >> "#{ctx.argv_trace}"
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-profile","cwd":"/tmp","tools":[]}'
      printf '%s\\n' '#{assistant}'
      printf '%s\\n' '#{result}'
      exit 0
      """)

      File.chmod!(ctx.fake_claude, 0o755)
    end

    defp write_workflow!(ctx, overrides) do
      write_workflow_file!(
        Workflow.workflow_file_path(),
        Keyword.merge(
          [
            workspace_root: ctx.workspace_root,
            agent_kind: "claude",
            agent_command: ctx.fake_claude,
            review_agent: %{enabled: true, kind: "claude", command: ctx.fake_claude},
            auto_review: %{"runtime" => "claude", "command" => ctx.fake_claude}
          ],
          overrides
        )
      )
    end

    defp argv!(ctx) do
      [line] = ctx.argv_trace |> File.read!() |> String.split("\n", trim: true)
      File.rm!(ctx.argv_trace)
      line
    end

    defp review!(ctx) do
      assert {:ok, %{verdict: :approve}} = evaluate!(ctx)
      argv!(ctx)
    end

    defp evaluate!(ctx) do
      repo = Path.join(ctx.workspace_root, "MT-REVIEW")
      File.mkdir_p!(repo)

      for args <- [
            ["init", "-q", "-b", "main"],
            ["config", "user.email", "t@example.test"],
            ["config", "user.name", "T"],
            ["commit", "-q", "--allow-empty", "-m", "base"],
            ["update-ref", "refs/remotes/origin/main", "HEAD"],
            ["commit", "-q", "--allow-empty", "-m", "change"]
          ] do
        {_output, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
      end

      issue = %Issue{
        id: "issue-review",
        identifier: "MT-REVIEW",
        title: "Review",
        description: "Review it",
        state: "Code Review"
      }

      ReviewAgent.evaluate(issue, repo, Config.settings!(), base_branch: "main")
    end

    test "the reviewer argv carries its own model and effort", ctx do
      write_fake_claude!(ctx, ~s({"verdict":"approve","trace":#{ReviewTrace.json()},"findings":[]}))

      write_workflow!(ctx,
        agent_model: "claude-sonnet-5-5",
        agent_effort: "medium",
        agent_run_profiles: %{"code_review" => %{"effort" => "xhigh"}, "qa" => %{"model" => "claude-haiku-4-5"}},
        review_agent: %{enabled: true, kind: "claude", command: ctx.fake_claude, model: "claude-opus-5-5"},
        auto_review: %{"runtime" => "claude", "command" => ctx.fake_claude, "effort" => "low"}
      )

      assert review!(ctx) =~ ~r/--print --model claude-opus-5-5 --effort xhigh$/
    end

    test "with no entry of its own the reviewer argv carries default's model and no effort", ctx do
      write_fake_claude!(ctx, ~s({"verdict":"approve","trace":#{ReviewTrace.json()},"findings":[]}))
      write_workflow!(ctx, [])

      argv = review!(ctx)
      assert argv =~ ~r/--print --model claude-test$/
      refute argv =~ "--effort"
    end

    test "a follow-up turn goes on with the reviewer's conversation", ctx do
      write_fake_claude!(ctx, "It looks fine.")
      write_workflow!(ctx, [])

      assert {:error, {:review_agent_inconclusive, _malformed}} = evaluate!(ctx)
      assert [first, second] = ctx.argv_trace |> File.read!() |> String.split("\n", trim: true)
      refute first =~ "--resume"
      assert second =~ "--resume sess-profile"
    end

    test "the reviewer uses the profile resolved at dispatch when one is passed", ctx do
      write_fake_claude!(ctx, ~s({"verdict":"approve","trace":#{ReviewTrace.json()},"findings":[]}))
      write_workflow!(ctx, agent_effort: "low")

      repo = Path.join(ctx.workspace_root, "MT-DISPATCH")
      File.mkdir_p!(repo)

      for args <- [
            ["init", "-q", "-b", "main"],
            ["-c", "user.email=t@e.t", "-c", "user.name=T", "commit", "-q", "--allow-empty", "-m", "a"],
            ["update-ref", "refs/remotes/origin/main", "HEAD"]
          ] do
        {_output, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
      end

      issue = %Issue{
        id: "issue-dispatch",
        identifier: "MT-DISPATCH",
        title: "Review",
        description: "Review it",
        state: "In Progress"
      }

      profile = %{kind: :code_review, model: "claude-opus-5-5", effort: nil}

      assert {:ok, %{verdict: :approve}} =
               ReviewAgent.evaluate(issue, repo, Config.settings!(), base_branch: "main", reviewer_run_profile: profile)

      assert argv!(ctx) =~ ~r/--print --model claude-opus-5-5$/
    end
  end
end
