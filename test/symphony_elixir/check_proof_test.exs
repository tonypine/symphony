defmodule SymphonyElixir.CheckProofTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CheckProof
  alias SymphonyElixir.TicketEvents.Types

  defp check(id, proved_by, state \\ :proved),
    do: %{id: id, kind: "outcome", statement: "It works.", proof: "test", state: state, proved_by: proved_by, waived: nil, reopened: nil}

  defp by_test(id, test), do: check(id, %{by: "test", test: test, evidence: nil})
  defp by_attached(id, evidence), do: check(id, %{by: "attached", test: nil, evidence: evidence})

  defp tests_ran(files, extra \\ %{}), do: %{id: "t", type: "tests.ran", payload: Map.merge(%{passed: 1, failed: 0, skipped: 0, files: files, failed_files: []}, extra)}

  defp test_step(id, payload),
    do: %{id: "s", type: "step.completed", payload: Map.merge(%{step_id: id, title: "Tests", mode: "machine", outcome: "passed"}, payload)}

  defp faults(claims, events, file? \\ fn _path -> true end), do: Map.new(CheckProof.unproved(claims, events, file?), &{&1.id, &1.unproved.reason})

  test "the reasons a proof does not hold are the ones a check.reopened takes" do
    assert CheckProof.reasons() == ~w(skipped never_ran failed test_not_found attachment_removed nothing_attached found_again)
    reopened = %{check_id: "c1", reason: "skipped", text: "x"}
    assert {:ok, _payload} = Types.validate("check.reopened", reopened, :machine, nil)
    assert {:error, {:invalid_payload, [:reason]}} = Types.validate("check.reopened", %{reopened | reason: "odd"}, :machine, nil)
    assert {:error, {:not_allowed, _why}} = Types.validate("check.reopened", reopened, :agent, "implementation")
  end

  test "a proved removed check rests on its search, whoever recorded the proof, and holds while the search finds nothing" do
    removed = fn id, by -> id |> check(%{by: by, test: nil, evidence: nil}) |> Map.merge(%{type: "removed", proof: "search", search: "workpad"}) end
    claims = CheckProof.claims([removed.("c1", "search"), removed.("c2", "attached"), Map.put(removed.("c3", "search"), :state, :open)], [])
    assert Enum.map(claims, &{&1.id, &1.rests_on}) == [{"c1", %{search: "workpad"}}, {"c2", %{search: "workpad"}}]

    assert CheckProof.unproved(claims, [], fn _path -> true end) == []
    searched = fn claim -> if claim.id == "c2", do: "the search for `workpad` still finds it in: lib/pad.ex." end

    assert [%{id: "c2", unproved: %{reason: "found_again", text: "the search for `workpad` still finds it in: lib/pad.ex."}}] =
             CheckProof.unproved(claims, [], fn _path -> true end, searched)
  end

  test "a proof's test file is the path its test opens with" do
    assert CheckProof.test_file("apps/worker/test/heartbeat.test.ts: schedules one repeating job") == "apps/worker/test/heartbeat.test.ts"
    assert CheckProof.test_file("./test/x_test.exs:12") == "test/x_test.exs"
    assert CheckProof.test_file("test/x_test.exs › shows the plan") == "test/x_test.exs"
    assert CheckProof.test_file("plan_test.exs") == "plan_test.exs"
    assert CheckProof.test_file("TimelineKeysTests testItWorks") == nil
    assert CheckProof.test_file(nil) == nil
  end

  test "claims are the proofs by a test and by an attachment that names no event of the ticket" do
    checks = [
      by_test("c1", "test/a_test.exs: works"),
      by_test("c2", "the describe the test"),
      by_attached("c3", "event-1"),
      by_attached("c4", ".github/workflows/ci.yml"),
      by_attached("c5", nil),
      by_attached("c6", "../outside"),
      check("c7", %{by: "qa", test: nil, evidence: nil}),
      check("c8", nil, :open)
    ]

    claims = CheckProof.claims(checks, [%{id: "event-1", type: "evidence", payload: %{caption: "x"}}])

    assert Enum.map(claims, &{&1.id, &1.rests_on}) == [
             {"c1", %{test: "test/a_test.exs"}},
             {"c2", %{unproved: "test_not_found"}},
             {"c4", %{file: ".github/workflows/ci.yml"}},
             {"c5", %{unproved: "nothing_attached"}},
             {"c6", %{unproved: "nothing_attached"}}
           ]
  end

  test "a proof by a test holds when the newest run Symphony saw of its file passed with nothing skipped" do
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: works")], [])

    assert faults(claims, [tests_ran(["test/a_test.exs", "test/b_test.exs"])]) == %{}
    assert faults(claims, [test_step("tests_changed", %{test_files: ["test/a_test.exs"], tests_skipped: 0})]) == %{}
    # A stored payload may have kept string keys.
    assert faults(claims, [%{id: "t", type: "tests.ran", payload: %{"files" => ["test/a_test.exs"], "failed_files" => [], "skipped" => 0}}]) == %{}
    # The newest run is the one that counts.
    assert faults(claims, [tests_ran(["test/a_test.exs"], %{skipped: 2}), tests_ran(["test/a_test.exs"])]) == %{}
    # Another file's failure in the same run is not this file's.
    assert faults(claims, [tests_ran(["test/a_test.exs", "test/b_test.exs"], %{failed: 1, failed_files: ["test/b_test.exs"]})]) == %{}
  end

  test "a skipped test proves nothing: a run that skipped a test leaves the check unproved, saying so" do
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: works")], [])

    assert [%{id: "c1", unproved: %{reason: "skipped", text: text}}] =
             CheckProof.unproved(claims, [tests_ran(["test/a_test.exs"]), tests_ran(["test/a_test.exs"], %{skipped: 3})], fn _path -> true end)

    # A fault is kept on the ticket, for a person and a run of any harness: it names no tool.
    assert text =~ "skipped: the agent's test run that ran `test/a_test.exs` skipped 3 test(s)"
    assert text =~ "run `test/a_test.exs` alone with your tool that runs tests when the skipped tests are another file's"

    step = test_step("tests_changed", %{test_files: ["test/a_test.exs"], tests_skipped: 1})
    assert [%{unproved: %{reason: "skipped", text: "skipped: the step `tests_changed` that ran" <> _rest}}] = CheckProof.unproved(claims, [step], fn _path -> true end)

    failed_other = tests_ran(["test/a_test.exs", "test/b_test.exs"], %{failed: 1, skipped: 1, failed_files: ["test/b_test.exs"]})
    assert faults(claims, [failed_other]) == %{"c1" => "skipped"}
    # A step that skipped tests and names every one it skipped, none in this file (a Go package's
    # skips are in other files), skipped none of this file's.
    other_files = test_step("tests_changed", %{test_files: ["test/a_test.exs"], tests_skipped: 23, tests_not_run: []})
    assert faults(claims, [other_files]) == %{}
  end

  test "a test no run of Symphony was given never ran, and an empty manifest is named as why" do
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: works"), by_test("c2", ".github/workflows/ci.yml: ci-gate runs")], [])

    unseen = [
      tests_ran(["test/b_test.exs"]),
      # An agent's own step, and a machine step that names no test file, are no test run.
      %{id: "a", type: "step.completed", payload: %{step_id: "code", mode: "delegated", outcome: "passed", test_files: ["test/a_test.exs"]}},
      test_step("build", %{}),
      %{id: "n", type: "note", payload: %{text: "ran test/a_test.exs, all green"}},
      %{id: "o", type: "tests.ran", payload: %{passed: 4, failed: 0}}
    ]

    found = CheckProof.unproved(claims, unseen, fn _path -> true end)
    assert [%{id: "c1", unproved: %{reason: "never_ran", text: text}}, %{id: "c2", unproved: %{reason: "never_ran"}}] = found
    assert text == "never ran: no test step of Symphony and no test run of an agent's ran `test/a_test.exs`. Run it with your tool that runs tests."

    empty = test_step("tests_changed", %{outcome: "empty", reason: "the repository's manifest has no test runner"})
    found = CheckProof.unproved(claims, unseen ++ [empty], fn _path -> true end)
    assert [%{unproved: %{reason: "never_ran", text: text}} | _rest] = found
    assert text == "never ran: the repository's manifest has no test runner, so Symphony ran no test of `test/a_test.exs`."

    # A later end of the step that is not empty is the one read.
    ran = test_step("tests_changed", %{test_files: ["test/b_test.exs"], tests_skipped: 0})
    found = CheckProof.unproved(claims, [empty, ran], fn _path -> true end)
    assert [%{unproved: %{text: "never ran: no test step" <> _rest}} | _other] = found
  end

  test "a failed file, a test that names no file and an attachment that names nothing are unproved with their reason" do
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: works"), by_test("c2", "Describe the test"), by_attached("c3", "")], [])
    failed = test_step("tests_changed", %{outcome: "failed", test_files: ["test/a_test.exs"], failed_files: ["test/a_test.exs"], tests_skipped: 0})

    assert [
             %{id: "c1", unproved: %{reason: "failed", text: "failed: the step `tests_changed` failed `test/a_test.exs`."}},
             %{id: "c2", unproved: %{reason: "test_not_found", text: not_found}},
             %{id: "c3", unproved: %{reason: "nothing_attached", text: "nothing is attached:" <> _rest}}
           ] = CheckProof.unproved(claims, [failed], fn _path -> true end)

    assert not_found =~ "test not found: the proof names no test file (`Describe the test`)"
  end

  test "an attached file of the repository holds while the checkout has it" do
    claims = CheckProof.claims([by_attached("c4", ".github/workflows/ci.yml")], [])

    assert faults(claims, [], &(&1 == ".github/workflows/ci.yml")) == %{}

    assert [%{id: "c4", unproved: %{reason: "attachment_removed", text: "the attached file `.github/workflows/ci.yml` is not on the branch any more."}}] =
             CheckProof.unproved(claims, [], fn _path -> false end)
  end

  test "a test the checkout does not hold is not found, whatever ran" do
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: adds"), by_test("c2", "test/a_test.exs: works")], [])
    missing = fn claim -> if claim.id == "c1", do: "`adds` is not in `test/a_test.exs`" end

    assert [%{id: "c1", unproved: %{reason: "test_not_found", text: "test not found: `adds` is not in `test/a_test.exs`."}}] =
             CheckProof.unproved(claims, [tests_ran(["test/a_test.exs"])], fn _path -> true end, fn _claim -> nil end, missing)
  end

  test "with the tests a run left out named, only a proof by one of them, or by a file left out whole, proves nothing" do
    left_out = [%{file: "test/a_test.exs", line: 9, name: "a shift needs Redis"}, %{"file" => "test/b_test.exs"}]
    run = tests_ran(["test/a_test.exs", "test/b_test.exs"], %{skipped: 2, tests_not_run: left_out})
    skipped? = fn test -> match?([%{unproved: %{reason: "skipped"}}], CheckProof.unproved(CheckProof.claims([by_test("c1", test)], []), [run], fn _path -> true end)) end

    for test <- [
          "test/a_test.exs: a shift needs Redis",
          "test/a_test.exs: needs Redis",
          ~s(test/a_test.exs › "a shift needs Redis"),
          "test/a_test.exs: test a shift needs Redis",
          "test/a_test.exs:9",
          "test/b_test.exs: anything"
        ],
        do: assert(skipped?.(test), test)

    for test <- ["test/a_test.exs", "test/a_test.exs: adds", "test/a_test.exs:99", "test/a_test.exs: Redis is there"], do: refute(skipped?.(test), test)
  end
end
