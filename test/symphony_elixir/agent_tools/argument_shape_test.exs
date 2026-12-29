defmodule SymphonyElixir.AgentTools.ArgumentShapeTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.ArgumentShape
  alias SymphonyElixir.Codex.DynamicTool

  defp question_schema, do: Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_request_human_action"))["inputSchema"]

  defp refusal(schema, arguments) do
    {:error, {:argument_shape, message}} = ArgumentShape.check(schema, arguments)
    message
  end

  test "arguments of the schema's shape pass, and what a plain value holds is the tool's to judge" do
    option = %{"label" => "A", "effect" => "Uses A", "unlocks" => ["WORKFLOW.md"], "tradeoffs" => nil}
    arguments = %{"title" => 5, "decision" => %{"question" => "Which?", "options" => [option]}, "unknown" => [1]}
    assert ArgumentShape.check(question_schema(), arguments) == :ok
    assert ArgumentShape.check(question_schema(), nil) == :ok
    assert ArgumentShape.check(%{}, "anything") == :ok
    assert ArgumentShape.check(%{"properties" => %{"any" => %{}}}, %{"any" => [%{}]}) == :ok
    assert ArgumentShape.check(%{"type" => "object"}, %{"any" => []}) == :ok
    assert ArgumentShape.check(%{"type" => ["array", "null"]}, [[1]]) == :ok
  end

  test "text where an object or a list goes is refused with the argument and the shape wanted" do
    decision = ~s(\n<parameter name="question">Should the sandbox reach the host?)

    assert refusal(question_schema(), %{"title" => "Allow the host", "decision" => decision}) ==
             "`decision` must be an object with `options`, `question`, `recommendation_reason`, and you sent text: write the value itself, not text that holds it."

    options = ~s([{"label":"Allow the host","effect":"The run reaches it"}])
    message = refusal(question_schema(), %{"decision" => %{"question" => "Which?", "options" => options}})
    assert message =~ "`decision.options` must be a list, each item an object with `back_to_review`, `effect`, `label`, "
    assert message =~ "and you sent text"
    assert refusal(question_schema(), "text") =~ "The arguments must be an object with `decision`, "
  end

  test "every tool answers text where it takes an object or a list with a refusal in words" do
    for scope <- [:default, :conductor, :qa, :read_only], spec <- DynamicTool.tool_specs(scope) do
      tool = spec["name"]

      for {name, %{"type" => type}} <- spec["inputSchema"]["properties"], type in ["object", "array"] do
        response = DynamicTool.execute(tool, %{name => "[not a list"}, tool_scope: scope)
        assert %{"success" => false, "output" => output} = response, "#{tool} took text for #{name}"
        assert %{"error" => %{} = error} = Jason.decode!(output)
        if tool not in ["qa_verdict", "review_verdict"], do: assert(%{"code" => "argument_shape", "message" => "`" <> _named} = error)
      end
    end
  end

  test "a question's field put in another place is refused with the place it goes, and one it does not take with what it takes" do
    ask = fn arguments -> ArgumentShape.check_call("linear_request_human_action", question_schema(), arguments) end
    option = %{"label" => "A", "effect" => "Uses A", "pause" => true}
    decision = %{"question" => "Which?", "options" => [option], "recommendation_reason" => "Shorter"}
    assert ask.(%{"title" => "Pick", "decision" => decision}) == :ok

    beside = %{"title" => "Pick", "decision" => Map.delete(decision, "recommendation_reason"), "recommendation_reason" => "Shorter"}
    assert ask.(beside) == {:error, {:argument_shape, "`recommendation_reason` goes in `decision`: give it as `decision.recommendation_reason`."}}

    assert ask.(%{"decision" => Map.put(decision, "why", "Two fit")}) == {:error, {:argument_shape, "`decision.why` goes beside `decision`: give it as `why`."}}

    assert {:error, {:argument_shape, message}} = ask.(%{"decision" => %{"options" => [option, Map.put(option, "reason", "x")]}, "notes" => "y"})
    assert message =~ "There is no `decision.options[1].reason`: `decision.options[1]` takes `back_to_review`, `effect`, `label`, "
    assert message =~ "There is no `notes`: the tool takes `decision`, `if_unanswered`, `title`, `unblocks`, `why`."

    assert {:error, {:argument_shape, "`decision` must be an object with " <> _}} = ask.(%{"decision" => "text", "notes" => "y"})
  end

  test "each other shape is named as it was sent" do
    assert refusal(question_schema(), %{"decision" => %{"options" => [%{"label" => "A"}, "B"]}}) =~ "`decision.options[1]` must be an object with"
    assert refusal(question_schema(), %{"decision" => %{"options" => [%{"unlocks" => 3}]}}) == "`decision.options[0].unlocks` must be a list of strings, and you sent `3`."
    assert refusal(question_schema(), %{"title" => ["A"]}) == "`title` must be one string, and you sent a list."
    assert refusal(%{"type" => ["array", "null"]}, %{}) == "The arguments must be a list, and you sent an object."
    assert refusal(%{"type" => "object"}, true) == "The arguments must be an object, and you sent `true`."
  end
end
