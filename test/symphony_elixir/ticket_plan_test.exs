defmodule SymphonyElixir.TicketPlanTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Conductor.Answer
  alias SymphonyElixir.{TicketEvents, TicketPlan}

  @repo_key "plan-repo"
  @issue_id "plan-issue"
  @base ~U[2026-11-20 09:00:00.000000Z]

  @check %{id: "c1", kind: "outcome", statement: "The page shows the plan.", proof: "test"}
  @plan %{
    reason: "Grooming",
    by: "grooming",
    shape: "single",
    layers: ["screen"],
    summary: "The ticket page shows the plan.",
    text: "Read the plan from the ledger and draw it.",
    checks: [@check],
    size: %{tokens: 200_000, runs: 2}
  }

  setup do
    :ok = RunStore.clear()
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: @issue_id, issue_identifier: "PLN-2"})
    :ok
  end

  defp at(minutes), do: DateTime.add(@base, minutes * 60)

  describe "standing_ask/1" do
    defp asked(asks) do
      for {source, text} <- asks do
        opts = [source: source, from: if(source == "message", do: "message of #{text}", else: "PLN-1")]
        {:ok, _event} = TicketPlan.record_ask(@repo_key, @issue_id, text, opts)
      end

      Enum.map(TicketPlan.standing_ask(@issue_id), & &1.text)
    end

    test "a ticket with no ask has none" do
      assert TicketPlan.standing_ask(@issue_id) == []
      assert TicketPlan.messages_in_ask(@issue_id) == MapSet.new()
    end

    test "a parent's ask replaces the parent's earlier ones, and ask/1 keeps them all" do
      assert asked([{"parent", "one"}, {"parent", "two"}, {"parent", "three"}]) == ["three"]
      assert Enum.map(TicketPlan.ask(@issue_id), & &1.text) == ["one", "two", "three"]
      assert TicketPlan.labelled_ask(@issue_id) == TicketPlan.standing_ask(@issue_id)
      assert TicketPlan.whole_ask(@issue_id).text == "three"
    end

    test "what a person wrote always stands: the ask as filed and each message, before and after a parent's rewrite" do
      asks = [{"control", "one"}, {"parent", "two"}, {"message", "three"}, {"parent", "four"}, {"message", "five"}]
      assert asked(asks) == ["one", "three", "four", "five"]
      assert TicketPlan.messages_in_ask(@issue_id) == MapSet.new(["message of three", "message of five"])

      assert Enum.map(TicketPlan.labelled_ask(@issue_id), & &1.text) == [
               "[The ask as the person filed it:]\n\none",
               "[Added to the ask by the person:]\n\nthree",
               "[The newest version of the ask from the parent ticket, PLN-1:]\n\nfour",
               "[Added to the ask by the person:]\n\nfive"
             ]

      assert TicketPlan.whole_ask(@issue_id).text == "four"
    end

    test "with no parent's ask nothing is labelled, and the whole ask is the one filed" do
      assert TicketPlan.whole_ask(@issue_id) == nil
      assert asked([{"linear", "one"}, {"message", "two"}]) == ["one", "two"]
      assert TicketPlan.labelled_ask(@issue_id) == TicketPlan.standing_ask(@issue_id)
      assert TicketPlan.whole_ask(@issue_id).text == "one"
    end

    test "a parent's ask with no parent named is labelled all the same" do
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "one", source: "parent")
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "two", source: "message")
      assert [%{text: "[The newest version of the ask from the parent ticket:]\n\none"}, _added] = TicketPlan.labelled_ask(@issue_id)
    end
  end

  describe "the plan" do
    test "a ticket with no plan is not groomed and has none" do
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "Show the plan.")

      refute TicketPlan.groomed?(@issue_id)
      assert TicketPlan.current(@issue_id) == nil
      assert TicketPlan.versions(@issue_id) == []
      refute TicketPlan.groomed?("no-such-issue")
      refute TicketPlan.groomed?([])
    end

    test "each write is the next version, whatever version the plan names, and the newest is the plan" do
      assert {:ok, first} = TicketPlan.write(@repo_key, @issue_id, Map.put(@plan, :version, 7), at: at(0))
      assert first.type == "plan.written" and first.actor == %{kind: :machine}
      assert first.payload.version == 1

      changed = %{@plan | reason: "A sub-ticket ended.", by: "recalibration", summary: "Two parts."} |> Map.put("version", 1)
      assert {:ok, second} = TicketPlan.write(@repo_key, @issue_id, changed, at: at(1))
      assert second.payload.version == 2

      assert TicketPlan.groomed?(@issue_id)
      assert [%{version: 1, reason: "Grooming"}, %{version: 2, reason: "A sub-ticket ended."}] = TicketPlan.versions(@issue_id)

      current = TicketPlan.current(@issue_id)
      assert Map.delete(current, :checks) == second.payload |> Map.merge(%{event_id: second.id, at: at(1)}) |> Map.delete(:checks)
      # A check stored without a type reads with the one its proof derives to.
      assert second.payload.checks == [@check]
      assert current.checks == [Map.put(@check, :type, "test")]
      assert current.size == %{tokens: 200_000, runs: 2}

      # The same reads from events a caller already holds.
      events = RunStore.list_ticket_events(@issue_id, [])
      assert TicketPlan.current(events) == current
      assert TicketPlan.groomed?(events)
    end

    test "a plan given with string keys, as a turn's answer has them, is stored with atom keys" do
      answer = %{
        "reason" => "Grooming",
        "by" => "grooming",
        "shape" => "split",
        "layers" => ["api", "engine"],
        "summary" => "Two parts.",
        "text" => "Build the model, then the view.",
        "checks" => [%{"id" => "c1", "kind" => "qa", "statement" => "The panel folds.", "proof" => "qa", "state" => "A groomed ticket", "action" => "Fold it", "expect" => "One line"}],
        "size" => %{"tokens" => 1, "runs" => 1},
        "sub_tickets" => [%{"key" => "s1", "title" => "The model", "ask" => "Build it."}, %{"key" => "s2", "title" => "The view", "ask" => "Draw it.", "after" => ["s1"]}]
      }

      assert {:ok, _event} = TicketPlan.write(@repo_key, @issue_id, answer)

      assert %{version: 1, shape: "split", checks: [check], sub_tickets: sub_tickets} = TicketPlan.current(@issue_id)
      assert [%{key: "s1"}, %{key: "s2", after: ["s1"]}] = sub_tickets
      assert %{id: "c1", state: "A groomed ticket"} = check
    end

    test "a plan the schema refuses, or one that does not hold together, writes nothing" do
      assert {:error, {:invalid_payload, [:summary]}} = TicketPlan.write(@repo_key, @issue_id, Map.delete(@plan, :summary))

      qa = %{id: "c2", kind: "qa", statement: "The panel folds.", proof: "qa"}

      sub_tickets = [
        %{key: "s1", title: "The model", ask: "Build it.", after: ["s1"]},
        %{key: "s1", title: "The view", ask: "Draw it.", after: ["s9"]}
      ]

      incoherent = @plan |> Map.put(:checks, [@check, qa]) |> Map.put(:sub_tickets, sub_tickets)

      assert {:error, {:invalid_plan, reasons}} = TicketPlan.write(@repo_key, @issue_id, incoherent)

      assert reasons == [
               "QA check c2 has no action",
               "QA check c2 has no expect",
               "sub-ticket key s1 is used twice",
               "sub-ticket s1 waits after s1",
               "sub-ticket s1 waits after s9"
             ]

      refute TicketPlan.groomed?(@issue_id)

      # An id is one check's: a version that gives a standing check's id to two is refused.
      {:ok, _first} = TicketPlan.write(@repo_key, @issue_id, @plan)
      assert {:error, {:invalid_plan, ["check id c1 is used twice"]}} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [@check, @check]})
      assert [_one] = TicketPlan.versions(@issue_id)
    end

    test "a check keeps the id it had, and a new one gets an id no version of the ticket ever used" do
      new = fn statement -> %{kind: "evidence", statement: statement, proof: "test"} end

      # The first version's checks are named in order, whatever ids they came with.
      first = [new.("A."), Map.put(new.("B."), :id, "c7"), Map.put(new.("C."), "id", "mine")]
      {:ok, _v1} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: first}, at: at(0))
      assert ["c1", "c2", "c3"] = Enum.map(TicketPlan.current(@issue_id).checks, & &1.id)

      # c2 and c3 are dropped; a check with no id, or with an id nobody had, is not given theirs.
      second = [Map.put(new.("A."), :id, "c1"), new.("D."), Map.put(new.("E."), :id, "c9")]
      {:ok, _v2} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: second}, at: at(1))
      current = TicketPlan.current(@issue_id)
      assert [%{id: "c1", statement: "A."}, %{id: "c4", statement: "D."}, %{id: "c5", statement: "E."}] = current.checks

      # Nor is a later version's: c2 was used once, so it is never a new check's id.
      third = %{"checks" => [%{"kind" => "evidence", "statement" => "F.", "proof" => "test"}]}
      {:ok, _v3} = TicketPlan.write(@repo_key, @issue_id, @plan |> Map.delete(:checks) |> Map.merge(third), at: at(2))
      assert [%{id: "c6", statement: "F."}] = TicketPlan.current(@issue_id).checks

      # Ids an older record holds that are no `c<n>` count for nothing, and are never a new check's.
      other = "plan-issue-old-ids"
      old = [Map.put(new.("A."), :id, "proof"), Map.put(new.("B."), :id, "cx"), Map.put(new.("C."), :id, "c2")]
      {:ok, _v1} = TicketEvents.record(@repo_key, other, "plan.written", @plan |> Map.merge(%{checks: old, version: 1}), at: at(0))
      {:ok, _v2} = TicketPlan.write(@repo_key, other, %{@plan | checks: [Map.put(new.("A."), :id, "proof"), new.("D.")]}, at: at(1))
      assert [%{id: "proof"}, %{id: "c3"}] = TicketPlan.current(other).checks

      # Checks that are no list are the schema's to refuse.
      assert {:error, {:invalid_payload, [:checks]}} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: "none"})
    end

    test "a plan holds at most 30 checks, 12 sub-tickets and 30 parts" do
      check = %{kind: "evidence", statement: "It works.", proof: "test"}
      subs = for n <- 1..13, do: %{key: "s#{n}", title: "Part #{n}", ask: "Build it."}
      parts = for n <- 1..31, do: "part-#{n}"
      large = %{@plan | checks: List.duplicate(check, 31), shape: "split"} |> Map.merge(%{sub_tickets: subs, parts: parts})

      assert TicketPlan.write(@repo_key, @issue_id, large) ==
               {:error,
                {:invalid_plan,
                 [
                   "a plan holds at most 30 checks, and this one holds 31",
                   "a plan holds at most 12 sub-tickets, and this one holds 13",
                   "a plan holds at most 30 parts, and this one holds 31"
                 ]}}

      # The event's own schema holds the same limits, whoever writes it.
      payload = Map.put(large, :version, 1)
      assert {:error, {:invalid_payload, fields}} = TicketEvents.Types.validate("plan.written", payload, :machine, nil)
      assert Enum.sort(fields) == [:checks, :parts, :sub_tickets]

      at_the_limit = %{large | checks: List.duplicate(check, 30), parts: Enum.take(parts, 30)} |> Map.put(:sub_tickets, Enum.take(subs, 12))
      assert {:ok, %{payload: %{checks: checks, sub_tickets: written, parts: named}}} = TicketPlan.write(@repo_key, @issue_id, at_the_limit)
      assert {length(checks), length(written), length(named)} == {30, 12, 30}
      assert {TicketPlan.max_checks(), TicketPlan.max_sub_tickets(), TicketPlan.max_parts()} == {30, 12, 30}
    end

    test "outcomes bind: a version that drops or rewords one is refused until the person asks for something new" do
      kept = %{id: "c2", kind: "evidence", statement: "A screenshot.", proof: "attached"}
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "Show the plan.", at: at(0))
      {:ok, _v1} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [@check, kept]}, at: at(1))

      # Everything else may change: the other checks, the text, the same outcome under more words around it.
      {:ok, _v2} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [%{@check | statement: " The page shows the plan. "}], text: "Another way."}, at: at(2))

      reworded = %{@check | statement: "The page shows half the plan."}
      as_evidence = %{@check | kind: "evidence"}
      binds = fn id, how -> {:error, {:invalid_plan, ["outcome check #{id} was #{how}, and no new ask says so"]}} end
      assert TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [reworded]}, at: at(3)) == binds.("c1", "reworded")
      assert TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [kept]}, at: at(3)) == binds.("c1", "removed")
      assert TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [as_evidence]}, at: at(3)) == binds.("c1", "removed")
      assert length(TicketPlan.versions(@issue_id)) == 2

      # A new ask is what permits it, for the next version only.
      {:ok, _ask} = TicketPlan.record_ask(@repo_key, @issue_id, "Half of it is enough.", source: "message", at: at(4))
      assert {:ok, _v3} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [reworded]}, at: at(5))
      assert TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [kept]}, at: at(6)) == binds.("c1", "removed")

      # So does the caller that records the new ask right after the version.
      assert {:ok, _v4} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [kept]}, at: at(6), new_ask: true)
    end

    test "a signal the machinery recorded with a plan is not part of the plan" do
      payload = @plan |> Map.merge(%{version: 1, signal: "groomed", signal_details: %{turn: 1}})
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "plan.written", payload)

      plan = TicketPlan.current(@issue_id)
      refute Map.has_key?(plan, :signal) or Map.has_key?(plan, :signal_details)
    end
  end

  describe "a QA check's setting and walked-on state (TP-1673)" do
    @setting %{source: "fixture", fixture: "macos/Tests/Fixtures/director-app", page: "Tickets", window: %{width: 2560, height: 1440}, appearance: "dark"}
    @walked_on [%{path: "priv/qa_seed/symphony/seed.json", holds: "present"}, %{path: "macos/Tests/Fixtures/director-app/filtered", holds: "added"}]
    @qa %{kind: "qa", statement: "The list is filtered.", proof: "qa", action: "Reload", expect: "Filtered"}

    defp with_qa(qa), do: %{@plan | checks: [@check, qa]}

    test "a plan from a Grooming answer keeps both on its QA check in the store, as data" do
      answered = %{"kind" => "evidence", "statement" => "The list is filtered.", "type" => "qa_step", "action" => "Reload", "expect" => "Filtered"}

      answered =
        Map.merge(answered, %{
          "setting" => %{"source" => "live", "page" => %{"ticket" => "SHOP-410"}, "window" => %{"width" => 1440, "height" => 900}, "appearance" => "light"},
          "walked_on" => [%{"path" => "priv/qa_seed/symphony/issues.json", "holds" => "present"}]
        })

      answer = Jason.encode!(%{"plan" => Map.put(stringify(@plan), "checks", [%{"kind" => "outcome", "statement" => "The page shows the plan.", "type" => "test"}, answered])})
      assert {:ok, %{plan: plan}} = Answer.parse(answer, plan: true, qa_setting: true)
      assert {:ok, _event} = TicketPlan.write(@repo_key, @issue_id, Map.merge(plan, %{reason: "Grooming", by: "grooming"}))

      assert [_outcome, %{id: "c2", setting: setting, walked_on: walked_on}] = TicketPlan.current(@issue_id).checks
      # A check about a ticket's page carries the ticket as data (TP-1695).
      assert setting == %{source: "live", page: %{ticket: "SHOP-410"}, window: %{width: 1440, height: 900}, appearance: "light"}
      assert walked_on == [%{path: "priv/qa_seed/symphony/issues.json", holds: "present"}]
      assert [_c1, %{id: "c2", setting: %{window: %{width: 1440}}, walked_on: [%{holds: "present"}]}] = SymphonyElixir.TicketChecks.list(@issue_id)
    end

    test "a later version that keeps a QA check's id without them keeps the stored ones; one that gives new ones replaces them" do
      assert {:ok, _first} = TicketPlan.write(@repo_key, @issue_id, with_qa(Map.merge(@qa, %{setting: @setting, walked_on: @walked_on})), at: at(0))
      [_c1, %{id: "c2"} = stored] = TicketPlan.current(@issue_id).checks

      rewritten = %{with_qa(Map.merge(@qa, %{id: "c2", expect: "Still filtered"})) | reason: "A message.", by: "recalibration"}
      assert {:ok, _second} = TicketPlan.write(@repo_key, @issue_id, rewritten, at: at(1), qa_setting: true)

      # The stored setting's free-text page, from a plan written before it was data, is carried as data (TP-1695).
      assert [_c1, %{id: "c2", expect: "Still filtered", setting: carried, walked_on: @walked_on}] =
               TicketPlan.current(@issue_id).checks

      assert carried == %{@setting | page: %{view: "tickets"}}

      assert stored.setting == @setting

      # Given with string keys, as a turn's answer may have them, and with a setting of its own.
      light = %{@setting | appearance: "light"}
      strings = %{"id" => "c2", "kind" => "qa", "statement" => "The list is filtered.", "proof" => "qa", "action" => "Reload", "expect" => "Filtered", "setting" => light}
      assert {:ok, _third} = TicketPlan.write(@repo_key, @issue_id, Map.put(stringify(@plan), "checks", [stringify(@check), strings]), at: at(2), qa_setting: true)
      assert [_c1, %{id: "c2", setting: ^light, walked_on: @walked_on}] = TicketPlan.current(@issue_id).checks

      # A stored page that names nowhere is carried as written, and the rewrite is not refused (TP-1695).
      nowhere = %{@setting | page: "Ticket page"}
      assert {:ok, _fourth} = TicketPlan.write(@repo_key, @issue_id, with_qa(Map.merge(@qa, %{id: "c2", setting: nowhere})), at: at(3))
      assert {:ok, _fifth} = TicketPlan.write(@repo_key, @issue_id, rewritten, at: at(4), qa_setting: true)
      assert [_c1, %{id: "c2", setting: ^nowhere}] = TicketPlan.current(@issue_id).checks
    end

    test "with qa_setting a QA check new to the plan must give both, and one kept from a plan without them need not" do
      assert {:ok, _old} = TicketPlan.write(@repo_key, @issue_id, with_qa(@qa), at: at(0))

      kept = %{with_qa(Map.put(@qa, :id, "c2")) | reason: "A message.", by: "recalibration"}
      assert {:ok, _kept} = TicketPlan.write(@repo_key, @issue_id, kept, at: at(1), qa_setting: true)
      refute Map.has_key?(List.last(TicketPlan.current(@issue_id).checks), :setting)

      fresh = %{kept | checks: [@check, Map.put(@qa, :id, "c2"), Map.put(@qa, :walked_on, @walked_on)]}

      assert TicketPlan.write(@repo_key, @issue_id, fresh, at: at(2), qa_setting: true) ==
               {:error, {:invalid_plan, ["QA check c3 has no setting (its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`)"]}}

      assert length(TicketPlan.versions(@issue_id)) == 2
    end

    test "a plan stored before them, whose QA check holds neither, still reads as a valid plan" do
      old = with_qa(Map.merge(@qa, %{id: "c2", state: "2 states"})) |> Map.put(:version, 1)
      assert {:ok, _valid} = SymphonyElixir.TicketEvents.Types.validate("plan.written", old, :machine, nil)
      assert {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "plan.written", old, at: at(0))

      assert %{version: 1, checks: [_c1, qa]} = TicketPlan.current(@issue_id)
      refute Map.has_key?(qa, :setting) or Map.has_key?(qa, :walked_on)
      assert [_c1, %{id: "c2", needs: "2 states", state: :open}] = SymphonyElixir.TicketChecks.list(@issue_id)
    end

    test "a history whose split holds no checks, as Initiatives reads a ticket's, gives that split as it is, with no checks made up" do
      split = %SymphonyElixir.TicketEvents.Event{id: "e1", type: "plan.written", at: at(0), payload: %{version: 1, shape: "split"}}
      written = %SymphonyElixir.TicketEvents.Event{id: "e2", type: "plan.written", at: at(1), payload: Map.put(@plan, :version, 2)}

      assert TicketPlan.current([split]) == %{version: 1, shape: "split", event_id: "e1", at: at(0)}

      assert [%{shape: "split"} = first, %{version: 2, checks: [%{id: "c1", type: "test"}]}] =
               TicketPlan.versions([split, written])

      refute Map.has_key?(first, :checks)
    end
  end

  describe "the plan against the repository's architecture map" do
    setup do
      {:ok, map} = SymphonyElixir.RepoManifest.parse(File.read!(".symphony/manifest.yml"))
      %{map: map}
    end

    defp qa_check(fields), do: Map.merge(%{kind: "evidence", statement: "The page reads.", proof: "qa", type: "qa_step", action: "Open it", expect: "It reads"}, fields)

    defp refusal(result) do
      assert {:error, {:invalid_plan, reasons}} = result
      reasons
    end

    test "a draft and a plan name the parts they touch, each one on the map", %{map: map} do
      assert refusal(TicketPlan.draft(@repo_key, @issue_id, Map.put(@plan, :began_at, "x"), map: map)) == [
               "the plan names no `parts`: name the parts of the repository's map it touches"
             ]

      # What is wrong with its checks is said with it.
      walked = %{@plan | checks: @plan.checks ++ [%{kind: "evidence", statement: "Seen.", type: "qa_step", proof: "qa", action: "Look", expect: "It"}]}
      assert [_no_parts, "QA check c" <> rest | _opening] = refusal(TicketPlan.write(@repo_key, @issue_id, walked, map: map))
      assert rest =~ "names no `part`"

      unknown = @plan |> Map.merge(%{began_at: "x", parts: ["server", "the-api"]})
      assert refusal(TicketPlan.draft(@repo_key, @issue_id, unknown, map: map)) == ["part the-api is not on the repository's map"]
      assert {:ok, %{payload: %{parts: ["server"]}}} = TicketPlan.draft(@repo_key, @issue_id, %{unknown | parts: ["server"]}, map: map)

      # A plan is checked the same way, and without a map nothing is.
      assert refusal(TicketPlan.write(@repo_key, @issue_id, @plan, map: map)) == ["the plan names no `parts`: name the parts of the repository's map it touches"]
      assert refusal(TicketPlan.write(@repo_key, @issue_id, Map.put(@plan, :parts, ["nope"]), map: map)) == ["part nope is not on the repository's map"]
      assert {:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, Map.put(@plan, :parts, ["nope"]))
    end

    test "neither a map Symphony cannot read nor one that places no change holds the plan on its parts", %{map: map} do
      # The dispatch gate holds the repository's runs on a refused manifest; the plan, the fixing
      # ticket's included, goes through.
      assert {:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, @plan, map: :unreadable)

      upgraded = %{map | raw: Map.put(map.raw || %{}, "upgraded_from", 6)}
      refute SymphonyElixir.RepoManifest.places_changes?(upgraded)
      assert SymphonyElixir.RepoManifest.places_changes?(map)
      assert {:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, @plan, map: upgraded)
    end

    test "a QA check new to the plan names a client its parts reach, and one of that client's platforms", %{map: map} do
      setting = %{source: "live", place: %{name: "tickets"}, window: %{width: 1440, height: 900}, appearance: "light"}
      plan = &Map.merge(@plan, %{parts: ["server"], checks: [@check, qa_check(Map.merge(%{setting: setting, walked_on: @walked_on}, &1))]})

      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(%{}), map: map)) == ["QA check c2 names no `part`: the client of the map it drives"]
      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(%{part: "web"}), map: map)) == ["QA check c2 drives web, which is not on the repository's map"]
      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(%{part: "gallery", platform: "macos"}), map: map)) |> hd() == "QA check c2 drives gallery, a catalog: QA drives a client"
      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(%{part: "mac-app"}), map: map)) == ["QA check c2 must name the `platform` it drives mac-app on: one of macos"]
      on_page = &Map.put(&1, :setting, %{source: "live", page: %{view: "tickets"}})
      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(on_page.(%{part: "cli", platform: "linux"})), map: map)) == ["QA check c2 names platform linux, and cli runs on none"]

      runner = Map.put(plan.(%{part: "mac-app", platform: "macos"}), :parts, ["runner"])
      assert refusal(TicketPlan.write(@repo_key, @issue_id, runner, map: map)) == ["QA check c2 drives mac-app, which the plan's parts do not reach"]

      assert {:ok, %{payload: %{checks: [_outcome, %{part: "mac-app", platform: "macos"}]}}} = TicketPlan.write(@repo_key, @issue_id, plan.(%{part: "mac-app", platform: "macos"}), map: map)
      assert {:ok, _cli} = TicketPlan.write(@repo_key, @issue_id, plan.(on_page.(%{id: "c2", part: "cli"})), map: map)
    end

    test "a check new to the plan names its window's size and its appearance, from the ones its client declares; one kept need not", %{map: map} do
      placed = fn client, setting -> qa_check(Map.merge(client, %{setting: Map.merge(%{source: "live", place: %{name: "tickets"}}, setting), walked_on: @walked_on})) end
      plan = &Map.merge(@plan, %{parts: ["server"], checks: [@check | List.wrap(&1)]})
      mac = %{part: "mac-app", platform: "macos"}
      opened = %{window: %{width: 1440, height: 900}, appearance: "light"}

      unnamed = [
        "check c2 names no `setting.window`, the size its app opens at: mac-app declares `minimum` (1440x900 px), `desktop` (2460x1360 px); or give {width, height} in px.",
        "check c2 names no `setting.appearance`: mac-app takes one of `dark`, `light`"
      ]

      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(placed.(mac, %{})), map: map)) == unnamed
      assert refusal(TicketPlan.draft(@repo_key, @issue_id, Map.put(plan.(placed.(mac, %{})), :began_at, "x"), map: map)) == unnamed

      # It starts from a place its client declares.
      on_page = &(&1 |> Map.delete(:place) |> Map.put(:page, %{view: "tickets"}))
      from = fn place -> plan.(placed.(mac, Map.put(opened, :place, place))) end
      assert [unknown] = refusal(TicketPlan.write(@repo_key, @issue_id, from.(%{name: "board"}), map: map))
      assert unknown =~ ~s(check c2's `setting.place`: "board" is not a place of mac-app) and unknown =~ "`tickets`: "
      assert [none] = refusal(TicketPlan.write(@repo_key, @issue_id, plan.(Map.update!(placed.(mac, opened), :setting, on_page)), map: map))
      assert none =~ "check c2 names no `setting.place`, where it starts: one of"

      # The stored window carries the name the app declares its size by, and no other.
      other = placed.(mac, %{opened | window: %{name: "minimum", width: 1500, height: 900}})
      assert {:ok, %{payload: %{checks: [_outcome, named, odd]}}} = TicketPlan.write(@repo_key, @issue_id, plan.([placed.(mac, opened), other]), map: map)
      assert named.setting.window == %{name: "minimum", width: 1440, height: 900}
      assert odd.setting.window == %{width: 1500, height: 900}

      # A command line opens no window. A client no map says anything of is asked for both, but a phone's.
      assert {:ok, _cli} = TicketPlan.write(@repo_key, @issue_id, plan.(Map.update!(placed.(%{part: "cli"}, %{}), :setting, on_page)), map: map)

      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(placed.(%{part: "web", platform: "web"}, %{})))) == [
               "check c5 names no `setting.window`, the size its app opens at: give {width, height} in px",
               "check c5 names no `setting.appearance`: `light` or `dark`"
             ]

      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.(placed.(%{part: "web", platform: "web"}, %{})), map: map)) |> Enum.any?(&(&1 =~ "check c5 names no `setting.window`"))
      assert {:ok, %{payload: %{checks: [_one, phone]}}} = TicketPlan.write(@repo_key, @issue_id, plan.(placed.(%{part: "app", platform: "android"}, %{})))

      # Kept by its id, a check stored with neither stays as it is.
      assert {:ok, _kept} = TicketPlan.write(@repo_key, @issue_id, plan.(Map.delete(phone, :platform)))
    end

    test "a design check is asked for what QA would ask of it: the app's window and appearance, read from the clients the plan reaches", %{map: map} do
      design = %{kind: "evidence", statement: "The list matches its design.", type: "design_match", proof: "design"}
      opened = %{source: "live", place: %{name: "tickets"}, window: %{width: 1440, height: 900}, appearance: "light"}
      walked = qa_check(%{part: "mac-app", platform: "macos", setting: opened, walked_on: @walked_on})
      plan = &Map.merge(@plan, %{parts: ["server"], checks: [@check | &1]})

      unnamed = [
        "check c2 names no `setting.window`, the size its app opens at: mac-app declares `minimum` (1440x900 px), `desktop` (2460x1360 px); or give {width, height} in px.",
        "check c2 names no `setting.appearance`: mac-app takes one of `dark`, `light`"
      ]

      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.([design]), map: map)) == unnamed
      assert refusal(TicketPlan.write(@repo_key, @issue_id, plan.([Map.put(design, :setting, Map.drop(opened, [:window, :appearance]))]), map: map)) == unnamed

      # With no setting, the screen is judged in what another check of the app opens it in.
      assert {:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, plan.([design, walked]), map: map)

      # On a phone it is asked for no window, and for no appearance its app does not declare.
      {:ok, phone} =
        SymphonyElixir.RepoManifest.parse("""
        version: 7
        status: empty
        parts:
          - id: app
            kind: client
            platforms: [android]
            paths: [app]
            delivery: none
            source: "app"
            ui: {android: {adapter: android-appium, app_id: dev.example.app}}
        """)

      for check <- [design, Map.put(design, :setting, %{source: "live", page: %{view: "tickets"}})],
          do: assert({:ok, _plan} = TicketPlan.write(@repo_key, @issue_id, Map.put(plan.([check]), :parts, ["app"]), map: phone))
    end

    test "a version keeps the parts and limits of the one before when it leaves them out, and a kept QA check may go without a client", %{map: map} do
      limits = [%{statement: "The update on a person's Mac.", because: "server ships with mac-app, delivered by release"}]
      unmapped_qa = qa_check(%{})
      {:ok, _first} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [@check, unmapped_qa]})

      assert {:ok, %{payload: second}} = TicketPlan.write(@repo_key, @issue_id, Map.merge(@plan, %{checks: [@check, Map.put(unmapped_qa, :id, "c2")], parts: ["server"], limits: limits}), map: map)
      assert %{parts: ["server"], limits: ^limits} = second

      assert {:ok, %{payload: third}} = TicketPlan.write(@repo_key, @issue_id, @plan, map: map)
      assert %{parts: ["server"], limits: ^limits} = third
      assert %{parts: ["server"], limits: ^limits} = TicketPlan.current(@issue_id)

      # A plan written before plans named parts is read as written; written again, it names them.
      :ok = RunStore.clear()
      assert {:ok, _old} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [@check, unmapped_qa]})
      assert %{checks: [_outcome, %{id: "c2"}]} = TicketPlan.current(@issue_id)
      assert refusal(TicketPlan.write(@repo_key, @issue_id, @plan, map: map)) == ["the plan names no `parts`: name the parts of the repository's map it touches"]
      assert {:ok, %{payload: %{parts: ["server"]}}} = TicketPlan.write(@repo_key, @issue_id, Map.put(@plan, :parts, ["server"]), map: map)
    end
  end

  describe "a check's type" do
    test "a plan written before types reads each check with the type its kind and proof derive to, and without the ones that fit none" do
      old = [
        @check,
        %{kind: "qa", statement: "The list is filtered.", proof: "qa", action: "Reload", expect: "Filtered"},
        %{kind: "outcome", statement: "The page looks like the design.", proof: "design"},
        %{kind: "qa", statement: "The page is attached.", proof: "attached", action: "Open it", expect: "It shows"},
        %{kind: "evidence", statement: "A report is attached.", proof: "attached"}
      ]

      assert {:ok, _event} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: old})
      assert Enum.map(TicketPlan.current(@issue_id).checks, &{&1.id, &1.type}) == [{"c1", "test"}, {"c2", "qa_step"}, {"c3", "design_match"}, {"c4", "qa_step"}]
      assert Enum.map(SymphonyElixir.TicketChecks.list(@issue_id), & &1.id) == ~w(c1 c2 c3 c4)
      assert [%{checks: [_c1, _c2, _c3, _c4]}] = TicketPlan.versions(@issue_id)

      assert SymphonyElixir.CheckType.types() == ~w(design_match qa_step removed test)
      assert Enum.map(SymphonyElixir.CheckType.types(), &SymphonyElixir.CheckType.proof/1) == ~w(design qa search test)
    end

    test "a typed check is stored with its type; a removed check names its search, and a qa_step what to do and expect" do
      removed = %{kind: "outcome", statement: "The workpad is gone.", type: "removed", proof: "search", search: "workpad", path: "lib"}
      step = %{kind: "evidence", statement: "The list is filtered.", type: "qa_step", proof: "qa", action: "Reload", expect: "Filtered"}
      assert {:ok, _event} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [removed, step]})
      assert [%{id: "c1", type: "removed", search: "workpad", path: "lib"}, step] = TicketPlan.current(@issue_id).checks
      assert %{id: "c2", type: "qa_step", kind: "evidence"} = step

      refused = %{@plan | checks: [Map.delete(removed, :search), Map.drop(step, [:id, :expect])]}

      assert TicketPlan.write(@repo_key, @issue_id, refused, change_outcomes: true) ==
               {:error, {:invalid_plan, ["QA check c4 has no expect", "check c3 is of type `removed` and names no `search`"]}}
    end

    test "a design check kept by its id keeps where it is drawn, as a walked check does" do
      setting = %{source: "fixture", fixture: "macos/Tests/Fixtures/director-app", page: %{view: "tickets"}, window: %{width: 1440, height: 900}, appearance: "light"}
      design = %{kind: "evidence", statement: "The list matches its design.", type: "design_match", proof: "design"}
      assert {:ok, _first} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [@check, Map.put(design, :setting, setting)]})
      assert {:ok, _second} = TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [@check, Map.put(design, :id, "c2")]}, qa_setting: true)
      assert [_c1, %{id: "c2", setting: ^setting}] = TicketPlan.current(@issue_id).checks
    end
  end

  describe "a check kept by its id" do
    @walked %{kind: "outcome", statement: "The bar is clear.", type: "qa_step", proof: "qa", state: "Home", action: "Look up", expect: "No band", size: "wide", story: "window-bar"}

    defp rewrite(checks), do: TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: checks}, change_outcomes: true)

    test "keeps everything it leaves out while its type and statement are the same" do
      gone = %{kind: "evidence", statement: "The old band is gone.", type: "removed", proof: "search", search: "TitleBand", path: "macos"}
      driven = Map.merge(@walked, %{part: "mac-app", platform: "macos"})
      {:ok, _first} = rewrite([driven, gone])
      stored = TicketPlan.current(@issue_id).checks

      {:ok, _second} =
        rewrite([
          %{id: "c1", kind: "outcome", statement: " The bar is clear. ", type: "qa_step", proof: "qa"},
          %{id: "c2", kind: "evidence", statement: gone.statement, type: "removed", proof: "search"}
        ])

      assert [%{id: "c1"} = walked, gone_now] = TicketPlan.current(@issue_id).checks
      assert Map.delete(walked, :statement) == Map.delete(hd(stored), :statement)
      assert gone_now == List.last(stored)

      # What it gives replaces what was stored, one field at a time; a client given takes no stored platform.
      {:ok, _third} = rewrite([%{id: "c1", kind: "outcome", statement: "The bar is clear.", type: "qa_step", proof: "qa", expect: "No line either", part: "phone"}])
      assert [%{action: "Look up", expect: "No line either", part: "phone"} = walked] = TicketPlan.current(@issue_id).checks
      refute Map.has_key?(walked, :platform)
    end

    test "named by its id and type alone, is kept whole; with another id or type it says its kind and statement" do
      clear = %{id: "c1", kind: "outcome", statement: "The bar is clear.", type: "test", proof: "test"}
      gone = %{id: "c2", kind: "evidence", statement: "The old bar is gone.", type: "removed", proof: "search", search: "OldBar"}
      {:ok, _v1} = rewrite([clear, gone])
      before = TicketPlan.current(@issue_id).checks
      assert {:ok, _v2} = rewrite([%{id: "c1", type: "test", proof: "test"}, %{id: "c2", type: "removed", proof: "search"}])
      assert TicketPlan.current(@issue_id).checks == before

      # What it lacks is said with everything else that is wrong.
      unknown = %{id: "c9", type: "qa_step", proof: "qa"}
      assert {:error, {:invalid_plan, reasons}} = rewrite([clear, unknown])
      assert reasons == ["the plan holds no check c9, so it is a new one, c3: it says its `kind` and its `statement`", "QA check c3 has no action", "QA check c3 has no expect"]
      assert rewrite([clear, Map.delete(%{unknown | type: "test"}, :id)]) == {:error, {:invalid_plan, ["check c3 is new: it says its `kind` and its `statement`"]}}
      retyped = %{id: "c1", type: "removed", proof: "search", search: "Bar", kind: "outcome"}
      other_type = {:error, {:invalid_plan, ["check c1 is given another type: it says its `statement`"]}}
      assert rewrite([retyped]) == other_type
      # Said once, and not as an outcome dropped, when the plan gives no reason either.
      assert TicketPlan.write(@repo_key, @issue_id, %{@plan | checks: [retyped]}) == other_type
      assert rewrite([%{id: "c2", type: "removed", proof: "search"}]) == {:error, {:invalid_plan, ["the plan holds no check of kind `outcome`"]}}
    end

    test "given another type, says what that type asks of a new check" do
      {:ok, _v1} = rewrite([%{id: "c1", kind: "outcome", statement: "The bar is clear.", type: "test", proof: "test"}])
      retyped = [Map.put(Map.drop(@walked, [:state, :size, :story]), :id, "c1")]
      plan = %{@plan | checks: retyped}
      assert {:error, {:invalid_plan, reasons}} = TicketPlan.write(@repo_key, @issue_id, plan, change_outcomes: true, qa_setting: true)

      assert reasons == [
               "QA check c1 has no setting (its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`)",
               "QA check c1 has no walked_on (each seed or fixture `path` and what it `holds`)"
             ]
    end

    test "of the kind `qa`, from before types, is kept as evidence: it is no outcome" do
      clear = %{id: "c1", kind: "outcome", statement: "The bar is clear.", proof: "test"}
      {:ok, _v1} = rewrite([clear, %{id: "c2", kind: "qa", statement: "It looks right.", proof: "qa", action: "Look", expect: "Clear"}])
      bare = %{id: "c2", type: "qa_step", proof: "qa"}
      assert rewrite([bare]) == {:error, {:invalid_plan, ["the plan holds no check of kind `outcome`"]}}
      assert {:ok, _v2} = rewrite([clear, bare])
      assert [_c1, %{kind: "evidence", action: "Look"}] = TicketPlan.current(@issue_id).checks
    end

    test "in a draft, is kept the same way, and a draft with no outcome or an unstated check is refused" do
      draft = fn checks -> TicketPlan.draft(@repo_key, @issue_id, Map.merge(@plan, %{checks: checks, began_at: "2026-12-16T00:00:00Z"}), []) end
      clear = %{kind: "outcome", statement: "The bar is clear.", type: "test", proof: "test"}
      assert draft.([%{id: "c1", statement: "It works.", type: "test", proof: "test"}]) == {:error, {:invalid_plan, ["check c1 is new: it says its `kind`"]}}
      {:ok, _first} = draft.([clear, %{clear | kind: "evidence", statement: "It builds."}])
      assert draft.([%{id: "c2", type: "test", proof: "test"}]) == {:error, {:invalid_plan, ["the plan holds no check of kind `outcome`"]}}
      assert {:ok, _second} = draft.([%{id: "c1", type: "test", proof: "test"}])
    end

    test "keeps where it is seen when it is reworded or judged by the design instead, and its client's platform with the client" do
      setting = %{source: "live", place: %{name: "tickets"}, window: %{width: 1440, height: 900}, appearance: "dark"}
      seen = %{setting: setting, walked_on: [%{path: "priv/qa_seed", holds: "present"}]}
      {:ok, _first} = rewrite([Map.merge(@walked, Map.merge(seen, %{part: "mac-app", platform: "macos"}))])

      kept = %{id: "c1", kind: "outcome", type: "qa_step", proof: "qa", part: "mac-app"}
      {:ok, _reworded} = rewrite([Map.merge(kept, %{statement: "No band shows.", action: "Look", expect: "None"})])
      assert [%{state: "Home", size: "wide", story: "window-bar"} = reworded] = TicketPlan.current(@issue_id).checks
      assert %{platform: "macos", setting: ^setting} = reworded

      {:ok, _design} = rewrite([%{id: "c1", kind: "outcome", statement: "No band shows.", type: "design_match", proof: "design"}])
      assert [%{type: "design_match", setting: %{source: "live"}} = design] = TicketPlan.current(@issue_id).checks
      refute Map.has_key?(design, :action) or Map.has_key?(design, :part) or Map.has_key?(design, :platform)
    end

    test "a new text to search for is searched where the version says, never under the old path" do
      gone = %{kind: "outcome", statement: "The old band is gone.", type: "removed", proof: "search", search: "TitleBand", path: "macos"}
      {:ok, _first} = rewrite([gone])
      {:ok, _same} = rewrite([gone |> Map.delete(:path) |> Map.put(:id, "c1")])
      assert [%{search: "TitleBand", path: "macos"}] = TicketPlan.current(@issue_id).checks
      {:ok, _second} = rewrite([gone |> Map.delete(:path) |> Map.merge(%{id: "c1", search: "WindowBand"})])
      assert [%{search: "WindowBand"} = check] = TicketPlan.current(@issue_id).checks
      refute Map.has_key?(check, :path)
    end

    test "written before checks had types, it is kept as the type it reads as" do
      {:ok, _first} = rewrite([Map.delete(@walked, :type)])
      {:ok, _second} = rewrite([%{id: "c1", kind: "outcome", statement: "The bar is clear.", type: "qa_step", proof: "qa"}])
      assert [%{type: "qa_step", action: "Look up", expect: "No band", state: "Home"}] = TicketPlan.current(@issue_id).checks
    end

    test "a draft that names a check of the draft before it keeps what it leaves out" do
      draft = fn checks -> TicketPlan.draft(@repo_key, @issue_id, Map.put(%{@plan | checks: checks}, :began_at, "2026-12-16T05:00:00Z"), []) end
      {:ok, _first} = draft.([@walked])
      {:ok, second} = draft.([%{id: "c1", kind: "outcome", statement: "The bar is clear.", type: "qa_step", proof: "qa"}])
      assert [%{id: "c1", action: "Look up", expect: "No band"}] = second.payload.checks
    end

    test "says how it is proved again once it is reworded or of another type, and is refused when it does not" do
      {:ok, _first} = rewrite([@walked])
      kept = %{id: "c1", kind: "outcome", statement: "The bar is clear.", type: "qa_step", proof: "qa"}
      refused = {:error, {:invalid_plan, ["QA check c1 has no action", "QA check c1 has no expect"]}}

      assert rewrite([%{kept | statement: "The bar holds its buttons."}]) == refused
      assert {:ok, _test} = rewrite([%{kept | type: "test", proof: "test"}])
      assert [check] = TicketPlan.current(@issue_id).checks
      refute Map.has_key?(check, :action)
      # The newest version holding the id has none to carry.
      assert rewrite([kept]) == refused
    end
  end

  describe "the plan a split's draft holds for a sub-ticket" do
    @own %{shape: "single", layers: [], summary: "The API filters.", text: "Add it.", checks: [Map.delete(@check, :id)], size: %{tokens: 1, runs: 1}}

    defp draft_split(plans, opts \\ []) do
      entries = for {plan, n} <- Enum.with_index(plans, 1), do: Map.merge(%{key: "s#{n}", title: "Part #{n}", ask: "Build it."}, plan)
      TicketPlan.draft(@repo_key, @issue_id, Map.merge(@plan, %{shape: "split", sub_tickets: entries, began_at: "2026-12-25T09:00:00Z"}), opts)
    end

    test "has its checks named, and a redraft of the same sub-ticket keeps them" do
      assert {:ok, %{payload: %{sub_tickets: [%{plan: planned}, bare]}}} = draft_split([%{plan: @own}, %{}])
      assert [%{id: "c1"}] = planned.checks
      refute Map.has_key?(bare, :plan)

      kept = %{@own | checks: [Map.put(@check, :id, "c1"), %{kind: "evidence", statement: "It reads.", proof: "test"}]}
      assert {:ok, %{payload: %{sub_tickets: [%{plan: redrafted}]}} = event} = draft_split([%{plan: kept}])
      assert [%{id: "c1"}, %{id: "c2"}] = redrafted.checks
      assert [entry] = TicketPlan.draft_read(event).sub_tickets
      refute Map.has_key?(entry, :plan)
    end

    test "is refused as the ticket's own is, each reason with the sub-ticket's key" do
      {:ok, map} = SymphonyElixir.RepoManifest.parse(File.read!(".symphony/manifest.yml"))
      many = %{@own | checks: List.duplicate(%{kind: "outcome", statement: "x", proof: "test"}, 31)}
      unstated = %{@own | checks: [%{kind: "outcome", statement: "It reads.", type: "qa_step", proof: "qa", expect: "It reads"}]}
      assert draft_split([%{plan: many}]) == {:error, {:invalid_plan, ["in the `plan` of sub-ticket s1, a plan holds at most 30 checks, and this one holds 31"]}}
      assert draft_split([%{plan: @own}, %{plan: unstated}]) == {:error, {:invalid_plan, ["in the `plan` of sub-ticket s2, QA check c1 has no action"]}}

      # Against the map of its own repository: this ticket's, or the one it names, which has none here.
      assert {:error, {:invalid_plan, reasons}} = draft_split([%{plan: @own}, %{plan: @own, repo: "another"}], map: map)
      assert "in the `plan` of sub-ticket s1, the plan names no `parts`: name the parts of the repository's map it touches" in reasons
      refute Enum.any?(reasons, &(&1 =~ "sub-ticket s2"))
    end

    test "becomes that ticket's first draft, or a note there says why it could not" do
      :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: "sub-1", issue_identifier: "PLN-3"})
      own = %{@own | checks: [Map.put(@check, :id, "c4")]}
      assert TicketPlan.draft_split_off(@repo_key, "sub-1", own, "conductor-1") == :ok
      # The parent's turn that wrote it, and the ids its text may name.
      assert [%{run_id: "conductor-1", payload: %{checks: [%{id: "c4"}], by: "grooming"}}] = RunStore.list_ticket_events("sub-1", types: ["plan.drafted"])

      # Once only: a split carried out again adds none.
      assert TicketPlan.draft_split_off(@repo_key, "sub-1", own, "conductor-1") == :ok
      assert [_one] = RunStore.list_ticket_events("sub-1", types: ["plan.drafted"])

      :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: "sub-2", issue_identifier: "PLN-4"})

      unstated = %{own | checks: [%{id: "c1", kind: "outcome", statement: "x", type: "qa_step", proof: "qa"}]}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert TicketPlan.draft_split_off(@repo_key, "sub-2", unstated, "conductor-1") == :ok
          assert TicketPlan.draft_split_off(@repo_key, "sub-2", %{own | size: nil}, "conductor-1") == :ok
        end)

      assert log =~ "issue_id=sub-2"
      assert RunStore.list_ticket_events("sub-2", types: ["plan.drafted"]) == []
      assert [%{payload: %{status: true, text: "The plan written for this ticket when its parent was split could not be taken" <> _why}}] = RunStore.list_ticket_events("sub-2", types: ["note"])
    end
  end

  describe "the ask" do
    test "every ask, oldest first, with where it came from" do
      {:ok, first} = TicketPlan.record_ask(@repo_key, @issue_id, "Show the plan.", at: at(0))
      from_message = [source: "message", from: "evt-9", actor: {:person, "the Director"}, at: at(1)]
      {:ok, second} = TicketPlan.record_ask(@repo_key, @issue_id, "And its checks.", from_message)
      {:ok, third} = TicketPlan.record_ask(@repo_key, @issue_id, "Only the model.", source: "parent", from: "PLN-1", at: at(2))

      assert second.actor == %{kind: :person, name: "the Director"}

      assert TicketPlan.ask(@issue_id) == [
               %{text: "Show the plan.", source: "linear", from: nil, at: at(0), event_id: first.id},
               %{text: "And its checks.", source: "message", from: "evt-9", at: at(1), event_id: second.id},
               %{text: "Only the model.", source: "parent", from: "PLN-1", at: at(2), event_id: third.id}
             ]

      assert TicketPlan.ask("no-such-issue") == []
      assert {:error, {:invalid_payload, [:text]}} = TicketPlan.record_ask(@repo_key, @issue_id, " ")
      assert {:error, {:invalid_payload, [:source]}} = TicketPlan.record_ask(@repo_key, @issue_id, "x", source: "comment")
    end
  end

  describe "notes and the parent" do
    test "the notes a run tagged, oldest first; a note with no tag is not one" do
      agent = {:agent, "run-1", "implementation"}
      {:ok, _plain} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "Chose the table."}, actor: agent, at: at(0))
      {:ok, found} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "The export has no test.", tag: "discovery"}, actor: agent, at: at(1))
      {:ok, fault} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "The base build is red.", tag: "base_fault"}, actor: agent, at: at(2))

      assert TicketPlan.notes(@issue_id) == [
               %{text: "The export has no test.", tag: "discovery", at: at(1), event_id: found.id},
               %{text: "The base build is red.", tag: "base_fault", at: at(2), event_id: fault.id}
             ]
    end

    test "the parent is the ticket the record names, when Symphony holds its record" do
      assert TicketPlan.parent_id(@issue_id) == nil
      assert TicketPlan.parent_id("no-such-issue") == nil

      child = %{repo_key: @repo_key, issue_id: @issue_id, issue_identifier: "PLN-2", parent: %{identifier: "PLN-1"}}
      :ok = RunStore.put_ticket_state(child)
      assert TicketPlan.parent_id(@issue_id) == nil

      :ok = RunStore.put_ticket_state(%{repo_key: "other-repo", issue_id: "plan-parent", issue_identifier: "PLN-1"})
      assert TicketPlan.parent_id(@issue_id) == "plan-parent"
    end
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
