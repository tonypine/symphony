defmodule SymphonyElixir.CheckTypeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.CheckType
  alias SymphonyElixir.TicketEvents.Types

  @plan %{version: 1, reason: "Grooming", by: "grooming", shape: "single", layers: [], summary: "s", text: "t", size: %{tokens: 1, runs: 1}}

  test "each type names how its check is proved, and the event catalog takes every type and proof" do
    assert CheckType.types() == ~w(design_match qa_step removed test)
    assert Enum.map(CheckType.types(), &CheckType.proof/1) == ~w(design qa search test)

    for type <- CheckType.types() do
      check = %{id: "c1", kind: "outcome", statement: "It holds.", type: type, proof: CheckType.proof(type), search: "old", path: "lib"}
      assert {:ok, _payload} = Types.validate("plan.written", Map.put(@plan, :checks, [check]), :machine, nil)
    end

    odd = %{id: "c1", kind: "outcome", statement: "It holds.", type: "artifact", proof: "attached"}
    assert {:error, {:invalid_payload, _fields}} = Types.validate("plan.written", Map.put(@plan, :checks, [odd]), :machine, nil)
  end

  test "a stored check keeps its type; one without derives it from its kind and proof, and one that fits none is not a check" do
    assert CheckType.typed(%{type: "removed", proof: "search"}) == %{type: "removed", proof: "search"}
    assert %{type: "test"} = CheckType.typed(%{kind: "outcome", proof: "test"})
    assert %{type: "design_match"} = CheckType.typed(%{kind: "qa", proof: "design"})
    assert %{type: "qa_step"} = CheckType.typed(%{kind: "outcome", proof: "qa"})
    assert %{type: "qa_step"} = CheckType.typed(%{kind: "qa", proof: "attached"})
    assert %{type: "test"} = CheckType.typed(%{"kind" => "outcome", "proof" => "test"})
    assert CheckType.typed(%{kind: "evidence", proof: "attached"}) == nil
    assert CheckType.typed(%{kind: "outcome", proof: "ci"}) == nil
  end

  test "QA walks a qa_step and an older qa check; a design check may also say where it is drawn" do
    assert CheckType.walked?(%{type: "qa_step", kind: "evidence"})
    assert CheckType.walked?(%{"kind" => "qa", "proof" => "qa"})
    refute CheckType.walked?(%{type: "design_match", kind: "evidence"})
    assert CheckType.placed?(%{"type" => "design_match"})
    assert CheckType.placed?(%{kind: "qa"})
    refute CheckType.placed?(%{type: "test", kind: "outcome"})
  end
end
