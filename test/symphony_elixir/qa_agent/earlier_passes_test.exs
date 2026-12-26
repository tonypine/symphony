defmodule SymphonyElixir.QaAgent.EarlierPassesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaAgent.EarlierPasses
  alias SymphonyElixir.TicketEvents.Event

  @no_clone Path.join(System.tmp_dir!(), "earlier-passes-no-clone")

  defp event(type, payload, attrs \\ %{}), do: struct!(%Event{type: type, payload: payload, actor: %{kind: :machine}}, attrs)

  defp verdict(outcome, head, steps, extra \\ %{}), do: event("verdict.recorded", Map.merge(%{kind: "qa", outcome: outcome, head: head, steps: steps}, extra))

  defp step(name, status, details \\ nil), do: %{name: name, status: status, details: details}

  defp finding(id, description, attrs \\ %{}),
    do: event("finding.recorded", %{description: description}, Map.merge(%{id: id, actor: %{kind: :agent, run_id: "run", run_kind: "qa"}}, attrs))

  defp resolved(id, finding_id, how), do: event("finding.resolved", %{finding_id: finding_id, how: how}, %{id: id, head_sha: "feedbeef00001111"})

  defp fact(events, job \\ %{}, pass_name \\ "the other playbooks"),
    do: EarlierPasses.fact(events, Map.merge(%{sha: "head", workspace_path: @no_clone}, job), pass_name)

  test "a ticket no QA pass judged has none: no verdict, one that judged nothing, another kind's, a signal's" do
    assert fact([]) == nil
    assert fact([verdict("blocked", "a", [step("Step 1", "blocked", "no app")]), verdict("skip", "a", [])]) == nil
    assert fact([event("verdict.recorded", %{kind: "code_review", outcome: "fail"}), verdict("fail", "a", [], %{signal: "qa fail"})]) == nil
    assert EarlierPasses.section(nil, :plan) == ""
  end

  describe "approved/4" do
    defp approved(events, steps, open_checks \\ [], attrs \\ %{}, pass_name \\ "the other playbooks"),
      do: EarlierPasses.approved(events, Map.merge(%{sha: "head", workspace_path: @no_clone, journey: %{steps: steps}}, attrs), pass_name, open_checks)

    defp design(status, run_id), do: event("step.completed", %{step_id: "design_check", result: %{status: status}}, %{run_id: run_id})

    test "is the walked steps the last verdict passed, but one it also failed, did not judge or whose check is open" do
      judged = [step("Step 1 [c1]: Open", "pass"), step("Step 2 [c2]: Save", "pass"), step("Step 2 [c2]: Its look", "fail"), step("Step 3 [c3]: Undo", "blocked"), step("Step 5 [c5]: Phone", "pass")]
      targets = for n <- 1..5, do: %{number: n, check_id: "c#{n}"}
      events = [verdict("pass", "old", [step("Step 3 [c3]", "pass")]), verdict("fail", "head", judged)]
      assert approved(events, targets, ["c5"]).walk == %{head: "head", numbers: [1]}
    end

    test "is none without a verdict, with nothing passed, or when git cannot compare the heads" do
      assert approved([], [%{number: 1}]) == %{walk: nil, design: nil}
      assert approved([verdict("fail", "head", [step("Step 1", "fail")])], [%{number: 1}]).walk == nil
      assert approved([verdict("fail", "gone", [step("Step 1", "pass")])], [%{number: 1}]).walk == nil
    end

    test "names the last head whose design check judged all it was given, and how it ended" do
      events = [design("fail", "r1"), verdict("fail", "one", [], %{}) |> Map.put(:run_id, "r1"), design("blocked", "r2"), verdict("fail", "two", []) |> Map.put(:run_id, "r2")]
      assert approved(events, []).design == %{head: "one", status: "fail"}
    end

    test "of a verdict on several clients, reads the design check of this client's own run" do
      ran = fn part, run_id -> event("qa_pass.judged", %{head: "one", part: part, platform: "web", run_id: run_id}) end
      events = [design("pass", "r-site-web"), design("fail", "r-admin-web"), ran.("site", "r-site-web"), ran.("admin", "r-admin-web"), verdict("fail", "one", []) |> Map.put(:run_id, "r")]
      assert approved(events, [], [], %{}, "site on web").design == %{head: "one", status: "pass"}
    end
  end

  test "holds the last verdict whole, and of an older one only what passed or failed in words not said already" do
    events = [
      verdict("fail", "head", [step("Step 1", "pass", "24px, not 22.4px: a remark."), step("Step 2", "pass", "Same words."), step("Step 3", "blocked", "no server")]),
      verdict("blocked", "head", [step("Step 1", "blocked", "no app")]),
      verdict("fail", "head", [step("Step 1", "fail", "A stray\n outline."), step("Step 2", "pass", "Same words."), step("Step 3", "blocked", "still none"), step("Step 4", "pass")])
    ]

    assert fact(events) == """
           The last verdict: fail, on head head. This pass is on the same head: nothing changed since.
           - Step 1: fail: A stray outline.
           - Step 2: pass: Same words.
           - Step 3: blocked: still none
           - Step 4: pass

           An earlier verdict: fail, on head head. This pass is on the same head: nothing changed since.
           - Step 1: pass: 24px, not 22.4px: a remark.\
           """
  end

  test "leaves out the steps a recorded test proves, by their check or their number" do
    steps = [step("Pre-check step 1 [c17]: tokens", "pass"), step("Step 2: fonts", "pass"), step("Step 11 [c27]: Header", "pass", "Fine.")]
    text = fact([verdict("pass", "head", steps)], %{proofs: [%{number: 1, check_id: "c17"}, %{number: 2}]})
    assert text =~ "Step 11 [c27]: Header: pass: Fine."
    refute text =~ "tokens"
    refute text =~ "fonts"
  end

  test "of a verdict on several clients, a pass is given its own steps; a client none of them judged, every step" do
    judged = fn part, platform -> event("qa_pass.judged", Map.merge(%{head: "head", part: part}, if(platform, do: %{platform: platform}, else: %{}))) end
    steps = [step("cli: Run it", "pass"), step("mac on macos: Save", "fail", "no row"), step("the other playbooks: Call it", "pass")]
    events = [judged.("cli", nil), judged.("mac", "macos"), judged.("other", nil), verdict("fail", "head", steps)]

    assert fact(events, %{}, "mac on macos") =~ ~r/since\.\n- Save: fail: no row$/
    assert fact(events, %{}, "the other playbooks") =~ ~r/since\.\n- Call it: pass$/
    assert fact(events, %{}, "site on web") =~ "- cli: Run it: pass\n- mac on macos: Save: fail: no row"
  end

  test "says how each finding of a pass stands, the newest twelve, and none another run recorded" do
    events =
      for(n <- 1..9, do: finding("old-#{n}", "Old #{n}")) ++
        [
          finding("open", "Never answered"),
          finding("answered", "Gap is 80px"),
          resolved("r1", "answered", "Margin cut"),
          finding("again", "Ring is cut"),
          resolved("r2", "again", "Ring inset"),
          finding("again-2", "Ring is still cut", %{supersedes: "r2"}),
          finding("fixed", "Row is gone"),
          resolved("r3", "fixed", "Row saved"),
          event("finding.confirmed", %{finding_id: "fixed", resolution: "r3"}),
          event("finding.recorded", %{description: "The seed lacks a row"}, %{id: "seed"}),
          verdict("fail", nil, [])
        ]

    text = fact(events)
    assert text =~ "The last verdict: fail, on head not recorded. The files changed since are not known"
    assert text =~ "how each was answered (1 older ones left out):\n- Old 2\n  Open: no run answered it."
    assert text =~ "- Gap is 80px\n  It was answered on head feedbeef0000: Margin cut"
    assert text =~ "- Ring is still cut\n  Open: found again after it was answered on head feedbeef0000: Ring inset"
    assert text =~ "- Row is gone\n  Confirmed fixed by a later pass. It was answered on head feedbeef0000: Row saved"
    refute text =~ "seed lacks"
  end

  test "a head git cannot compare is said with git's answer, never an error" do
    assert fact([verdict("fail", "0123456789abcdef", [])]) =~ ~r/on head 0123456789ab\. The files changed since are not known: git could not compare that head with this one \(exit \d+: .+\)\./
  end

  @tag :tmp_dir
  test "names the files changed since the head a verdict judged, the first forty of many", %{tmp_dir: clone} do
    git = fn args -> {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t" | args], cd: clone) end

    commit = fn message ->
      git.(["add", "."])
      git.(["commit", "-q", "--allow-empty", "-m", message])
      git.(["rev-parse", "HEAD"]) |> elem(0) |> String.trim()
    end

    git.(["init", "-q"])
    first = commit.("first")
    empty = commit.("empty")
    for n <- 10..51, do: File.write!(Path.join(clone, "f#{n}"), "x")
    head = commit.("many")

    assert fact([verdict("fail", first, [])], %{sha: empty, workspace_path: clone}) =~ "No file changed since."
    text = fact([verdict("fail", first, [])], %{sha: head, workspace_path: clone})
    assert text =~ "(42): f10, f11, "
    assert text =~ "f49, and 2 more."
  end

  test "cuts long details in the middle, and says how many older ones found no room" do
    long = fn letter -> "start " <> String.duplicate(letter, 1_480) <> " end" end
    older = for(n <- 1..8, do: step("Step #{n}", "pass", long.(<<?a + n>>)))
    last = [step("Step 1", "fail", String.duplicate("x", 2_000) <> " Remark: 24px.") | for(n <- 2..6, do: step("Step #{n}", "pass", long.(<<?n + n>>)))]
    text = fact([verdict("fail", "head", older), verdict("fail", "head", last)])

    assert text =~ ~r/x … 514 characters left out … x+ Remark: 24px\./
    assert text =~ "Older rulings left out for want of room: 4."
    assert String.length(text) < 20_000
  end

  test "each reader is given the fact and its own rules, a walk the rules alone" do
    for reader <- [:plan, :design_check, :review, :pass] do
      assert EarlierPasses.section("The last verdict.", reader) =~ "<earlier_qa_passes>\nThe last verdict.\n</earlier_qa_passes>"
    end

    refute EarlierPasses.section("The last verdict.", :walk) =~ "The last verdict."
    assert EarlierPasses.section("The last verdict.", :pass) =~ "Recheck first each finding"
    assert EarlierPasses.section("The last verdict.", :pass) =~ "An earlier ruling stands unless"
    refute EarlierPasses.section("The last verdict.", :pass) =~ "recheck's brief"
  end
end
