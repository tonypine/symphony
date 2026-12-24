defmodule SymphonyElixir.QaAgent.StepPayloadTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaAgent.StepPayload
  alias SymphonyElixir.TicketEvents.Types

  defp valid!(payload) do
    base = %{step_id: "s", title: "S", mode: "orchestrated", outcome: "passed"}
    assert {:ok, _} = Types.validate("step.completed", Map.merge(base, payload), :machine, nil)
  end

  describe "result/1" do
    test "keeps the status, expected and actual, cut to 1500 characters and never blank" do
      assert StepPayload.result(%{"status" => "pass", "expected" => "a", "actual" => "b"}) == %{status: "pass", expected: "a", actual: "b"}
      assert %{expected: "not given", actual: "not given"} = StepPayload.result(%{"status" => "blocked", "expected" => "  ", "actual" => nil})
      assert %{expected: "7", actual: ~s({"a":1})} = StepPayload.result(%{"status" => "fail", "expected" => 7, "actual" => %{"a" => 1}})

      long = StepPayload.result(%{"status" => "fail", "expected" => String.duplicate("e", 4_000), "actual" => "ok"})
      assert String.length(long.expected) == 1_500 and String.ends_with?(long.expected, "…")
      valid!(%{result: long})

      assert StepPayload.result(%{"expected" => "no status"}) == nil
      assert StepPayload.result(%{"status" => 3}) == nil

      # Why a result is not a pass, in one sentence, cut to 300; a blank one is left out.
      said = StepPayload.result(%{"status" => "fail", "expected" => "a", "actual" => "b", "why" => String.duplicate("w", 400)})
      assert String.length(said.why) == 300
      valid!(%{result: said})
      refute Map.has_key?(StepPayload.result(%{"status" => "fail", "expected" => "a", "actual" => "b", "why" => "  "}), :why)
    end
  end

  describe "result/1's measured values (TP-1680)" do
    test "keeps each in the one measure shape, cut and at most 20; one in another shape is left out" do
      answer = %{
        "status" => "fail",
        "expected" => "24 pt rows",
        "actual" => "22 pt rows",
        "measures" => [
          %{"name" => " row height ", "value" => 22, "unit" => "pt", "expected" => 24},
          %{"name" => String.duplicate("n", 300), "value" => 1.5, "unit" => String.duplicate("u", 50), "expected" => "about 1"},
          %{"name" => "width", "value" => "280", "unit" => "pt"},
          %{"name" => " ", "value" => 1, "unit" => "pt"},
          %{"name" => "gap", "value" => 8, "unit" => " "},
          %{"value" => 1, "unit" => "pt"},
          "12 pt"
        ]
      }

      result = StepPayload.result(answer)
      assert [%{name: "row height", value: 22, unit: "pt", expected: 24}, long] = result.measures
      assert %{value: 1.5} = long
      refute Map.has_key?(long, :expected)
      assert String.length(long.name) == 200 and String.length(long.unit) == 40
      valid!(%{result: result})

      many = %{answer | "measures" => for(n <- 1..25, do: %{"name" => "m#{n}", "value" => n, "unit" => "pt"})}
      assert length(StepPayload.result(many).measures) == 20
      valid!(%{result: StepPayload.result(many)})

      for none <- [nil, "22 pt", [], ["x"]], do: refute(Map.has_key?(StepPayload.result(%{answer | "measures" => none}), :measures))

      assert [%{step: 3, measures: [%{name: "row height"}, %{value: 1.5}]}] = StepPayload.results([Map.put(answer, "step", 3)])
    end
  end

  describe "results/1" do
    test "keeps one result per walkthrough step of a grouped walk, each with its step, at most 20" do
      results = [
        %{"step" => 1, "status" => "pass", "expected" => "a", "actual" => "a", "details" => "d", "evidence" => []},
        %{"step" => 2, "status" => "fail", "expected" => "b", "actual" => "c"}
      ]

      assert StepPayload.results(results) == [
               %{step: 1, status: "pass", expected: "a", actual: "a"},
               %{step: 2, status: "fail", expected: "b", actual: "c"}
             ]

      many = for step <- 1..25, do: %{"step" => step, "status" => "pass", "expected" => String.duplicate("e", 4_000), "actual" => "ok"}
      assert length(StepPayload.results(many)) == 20
      valid!(%{results: StepPayload.results(many)})
    end
  end

  describe "plan/2" do
    test "maps each walk brief and screen of the app to a check, and the skips" do
      answer = %{
        "needs_app" => false,
        "walk" => [
          %{"step" => 1, "where" => "Settings", "do" => "Open it", "expect" => "It shows"},
          %{"step" => "2", "expect" => "Menu"},
          %{"where" => "The menu"},
          %{},
          "not a brief"
        ],
        "screens" => [%{"screen" => "Settings", "where" => ["Open", "Settings"]}, %{"screen" => "Inbox", "why" => "changed", "where" => "the window"}, "Menu", %{}]
      }

      skips = [%{title: "Wide pass", why: "nothing on screen"}]
      plan = StepPayload.plan(answer, skips)

      assert plan.checks == [
               %{title: "Step 1: Settings", expect: "It shows"},
               %{title: "Step 2", expect: "Menu"},
               %{title: "The menu", expect: "not given"},
               %{title: "Check", expect: "not given"},
               %{title: "Design: Settings", expect: "Open, Settings"},
               %{title: "Design: Inbox", expect: "changed"},
               %{title: "Design: Menu", expect: "not given"},
               %{title: "Design: ", expect: "not given"}
             ]

      assert plan.skips == skips
      assert plan.summary =~ "QA plan. Needs the app: no."
      assert plan.summary =~ "- Step 1: Settings; Open it; expect It shows"
      assert plan.summary =~ "Screens:\n- Settings\n- Inbox\n- Menu"
      valid!(%{plan: plan})
    end

    test "an empty plan and an oversized one stay within the bounds" do
      empty = StepPayload.plan(%{}, [])
      assert %{checks: [], skips: [], summary: "QA plan. Needs the app: no.\nWalk: nothing.\nScreens: none."} = empty

      walk = for n <- 1..60, do: %{"step" => n, "where" => String.duplicate("w", 300), "expect" => String.duplicate("x", 900)}
      big = StepPayload.plan(%{"needs_app" => true, "walk" => walk}, [%{title: String.duplicate("t", 300), why: String.duplicate("y", 900)}])

      assert length(big.checks) == 40
      assert Enum.all?(big.checks, &(String.length(&1.title) <= 120 and String.length(&1.expect) <= 400))
      assert String.length(big.summary) == 600
      assert [%{title: title, why: why}] = big.skips
      assert String.length(title) == 120 and String.length(why) == 400
      valid!(%{plan: big})
    end
  end

  describe "recheck/1" do
    test "gives one entry per brief: a short title, each instruction on its own, expect and design" do
      briefs = [
        %{"step" => 2, "where" => "Page 2, scrolled", "do" => "1. Scroll down\n- Click the row\n\n  \n* Look", "expect" => "Row 9 shows", "design" => " Screen 3 "},
        %{"where" => "The menu", "do" => ["Open it", ["Close it"], 5], "expect" => nil, "design" => "  "},
        %{"do" => 12},
        "not a brief"
      ]

      assert StepPayload.recheck(briefs) == [
               %{title: "Step 2: Page 2, scrolled", do: ["Scroll down", "Click the row", "Look"], expect: "Row 9 shows", design: "Screen 3"},
               %{title: "The menu", do: ["Open it", "Close it"], expect: "not given"},
               %{title: "Check", do: [], expect: "not given"}
             ]

      valid!(%{recheck: StepPayload.recheck(briefs)})
    end

    test "cuts each string, then drops whole trailing briefs, and trims what is left" do
      long = %{
        "step" => 1,
        "where" => String.duplicate("w", 300),
        "do" => String.duplicate("d\n", 30) <> String.duplicate("z", 900),
        "expect" => String.duplicate("e", 4_000),
        "design" => String.duplicate("g", 2_000)
      }

      [only] = StepPayload.recheck([long])
      assert String.length(only.title) == 120 and length(only.do) == 12 and String.length(only.expect) == 1_500 and String.length(only.design) == 600
      valid!(%{recheck: [only]})

      three = StepPayload.recheck([long, %{long | "step" => 2}, %{long | "step" => 3}])
      assert Enum.map(three, &(&1.title =~ ~r/\AStep [12]: w/)) == [true, true]
      valid!(%{recheck: three})

      # One brief that alone passes the size is trimmed, not dropped.
      heavy = %{long | "do" => Enum.map(1..12, fn _n -> String.duplicate("i", 400) end)}
      assert [trimmed] = StepPayload.recheck([heavy])
      assert length(trimmed.do) == 3 and Enum.all?(trimmed.do, &(String.length(&1) <= 100))
      assert String.length(trimmed.expect) <= 600 and String.length(trimmed.design) <= 200
      valid!(%{recheck: [trimmed]})

      assert [plain] = StepPayload.recheck([Map.delete(heavy, "design")])
      refute Map.has_key?(plain, :design)
    end
  end

  describe "verdict_summary/1" do
    test "is the review's summary cut, or nil when there is none" do
      assert StepPayload.verdict_summary(" Every step behaved. ") == "Every step behaved."
      assert String.length(StepPayload.verdict_summary(String.duplicate("s", 700))) == 600
      assert StepPayload.verdict_summary("  ") == nil
      assert StepPayload.verdict_summary(nil) == nil
    end
  end

  test "reason/1 cuts to 300 characters, with the whole beside it, and is never blank" do
    assert StepPayload.reason("no answer") == %{reason: "no answer"}
    assert StepPayload.reason(" ") == %{reason: "none"}
    why = "no answer in /" <> String.duplicate("r", 500) <> ": it runs once more"
    assert %{reason: reason, reason_detail: ^why} = cut = StepPayload.reason(why)
    assert String.length(reason) == 300
    assert String.length(StepPayload.reason(String.duplicate("r", 5_000)).reason_detail) == 4_000
    valid!(Map.merge(%{outcome: "failed", returns_to: "review"}, cut))
  end

  test "failed_command/1 says what failed and the end of what the command printed, whatever their lengths" do
    assert StepPayload.failed_command("qa_places_failed: no base\n") == %{}
    assert StepPayload.failed_command("not built:\n\n  no lockfile \n").reason == "not built: no lockfile"

    # A build of a repository whose commands are long, and an output that is longer.
    failed = "qa_gallery_failed: the base's catalog could not be drawn (gallery: `pnpm --filter #{String.duplicate("a", 300)} build` exited with status 1:"
    output = String.duplicate("Resolving packages\n", 500) <> "sh: storybook: command not found\n)."
    assert %{reason: reason, reason_detail: detail} = said = StepPayload.failed_command(failed <> "\n" <> output)
    assert String.length(reason) <= 300
    assert reason =~ "qa_gallery_failed: the base's catalog"
    assert reason =~ "exited with status 1: ...", "how it ended is before what it printed"
    assert String.ends_with?(reason, "sh: storybook: command not found ).")
    assert String.starts_with?(detail, failed <> "\n...")
    assert String.ends_with?(detail, "sh: storybook: command not found\n).")
    valid!(Map.merge(%{outcome: "failed", returns_to: "review"}, said))
  end
end
