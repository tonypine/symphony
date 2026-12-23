defmodule SymphonyElixir.Playbook.AssemblyTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Playbook
  alias SymphonyElixir.Playbook.Assembly

  defp files(files), do: fn _dir -> {:ok, files} end

  defp expand!(body, settings, read_instructions, aggregate \\ Playbook.aggregate()) do
    assert {:ok, lines} = Assembly.expand(String.split(body, "\n"), settings, read_instructions, aggregate)
    Enum.join(lines, "\n")
  end

  test "a body without the playbook line is left as it is, without reading instruction files" do
    body = "Intro\n\n{% render \"status_map\" %}"
    reader = fn _dir -> flunk("read instruction files without a playbook line") end

    assert expand!(body, %{}, reader) == body
  end

  test "the playbook line becomes the sections that read no ticket by number, the ticket marker, then the ones that read the ticket" do
    files = [
      {"121-priority.md", "## Priority\n\nBody.\n"},
      {"005-intro.md", "\nYou are working on `{{ issue.identifier }}`\n"},
      {"041-hygiene.md", "## Hygiene\n\n{% if run.step_runner %}Leave the checks.{% endif %} An issue. A pr."},
      {"093-conflict.md", "{% if pr_conflict %}Resolve it.{% endif %}"},
      {"010-after-continuation.md", "Same slot as a partial: after it."},
      {"README.md", "Not an instruction file."},
      {"notes.txt", "Neither."}
    ]

    expanded = expand!("Before\n  {% render \"playbook\" %}  \nAfter", %{"lockfile" => "mix.lock"}, files(files))

    assert expanded ==
             Enum.join(
               [
                 ~s(Before\nSame slot as a partial: after it.),
                 ~s({% render "default_posture" %}),
                 ~s({% render "scoped_tools" %}),
                 "## Hygiene\n\n{% if run.step_runner %}Leave the checks.{% endif %} An issue. A pr.",
                 ~s({% render "status_map" %}),
                 ~s({% render "pr_feedback_sweep" %}),
                 ~s({% render "ci_triage" %}),
                 ~s({% render "escape_hatches" %}),
                 ~s({% render "review_brief" %}),
                 ~s({% render "completion_bar" %}),
                 ~s({% render "guardrails" %}),
                 ~s({% render "out_of_scope_backlog" %}),
                 "## Priority\n\nBody.",
                 ~s({% render "dependency_guardrail", lockfile: "mix.lock" %}),
                 ~s({% render "ci_conventions" %}),
                 "{{ ticket_marker }}",
                 "You are working on `{{ issue.identifier }}`",
                 ~s({% render "continuation_context", attempt: attempt %}),
                 ~s({% render "issue_context", issue: issue %}),
                 ~s({%- render "ticket_types", issue: issue %}),
                 "{% if pr_conflict %}Resolve it.{% endif %}\nAfter"
               ],
               "\n\n"
             )
  end

  test "a playbook whose sections all read the ticket, or none of them, is one text with no marker" do
    no_partials = %{"partials" => Map.new(Playbook.aggregate(), fn {name, _slot} -> {name, false} end)}

    assert expand!(~s({% render "playbook" %}), no_partials, files([{"010-rules.md", "Repo rules."}])) == "Repo rules."
    assert expand!(~s({% render "playbook" %}), no_partials, files([{"010-ticket.md", "On `{{ issue.identifier }}`."}])) == "On `{{ issue.identifier }}`."
  end

  test "front matter settings move, add and drop partials and leave out dependency_guardrail without a lock file" do
    settings = %{
      "instructions" => "prompt",
      "partials" => %{"status_map" => 45, "reproduce_and_blast_radius" => 47, "ci_triage" => false}
    }

    reader = fn "prompt" -> {:ok, [{"046-after-status-map.md", "Routing."}]} end
    expanded = expand!(~s({% render "playbook" %}), settings, reader)

    assert expanded =~ ~s({% render "scoped_tools" %}\n\n{% render "status_map" %}\n\nRouting.\n\n{% render "reproduce_and_blast_radius" %})
    refute expanded =~ "ci_triage"
    refute expanded =~ "dependency_guardrail"
  end

  test "a failed read and a playbook line inside an instruction file are errors" do
    assert Assembly.expand([Assembly.directive()], %{}, fn _dir -> {:error, :eacces} end) ==
             {:error, {:workflow_instructions_error, ".symphony/instructions", :eacces}}

    nested = files([{"001-loop.md", "Text\r\n{% render \"playbook\" %}\n"}])

    assert Assembly.expand([Assembly.directive()], %{}, nested) ==
             {:error, {:workflow_instructions_error, ".symphony/instructions", {:playbook_line_in_instruction_file, "001-loop.md"}}}
  end

  test "an instruction file that names a tool Symphony does not have is an error naming the file and the name" do
    named = files([{"010-rules.md", ~s(Run `{{ "run_tests" | tool_name }}` and any of `{{- "github_" | tool_family -}}`. Old files write `run_tsts` as it is.)}])
    assert {:ok, [_expanded]} = Assembly.expand([Assembly.directive()], %{}, named)

    typo = files([{"010-rules.md", "Fine."}, {"043-tests.md", ~s(Run `{{ "run_tsts" | tool_name }}`.)}])

    assert Assembly.expand([Assembly.directive()], %{}, typo) ==
             {:error, {:workflow_instructions_error, ".symphony/instructions", {:unknown_tool, "043-tests.md", "043-tests.md names `run_tsts`, which is no tool of Symphony's"}}}

    family = files([{"043-tests.md", ~s(Any of `{{ "gitlab_" | tool_family }}`.)}])

    assert Assembly.expand([Assembly.directive()], %{}, family) ==
             {:error, {:workflow_instructions_error, ".symphony/instructions", {:unknown_tool, "043-tests.md", "043-tests.md names `gitlab_`, which is no tool of Symphony's"}}}
  end

  test "the load reads each file as the Liquid the render reads: either quote, any tag, and a filter given no quoted name is refused" do
    refused = fn body ->
      assert {:error, {:workflow_instructions_error, ".symphony/instructions", {:unknown_tool, "043-tests.md", problem}}} =
               Assembly.expand([Assembly.directive()], %{}, files([{"010-rules.md", "Fine."}, {"043-tests.md", body}]))

      problem
    end

    no_tool = &"043-tests.md names `#{&1}`, which is no tool of Symphony's"

    # A name in single quotes, and one inside a block or a tag of its own, is read as the render reads it.
    assert refused.(~s(Run `{{ 'run_tsts' | tool_name }}`.)) == no_tool.("run_tsts")
    assert refused.(~s({% if issue %}{{ "run_tsts" | tool_name }}{% endif %})) == no_tool.("run_tsts")
    assert refused.(~s({% for label in issue.labels %}{% case label %}{% when "a" %}{{ "run_tsts" | tool_name }}{% endcase %}{% endfor %})) == no_tool.("run_tsts")
    assert refused.(~s({% assign tool = "run_tsts" | tool_name %})) == no_tool.("run_tsts")
    # The family of every tool is none: the render refuses the empty start too.
    assert refused.(~s({{ "" | tool_family }})) == no_tool.("")

    # A variable, or another filter's output, is no name the load can read: the render would raise for every run.
    not_quoted = &"043-tests.md gives `#{&1}` something other than a quoted name, so no load can tell the tool it names"
    assert refused.(~s({{ issue.identifier | tool_name }})) == not_quoted.("tool_name")
    assert refused.(~s({{ "github_" | upcase | tool_family }})) == not_quoted.("tool_family")

    for body <- [~s(`{{ 'run_tests' | tool_name }}` and `{{- 'github_' | tool_family -}}`), ~s({% if issue %}{{ "run_tests" | tool_name | upcase }}{% endif %})] do
      assert {:ok, [_expanded]} = Assembly.expand([Assembly.directive()], %{}, files([{"043-tests.md", body}]))
    end

    # A file that is not Liquid is the render's to refuse, with its line: the load checks no tool in it.
    assert {:ok, [_expanded]} = Assembly.expand([Assembly.directive()], %{}, files([{"043-tests.md", ~s({% if %} `{{ "run_tsts" | tool_name }}`)}]))
  end

  test "a file that writes a tool's name in backticks with no filter loads, and the load says where" do
    old = "Rules.\nRun `run_tests` on what you changed,\nthen `run_checks`, never `mix test` or `run_tsts`.\n{% if issue %}Read `ticket_plan` first.{% endif %}"
    filtered = ~s(Run `{{ "run_tests" | tool_name }}` and read the `README`.)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, [_expanded]} = Assembly.expand([Assembly.directive()], %{}, files([{"010-rules.md", filtered}, {"043-tests.md", old}]))
      end)

    assert log =~
             "Workflow instructions name Symphony tools without the tool_name filter, so a run reads them as written whatever its harness calls them " <>
               "dir=.symphony/instructions names=043-tests.md:2 run_tests, 043-tests.md:3 run_checks, 043-tests.md:4 ticket_plan"

    quiet = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, [_expanded]} = Assembly.expand([Assembly.directive()], %{}, files([{"010-rules.md", filtered}])) end)
    refute quiet =~ "without the tool_name filter"
  end

  test "a partial added to the aggregate reaches the rendered prompt with no WORKFLOW.md change" do
    workflow_body = ~s(Intro\n\n{% render "playbook" %})
    # Drop every shipped partial but completion_bar and review_brief, to keep the prompt short.
    without_brief = List.keydelete(Playbook.aggregate(), "review_brief", 0)
    settings = %{"partials" => Map.new(without_brief, fn {name, _slot} -> {name, false} end)}
    settings = put_in(settings, ["partials", "completion_bar"], 100)
    instructions = files([{"101-repo-bar.md", "- Repo bar item."}])

    render = fn aggregate ->
      template = expand!(workflow_body, settings, instructions, aggregate)
      {:ok, result, []} = Solid.render(Solid.parse!(template), %{"ticket_marker" => "---"}, file_system: {Playbook.FileSystem, nil}, strict_variables: true)
      IO.iodata_to_binary(result)
    end

    before = render.(without_brief)
    refute before =~ "## Review brief"

    prompt = render.(Playbook.aggregate())
    assert prompt =~ "## Review brief\n\nAt every handoff, leave one comment"
    assert prompt =~ ~r/## Review brief.*## Completion bar.*- Repo bar item\./s
  end

  test "instructions_dir, instruction_file? and directive?" do
    assert Assembly.instructions_dir(%{}) == ".symphony/instructions"
    assert Assembly.instructions_dir(%{"instructions" => "docs/agent"}) == "docs/agent"
    assert Assembly.instruction_file?("010-a-b.md")
    refute Assembly.instruction_file?("a-010.md")
    refute Assembly.instruction_file?("010-a.txt")
    assert Assembly.directive?("  {% render \"playbook\" %}\t")
    refute Assembly.directive?(~s({% render "playbook", issue: issue %}))
  end

  describe "validate_settings/1" do
    test "accepts no settings and valid settings" do
      assert Assembly.validate_settings(nil) == :ok

      assert Assembly.validate_settings(%{
               "instructions" => "docs/agent",
               "lockfile" => "pnpm-lock.yaml",
               "partials" => %{"ci_triage" => false, "reproduce_and_blast_radius" => 0}
             }) == :ok
    end

    test "names the first problem" do
      for {settings, message} <- [
            {"x", "playbook must be a map"},
            {%{"order" => []}, "not `order`"},
            {%{"instructions" => 1}, "playbook.instructions must be a string"},
            {%{"instructions" => " "}, "inside the repo"},
            {%{"instructions" => "/etc"}, "inside the repo"},
            {%{"instructions" => "../other"}, "inside the repo"},
            {%{"lockfile" => 1}, "playbook.lockfile must be a string"},
            {%{"lockfile" => ~s(a"b)}, "without quotes or braces"},
            {%{"lockfile" => ""}, "without quotes or braces"},
            {%{"partials" => []}, "playbook.partials must be a map"},
            {%{"partials" => %{"nope" => 1}}, "unknown partial `nope`"},
            {%{"partials" => %{"ci_triage" => -1}}, "playbook.partials.ci_triage must be a slot number or false"},
            {%{"partials" => %{"ci_triage" => true}}, "playbook.partials.ci_triage must be a slot number or false"}
          ] do
        assert {:error, error} = Assembly.validate_settings(settings)
        assert error =~ message
      end
    end
  end
end
