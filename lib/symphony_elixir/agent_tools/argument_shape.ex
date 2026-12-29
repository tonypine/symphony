defmodule SymphonyElixir.AgentTools.ArgumentShape do
  @moduledoc """
  Whether the arguments of a tool's call have the shape its `inputSchema` gives, read before the tool
  runs: an object where it takes an object, a list where it takes a list, and neither where it takes a
  plain value. An agent that writes a list as text, `"[{...}]"`, is told which argument it is, what it
  sent and the shape wanted, in place of a tool that fails on it.

  What a plain value must be, which arguments are required and what they may say is each tool's own to
  refuse, in its own words. A null is an argument that was not given.

  The question tool's fields are nested, and a field given one level off reads as one left out: its call
  is also told each field that is not where the schema has it, and where it goes.
  """

  # The tools that take an argument written in more ways than their schema says, and refuse the rest in
  # words of their own: the two verdicts, and the runner's `ui_*` (`SymphonyElixir.Runner.UiTools`).
  @verdict_tools ~w(qa_verdict review_verdict)
  @question_tool "linear_request_human_action"

  @doc """
  `check/2` for a call of the tool `name`, before it runs. A tool that takes an argument written in more
  ways than its schema says reads its own.
  """
  @spec check_call(String.t(), map(), term()) :: :ok | {:error, {:argument_shape, String.t()}}
  def check_call("ui_" <> _name, _schema, _arguments), do: :ok
  def check_call(name, _schema, _arguments) when name in @verdict_tools, do: :ok

  def check_call(@question_tool, schema, arguments) do
    with :ok <- check(schema, arguments), do: check_places(schema, arguments)
  end

  def check_call(_name, schema, arguments), do: check(schema, arguments)

  @doc "`:ok`, or `{:error, {:argument_shape, message}}` for the first argument of another shape than `schema` gives it."
  @spec check(map(), term()) :: :ok | {:error, {:argument_shape, String.t()}}
  def check(schema, arguments) do
    case shape_fault(schema, arguments, nil) do
      nil -> :ok
      {path, schema, value} -> {:error, {:argument_shape, "#{subject(path)} must be #{wanted(schema)}, and you sent #{sent(value)}."}}
    end
  end

  # Every field of `arguments` the schema does not have there, each with the place it goes, or with what its place takes.
  defp check_places(schema, arguments) do
    case misplaced(schema, arguments, nil) do
      [] -> :ok
      misplaced -> {:error, {:argument_shape, Enum.map_join(misplaced, " ", &placing(&1, field_paths(schema, nil)))}}
    end
  end

  defp misplaced(%{"properties" => properties}, %{} = value, path) do
    own = for name <- Map.keys(value), not is_map_key(properties, name), do: {path, name, Map.keys(properties)}
    own ++ Enum.flat_map(properties, fn {name, schema} -> misplaced(schema, value[name], join(path, name)) end)
  end

  defp misplaced(%{"items" => schema}, [_ | _] = values, path) do
    values |> Enum.with_index() |> Enum.flat_map(fn {value, index} -> misplaced(schema, value, "#{path}[#{index}]") end)
  end

  defp misplaced(_schema, _value, _path), do: []

  # The path of every field that is not inside a list, by its name.
  defp field_paths(%{"properties" => properties}, path) do
    Enum.reduce(properties, %{}, fn {name, schema}, paths -> schema |> field_paths(join(path, name)) |> Map.merge(paths) |> Map.put(name, join(path, name)) end)
  end

  defp field_paths(_schema, _path), do: %{}

  defp placing({path, name, taken}, field_paths) do
    given = join(path, name)

    case field_paths do
      %{^name => place} -> "`#{given}` goes #{beside_or_in(place, path)}: give it as `#{place}`."
      _none -> "There is no `#{given}`: #{if path, do: "`#{path}`", else: "the tool"} takes #{names(taken)}."
    end
  end

  defp beside_or_in(place, path) do
    case place |> String.split(".") |> Enum.drop(-1) do
      [] -> "beside `#{path |> String.split([".", "["]) |> hd()}`"
      parents -> "in `#{Enum.join(parents, ".")}`"
    end
  end

  defp join(nil, name), do: name
  defp join(path, name), do: "#{path}.#{name}"

  defp shape_fault(_schema, nil, _path), do: nil

  defp shape_fault(schema, value, path) do
    if shape(value) in shapes(schema), do: shape_fault_within(schema, value, path), else: {path, schema, value}
  end

  defp shape_fault_within(%{"properties" => properties}, %{} = value, path) do
    Enum.find_value(properties, fn {name, schema} -> shape_fault(schema, value[name], join(path, name)) end)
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
