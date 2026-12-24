defmodule SymphonyElixir.ConfigPhasesTest do
  # `symphony.yml`'s `phases.<kind>.steps` (`Config.Schema.Phases`): the step list a run follows.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.{Phase, Step}
  alias SymphonyElixir.Config.Schema.Phases.Step.Command
  alias SymphonyElixir.Config.SystemSchema

  defp symphony(sections) do
    Map.merge(
      %{
        "issues" => %{"provider" => "memory"},
        "execution" => %{"harnesses" => %{"claude" => %{"command" => "claude --dangerously-skip-permissions", "small_model" => %{"anthropic" => "small-test"}}}},
        "runs" => %{"default" => %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-test"}},
        "repositories" => [%{"key" => "app", "workflow" => "WORKFLOW.md", "route" => %{"team" => "Test"}}]
      },
      sections
    )
  end

  defp parse(phases), do: SystemSchema.parse(symphony(%{"phases" => phases}))

  defp steps!(steps, kind \\ "code_review") do
    assert {:ok, system} = parse(%{kind => %{"steps" => steps}})
    Phases.steps(system.phases, String.to_existing_atom(kind))
  end

  defp refused(phases) do
    assert {:error, {:invalid_symphony_config, message}} = parse(phases)
    message
  end

  defp refused_steps(steps), do: refused(%{"code_review" => %{"steps" => steps}})

  defp code, do: %{"id" => "code", "mode" => "delegated"}
  defp machine(id, fields \\ %{}), do: Map.merge(%{"id" => id, "mode" => "machine", "command" => "make #{id}"}, fields)

  describe "the default list" do
    test "a symphony.yml with no phases key gives every kind no steps: its run is one agent session" do
      assert {:ok, system} = SystemSchema.parse(symphony(%{}))

      for kind <- SymphonyElixir.RunKind.phase_kinds() do
        assert Phases.steps(system.phases, kind) == [], "#{kind}"
        assert Phases.default_steps(kind) == [], "#{kind}"
      end
    end

    test "the coding kinds are not phases': they follow Symphony's central list" do
      for kind <- ~w(implementation rework ci_fix) do
        refute kind in Phases.kinds()
        assert Phases.kind(kind) == nil
        assert refused(%{kind => %{"steps" => [code()]}}) =~ "unknown symphony.yml key `phases.#{kind}`"
      end
    end

    test "Symphony's own commands, and the checks only CI can prove" do
      assert Phases.checks_command() == "symphony:checks"
      assert Phases.e2e_tests_command() == "symphony:e2e_tests"
      assert Phases.findings_command() == "symphony:findings"
      assert Phases.failed_check_command() == "symphony:failed_check"
      assert Enum.any?(Phases.ci_only_checks(), &(&1.check == "dialyzer" and &1.step == nil))
      assert length(Phases.ci_only_checks()) <= 8
    end

    test "a kind the file doesn't set keeps its default" do
      assert {:ok, system} = parse(%{"code_review" => %{"steps" => [code()]}})

      assert [%Step{id: "code"}] = Phases.steps(system.phases, :code_review)
      assert Phases.steps(system.phases, :landing) == []
      assert Phases.steps(system.phases, :qa) == []
    end

    test "names the kinds phases takes: every run kind but the Conductor's and the coding kinds" do
      assert "code_review" in Phases.kinds()
      assert Phases.kinds() == SymphonyElixir.RunKind.names() -- ["conductor", "implementation", "rework", "ci_fix", "review_feedback"]
      assert Phases.kind("conductor") == nil
      assert Phases.kind("code_review") == :code_review
      assert Phases.kind(:qa) == :qa
      assert Phases.kind("not_a_kind") == nil
      assert Phases.kind(42) == nil
    end
  end

  describe "a list the file sets" do
    test "is the kind's list, in its order" do
      steps = steps!([code(), machine("build", %{"on_fail" => "code"}), %{"id" => "handoff", "mode" => "delegated", "title" => "Hand off"}])

      assert Enum.map(steps, & &1.id) == ["code", "build", "handoff"]

      assert [%Step{title: "code"}, %Step{title: "build", timeout_ms: 600_000, when: "always"}, %Step{title: "Hand off", timeout_ms: nil}] =
               steps

      assert [%Command{run: "make build", when: "always"}] = Enum.at(steps, 1).command
    end

    test "an empty list means no steps: the run is one agent session" do
      assert steps!([]) == []
    end

    test "an orchestrated step carries its prompt, a step its own timeout and no-result limit" do
      steps =
        steps!([
          code(),
          %{"id" => "review", "mode" => "orchestrated", "prompt" => "Review the diff.", "timeout_ms" => 1_000, "no_result_limit" => 3, "on_fail" => "code"}
        ])

      assert [_, %Step{prompt: "Review the diff.", timeout_ms: 1_000, no_result_limit: 3, on_fail: "code", command: []}] = steps
    end

    test "an orchestrated step carries the answer its agent gives, each field with its type" do
      steps =
        steps!([
          code(),
          %{"id" => "layout", "mode" => "orchestrated", "prompt" => "Pick a layout.", "answer" => %{"layout" => "string", "columns" => "number"}}
        ])

      assert [%Step{answer: %{}}, %Step{answer: %{"layout" => "string", "columns" => "number"}}] = steps
    end

    test "a machine step may loop through a delegated step" do
      assert [_, _, _] = steps!([code(), machine("build", %{"on_fail" => "code"}), machine("tests", %{"on_fail" => "code"})])
    end

    test "a forward on_fail is no loop" do
      assert [_, _, _] = steps!([machine("build", %{"on_fail" => "report"}), code(), %{"id" => "report", "mode" => "delegated"}])
    end
  end

  describe "an invalid list is refused at load, naming the step" do
    test "an on_fail naming a step not in the list" do
      message = refused_steps([code(), machine("build", %{"on_fail" => "cod"})])
      assert message =~ "phases.code_review.steps has no step `cod`, which step `build` returns to on failure"
    end

    test "a loop with no delegated step" do
      message = refused_steps([code(), machine("build"), machine("tests", %{"on_fail" => "build"})])
      assert message =~ "phases.code_review.steps loop `build` → `tests` → `build` has no delegated step"

      assert refused_steps([machine("build", %{"on_fail" => "build"})]) =~ "loop `build` → `build` has no delegated step"
    end

    test "a machine step with no command" do
      assert refused_steps([code(), %{"id" => "build", "mode" => "machine"}]) =~
               "phases.code_review.steps.command is required for machine step `build`"

      assert refused_steps([%{"id" => "build", "mode" => "machine", "command" => []}]) =~ "is required for machine step `build`"
    end

    test "an orchestrated step with no prompt" do
      assert refused_steps([%{"id" => "review", "mode" => "orchestrated", "prompt" => " "}]) =~
               "phases.code_review.steps.prompt is required for orchestrated step `review`"
    end

    test "a command, prompt or when on a step of another mode" do
      assert refused_steps([%{"id" => "code", "mode" => "delegated", "command" => "make"}]) =~
               "steps.command is only for a machine step; step `code` is delegated"

      assert refused_steps([machine("build", %{"prompt" => "Build it."})]) =~
               "steps.prompt is only for an orchestrated step; step `build` is machine"

      assert refused_steps([%{"id" => "code", "mode" => "delegated", "when" => "always"}]) =~
               "steps.when is only for a machine step; step `code` is delegated"

      assert refused_steps([%{"id" => "code", "mode" => "delegated", "answer" => %{"layout" => "string"}}]) =~
               "steps.answer is only for an orchestrated step; step `code` is delegated"
    end

    test "an answer field with a bad name or type" do
      step = &%{"id" => "layout", "mode" => "orchestrated", "prompt" => "Pick.", "answer" => &1}

      assert refused_steps([step.(%{"layout" => "text"})]) =~
               "steps.answer field `layout` of step `layout` must be a lowercase name with a type: string, number, boolean, list, object"

      assert refused_steps([step.(%{"Layout" => "string"})]) =~ "field `Layout` of step `layout`"
    end

    test "a missing or unknown mode, a missing or malformed id, and duplicate ids" do
      assert refused_steps([%{"id" => "build"}]) =~ "steps.mode is required for step `build`"
      assert refused_steps([%{"id" => "build", "mode" => "manual"}]) =~ "steps.mode of step `build` must be one of: machine, orchestrated, delegated"
      assert refused_steps([%{"mode" => "delegated"}]) =~ "steps.id is required for every step"
      assert refused_steps([%{"id" => "Build it", "mode" => "delegated"}]) =~ "steps.id `Build it` must be lowercase letters"
      assert refused_steps([code(), code()]) =~ "phases.code_review.steps has two steps with the id `code`"
    end

    test "a bad when, timeout or no-result limit" do
      assert refused_steps([machine("build", %{"when" => "sometimes"})]) =~
               "steps.when of step `build` must be one of: always"

      assert refused_steps([machine("build", %{"timeout_ms" => 0})]) =~ "steps.timeout_ms of step `build` must be greater than 0"
      assert refused_steps([machine("build", %{"no_result_limit" => 0})]) =~ "steps.no_result_limit of step `build` must be greater than 0"
    end

    test "a command entry with no command or a bad when" do
      assert refused_steps([machine("build", %{"command" => [%{"when" => "always"}]})]) =~
               "steps.command.run of step `build` has an entry with no command"

      assert refused_steps([machine("build", %{"command" => [%{"run" => "make", "when" => "never"}]})]) =~
               "steps.command.when of step `build` must be one of: always"
    end

    test "an unknown key on a step or a command entry" do
      assert refused_steps([machine("build", %{"retries" => 3})]) =~ "step `build` has an unknown key `retries`"
      assert refused_steps([machine("build", %{"command" => [%{"run" => "make", "if" => "x"}]})]) =~ "step `build` has an unknown key `if`"
      assert refused_steps([%{"mode" => "delegated", "x" => 1, "id" => ""}]) =~ "step `(no id)` has an unknown key `x`"
    end

    test "an unknown kind, an unknown key under a kind, and a kind without a list of steps" do
      assert refused(%{"deploy" => %{"steps" => []}}) =~ "unknown symphony.yml key `phases.deploy`"
      assert refused(%{"code_review" => %{"steps" => [], "parallel" => true}}) =~ "unknown symphony.yml key `phases.code_review.parallel`"
      assert refused(%{"code_review" => nil}) =~ "`phases.code_review.steps` is required; remove `phases.code_review` to follow the default list"
      assert refused(%{"code_review" => %{"steps" => "code"}}) =~ "`phases.code_review.steps` must be a list of steps, each an object"
      assert refused(%{"code_review" => %{"steps" => ["code"]}}) =~ "`phases.code_review.steps` must be a list of steps, each an object"
      assert refused(%{"code_review" => "code"}) =~ "`phases.code_review` must be an object"
      assert refused(["code_review"]) =~ "`phases` must be an object"
    end
  end

  test "each kind's steps are one setting of symphony.yml, and QA's switch and playbook lists are two more" do
    paths = SystemSchema.operator_key_paths()

    assert "phases.code_review.steps" in paths
    refute "phases.implementation.steps" in paths
    assert "phases.qa.stepped" in paths
    assert "phases.qa.playbooks" in paths
  end

  describe "an agent step's model, effort, session and repeat" do
    test "an agent step of any kind's list takes them" do
      steps =
        steps!([
          %{"id" => "code", "mode" => "delegated", "model" => "claude-test", "effort" => "high", "session" => "lead"},
          %{"id" => "look", "mode" => "orchestrated", "prompt" => "Look.", "session" => "fresh", "repeat" => "walkthrough", "model" => "small"}
        ])

      assert [%Step{model: "claude-test", effort: "high", session: "lead", repeat: nil}, %Step{model: "small", session: "fresh", repeat: "walkthrough"}] = steps
      assert Step.repeats() == ["walkthrough"]
      assert Step.fresh_session() == "fresh"
    end

    test "a step that sets none keeps the run's" do
      assert [%Step{model: nil, effort: nil, session: nil, repeat: nil}] = steps!([code()])
    end

    test "a machine step is refused them, naming the key" do
      for key <- ~w(model effort session repeat) do
        assert refused_steps([machine("build", %{key => "x"})]) =~ "phases.code_review.steps.#{key} is only for an agent step; step `build` is machine"
      end
    end

    test "a bad value is refused, naming the key" do
      assert refused_steps([%{"id" => "code", "mode" => "delegated", "effort" => "huge"}]) =~
               "phases.code_review.steps.effort of step `code` must be one of: low, medium, high, xhigh, max"

      assert refused_steps([%{"id" => "code", "mode" => "delegated", "session" => "Lead one"}]) =~
               "phases.code_review.steps.session of step `code` must be `fresh` or a name"

      assert refused_steps([%{"id" => "code", "mode" => "delegated", "repeat" => "always"}]) =~
               "phases.code_review.steps.repeat of step `code` must be one of: walkthrough"

      assert [%Step{model: nil}] = steps!([%{"id" => "code", "mode" => "delegated", "model" => " "}])
    end
  end

  describe "QA's stepped passes" do
    test "are off by default, and a file with no phases.qa has the default list for a macOS and a web app, and none for an Android one" do
      assert {:ok, system} = SystemSchema.parse(symphony(%{}))

      refute Phases.qa_stepped?(system.phases)
      steps = Phases.qa_steps(system.phases, "macos_app")

      assert Enum.map(steps, &{&1.id, &1.mode}) == [
               {"pre_checks", "machine"},
               {"build", "machine"},
               {"places", "machine"},
               {"plan", "orchestrated"},
               {"launch", "machine"},
               {"walk", "orchestrated"},
               {"gallery", "machine"},
               {"design_check", "orchestrated"},
               {"quit", "machine"},
               {"attach", "machine"},
               {"review", "orchestrated"}
             ]

      by_id = Map.new(steps, &{&1.id, &1})
      assert %Step{session: "lead", effort: "high", answer: %{"needs_app" => "boolean", "walk" => "list"}} = by_id["plan"]
      assert %Step{repeat: "walkthrough", session: "fresh", model: "small"} = by_id["walk"]
      assert %Step{session: "lead", answer: %{}} = by_id["review"]
      assert by_id["plan"].prompt =~ "You plan this QA pass"
      assert [%Command{run: "symphony:qa_launch"}] = by_id["launch"].command
      assert %Step{on_fail: "quit", command: [%Command{run: "symphony:qa_gallery"}]} = by_id["gallery"]
      assert by_id["plan"].answer["screens"] == "list"
      refute Map.has_key?(by_id["plan"].answer, "gallery")
      assert Phases.qa_steps(system.phases, "cli") == []
      assert system.phases |> Phases.qa_steps("web") |> Enum.map(& &1.id) == Enum.map(steps, & &1.id)
      assert Phases.qa_steps(system.phases, "android_app") == []
      assert "symphony:qa_build" in Phases.qa_commands()
      assert "symphony:qa_gallery" in Phases.qa_commands()
    end

    test "stepped turns them on, with only the switch set" do
      assert {:ok, system} = parse(%{"qa" => %{"stepped" => true}})
      assert Phases.qa_stepped?(system.phases)
      assert Phases.steps(system.phases, :qa) == []
      assert length(Phases.qa_steps(system.phases, "macos_app")) == 11
    end

    test "web and Android walk the app's list once the file gives it to them, with Symphony's prompts" do
      listed =
        for step <- Phases.app_qa_steps("web") do
          command = with [%Command{run: run}] <- step.command, do: run
          fields = %{"id" => step.id, "title" => step.title, "mode" => step.mode, "command" => command, "timeout_ms" => step.timeout_ms, "on_fail" => step.on_fail}
          agent = %{"session" => step.session, "effort" => step.effort, "model" => step.model, "repeat" => step.repeat, "answer" => step.answer}
          fields |> Map.merge(agent) |> Map.reject(fn {_key, value} -> value in [nil, [], %{}] end)
        end

      assert {:ok, system} = parse(%{"qa" => %{"stepped" => true, "playbooks" => Map.new(["web", "android_app"], &{&1, %{"steps" => listed}})}})

      for kind <- ["web", "android_app"] do
        steps = Phases.qa_steps(system.phases, kind)
        assert Enum.map(steps, & &1.id) == Enum.map(Phases.app_qa_steps("macos_app"), & &1.id)
        assert Enum.find(steps, &(&1.id == "walk")).prompt =~ "You walk one step of the ticket's user walkthrough"
      end
    end

    test "a playbook's list replaces its default, and an orchestrated step with no prompt takes Symphony's own" do
      list = [
        %{"id" => "build", "mode" => "machine", "command" => "symphony:qa_build"},
        %{"id" => "walk", "mode" => "orchestrated", "repeat" => "walkthrough"},
        %{"id" => "review", "mode" => "orchestrated", "prompt" => "Judge it."}
      ]

      review = %{"id" => "review", "mode" => "orchestrated", "prompt" => "Give the verdict."}

      playbooks = %{"macos_app" => %{"steps" => list}, "cli" => %{"steps" => [code(), review]}}
      assert {:ok, system} = parse(%{"qa" => %{"stepped" => true, "playbooks" => playbooks}})

      assert [%Step{id: "build"}, %Step{id: "walk", prompt: walk_prompt}, %Step{id: "review", prompt: "Judge it."}] = Phases.qa_steps(system.phases, "macos_app")
      assert walk_prompt =~ "You walk one step"
      assert [%Step{id: "code"}, %Step{id: "review"}] = Phases.qa_steps(system.phases, "cli")
    end

    test "a list written before the wide pass was retired still loads, without it" do
      list = [
        %{"id" => "walk", "mode" => "orchestrated", "repeat" => "walkthrough"},
        %{"id" => "wide_pass", "mode" => "orchestrated"},
        %{"id" => "review", "mode" => "orchestrated", "prompt" => "Judge it."}
      ]

      assert {:ok, system} = parse(%{"qa" => %{"stepped" => true, "playbooks" => %{"macos_app" => %{"steps" => list}}}})
      assert Enum.map(Phases.qa_steps(system.phases, "macos_app"), & &1.id) == ["walk", "review"]

      # A step of that id with a prompt of its own is the repo's, and stays.
      own = List.replace_at(list, 1, %{"id" => "wide_pass", "mode" => "orchestrated", "prompt" => "Run it wide."})
      assert {:ok, system} = parse(%{"qa" => %{"stepped" => true, "playbooks" => %{"macos_app" => %{"steps" => own}}}})
      assert Enum.map(Phases.qa_steps(system.phases, "macos_app"), & &1.id) == ["walk", "wide_pass", "review"]
    end

    test "a bad playbook list is refused, naming its key" do
      qa = &%{"qa" => %{"stepped" => true, "playbooks" => &1}}

      assert refused(qa.(%{"cli" => %{"steps" => [%{"id" => "look", "mode" => "orchestrated"}]}})) =~
               "phases.qa.playbooks.cli.steps.prompt is required for orchestrated step `look`"

      assert refused(qa.(%{"macos_app" => %{"steps" => [code(), code()]}})) =~ "phases.qa.playbooks.macos_app.steps has two steps with the id `code`"

      assert refused(qa.(%{"cli" => %{"steps" => [code()]}})) =~
               "phases.qa.playbooks.cli.steps has no orchestrated step `review`, which gives a QA pass's verdict"

      assert refused(qa.(%{"macos_app" => %{"steps" => [code()], "when" => "x"}})) =~ "unknown symphony.yml key `phases.qa.playbooks.macos_app.when`"
      assert refused(qa.(%{"macos_app" => %{}})) =~ "`phases.qa.playbooks.macos_app.steps` is required"
      assert refused(qa.(%{"macos_app" => "x"})) =~ "`phases.qa.playbooks.macos_app` must be an object"
      assert refused(qa.(["macos_app"])) =~ "`phases.qa.playbooks` must be an object"
      assert refused(qa.(%{"Mac App" => %{"steps" => []}})) =~ "phases.qa.playbooks.Mac App must be named in lowercase letters"
      assert refused(%{"qa" => %{"stepped" => "yes"}}) =~ "phases.qa.stepped is invalid"
    end

    test "QA's step lists read alone refuse playbooks that are not objects" do
      refute Phases.QaPhase.changeset(%Phases.QaPhase{}, %{"playbooks" => "macos_app"}).valid?
      refute Phases.QaPhase.changeset(%Phases.QaPhase{}, %{"playbooks" => %{"cli" => %{"steps" => "x"}}}).valid?
      assert Phases.QaPhase.changeset(%Phases.QaPhase{}, %{}).valid?
    end

    test "only a QA playbook's list runs the QA pass's own commands" do
      assert refused_steps([code(), machine("build", %{"command" => "symphony:qa_build"})]) =~
               "phases.code_review.steps step `build` runs `symphony:qa_build`, which only a QA playbook's list"

      assert refused(%{"qa" => %{"steps" => [machine("launch", %{"command" => "symphony:qa_launch"})]}}) =~ "phases.qa.steps step `launch` runs `symphony:qa_launch`"
    end
  end

  test "the step model's modes and conditions" do
    assert Step.modes() == ~w(machine orchestrated delegated)
    assert Step.conditions() == ~w(always)
    assert Step.answer_types() == ~w(string number boolean list object)
    assert %Phase{steps: []} = %Phase{}
  end
end
