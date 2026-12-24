defmodule SymphonyElixir.CheckProofTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CheckProof
  alias SymphonyElixir.TicketEvents.Types

  defp check(id, proved_by, state \\ :proved),
    do: %{id: id, kind: "outcome", statement: "It works.", proof: "test", state: state, proved_by: proved_by, waived: nil, reopened: nil}

  defp by_test(id, test), do: check(id, %{by: "test", test: test, evidence: nil})
  defp by_attached(id, evidence), do: check(id, %{by: "attached", test: nil, evidence: evidence})

  defp unproved(claims, checkout \\ []) do
    file? = Keyword.get(checkout, :file?, fn _path -> true end)
    CheckProof.unproved(claims, file?, Keyword.get(checkout, :searched, fn _claim -> nil end), Keyword.get(checkout, :missing_test, fn _claim -> nil end))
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

  test "a proof by a test holds while the checkout holds the test, whatever ran it: a test no step of a run can run too" do
    linux_host = "scripts/ci/linux-host-e2e.sh: the answer taken back"
    claims = CheckProof.claims([by_test("c1", "test/a_test.exs: adds"), by_test("c2", linux_host), by_test("c3", "test/a_test.exs: works")], [])
    missing = fn claim -> if claim.id == "c1", do: "`adds` is not in `test/a_test.exs`" end

    assert unproved(claims) == []

    assert [%{id: "c1", unproved: %{reason: "test_not_found", text: "test not found: `adds` is not in `test/a_test.exs`."}}] =
             unproved(claims, missing_test: missing)
  end

  test "a test that names no file and an attachment that names nothing are unproved with their reason" do
    claims = CheckProof.claims([by_test("c2", "Describe the test"), by_attached("c3", "")], [])

    assert [
             %{id: "c2", unproved: %{reason: "test_not_found", text: not_found}},
             %{id: "c3", unproved: %{reason: "nothing_attached", text: "nothing is attached:" <> _rest}}
           ] = unproved(claims)

    assert not_found =~ "test not found: the proof names no test file (`Describe the test`)"
  end

  test "an attached file of the repository holds while the checkout has it" do
    claims = CheckProof.claims([by_attached("c4", ".github/workflows/ci.yml")], [])

    assert unproved(claims, file?: &(&1 == ".github/workflows/ci.yml")) == []

    assert [%{id: "c4", unproved: %{reason: "attachment_removed", text: "the attached file `.github/workflows/ci.yml` is not on the branch any more."}}] =
             unproved(claims, file?: fn _path -> false end)
  end
end
