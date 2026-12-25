defmodule SymphonyElixir.AgentTools.ArgumentShape do
  @moduledoc """
  Whether the arguments of a tool's call have the shape its `inputSchema` gives, read before the tool
  runs: an object where it takes an object, a list where it takes a list, and neither where it takes a
  plain value. An agent that writes a list as text, `"[{...}]"`, is told which argument it is, what it
  sent and the shape wanted, in place of a tool that fails on it.

  What a plain value must be, which arguments are required and what they may say is each tool's own to
  refuse, in its own words. A null is an argument that was not given.
  """

  # The tools that take an argument written in more ways than their schema says, and refuse the rest in
  # words of their own: the two verdicts, and the runner's `ui_*` (`SymphonyElixir.Runner.UiTools`).
  @verdict_tools ~w(qa_verdict review_verdict)

  @doc """
  `check/2` for a call of the tool `name`, before it runs. A tool that takes an argument written in more
  ways than its schema says reads its own.
  """
  @spec check_call(String.t(), map(), term()) :: :ok | {:error, {:argument_shape, String.t()}}
  def check_call("ui_" <> _name, _schema, _arguments), do: :ok
  def check_call(name, _schema, _arguments) when name in @verdict_tools, do: :ok
  def check_call(_name, schema, arguments), do: check(schema, arguments)

  @doc "`:ok`, or `{:error, {:argument_shape, message}}` for the first argument of another shape than `schema` gives it."
  @spec check(map(), term()) :: :ok | {:error, {:argument_shape, String.t()}}
  def check(schema, arguments) do
    case shape_fault(schema, arguments, nil) do
      nil -> :ok
      {path, schema, value} -> {:error, {:argument_shape, "#{subject(path)} must be #{wanted(schema)}, and you sent #{sent(value)}."}}
    end
  end

  defp shape_fault(_schema, nil, _path), do: nil

  defp shape_fault(schema, value, path) do
    if shape(value) in shapes(schema), do: shape_fault_within(schema, value, path), else: {path, schema, value}
  end

  defp shape_fault_within(%{"properties" => properties}, %{} = value, path) do
    Enum.find_value(properties, fn {name, schema} -> shape_fault(schema, value[name], if(path, do: "#{path}.#{name}", else: name)) end)
  end

  defp shape_fault_within(%{"items" => schema}, [_ | _] = values, path) do
    values |> Enum.with_index() |> Enum.find_value(fn {value, index} -> shape_fault(schema, value, "#{path}[#{index}]") end)
  end

  defp shape_fault_within(_schema, _value, _path), do: nil

  # A schema that names no type takes any.
  defp shapes(%{"type" => types}), do: types |> List.wrap() |> Enum.map(&if(&1 in ["object", "array"], do: &1, else: "plain"))
  defp shapes(_schema), do: ["object", "array", "plain"]

  defp shape(%{}), do: "object"
  defp shape(value) when is_list(value), do: "array"
  defp shape(_value), do: "plain"

  defp subject(nil), do: "The arguments"
  defp subject(path), do: "`#{path}`"

  defp wanted(%{"type" => types} = schema), do: types |> List.wrap() |> List.delete("null") |> Enum.map_join(" or ", &wanted(&1, schema))

  defp wanted("object", %{"properties" => %{} = properties}) when properties != %{}, do: "an object with #{names(Map.keys(properties))}"
  defp wanted("object", _schema), do: "an object"
  defp wanted("array", %{"items" => %{"type" => "object"} = items}), do: "a list, each item #{wanted(items)}"
  defp wanted("array", %{"items" => %{"type" => type}}) when is_binary(type), do: "a list of #{type}s"
  defp wanted("array", _schema), do: "a list"
  defp wanted(type, _schema), do: "one #{type}"

  defp names(names), do: names |> Enum.sort() |> Enum.map_join(", ", &"`#{&1}`")

  defp sent(%{}), do: "an object"
  defp sent(value) when is_list(value), do: "a list"
  defp sent(value) when is_binary(value), do: "text: write the value itself, not text that holds it"
  defp sent(value), do: "`#{inspect(value)}`"
end
