defmodule SymphonyElixir.TestRunner.BuildConditionTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.BuildCondition

  test "a condition holds as Go and Swift read it, and is unknown when a name that decides it is" do
    holds? = fn
      "yes" -> true
      "no" -> false
      _other -> nil
    end

    for {condition, value} <- [
          {"yes", true},
          {"!yes", false},
          {"yes && no", false},
          {"yes || no && no", true},
          {"(yes || no) && !no", true},
          {"what", nil},
          {"what || yes", true},
          {"what && no", false},
          {"what && yes", nil},
          {"!what", nil},
          {"canImport(A) || no", nil},
          {"", nil},
          {"yes yes", nil},
          {"(yes", nil},
          {"yes &&", nil}
        ],
        do: assert(BuildCondition.evaluate(condition, holds?) == value, condition)
  end
end
