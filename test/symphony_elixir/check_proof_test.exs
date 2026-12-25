defmodule SymphonyElixir.CheckProofTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CheckProof
  alias SymphonyElixir.TicketEvents.Types

  @accepted "Name each test in `tests`, by its `file` and its `name` as the file writes it."

  defp check(id, proved_by, state \\ :proved),
    do: %{id: id, kind: "outcome", statement: "It works.", proof: "test", state: state, proved_by: proved_by, waived: nil, reopened: nil}

  defp by_test(id, test), do: check(id, %{by: "test", test: test, evidence: nil})
  defp by_attached(id, evidence), do: check(id, %{by: "attached", test: nil, evidence: evidence})

  defp unproved(claims, checkout \\ []) do
    file? = Keyword.get(checkout, :file?, fn _path -> true end)
    CheckProof.unproved(claims, file?, Keyword.get(checkout, :searched, fn _claim -> nil end), Keyword.get(checkout, :test_fault, fn _claim -> nil end))
  end

  test "the reasons a proof does not hold are ones a check.reopened takes, and so are those of an older ledger" do
    assert CheckProof.reasons() == ~w(test_not_found attachment_removed nothing_attached found_again)
    reopened = %{check_id: "c1", reason: "skipped", text: "x"}

    for reason <- ~w(skipped never_ran failed) ++ CheckProof.reasons(),
        do: assert({:ok, _payload} = Types.validate("check.reopened", %{reopened | reason: reason}, :machine, nil))

    assert {:error, {:invalid_payload, [:reason]}} = Types.validate("check.reopened", %{reopened | reason: "odd"}, :machine, nil)
    assert {:error, {:not_allowed, _why}} = Types.validate("check.reopened", reopened, :agent, "implementation")
  end

  test "a proved removed check rests on its search, whoever recorded the proof, and holds while the search finds nothing" do
    removed = fn id, by -> id |> check(%{by: by, test: nil, evidence: nil}) |> Map.merge(%{type: "removed", proof: "search", search: "workpad"}) end
    claims = CheckProof.claims([removed.("c1", "search"), removed.("c2", "attached"), Map.put(removed.("c3", "search"), :state, :open)], [])
    assert Enum.map(claims, &{&1.id, &1.rests_on}) == [{"c1", %{search: "workpad"}}, {"c2", %{search: "workpad"}}]

    assert unproved(claims) == []
    searched = fn claim -> if claim.id == "c2", do: "the search for `workpad` still finds it in: lib/pad.ex." end

    assert [%{id: "c2", unproved: %{reason: "found_again", text: "the search for `workpad` still finds it in: lib/pad.ex."}}] =
             unproved(claims, searched: searched)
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
      check("c8", nil, :open),
      check("c9", %{by: "test", test: nil, evidence: nil})
    ]

    claims = CheckProof.claims(checks, [%{id: "event-1", type: "evidence", payload: %{caption: "x"}}])

    assert Enum.map(claims, &{&1.id, &1.rests_on}) == [
             {"c1", %{test: "test/a_test.exs", tests: ["test/a_test.exs: works"]}},
             {"c2", %{unproved: "test_not_found"}},
             {"c4", %{file: ".github/workflows/ci.yml"}},
             {"c5", %{unproved: "nothing_attached"}},
             {"c6", %{unproved: "nothing_attached"}},
             {"c9", %{unproved: "test_not_found"}}
           ]
  end

  test "a proof by a test holds while the checkout holds the test, whatever ran it: a test no step of a run can run too" do
    linux_host = "scripts/ci/linux-host-e2e.sh: the answer taken back"
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: adds"), by_test("c2", linux_host), by_test("c3", "test/a_test.exs: works")], [])
    fault = fn claim -> CheckProof.test_fault(claim.rests_on.tests, &if(&1 == "test/a_test.exs: adds", do: "`adds` is not in `test/a_test.exs`")) end

    assert unproved(claims) == []

    assert [%{id: "c1", unproved: %{reason: "test_not_found", text: "test not found: `adds` is not in `test/a_test.exs`. " <> @accepted}}] =
             unproved(claims, test_fault: fault)
  end

  test "a test that names no file and an attachment that names nothing are unproved with their reason" do
    claims = CheckProof.claims([by_test("c2", "Describe the test"), by_attached("c3", "")], [])

    assert [
             %{id: "c2", unproved: %{reason: "test_not_found", text: not_found}},
             %{id: "c3", unproved: %{reason: "nothing_attached", text: "nothing is attached:" <> _rest}}
           ] = unproved(claims)

    assert not_found == "test not found: the proof names no test file (`Describe the test`). " <> @accepted
  end

  test "a proof names one test or several, by file and name, or one as a text, as a run or the ledger writes it" do
    assert CheckProof.tests(%{tests: [%{file: "./test/a_test.exs", name: " adds\n   two "}, %{file: "b.test.ts"}]}) ==
             [%{file: "test/a_test.exs", name: "adds two"}, %{file: "b.test.ts", name: nil}]

    assert CheckProof.tests(%{"tests" => [%{"file" => "b.test.ts", "name" => "keeps `a`"}, %{"name" => "no file"}, %{"file" => " "}, "b.test.ts"]}) ==
             [%{file: "b.test.ts", name: "keeps `a`"}]

    assert CheckProof.tests(%{"test" => " a_test.exs: adds\n two "}) == ["a_test.exs: adds two"]
    assert CheckProof.tests(%{tests: [], test: "a_test.exs"}) == ["a_test.exs"]
    for none <- [%{}, %{test: nil}, %{test: " "}, %{tests: []}], do: assert({CheckProof.tests(none), CheckProof.text(none)} == {[], nil})
  end

  test "an event keeps the tests, and the first of them as the one test an older build reads" do
    tests = [%{file: "./a.test.ts", name: "opens; closes"}, %{file: "b.test.ts"}]
    recorded = CheckProof.recorded(%{check_id: "c1", by: "test", tests: tests})
    assert recorded == %{check_id: "c1", by: "test", test: "a.test.ts: opens; closes", tests: [%{file: "a.test.ts", name: "opens; closes"}, %{file: "b.test.ts"}]}
    assert CheckProof.text(recorded) == "a.test.ts: opens; closes; b.test.ts"
    assert {:ok, ^recorded} = Types.validate("check.proved", recorded, :agent, "implementation")
    assert CheckProof.test_file(recorded.test) == "a.test.ts"

    # A name too long for the one test leaves its file, which proves by itself.
    long = String.duplicate("x", 495)
    assert %{test: "a.test.ts", tests: [%{name: ^long}]} = CheckProof.recorded(%{tests: [%{file: "a.test.ts", name: long}]})

    assert CheckProof.recorded(%{by: "test", test: " a_test.exs ", tests: []}) == %{by: "test", test: "a_test.exs"}
    assert CheckProof.recorded(%{by: "test", tests: []}) == %{by: "test"}
  end

  test "a proof by several tests holds when each is there, and says every one that is not" do
    tests = [%{file: "a.test.ts", name: "adds"}, %{file: "b.test.ts", name: nil}, "c_test.exs: works"]
    assert CheckProof.test_fault(tests, fn _test -> nil end) == nil

    assert CheckProof.test_fault(tests, &if(&1 != hd(tests), do: "`it` is gone")) == "test not found: `it` is gone; `it` is gone. " <> @accepted
    assert CheckProof.test_fault([], fn _test -> nil end) == "test not found: the proof names no test. " <> @accepted
    assert CheckProof.test_fault(["adds"], fn _test -> nil end) =~ "names no test file (`adds`)"
    assert CheckProof.test_fault(["adds"], fn _test -> nil end, file: :optional) == nil

    # Several files in one text are no test's name.
    assert [%{unproved: %{text: text}}] = [by_test("c2", "a.test.ts; b.test.ts")] |> CheckProof.claims([]) |> unproved()
    assert text == "test not found: the proof names no test file (`a.test.ts; b.test.ts`). " <> @accepted
  end

  test "an attached file of the repository holds while the checkout has it" do
    claims = CheckProof.claims([by_attached("c4", ".github/workflows/ci.yml")], [])

    assert unproved(claims, file?: &(&1 == ".github/workflows/ci.yml")) == []

    assert [%{id: "c4", unproved: %{reason: "attachment_removed", text: "the attached file `.github/workflows/ci.yml` is not on the branch any more."}}] =
             unproved(claims, file?: fn _path -> false end)
  end
end
