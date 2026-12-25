defmodule SymphonyElixir.PathUnlockTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AgentSandboxConfig, Decisions, PathUnlock, Questions}
  alias SymphonyElixir.ClaudeCode.AppServer, as: ClaudeAppServer
  alias SymphonyElixir.Config.Schema.Execution.NetworkAccess
  alias SymphonyElixir.HumanActions.PlainWords

  @path "config/settings_ui_exempt.yml"
  @grant "Unlock config/settings_ui_exempt.yml for TP-760 so the run can drop the human_actions.label exemption."

  @request %{
    title: "Change the agents' shared guides",
    question: "May TP-760 change the agents' shared guides?",
    why: "The guide lives there.",
    if_unanswered: "TP-760 waits.",
    recommendation_reason: "It is what the ticket needs.",
    options: [
      %{label: "Allow this ticket to change the agents' shared guides", effect: "the next run changes them", recommended: true, unlocks: [".agents/skills"]},
      %{label: "Keep them as they are", effect: "nothing changes"}
    ]
  }

  setup do
    :ok = RunStore.clear()
  end

  describe "grants/1" do
    test "reads a grant from a recorded decision, and from a ruling the poll read before it is recorded" do
      issue = issue("TP-760", [entry("comment-1", "Teach Symphony to unlock the list."), entry("ruling-c2", @grant)])

      assert [%{id: "ruling-c2:" <> @path, decision: "D2", path: @path, answer: @grant}] = PathUnlock.grants(issue)

      ruling = Decisions.entry("ruling-c3", ~D[2026-10-14], nil, nil, "Unlock `WORKFLOW.md` for tp-760 too.")
      issue = %{issue | rulings: [ruling, entry("ruling-c2", @grant)]}

      assert [%{decision: "D2", path: @path}, %{id: "ruling-c3:WORKFLOW.md", decision: "ruling", path: "WORKFLOW.md"}] =
               PathUnlock.grants(issue)
    end

    test "ignores Linear's escapes, backticks and links around the path" do
      for text <- [
            "Unlock `config/settings\\_ui\\_exempt.yml` for TP-760.",
            "unlock ./config/settings_ui_exempt.yml for TP-760",
            "Unlock **[config/settings_ui_exempt.yml](<https://example.com/x>)** for TP-760"
          ] do
        assert PathUnlock.granted_paths(text, "TP-760") == [@path], text
      end
    end

    test "a decision cannot unlock a path outside the agent-protected list" do
      for text <- [
            "Unlock lib/symphony_elixir/agent_sandbox_config.ex for TP-760",
            "Unlock .git for TP-760",
            "Unlock ~/.zshrc for TP-760",
            "Unlock config for TP-760",
            "Unlock ../config/settings_ui_exempt.yml for TP-760"
          ] do
        assert PathUnlock.granted_paths(text, "TP-760") == [], text
        refute PathUnlock.grant_text?(text), text
        assert PathUnlock.grants(issue("TP-760", [entry("ruling-c1", text)])) == []
      end

      # Even a list handed straight to the sandbox can only lift workspace-protected paths.
      assert AgentSandboxConfig.unlocked_entries([".git", "~/.zshrc", "lib/app.ex", nil, " ./#{@path} "]) == ["./#{@path}"]
      assert "./.git" in AgentSandboxConfig.deny_write_paths([".git", "~/.zshrc"])
      assert "~/.zshrc" in AgentSandboxConfig.deny_write_paths([".git", "~/.zshrc"])
      assert AgentSandboxConfig.unlocked_entries(:nonsense) == []
    end

    test "a grant on an alias of a protected folder is a grant on the real folder, lifted under every name" do
      names = [".agents/skills", ".claude/skills", ".codex/skills"]

      assert PathUnlock.granted_paths("Unlock `.claude/skills` for TP-760.", "TP-760") == [".agents/skills"]
      assert PathUnlock.protected(["./.codex/skills", ".claude/skills", ".agents/skills"]) == [".agents/skills"]
      assert PathUnlock.unprotected([".codex/skills", ".claude/skills/linear/SKILL.md"]) == [".claude/skills/linear/SKILL.md"]
      assert PathUnlock.describe(".claude/skills") == PathUnlock.describe(".agents/skills")

      for name <- names do
        assert Enum.sort(AgentSandboxConfig.unlocked_entries([name])) == Enum.sort(Enum.map(names, &("./" <> &1))), name
        protected = AgentSandboxConfig.workspace_protected_paths([name])
        assert protected -- names == protected, name
      end

      # An ungranted ticket keeps every name denied.
      assert Enum.all?(names, &(&1 in AgentSandboxConfig.workspace_protected_paths([@path])))
    end

    test "real_path/1 names an alias, and a path under one, by the real folder" do
      assert AgentSandboxConfig.aliases() == %{".agents/skills" => [".claude/skills", ".codex/skills"]}
      assert AgentSandboxConfig.aliases(".agents/skills") == [".claude/skills", ".codex/skills"]
      assert AgentSandboxConfig.aliases("WORKFLOW.md") == []
      assert AgentSandboxConfig.real_path(" ./.claude/skills ") == ".agents/skills"
      assert AgentSandboxConfig.real_path(".codex/skills/linear/SKILL.md") == ".agents/skills/linear/SKILL.md"
      assert AgentSandboxConfig.real_path(".claude/skillset") == ".claude/skillset"
      assert AgentSandboxConfig.real_path("WORKFLOW.md") == "WORKFLOW.md"
    end

    test "a grant on an alias stops protecting the files the folder's links point at" do
      workspace = Path.join(System.tmp_dir!(), "path-unlock-aliases-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(workspace) end)
      File.mkdir_p!(Path.join(workspace, "priv/skills/linear"))
      File.mkdir_p!(Path.join(workspace, ".agents/skills"))
      File.ln_s!("../../priv/skills/linear", Path.join(workspace, ".agents/skills/linear"))

      for agent <- [".claude", ".codex"] do
        File.mkdir_p!(Path.join(workspace, agent))
        File.ln_s!("../.agents/skills", Path.join(workspace, agent <> "/skills"))
      end

      assert "priv/skills/linear" in AgentSandboxConfig.workspace_link_targets(workspace)

      for name <- [".agents/skills", ".claude/skills", ".codex/skills"] do
        assert AgentSandboxConfig.workspace_link_targets(workspace, [name]) == [], name
      end
    end

    test "a grant names its own ticket: a decision copied onto another ticket unlocks nothing there" do
      assert PathUnlock.grants(issue("TP-761", [entry("ruling-c1", @grant)])) == []
      assert PathUnlock.granted_paths(@grant, "TP-761") == []
      assert PathUnlock.granted_paths(nil, "TP-760") == []
      assert PathUnlock.grants(%{id: issue("TP-760", [entry("ruling-c1", @grant)]).id}) == []
    end

    test "grant_text?/1 tells a grant apart from a mention of the path" do
      assert PathUnlock.grant_text?(@grant)
      refute PathUnlock.grant_text?("Only a person edits config/settings_ui_exempt.yml.")
      refute PathUnlock.grant_text?(nil)
    end
  end

  describe "grants by option" do
    test "an option with unlocks picked from the Inbox grants its paths for that ticket, so the next run may write them" do
      request = %{options: [%{label: "Allow this ticket to change the workflow settings file", unlocks: ["WORKFLOW.md"]}, %{label: "Keep it as it is"}]}
      unlocks = PathUnlock.picked_paths(request, ["Allow this ticket to change the workflow settings file"])
      picked = Decisions.entry("comment-1", ~D[2026-10-20], "Change the workflow settings", "Allow it?", "Allow this ticket to change the workflow settings file", unlocks)
      issue = issue("TP-760", [picked])

      assert [%{id: "comment-1:WORKFLOW.md", decision: "D1", path: "WORKFLOW.md"}] = PathUnlock.grants(issue)
      assert PathUnlock.grants(%{issue | identifier: "TP-761"}) == PathUnlock.grants(issue)

      granted = PathUnlock.claim(issue, "repo-a", run_id: "run-1")
      assert PathUnlock.paths(granted) == ["WORKFLOW.md"]
      refute "./WORKFLOW.md" in AgentSandboxConfig.deny_write_paths(PathUnlock.paths(granted))
    end

    test "an answered Question grants its picked option's paths with no Decisions section, labelled by the stored decision" do
      ticket = {:ticket, "repo-a", "issue-TP-760"}
      {:ok, question} = Questions.ask(ticket, @request, request: true)
      {:ok, _answered} = Questions.answer(ticket, question.id, "Allow this ticket to change the agents' shared guides")
      issue = issue("TP-760", "No decisions yet.")

      assert [%{id: id, decision: "question", path: ".agents/skills", answer: "Allow this ticket to change the agents' shared guides"}] = PathUnlock.grants(issue)
      assert id == question.id <> ":.agents/skills"

      # The decision recorded under the request comment the Question's row names labels the grant.
      entry = Decisions.entry("comment-7", ~D[2026-11-03], "Guides", "May it?", "Allow this ticket to change the agents' shared guides", [".agents/skills"])
      :ok = RunStore.update_ticket_state(issue.id, %{decisions: [entry], projected: %{comments: %{question.id => %{comment: "comment-7"}}}})

      assert [%{decision: "D1", path: ".agents/skills"}] = PathUnlock.grants(issue)
      assert PathUnlock.prompt_section(PathUnlock.grants(issue), nil) =~ "by decision D1"

      # Another ticket's runs stay locked.
      assert PathUnlock.grants(issue("TP-761", "No decisions yet.")) == []
    end

    test "a Question answered with no option, or one that unlocks nothing, grants nothing" do
      ticket = {:ticket, "repo-a", "issue-TP-760"}
      {:ok, kept} = Questions.ask(ticket, @request, request: true)
      {:ok, _answered} = Questions.answer(ticket, kept.id, "Keep them as they are")
      {:ok, free} = Questions.ask(ticket, %{@request | title: "Another"}, request: true)
      {:ok, _answered} = Questions.answer(ticket, free.id, "Do something else entirely")

      assert PathUnlock.grants(issue("TP-760", "No decisions yet.")) == []
      assert PathUnlock.grants(%{identifier: "TP-760", description: "No id."}) == []
    end

    test "prompt_section/1 names a Question's grant as a person's answer" do
      assert PathUnlock.prompt_section([%{id: "q:WORKFLOW.md", decision: "question", path: "WORKFLOW.md", answer: "Allow it"}], nil) =~
               "- `WORKFLOW.md`, by a person's answer to a question on this ticket"
    end

    test "only the protected paths a recorded option names count" do
      picked = Map.put(Decisions.entry("comment-1", ~D[2026-10-20], "t", "q", "Allow it"), :unlocks, ["lib/app.ex", ".git", "WORKFLOW.md"])
      assert [%{path: "WORKFLOW.md"}] = PathUnlock.grants(issue("TP-760", [picked]))
    end

    test "picked_paths/2 reads the one option an answer picks, by label or by number alone" do
      request = %{
        options: ["**Allow the change** (recommended): TP-7 may change it", "**Drop the change in Rework**: the ticket moves to Rework"],
        unlocks: [["WORKFLOW.md", "lib/app.ex"], []]
      }

      for answer <- ["Allow the change", "**allow the change**, thanks", "1", "Option 1", "#1.", "1. Allow?\n   **Decision:** Allow the change"] do
        assert PathUnlock.picked_paths(request, [answer]) == ["WORKFLOW.md"], answer
      end

      for answer <- ["Drop the change in Rework", "2", "3", "0", "Don't allow the change", "no, never allow the change", "Something else", nil] do
        assert PathUnlock.picked_paths(request, [answer]) == [], inspect(answer)
      end

      # An answer that picks both options, or answers that disagree, pick none.
      assert PathUnlock.picked_paths(request, ["Allow the change or drop the change in Rework"]) == []
      assert PathUnlock.picked_paths(request, ["Allow the change", "2"]) == []
      assert PathUnlock.picked_paths(%{options: [%{label: "Allow", unlocks: ["WORKFLOW.md"]}, 42]}, ["allow"]) == ["WORKFLOW.md"]
    end

    test "grant_text?/1 also catches the hidden line that carries an option's paths" do
      assert PathUnlock.grant_text?("<!-- symphony:unlocks option=1 WORKFLOW.md -->")
      assert PathUnlock.grant_text?("text\n  <!--symphony:UNLOCKS WORKFLOW.md -->")
      refute PathUnlock.grant_text?("<!-- symphony:decision:c1 -->")
    end

    test "protected/1 and unprotected/1 split paths by the protected list" do
      assert PathUnlock.protected(["./WORKFLOW.md", " .agents/skills ", "lib/app.ex", "WORKFLOW.md", 3]) == ["WORKFLOW.md", ".agents/skills"]
      assert PathUnlock.protected(nil) == []
      assert PathUnlock.unprotected(["./WORKFLOW.md", "lib/app.ex", ".git", "~/.zshrc"]) == ["lib/app.ex", ".git", "~/.zshrc"]
    end

    test "a grant may name one CI workflow, which unlocks that file and not the rest of .github" do
      assert PathUnlock.granted_paths("Unlock `.github/workflows/backend-ci.yml` for TP-1432.", "TP-1432") == [".github/workflows/backend-ci.yml"]
      assert PathUnlock.granted_paths("Unlock .github/../WORKFLOW.md for TP-1432", "TP-1432") == []

      assert PathUnlock.protected([".github/workflows/backend-ci.yml", ".github", ".github/workflows/*.yml"]) == [".github/workflows/backend-ci.yml", ".github"]
      assert PathUnlock.unprotected([".github/workflows/backend-ci.yml", ".github/../lib/app.ex"]) == [".github/../lib/app.ex"]

      description = PathUnlock.describe(".github/workflows/backend-ci.yml")
      assert description == "a CI workflow or GitHub setting, which decides what merges and how the app is built"
      assert PlainWords.tokens(description) == []
    end

    test "every protected path has a plain description, which names no file" do
      for path <- AgentSandboxConfig.workspace_protected_paths() do
        description = PathUnlock.describe(path)
        refute description == PathUnlock.describe("lib/unknown.ex"), path
        assert PlainWords.tokens(description) == [], description
      end

      assert PathUnlock.describe("lib/unknown.ex") == "a file agents may change only with your permission"
      assert PathUnlock.describe_all(["WORKFLOW.md"]) == "the workflow settings file, which runs commands on your Mac"

      assert PathUnlock.describe_all([".agents/skills", "mise.toml", ".agents/skills", "symphony.yml"]) ==
               "the agents' shared guides, also linked from the Claude and Codex agents' folders; the tool versions file, which picks the language versions the repo builds with and the repo's Symphony settings"
    end
  end

  describe "claim/3" do
    test "a ticket with a recorded unlock decision builds sandbox settings without that path, and another ticket's still deny it" do
      granted = PathUnlock.claim(issue("TP-760", [entry("ruling-c1", @grant)]), "repo-a", run_id: "run-1")
      other = PathUnlock.claim(issue("TP-761", [entry("ruling-c1", @grant)]), "repo-a", run_id: "run-2")

      assert PathUnlock.paths(granted) == [@path]
      assert other == []

      refute denied?(PathUnlock.paths(granted))
      assert denied?(PathUnlock.paths(other))
    end

    test "the unlock is the ticket's: every later run keeps it, and the record names the run that first used it" do
      issue = issue("TP-760", [entry("ruling-c1", @grant)])

      assert [%{path: @path}] = PathUnlock.claim(issue, "repo-a", run_id: "run-1")
      assert [%{path: @path}] = PathUnlock.claim(issue, "repo-a", run_id: "run-2")
      assert %{path_unlocks: [%{id: "ruling-c1:" <> @path, run_id: "run-1"}]} = RunStore.get_ticket_state(issue.id)
    end

    test "a ticket without a grant costs no store call, and a store that can't record the claim unlocks nothing" do
      defmodule FailingStore do
        def claim_path_unlocks(_repo_key, _issue_id, _ids, _run_id), do: {:error, :store_down}
      end

      assert PathUnlock.claim(issue("TP-760", "No decisions."), "repo-a", run_store: FailingStore) == []

      log =
        capture_log(fn ->
          assert PathUnlock.claim(issue("TP-760", [entry("ruling-c1", @grant)]), "repo-a", run_store: FailingStore) == []
        end)

      assert log =~ "Failed to claim path unlocks; the run keeps every protection issue_identifier=TP-760 reason=:store_down"
    end
  end

  test "facts/1 keeps apart the paths still protected and the ones the ticket's grants lift" do
    none = PathUnlock.facts(issue("TP-761", "No decisions yet."))
    assert none == %{paths: AgentSandboxConfig.workspace_protected_paths(), unlocked: []}

    granted = PathUnlock.facts(issue("TP-760", [entry("c1", "Unlock WORKFLOW.md for TP-760"), entry("c2", "Unlock .github/workflows/ci.yml for TP-760")]))
    assert granted.unlocked == ["WORKFLOW.md", ".github/workflows/ci.yml"]
    # One file of .github is lifted, and the rest of the folder stays protected.
    assert granted.paths == none.paths -- ["WORKFLOW.md"]
  end

  test "protected_section/1 names every protected path and the tool that asks for one, as the harness calls it" do
    section = PathUnlock.protected_section("claude")
    for path <- AgentSandboxConfig.workspace_protected_paths(), do: assert(section =~ "`#{path}`")
    assert section =~ "ask before you edit: `mcp__symphony__linear_request_human_action` with an option whose `unlocks` names the path"
    assert PathUnlock.protected_section("codex") =~ "you edit: `linear_request_human_action` with"
  end

  test "prompt_section/1 names each unlocked path and the decision, with the decision's words as untrusted text" do
    assert PathUnlock.prompt_section([], nil) == nil
    assert PathUnlock.prompt_section([], "claude") == nil

    grant = %{id: "q:WORKFLOW.md", decision: "question", path: "WORKFLOW.md", answer: "Allow it"}
    assert PathUnlock.prompt_section([grant], "claude") =~ "and `mcp__symphony__github_sync_base` and `mcp__symphony__github_push_branch` accept this branch's change to them"
    assert PathUnlock.prompt_section([grant], "codex") =~ "and `github_sync_base` and `github_push_branch` accept this branch's change to them"

    section =
      PathUnlock.prompt_section(
        [
          %{id: "a", decision: "D2", path: @path, answer: @grant},
          %{id: "b", decision: "ruling", path: "WORKFLOW.md", answer: @grant},
          %{id: "c", decision: "D3", path: ".agents/skills", answer: @grant}
        ],
        nil
      )

    assert section =~ "Protected paths unlocked for this run:"
    assert section =~ "- `#{@path}`, by decision D2"
    assert section =~ "- `WORKFLOW.md`, by a ruling in a comment"
    assert section =~ "- `.agents/skills` (also `.claude/skills` and `.codex/skills`), by decision D3"
    assert section =~ "<linear_issue_decisions>"
    assert length(String.split(section, @grant)) == 2
  end

  # Whether every runtime's sandbox still denies writing `@path` with `unlocked` lifted.
  defp denied?(unlocked) do
    claude = ClaudeAppServer.build_claude_settings(%NetworkAccess{mode: "block"}, [], [], [], unlocked_paths: unlocked)
    {:ok, srt} = AgentSandboxConfig.srt_settings("block", [], [], [], unlocked_paths: unlocked)
    codex = AgentSandboxConfig.codex_config_overrides("block", [], [], [], workspace: "/work/TP-760", unlocked_paths: unlocked)
    legacy_codex = AgentSandboxConfig.codex_config_overrides("block", [], [], [], unlocked_paths: unlocked)

    checks = [
      "./#{@path}" in get_in(claude, ["sandbox", "filesystem", "denyWrite"]),
      "Edit(./#{@path})" in get_in(claude, ["permissions", "deny"]),
      "./#{@path}" in get_in(srt, ["filesystem", "denyWrite"]),
      Enum.any?(codex, &String.contains?(&1, ~s("/work/TP-760/#{@path}"="read"))),
      Enum.any?(legacy_codex, &String.contains?(&1, ~s("#{@path}"="read")))
    ]

    assert Enum.uniq(checks) in [[true], [false]], "runtimes disagree: #{inspect(checks)}"
    hd(checks)
  end

  # The ticket, with `decisions` recorded in its store record when it has any.
  defp issue(identifier, decisions) do
    issue = %Issue{id: "issue-#{identifier}", identifier: identifier, title: "Remove the label", state: "Rework", description: "## Why\n\nDrop the setting."}
    if is_list(decisions), do: {:ok, _recorded} = RunStore.record_ticket_decisions("repo-a", issue.id, decisions)
    issue
  end

  defp entry(key, answer), do: Decisions.entry(key, ~D[2026-10-14], nil, "Ruling given in a comment.", answer)
end
