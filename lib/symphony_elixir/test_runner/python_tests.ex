defmodule SymphonyElixir.TestRunner.PythonTests do
  @moduledoc """
  Lists the tests a Python test file declares, for `SymphonyElixir.TestRunner.PythonUnittest`: the
  `test…` methods of its classes of `unittest.TestCase`, each named `<class>.<method>`. What it
  cannot be sure of is left out and said (`left_out`): the tests a class inherits (from a class of
  tests, or from any other base beside `TestCase`, a mixin), the tests of a
  class whose base is another file's, a test inside a condition, and `load_tests`.
  """

  alias SymphonyElixir.TestRunner.{Adapter, SourceCode}

  @statement ~r/^(?<indent>[ \t]*)(?:(?<class>class)\s+(?<name>\w+)\s*(?:\[[^\]]*\])?\s*(?:\((?<bases>[^)]*)\))?\s*:|(?:async\s+)?def\s+(?<function>\w+)\s*\(|(?<block>(?:if|elif|else|for|while|try|except|finally|with)\b))/m
  @test_bases ~w(TestCase IsolatedAsyncioTestCase)

  @doc "The tests of the Python test file at `file`, its `source`; `:unknown` when it was not read right."
  @spec read(String.t(), String.t()) :: {:ok, Adapter.tests()} | :unknown
  def read(file, source) do
    case SourceCode.blank_text(source, :python) do
      {:ok, code} -> {:ok, listed(file, code)}
      :error -> :unknown
    end
  end

  defp listed(file, code) do
    start = %{open: [], test_classes: [], plain: [], heirs: [], tests: [], left_out: []}
    statements = Regex.scan(@statement, code, return: :index, capture: :first)
    found = Enum.reduce(statements, start, fn [{offset, length}], state -> statement(binary_part(code, offset, length), offset, state) end)
    tests = for {name, offset} <- Enum.reverse(found.tests), do: %{name: name, line: SourceCode.line(code, offset)}
    SourceCode.listed([file], tests, Enum.reverse(found.left_out))
  end

  defp statement(text, offset, state) do
    found = Regex.named_captures(@statement, text)
    indent = String.length(found["indent"])
    state = %{state | open: Enum.drop_while(state.open, &(&1.indent >= indent))}

    cond do
      found["class"] != "" -> class(found, indent, state)
      found["function"] != "" -> function(found["function"], indent, offset + String.length(found["indent"]), state)
      true -> open(state, %{kind: :block, indent: indent})
    end
  end

  defp class(%{"name" => name, "bases" => bases}, indent, %{open: []} = state) do
    bases = base_names(bases)
    givers = Enum.filter(bases, &may_give_tests?(&1, state))

    cond do
      not Enum.any?(bases, &(&1 in @test_bases or &1 in state.test_classes)) ->
        plain = if bases == [], do: [name | state.plain], else: state.plain
        open(%{state | plain: plain}, %{kind: :other_class, name: name, bases: bases, indent: indent})

      givers == [] ->
        tests_of(state, name, indent)

      true ->
        %{state | heirs: [name | state.heirs]}
        |> tests_of(name, indent)
        |> leave_out("the tests #{name} inherits from #{Enum.join(givers, ", ")}")
    end
  end

  defp class(_found, indent, state), do: open(state, %{kind: :inner, indent: indent})

  defp base_names(bases) do
    bases
    |> String.split(",")
    |> Enum.map(&(&1 |> String.split(".") |> List.last() |> String.trim()))
    |> Enum.reject(&(&1 in ["", "object"] or String.contains?(&1, "=")))
  end

  # A class of tests gives the ones it has or inherits. Any other base gives its `test…` methods: another
  # file's, or a mixin of this one that has some.
  defp may_give_tests?(base, state) do
    if base in state.test_classes,
      do: base in state.heirs or Enum.any?(state.tests, &String.starts_with?(elem(&1, 0), base <> ".")),
      else: base not in @test_bases and base not in state.plain
  end

  defp tests_of(state, name, indent), do: open(%{state | test_classes: [name | state.test_classes]}, %{kind: :test_class, name: name, indent: indent})

  defp function("load_tests", 0, _offset, state), do: state |> leave_out("the tests its load_tests makes as they run") |> open(%{kind: :inner, indent: 0})

  defp function("test" <> _name = name, indent, offset, state) do
    state =
      case state.open do
        [%{kind: :test_class, name: class} | _outer] ->
          %{state | tests: [{"#{class}.#{name}", offset} | state.tests]}

        # A helper for other classes to inherit, or a class of tests: its base is another file's.
        [%{kind: :other_class, name: class, bases: [_ | _] = bases} | _outer] ->
          leave_out(state, "the tests of #{class}, whose base #{Enum.join(bases, ", ")} is declared in another file")

        [%{kind: :block} | _outer] ->
          leave_out(state, "#{name}, which is inside a condition or another block")

        # A class of no base with `test…` methods gives them to the classes of tests that take it in.
        [%{kind: :other_class, name: class} | _outer] ->
          %{state | plain: List.delete(state.plain, class)}

        _helper ->
          state
      end

    open(state, %{kind: :inner, indent: indent})
  end

  defp function(_name, indent, _offset, state), do: open(state, %{kind: :inner, indent: indent})

  defp open(state, scope), do: %{state | open: [scope | state.open]}
  defp leave_out(state, what), do: %{state | left_out: Enum.uniq([what | state.left_out])}
end
