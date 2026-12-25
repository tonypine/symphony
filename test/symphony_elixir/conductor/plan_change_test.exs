defmodule SymphonyElixir.Conductor.PlanChangeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Conductor.PlanChange

  @last_draft %{
    "shape" => "split",
    "layers" => ["api"],
    "parts" => ["server"],
    "summary" => "It keeps the filter.",
    "text" => "Approach: keep it.\n\nTests: none.\n\nAssumptions: none.",
    "checks" => [
      %{"id" => "c1", "kind" => "outcome", "type" => "test", "proof" => "test", "statement" => "It is kept."},
      %{"id" => "c2", "kind" => "evidence", "type" => "qa_step", "statement" => "It reads.", "action" => "Look", "setting" => %{"source" => "live"}, "walked_on" => []}
    ],
    "size" => %{"tokens" => 1, "runs" => 1},
    "sub_tickets" => [%{"key" => "s1", "title" => "The API", "ask" => "Store the filter."}, %{"key" => "s2", "title" => "The list", "ask" => "Read it.", "after" => ["s1"]}]
  }

  defp changed(change), do: PlanChange.apply_to(change, @last_draft)

  test "what the change does not name stands, and one that names nothing is the last draft again" do
    assert changed(%{}) == {:ok, @last_draft}
    assert {:ok, plan} = changed(%{"summary" => "It keeps it.", "limits" => [], "layers" => nil})
    assert plan == Map.merge(@last_draft, %{"summary" => "It keeps it.", "limits" => []})
  end

  test "edits of the text are made in order, each on what the ones before it left" do
    edits = [
      %{"find" => "keep it", "replace" => "keep it in the view state"},
      %{"find" => "view state.", "replace" => "view state, per window."},
      %{"find" => "\n\nAssumptions: none.", "replace" => ""}
    ]

    assert {:ok, %{"text" => "Approach: keep it in the view state, per window.\n\nTests: none."}} = changed(%{"text_edits" => edits})
  end

  test "an edit replaces a long passage by its first and last words" do
    passage = %{"find" => "Approach:", "through" => "none.", "replace" => "Approach: store it."}
    assert {:ok, %{"text" => "Approach: store it.\n\nAssumptions: none."}} = changed(%{"text_edits" => [passage]})
    assert {:error, why} = changed(%{"text_edits" => [%{passage | "through" => "Limits:"}, %{passage | "through" => ""}]})
    assert why =~ ~s(finds no "Limits:" after its `find`)
    assert why =~ "`plan_change.text_edits[2]` must hold the passage's last words in `through`"
  end

  test "a check changes by its id, a new one goes last, and one removed goes" do
    new = %{"kind" => "evidence", "type" => "test", "statement" => "It survives a reload."}
    assert {:ok, %{"checks" => checks}} = changed(%{"checks" => [new, %{"id" => "c2", "statement" => "It reads well."}], "removed_checks" => ["c1"]})
    # Its other fields are the stored check's to carry; the reader asks where it is walked.
    assert checks == [%{"id" => "c2", "type" => "qa_step", "statement" => "It reads well.", "setting" => %{"source" => "live"}, "walked_on" => []}, new]
  end

  test "a sub-ticket changes by its key, and a new one takes a key none had" do
    change = %{
      "sub_tickets" => [%{"key" => "s2", "ask_edits" => [%{"find" => "Read it", "replace" => "Read the stored filter"}]}, %{"title" => "The docs", "ask" => "Say so."}],
      "removed_sub_tickets" => ["s1"]
    }

    assert {:ok, %{"sub_tickets" => [list, docs]}} = changed(change)
    assert list == %{"key" => "s2", "title" => "The list", "ask" => "Read the stored filter.", "after" => ["s1"]}
    assert docs == %{"key" => "s3", "title" => "The docs", "ask" => "Say so."}

    assert {:ok, %{"sub_tickets" => [_api, _list, %{"key" => "docs"}, "s4"]}} = changed(%{"sub_tickets" => [%{"key" => "docs", "title" => "The docs", "ask" => "x"}, "s4"]})

    own_keys = put_in(@last_draft["sub_tickets"], [%{"key" => "api", "title" => "A", "ask" => "a"}, %{"key" => "s1b", "title" => "B", "ask" => "b"}])
    assert {:ok, %{"sub_tickets" => [_a, _b, %{"key" => "s1"}]}} = PlanChange.apply_to(%{"sub_tickets" => [%{"title" => "C", "ask" => "c"}]}, own_keys)
  end

  test "a sub-ticket's own plan changes in the same form, its services too, and one with none takes a whole one" do
    own = %{"shape" => "single", "text" => "Read it somewhere.", "checks" => [%{"id" => "c1", "type" => "test", "statement" => "It reads."}], "services" => ["redis"]}
    draft = update_in(@last_draft["sub_tickets"], fn [api, list] -> [api, Map.put(list, "plan", own)] end)
    entry = fn entry -> PlanChange.apply_to(%{"sub_tickets" => [entry]}, draft) end
    edit = %{"text_edits" => [%{"find" => "somewhere", "replace" => "from the API"}]}

    assert {:ok, %{"sub_tickets" => [_api, list]}} = entry.(%{"key" => "s2", "plan_change" => Map.put(edit, "services", ["postgres"])})
    assert list["plan"] == %{own | "text" => "Read it from the API.", "services" => ["postgres"]}
    assert list["ask"] == "Read it."
    refute Map.has_key?(list, "plan_change")

    assert {:ok, %{"sub_tickets" => [%{"plan" => ^own}, _list]}} = entry.(%{"key" => "s1", "plan" => own})
    assert {:ok, %{"sub_tickets" => [_api, %{"plan" => nil}]}} = entry.(%{"key" => "s2", "plan" => nil})

    assert {:error, why} = entry.(%{"key" => "s2", "plan_change" => %{"text_edits" => [%{"find" => "nowhere", "replace" => ""}]}})
    assert why =~ "in `plan_change.sub_tickets.s2`, `plan_change.text_edits[1]` finds \"nowhere\" nowhere"
    assert {:error, why} = entry.(%{"key" => "s1", "plan_change" => edit})
    assert why =~ "`plan_change.sub_tickets.s1.plan_change` must be an object, and that sub-ticket must have a `plan` to change"
  end

  test "a plan made single holds no sub-tickets, and one made a split takes the new ones" do
    assert {:ok, single} = changed(%{"shape" => "single"})
    refute Map.has_key?(single, "sub_tickets")

    assert {:ok, %{"sub_tickets" => [%{"key" => "s1"}]}} = PlanChange.apply_to(%{"shape" => "split", "sub_tickets" => [%{"title" => "The API", "ask" => "x"}]}, single)
  end

  test "a change that cannot be made as given is refused whole, with every reason" do
    long = String.duplicate("x", 90)

    change = %{
      "text_edits" => [%{"find" => "none", "replace" => "some"}, %{"find" => long, "replace" => ""}, %{"find" => "", "replace" => "x"}],
      "checks" => [%{"id" => "c9", "statement" => "x"}],
      "removed_checks" => "c1",
      "sub_tickets" => [%{"key" => "s1", "ask_edits" => "x"}],
      "removed_sub_tickets" => ["s7"],
      "remove_checks" => ["c1"]
    }

    assert {:error, why} = changed(change)

    for reason <- [
          "`plan_change` takes no `remove_checks`",
          "`plan_change.text_edits[1]` finds \"none\" 2 times: give more of the words around it",
          "`plan_change.text_edits[2]` finds \"#{String.duplicate("x", 80)}...\" nowhere: copy the words as they stand",
          "`plan_change.text_edits[3]` must hold the words to `find`",
          "`plan_change.removed_checks` must be a list",
          "the last draft holds no check \"c9\"",
          "the last draft holds no sub-ticket \"s7\"",
          "`plan_change.sub_tickets.s1.ask_edits` must be a list"
        ],
        do: assert(why =~ reason)

    assert PlanChange.apply_to(%{}, nil) == {:error, "there is no `last_draft` to change: give the whole `plan`"}
  end
end
