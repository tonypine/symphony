defmodule SymphonyElixir.QaAgent.VerdictTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaAgent.Verdict

  describe "from_map/1" do
    test "reads a verdict word in any case, or a synonym" do
      for {word, verdict} <- [
            {"pass", :pass},
            {" PASS ", :pass},
            {"Passed", :pass},
            {"fail", :fail},
            {"FAILED", :fail},
            {"blocked", :blocked},
            {"Block", :blocked}
          ] do
        decoded = %{"verdict" => word, "findings" => ["A defect."], "reason" => "No key."}
        assert {:ok, %{verdict: ^verdict}} = Verdict.from_map(decoded)
      end

      for word <- ["maybe", "", nil, 1] do
        assert Verdict.from_map(%{"verdict" => word}) == {:error, :invalid_verdict}
      end

      assert Verdict.from_map(["pass"]) == {:error, :not_a_json_object}
    end

    test "reads findings as a list, a single object or a single sentence" do
      finding = %{"summary" => "The header is clipped", "viewport" => "1400×900 pt"}

      assert {:ok, %{findings: ["At 1400×900 pt: The header is clipped."]}} = Verdict.from_map(%{"verdict" => "fail", "findings" => finding})
      assert {:ok, %{findings: ["The header is clipped."]}} = Verdict.from_map(%{"verdict" => "fail", "findings" => "The header is clipped."})
      assert {:ok, %{findings: ["The header is clipped."]}} = Verdict.from_map(%{"verdict" => "fail", "findings" => %{"summary" => "The header is clipped"}})

      assert {:ok, %{findings: ["One.", "Step 1: Two! Expected: shown. Actual: hidden?"]}} =
               Verdict.from_map(%{
                 "verdict" => "fail",
                 "findings" => ["One.", %{"step" => "Step 1", "summary" => "Two!", "expected" => "shown", "actual" => "hidden?", "evidence" => []}]
               })

      # Nothing is dropped: a blank finding, a field the tool does not name, a field of the wrong
      # kind and an evidence entry that is not a string are refused.
      assert Verdict.from_map(%{"verdict" => "fail", "findings" => ["One.", " "]}) == {:error, :invalid_finding}
      assert Verdict.from_map(%{"verdict" => "fail", "findings" => [%{"summary" => "One", "severity" => "high"}]}) == {:error, :invalid_finding_field}
      assert Verdict.from_map(%{"verdict" => "fail", "findings" => [%{"summary" => "One", "step" => 2}]}) == {:error, :invalid_finding}
      assert Verdict.from_map(%{"verdict" => "fail", "findings" => [%{"summary" => "One", "evidence" => [3]}]}) == {:error, :invalid_evidence}

      for findings <- [[%{"step" => "Step 1", "expected" => "shown"}], [3], 3] do
        assert {:error, reason} = Verdict.from_map(%{"verdict" => "fail", "findings" => findings})
        assert reason in [:invalid_finding, :invalid_findings]
      end
    end

    test "keeps each finding's step, viewport and evidence beside the line it renders" do
      findings = [
        "One.",
        %{
          "step" => " Step 2 ",
          "viewport" => "1400×900 pt",
          "summary" => "The header is clipped",
          "expected" => "the whole header",
          "evidence" => ["qa-evidence/header.png", " ", "https://uploads.linear.app/a/b.png"]
        }
      ]

      assert {:ok, %{findings: [one, two] = lines, finding_details: details}} =
               Verdict.from_map(%{"verdict" => "fail", "findings" => findings})

      assert two == "Step 2 at 1400×900 pt: The header is clipped. Expected: the whole header. Evidence: qa-evidence/header.png, https://uploads.linear.app/a/b.png."
      assert Enum.map(details, & &1.line) == lines

      assert details == [
               %{line: one, step: nil, viewport: nil, evidence: []},
               %{
                 line: two,
                 step: "Step 2",
                 viewport: "1400×900 pt",
                 evidence: ["qa-evidence/header.png", "https://uploads.linear.app/a/b.png"],
                 summary: "The header is clipped",
                 expected: "the whole header",
                 actual: nil
               }
             ]
    end

    test "reads steps as a list or a single object, with a status in any case" do
      step = %{
        "name" => " Settings pane ",
        "status" => "Failed",
        "details" => " clipped ",
        "evidence" => "qa-evidence/a.png",
        "check" => " c2 ",
        "gap" => "Clipped pane",
        "defect" => " clip ",
        "blocked_by" => "TP-1",
        "environment" => " Live Server "
      }

      assert {:ok, %{verdict: :fail, findings: [], steps: [coerced]}} = Verdict.from_map(%{"verdict" => "fail", "steps" => step})

      assert coerced == %{
               name: "Settings pane",
               status: "fail",
               details: "clipped",
               evidence: ["qa-evidence/a.png"],
               check: "c2",
               gap: "Clipped pane",
               defect: "clip",
               blocked_by: ["TP-1"],
               environment: "live"
             }

      assert {:ok, %{steps: [%{environment: "fixture"}]}} =
               Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "environment" => "fixtures"}]})

      assert {:ok, %{steps: [%{environment: "host"}]}} =
               Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "environment" => "Host sandbox"}]})

      # Nothing is dropped: an environment that is not one of its words, a field the tool does not
      # name and an entry that is not a string are refused.
      assert Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "environment" => "staging"}]}) ==
               {:error, :invalid_step_environment}

      assert Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "score" => 3}]}) == {:error, :invalid_step_field}
      assert Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "blocked_by" => [1]}]}) == {:error, :invalid_evidence}
      assert Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "details" => 1}]}) == {:error, :invalid_steps}
      assert Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "check" => 1}]}) == {:error, :invalid_steps}

      assert {:ok, %{steps: [%{name: "a", status: "skipped", details: "", evidence: []}]}} =
               Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "SKIP"}]})

      assert {:ok, %{steps: [%{name: "a", status: "unprovable", details: "no app here"}]}} =
               Verdict.from_map(%{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "Unprovable", "details" => "no app here"}]})

      for steps <- [[%{"name" => " ", "status" => "pass"}], [%{"name" => "a", "status" => "maybe"}], [%{"status" => "pass"}], "a"] do
        assert Verdict.from_map(%{"verdict" => "pass", "steps" => steps}) == {:error, :invalid_steps}
      end
    end

    test "a blocked verdict carries needs_person, needs_dev_server and covered_by as the parsed JSON did" do
      assert {:ok, result} =
               Verdict.from_map(%{
                 "verdict" => "blocked",
                 "reason" => " The project's server was not running. ",
                 "needs_person" => "TRUE",
                 "needs_dev_server" => true,
                 "covered_by" => " tp-12 "
               })

      assert result == %{
               verdict: :blocked,
               summary: "",
               steps: [],
               findings: [],
               finding_details: [],
               reason: "The project's server was not running.",
               needs_person: true,
               needs_dev_server: true,
               covered_by: "TP-12"
             }

      assert {:ok, result} =
               Verdict.from_map(%{"verdict" => "blocked", "reason" => "x", "needs_person" => false, "needs_dev_server" => "no", "covered_by" => " "})

      refute Map.has_key?(result, :needs_person)
      refute Map.has_key?(result, :needs_dev_server)
      refute Map.has_key?(result, :covered_by)

      # A covered_by that names no ticket is refused, not dropped.
      assert Verdict.from_map(%{"verdict" => "blocked", "reason" => "x", "covered_by" => "the tools ticket"}) == {:error, :invalid_covered_by}
      assert Verdict.from_map(%{"verdict" => "blocked", "reason" => "x", "covered_by" => 12}) == {:error, :invalid_covered_by}
    end

    test "reads scope none on a pass" do
      assert {:ok, %{scope: :none}} = Verdict.from_map(%{"verdict" => "pass", "scope" => " None "})
      assert {:ok, result} = Verdict.from_map(%{"verdict" => "pass", "scope" => ""})
      refute Map.has_key?(result, :scope)
      assert Verdict.from_map(%{"verdict" => "pass", "scope" => "all"}) == {:error, :invalid_scope}
      assert Verdict.from_map(%{"verdict" => "pass", "score" => 3}) == {:error, :unknown_field}
    end

    test "a fail needs a finding or a failing step, and a blocked verdict a reason" do
      assert Verdict.from_map(%{"verdict" => "fail"}) == {:error, :missing_fail_findings}
      assert Verdict.from_map(%{"verdict" => "blocked", "reason" => " "}) == {:error, :missing_blocked_reason}
      assert Verdict.from_map(%{"verdict" => "fail", "findings" => {:bad}}) == {:error, :invalid_findings}
    end
  end

  describe "record/2" do
    test "sends a readable verdict to the QA process and refuses one it cannot read" do
      assert {:ok, %{"recorded" => true, "verdict" => "fail"}} = Verdict.record(%{"verdict" => "fail", "findings" => "Broken."}, self())
      assert_received {:qa_verdict, %{verdict: :fail, findings: ["Broken."]}}

      assert Verdict.record(%{"verdict" => "maybe"}, self()) == {:error, {:invalid_qa_verdict, :invalid_verdict}}
      refute_received {:qa_verdict, _result}
    end

    test "refuses any verdict while one of the pass's items is open, and records nothing" do
      assert {:error, {:invalid_qa_verdict, {:open_items, ["i2"]} = reason}} = Verdict.record(%{"verdict" => "pass"}, self(), open_items: ["i2"])
      assert Verdict.describe_error(reason) =~ "items i2 are still open"
      refute_received {:qa_verdict, _result}
      assert {:ok, %{"recorded" => true}} = Verdict.record(%{"verdict" => "fail", "findings" => "Broken."}, self(), open_items: [])
    end

    test "is unavailable without a process to record to" do
      assert Verdict.record(%{"verdict" => "pass"}, nil, open_items: ["i1"]) == {:error, :qa_verdict_unavailable}
      assert Verdict.record(%{"verdict" => "pass"}, nil) == {:error, :qa_verdict_unavailable}
    end
  end

  describe "to_map/1 and from_record/1" do
    test "a result travels as the tool's arguments and reads back to the same result" do
      args = %{
        "verdict" => "fail",
        "summary" => "It broke.",
        "steps" => [%{"name" => "Open it", "status" => "fail", "details" => "blank", "environment" => "fixture"}],
        "findings" => [%{"summary" => "Blank", "step" => "Open it"}, "A line"],
        "covered_by" => "TP-4"
      }

      {:ok, result} = Verdict.from_map(args)
      assert Verdict.to_map(result)["findings"] == [%{"summary" => "Blank", "step" => "Open it"}, "A line"]
      assert {:ok, ^result} = result |> Verdict.to_map() |> Verdict.from_record()

      # Findings with no details travel as their lines.
      assert Verdict.to_map(%{verdict: :fail, summary: "", steps: [], findings: ["One"]})["findings"] == ["One"]
    end

    test "only Symphony's own record takes a step's needs, the design check's judgment and inconclusive" do
      step = %{"name" => "Walkthrough step 1", "status" => "unprovable", "needs" => ["the tool qa_drag"]}
      record = %{"verdict" => "inconclusive", "steps" => [step], "design" => %{"status" => "pass", "checks" => []}}

      assert {:ok, read} = Verdict.from_record(record)
      assert %{verdict: :inconclusive, steps: [%{needs: ["the tool qa_drag"]}]} = read
      assert read.design == %{status: "pass", checks: [], details: nil}
      assert Verdict.from_map(record) == {:error, :unknown_field}
      assert Verdict.from_map(Map.delete(record, "design")) == {:error, :invalid_verdict}
      assert Verdict.from_map(%{"verdict" => "pass", "steps" => [step]}) == {:error, :invalid_step_field}

      for design <- [%{"checks" => []}, %{"status" => "pass", "checks" => [1]}, %{"status" => "pass", "details" => 2}, "pass"] do
        assert Verdict.from_record(%{"verdict" => "pass", "design" => design}) == {:error, :invalid_design}
      end

      assert Verdict.from_record(%{"verdict" => "pass", "steps" => [Map.put(step, "needs", [1])]}) == {:error, :invalid_evidence}
      assert Verdict.from_record("pass") == {:error, :not_a_json_object}
    end
  end

  test "the tool spec names the verdict's fields" do
    spec = Verdict.tool_spec()

    assert spec["name"] == Verdict.tool_name()
    assert spec["name"] == "qa_verdict"
    assert spec["inputSchema"]["required"] == ["verdict"]

    assert Enum.sort(Verdict.tool_arguments()) ==
             ~w(covered_by findings needs_dev_server needs_person reason scope steps summary verdict)

    assert Map.keys(spec["inputSchema"]["properties"]["findings"]["items"]["properties"]) |> Enum.sort() ==
             ~w(actual evidence expected step summary viewport)
  end

  test "describe_error/1 says what was wrong in a sentence" do
    for {reason, text} <- [
          {:empty_response, "the answer was empty."},
          {:no_verdict_object, "the answer had no verdict tool call and no JSON verdict object."},
          {:not_a_json_object, "the verdict must be a JSON object."},
          {:invalid_verdict, "`verdict` must be one of pass, fail or blocked."},
          {:invalid_steps, "each step must be an object with a non-empty `name` and a `status` of pass, fail, blocked, skipped or unprovable."},
          {:invalid_findings, "`findings` must be a list of findings."},
          {:invalid_finding, "each finding must be a sentence, or an object with a `summary` or the `actual` result."},
          {:missing_fail_findings, "a fail needs at least one finding or failing step."},
          {:missing_blocked_reason, "a blocked verdict needs a non-empty `reason`."},
          {:unknown_field, "the verdict names a field the tool does not take; use only the fields of the valid shape."},
          {:invalid_step_field, "a step names a field the tool does not take; a step takes name, status, details, evidence, environment, check, gap, blocked_by and defect."},
          {:invalid_finding_field, "a finding names a field the tool does not take; a finding takes summary, step, viewport, expected, actual and evidence."},
          {:invalid_step_environment, "a step's `environment` must be the word this pass's instructions give for its product, or `host`."},
          {:invalid_evidence, "`evidence` and `blocked_by` must be lists of strings."},
          {:invalid_scope, "`scope` must be none, or left out."},
          {:invalid_covered_by, "`covered_by` must be a ticket identifier such as TP-12, or left out."},
          {:invalid_design, "`design` must be an object with a `status`, `checks` as a list of strings and `details` as a string."},
          {:other, ":other."}
        ] do
      assert Verdict.describe_error(reason) == text
    end
  end
end
