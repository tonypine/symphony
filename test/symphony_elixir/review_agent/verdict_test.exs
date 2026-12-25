defmodule SymphonyElixir.ReviewAgent.VerdictTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.ArgumentShape
  alias SymphonyElixir.TestSupport.ReviewTrace

  alias SymphonyElixir.ReviewAgent.Verdict

  defp finding(overrides) do
    Map.merge(
      %{
        "summary" => "Handle the empty list.",
        "file" => "lib/app.ex",
        "line_range" => [3, 4],
        "quoted_snippet" => "def run([]), do: :ok",
        "suggested_fix" => "Return an error."
      },
      overrides
    )
  end

  defp line_range(range) do
    assert {:ok, %{findings: [%{line_range: line_range}]}} =
             Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{"line_range" => range})]})

    line_range
  end

  describe "from_map/1" do
    test "reads a verdict word in another case, with spaces or dashes, or a synonym" do
      for {word, verdict} <- [
            {"approve", :approve},
            {"Approved", :approve},
            {" APPROVE ", :approve},
            {"request_changes", :request_changes},
            {"request-changes", :request_changes},
            {"Request Changes", :request_changes},
            {"changes_requested", :request_changes},
            {"request_change", :request_changes},
            {"blocked", :block},
            {"Block", :block}
          ] do
        decoded = %{"verdict" => word, "comments" => ["note"], "reason" => "Unsafe.", "trace" => ReviewTrace.trace()}
        assert {:ok, %{verdict: ^verdict}} = Verdict.from_map(decoded), "#{inspect(word)} should read as #{verdict}"
      end
    end

    test "refuses a verdict word with no single reading" do
      for word <- ["maybe", "", "lgtm", nil, 1] do
        assert {:error, :invalid_verdict} = Verdict.from_map(%{"verdict" => word})
      end
    end

    test "reads a line range given as one line, a span, a reversed pair or an object" do
      assert line_range([3, 4]) == {3, 4}
      assert line_range([15, 12]) == {12, 15}
      assert line_range([7]) == {7, 7}
      assert line_range(12) == {12, 12}
      assert line_range("12") == {12, 12}
      assert line_range("12-15") == {12, 15}
      assert line_range("L12-L15") == {12, 15}
      assert line_range("15 - 12") == {12, 15}
      assert line_range("12:15") == {12, 15}
      assert line_range(["12", "15"]) == {12, 15}
      assert line_range(%{"start" => 12, "end" => 15}) == {12, 15}
      assert line_range(%{"start" => "9"}) == {9, 9}
    end

    test "refuses a line range with no positive line in it" do
      refused = [nil, 0, -3, "", "twelve", "12-", "12a", [0, 3], ["x", 3], ["0", 3], [1, 2, 3], [], %{"end" => 4}, %{"start" => 1.5}, 2.0]

      for range <- refused do
        assert {:error, :invalid_finding_line_range} =
                 Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{"line_range" => range})]}),
               "#{inspect(range)} should be refused"
      end
    end

    test "keeps a finding's recorded decision, upcased, and drops a blank one" do
      assert {:ok, %{findings: [%{decision: "D2"}]}} =
               Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{"decision" => " d2 "})]})

      assert {:ok, %{findings: [kept]}} =
               Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{"decision" => "  "})]})

      refute Map.has_key?(kept, :decision)
    end

    test "trims comments and drops the blank ones, and refuses a comment that is not a string" do
      assert {:ok, %{verdict: :approve, comments: ["Nit."], findings: []} = result} =
               Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "comments" => [" Nit. ", ""]})

      refute Map.has_key?(result, :reason)
      assert {:error, :invalid_comments} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "comments" => [" Nit. ", 3]})
    end

    # The refused calls of the reviews of TP-1584 and TP-1697: `"comments": <parameter name="comments">["c2: grep...`,
    # a list of sentences the model wrote as text, which made the whole call no JSON.
    test "takes comments as text, one note to a line, as its schema asks for them" do
      assert %{"type" => "string"} = Verdict.tool_spec()["inputSchema"]["properties"]["comments"]

      text = "c2: grep for after_merge / 'after the merge' across lib/ finds nothing.\n\n- c1: \"answer.ex\" builds each check as a fresh map.\n * No coverage was removed."

      assert {:ok, %{comments: comments}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "comments" => text})

      assert comments == [
               "c2: grep for after_merge / 'after the merge' across lib/ finds nothing.",
               "c1: \"answer.ex\" builds each check as a fresh map.",
               "No coverage was removed."
             ]

      assert {:ok, %{comments: []}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "comments" => " \n"})
    end

    test "refuses a field the tool does not name, on the verdict or a finding, and a decision that is not text" do
      assert {:error, :unknown_field} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "score" => 3})

      assert {:error, :invalid_finding_field} =
               Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{"severity" => "high"})]})

      assert {:error, :invalid_finding_decision} =
               Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{"decision" => 2})]})
    end

    test "keeps a trimmed reason on any verdict and requires one for block" do
      assert {:ok, %{reason: "Fine."}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "reason" => " Fine. "})
      assert {:ok, %{verdict: :block, reason: "Unsafe."}} = Verdict.from_map(%{"verdict" => "block", "reason" => " Unsafe. "})
      assert {:error, :missing_block_reason} = Verdict.from_map(%{"verdict" => "block", "reason" => "  "})
      assert {:error, :missing_block_reason} = Verdict.from_map(%{"verdict" => "block"})
    end

    test "keeps the trimmed files the reviewer did not read, and leaves them out when it read everything" do
      assert {:ok, %{unread_files: ["lib/a.ex", "lib/b.ex"]}} =
               Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "unread_files" => [" lib/a.ex ", "", "lib/b.ex", "lib/a.ex"]})

      assert {:ok, result} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "unread_files" => []})
      refute Map.has_key?(result, :unread_files)

      assert {:error, :invalid_unread_files} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "unread_files" => "lib/a.ex"})
      assert {:error, :invalid_unread_files} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "unread_files" => [3]})
    end

    test "refuses malformed comments, findings and finding fields" do
      assert {:error, :not_a_json_object} = Verdict.from_map(["approve"])
      assert {:error, :invalid_comments} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "comments" => %{"note" => 1}})
      assert {:error, :invalid_findings} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "findings" => %{}})
      assert {:error, :invalid_finding} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "findings" => ["text"]})
      assert {:error, :missing_request_changes_comments} = Verdict.from_map(%{"verdict" => "request_changes"})

      for {field, error} <- [
            {"summary", :invalid_finding_summary},
            {"file", :invalid_finding_file},
            {"quoted_snippet", :invalid_finding_quoted_snippet},
            {"suggested_fix", :invalid_finding_suggested_fix}
          ] do
        assert {:error, ^error} = Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{field => " "})]})
        assert {:error, ^error} = Verdict.from_map(%{"verdict" => "request_changes", "findings" => [finding(%{field => 7})]})
      end
    end
  end

  describe "the plan's checks" do
    defp check(id, proved), do: %{"id" => id, "proved" => proved, "evidence" => "Read #{id}."}

    @plan [plan_checks: ["c1", "c2", "c3"]]

    test "approve is refused while a check of the plan is unstated or stated unproved, naming the open ids" do
      assert {:error, {:unproved_checks, ["c1", "c2", "c3"]}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace()}, @plan)

      checks = [check("c1", true), check("C2", true), check("c3", false)]
      assert {:error, {:unproved_checks, ["c3"]}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "checks" => checks}, @plan)

      checks = [check("c1", true), check("c2", true)]
      assert {:error, {:unproved_checks, ["c3"]}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "checks" => checks}, @plan)
    end

    test "approve with every check proved records each statement" do
      checks = [check("c1", true), check("c2", true), check("c3", true)]

      assert {:ok, %{verdict: :approve, checks: [%{id: "c1", proved: true, evidence: "Read c1."} | _rest]}} =
               Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "checks" => checks}, @plan)
    end

    test "request_changes may state a check unproved, and needs no statement of the others" do
      verdict = %{"verdict" => "request_changes", "comments" => ["c3 is not met."], "checks" => [check("c3", false)]}

      assert {:ok, %{verdict: :request_changes, checks: [%{id: "c3", proved: false}]}} = Verdict.from_map(verdict, @plan)
      assert {:ok, %{verdict: :request_changes} = result} = Verdict.from_map(Map.delete(verdict, "checks"), @plan)
      refute Map.has_key?(result, :checks)
    end

    test "a check the plan does not hold, or one not in the shape, is refused" do
      assert {:error, {:unknown_checks, ["c9"]}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace(), "checks" => [check("c9", true)]}, @plan)

      for checks <- [
            "c1",
            ["c1"],
            [%{"id" => "c1", "proved" => "yes", "evidence" => "x"}],
            [%{"id" => "c1", "proved" => true}],
            [%{"id" => " ", "proved" => true, "evidence" => "x"}],
            [%{"id" => "c1", "proved" => true, "evidence" => " "}],
            [Map.put(check("c1", true), "severity", "high")]
          ] do
        assert {:error, :invalid_checks} = Verdict.from_map(%{"verdict" => "request_changes", "comments" => ["x"], "checks" => checks}, @plan)
      end
    end

    test "a ticket with no plan asks for no checks, so an approve without any stands" do
      assert {:ok, %{verdict: :approve} = result} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace()})
      refute Map.has_key?(result, :checks)
      assert Verdict.plan_checks("issue-with-no-plan-#{System.unique_integer([:positive])}") == []
      assert Verdict.plan_checks(nil) == []
    end

    test "the tool refuses the approve and records nothing" do
      assert {:error, {:invalid_review_verdict, {:unproved_checks, ["c1", "c2", "c3"]}}} =
               Verdict.record(%{"verdict" => "approve", "trace" => ReviewTrace.trace()}, self(), @plan)

      refute_received {:review_verdict, _result}
    end
  end

  describe "the trace" do
    test "an approve without one, or with a major gap open, is refused" do
      approve = %{"verdict" => "approve"}
      assert {:error, :missing_trace} = Verdict.from_map(approve)
      assert {:error, {:open_majors, ["g1"]}} = Verdict.from_map(Map.put(approve, "trace", ReviewTrace.trace_with_gap()))

      still_open = Map.put(ReviewTrace.trace(), "earlier", [%{"id" => "r1f1", "state" => "partly", "proof" => "Half done."}])
      assert {:error, {:open_majors, ["r1f1"]}} = Verdict.from_map(Map.put(approve, "trace", still_open))

      minor = Map.put(approve, "trace", ReviewTrace.trace_with_gap("minor"))
      assert {:ok, %{verdict: :approve, trace: trace}} = Verdict.from_map(minor)
      assert %{segments: [%{id: "p1"}], gaps: [%{id: "g1", severity: "minor"}]} = trace
    end

    test "a major gap alone is reason enough to request changes; a minor one is not" do
      request = %{"verdict" => "request_changes"}
      assert {:ok, %{verdict: :request_changes, findings: [], trace: %{gaps: [%{id: "g1"}]}}} = Verdict.from_map(Map.put(request, "trace", ReviewTrace.trace_with_gap()))
      assert {:error, :missing_request_changes_comments} = Verdict.from_map(Map.put(request, "trace", ReviewTrace.trace_with_gap("minor")))
    end

    test "one that cannot be read is refused, whatever the verdict" do
      for verdict <- ["approve", "request_changes"], trace <- [%{"segments" => []}, "fine"] do
        assert {:error, {:invalid_trace, _why}} = Verdict.from_map(%{"verdict" => verdict, "comments" => ["x"], "trace" => trace})
      end
    end
  end

  describe "record/2" do
    test "sends a readable verdict to the reviewer process and tells the model to end its turn" do
      assert {:ok, %{"recorded" => true, "verdict" => "request_changes", "next" => next}} =
               Verdict.record(%{"verdict" => "Request-Changes", "findings" => [finding(%{"line_range" => "3-4"})]}, self())

      assert next =~ "End your turn"
      assert_received {:review_verdict, %{verdict: :request_changes, findings: [%{line_range: {3, 4}}]}}
    end

    test "returns the parser's error for a verdict it cannot read, and records nothing" do
      assert {:error, {:invalid_review_verdict, :invalid_verdict}} = Verdict.record(%{"verdict" => "maybe"}, self())
      refute_received {:review_verdict, _result}
    end

    test "refuses any verdict while one of the review's items is open, naming them, and records nothing" do
      for verdict <- [%{"verdict" => "approve", "trace" => ReviewTrace.trace()}, %{"verdict" => "block", "reason" => "Unsafe."}] do
        assert {:error, {:invalid_review_verdict, {:open_items, ["i1", "i3"]} = reason}} = Verdict.record(verdict, self(), open_items: ["i1", "i3"])
        assert Verdict.describe_error(reason) =~ "items i1, i3 are still open"
      end

      assert Verdict.describe_error({:open_items, ["i1"]}) =~ "i1 is still open"
      refute_received {:review_verdict, _result}
      assert {:ok, %{verdict: :approve}} = Verdict.from_map(%{"verdict" => "approve", "trace" => ReviewTrace.trace()}, open_items: [])
    end

    test "is unavailable without a reviewer process to record to" do
      assert {:error, :review_verdict_unavailable} = Verdict.record(%{"verdict" => "approve", "trace" => ReviewTrace.trace()}, nil)
    end
  end

  test "the tool spec is the contract: a verdict enum and evidence-backed findings" do
    spec = Verdict.tool_spec()

    assert spec["name"] == Verdict.tool_name()
    assert spec["name"] == "review_verdict"
    assert get_in(spec, ["inputSchema", "properties", "verdict", "enum"]) == ["approve", "request_changes", "block"]
    assert get_in(spec, ["inputSchema", "required"]) == ["verdict"]

    finding_schema = get_in(spec, ["inputSchema", "properties", "findings", "items"])
    assert finding_schema["required"] == ["summary", "file", "line_range", "quoted_snippet", "suggested_fix"]
    assert get_in(finding_schema, ["properties", "line_range", "minItems"]) == 2
    assert Enum.sort(Verdict.tool_arguments()) == ["checks", "comments", "findings", "reason", "trace", "unread_files", "verdict"]

    check_schema = get_in(spec, ["inputSchema", "properties", "checks", "items"])
    assert check_schema["required"] == ["id", "proved", "evidence"]
  end

  test "record/3 refuses an argument of another shape naming it, what was sent and what is taken" do
    refusal = fn args ->
      assert {:error, {:invalid_review_verdict, reason}} = Verdict.record(Map.put(args, "verdict", "request_changes"), self())
      Verdict.describe_error(reason)
    end

    assert refusal.(%{"comments" => %{"note" => "x"}}) == "`comments` must be one string, and you sent an object."
    assert refusal.(%{"unread_files" => "lib/a.ex"}) == "`unread_files` must be a list of strings, and you sent text: write the value itself, not text that holds it."
    assert refusal.(%{"findings" => "[{}]"}) =~ "`findings` must be a list, each item an object with `decision`, `file`, "
    assert refusal.(%{"findings" => [finding(%{}), "text"]}) =~ "`findings[1]` must be an object with "
    assert refusal.(%{"checks" => %{"id" => "c1"}}) =~ "`checks` must be a list, each item an object with `evidence`, `id`, `proved`, and you sent an object."
    assert refusal.(%{"comments" => "x", "trace" => "p1"}) =~ "`trace` must be an object with `earlier`, `gaps`, `segments`, and you sent text"

    # Of its shape, so refused for what it says.
    assert refusal.(%{"checks" => [%{"id" => "c1", "proved" => true, "evidence" => " "}]}) == Verdict.describe_error(:invalid_checks)
    assert refusal.(%{}) == Verdict.describe_error(:missing_request_changes_comments)
    refute_received {:review_verdict, _result}
  end

  test "the example a refusal shows is a verdict the tool takes, of its schema's shape" do
    assert {:ok, %{"recorded" => true}} = Verdict.record(Verdict.example(), self(), plan_checks: ["c1"])
    assert ArgumentShape.check(Verdict.tool_spec()["inputSchema"], Verdict.example()) == :ok
  end

  test "describe_error/1 names what to fix for every parser error" do
    {:error, decode_error} = Jason.decode("{")

    for {reason, text} <- [
          {:empty_response, "the reply was empty."},
          {:no_json_object, "the reply had no {{tool:review_verdict}} call and no JSON object."},
          {:not_a_json_object, "the verdict must be a JSON object."},
          {:invalid_verdict, "`verdict` must be one of approve, request_changes or block."},
          {:invalid_comments, "`comments` must be text, one note to a line."},
          {:invalid_unread_files, "`unread_files` must be a list of file paths."},
          {:invalid_findings, "`findings` must be a list of objects."},
          {:invalid_finding, "each finding must be an object."},
          {:invalid_finding_summary, "each finding needs a non-empty `summary`."},
          {:invalid_finding_file, "each finding needs a non-empty `file`."},
          {:invalid_finding_quoted_snippet, "each finding needs a non-empty `quoted_snippet`."},
          {:invalid_finding_suggested_fix, "each finding needs a non-empty `suggested_fix`."},
          {:invalid_finding_line_range, "each finding's `line_range` must be [start, end] with positive line numbers."},
          {:missing_block_reason, "a block needs a non-empty `reason`."},
          {:missing_request_changes_comments, "request_changes needs at least one finding, comment or major gap in its `trace`."},
          {{:invalid_trace, "`segments` must be a list"}, "`trace` could not be read: `segments` must be a list."},
          {:missing_trace, "approve needs the `trace` of the path the change lives on."},
          {{:open_majors, ["g1"]}, "approve needs a `trace` that leaves no major gap open, and g1 is. Request changes for it."},
          {{:open_majors, ["g1", "r1f1"]}, "approve needs a `trace` that leaves no major gap open, and g1, r1f1 are. Request changes for it."},
          {:unknown_field, "the verdict names a field the tool does not take; use only the fields of the valid shape."},
          {:invalid_finding_field, "a finding names a field the tool does not take; a finding takes summary, file, line_range, quoted_snippet, suggested_fix and decision."},
          {:invalid_finding_decision, "a finding's `decision` must be a recorded decision's id, such as D2."},
          {:invalid_checks, "`checks` must be a list of objects, each with a plan check's `id`, `proved` (true or false) and a non-empty `evidence`."},
          {{:unknown_checks, ["c9"]}, "`checks` names c9, which is not a check of the plan this review answers for; state only the checks the review's instructions name."},
          {{:unproved_checks, ["c3"]},
           "approve needs every check of the plan stated as proved in `checks`, and c3 is not. " <>
             "Prove each from the diff, its tests and the pull request's title and description, or request changes naming the check the change does not meet."},
          {{:unproved_checks, ["c1", "c3"]},
           "approve needs every check of the plan stated as proved in `checks`, and c1, c3 are not. " <>
             "Prove each from the diff, its tests and the pull request's title and description, or request changes naming the check the change does not meet."},
          {:something_else, ":something_else."}
        ] do
      assert Verdict.describe_error(reason) == text
    end

    assert Verdict.describe_error({:invalid_json, decode_error}) =~ "the JSON object did not parse ("
  end
end
