defmodule SymphonyElixir.TestRunner.JvmTests do
  @moduledoc """
  Lists the tests a Java or Kotlin test file declares, for `SymphonyElixir.TestRunner.Gradle`: the
  functions with a test annotation (`@Test`, `@ParameterizedTest`) of its classes. The tests a class may
  inherit from another it extends or implements are left out and said; the class is among `select`,
  so the file still runs whole. A file with a class of tests inside a class, a class of tests with no test
  read in it, or that does not parse is `:unknown`
  (`c:SymphonyElixir.TestRunner.Adapter.tests_in/2`).
  """

  alias SymphonyElixir.TestRunner.{Adapter, SourceCode}

  @token ~r/
    (?<class>(?<![.:\w])(?:class|object|interface|enum|record)\s+(?<name>[A-Za-z_]\w*)(?<head>[^{};@]*?)(?<open>\{|(?=\n\s*\n|\n\S|\z)))
    |(?<test>@\w*(?:Test|Property|Theory|TestFactory|TestTemplate)\b(?!\s*[:.]))
    |(?<function>\bfun\s+(?<kotlin>\w+)\(|\bvoid\s+(?<java>\w+)\()
    |(?<brace>[{}])
  /x

  @test_type ~r/(?:Tests?|Spec)$/

  @doc "The tests of the Java or Kotlin test file at `file`, its `source`: each `<class>.<test>`, and `select`, the full names of their classes."
  @spec read(String.t(), String.t()) :: {:ok, Adapter.tests()} | :unknown
  def read(file, source) do
    with {:ok, code} <- source |> name_quoted() |> SourceCode.blank_text(:jvm),
         %{unsure: false} = found <- scan(code),
         false <- found.tests == [] and found.heirs == [] and Regex.match?(@test_type, Path.rootname(file)) do
      tests = Enum.reverse(found.tests)
      package = package(code)
      heirs = Enum.reverse(found.heirs)
      select = for class <- Enum.uniq(Enum.map(tests, & &1.class) ++ heirs), do: Enum.join(package ++ [class], ".")
      tests = Enum.map(tests, &%{name: "#{&1.class}.#{test_name(source, &1)}", line: SourceCode.line(code, &1.offset)})
      # A file of helpers alone may look the same: no filter is sure to name a test.
      select = if tests == [] and heirs != [], do: :unknown, else: select
      {:ok, SourceCode.listed(select, tests, Enum.map(heirs, &"any tests #{&1} inherits from what it extends or implements"))}
    else
      _unread -> :unknown
    end
  end

  defp package(code) do
    case Regex.run(~r/^\s*package\s+([\w.]+)/m, code, capture: :all_but_first) do
      [package] -> [package]
      nil -> []
    end
  end

  # Kotlin names a test in words between backticks: as a plain name of the same length, so offsets stay.
  defp name_quoted(source), do: Regex.replace(~r/(?<=fun )`[^`\n]+`/, source, &String.duplicate("_", byte_size(&1)))

  defp test_name(source, %{name_offset: offset, name: name}), do: source |> binary_part(offset, byte_size(name)) |> String.trim("`")

  defp scan(code) do
    start = %{depth: 0, class: nil, classes: [], heirs: [], tests: [], annotated: false, unsure: false}

    found =
      @token
      |> Regex.scan(code, return: :index, capture: :first)
      |> Enum.reduce(start, fn [{offset, length}], state -> token(binary_part(code, offset, length), offset, state) end)

    untested = (found.classes -- Enum.map(found.tests, & &1.class)) -- found.heirs
    %{found | unsure: found.unsure or found.annotated or untested != []}
  end

  defp token("{", _offset, state), do: %{state | depth: state.depth + 1}
  defp token("}", _offset, %{depth: 1} = state), do: %{state | depth: 0, class: nil}
  defp token("}", _offset, state), do: %{state | depth: state.depth - 1}
  # Two test annotations with no function read between them: one is on something not read here.
  defp token("@" <> _annotation, _offset, state), do: %{state | annotated: true, unsure: state.unsure or state.annotated}

  defp token(text, offset, state) do
    case Regex.named_captures(@token, text) do
      %{"class" => "", "kotlin" => kotlin, "java" => java} -> function(kotlin <> java, offset + byte_size(text), state)
      found -> class(found, state)
    end
  end

  defp function(_name, _end, %{annotated: false} = state), do: state
  defp function(_name, _end, %{class: class, depth: depth} = state) when class == nil or depth != 1, do: %{state | annotated: false, unsure: true}

  defp function(name, ends, state) do
    test = %{class: state.class, name: name, offset: ends, name_offset: ends - byte_size(name) - 1}
    %{state | annotated: false, tests: [test | state.tests]}
  end

  defp class(%{"name" => name, "head" => head, "open" => open}, state) do
    top? = state.depth == 0
    extends? = Regex.match?(~r/:|\bextends\b|\bimplements\b/, Regex.replace(~r/\([^()]*\)/, head, ""))
    test_type? = Regex.match?(@test_type, name)

    open(
      %{
        state
        | classes: if(top? and test_type?, do: [name | state.classes], else: state.classes),
          heirs: if(top? and extends?, do: [name | state.heirs], else: state.heirs),
          unsure: state.unsure or (not top? and test_type?),
          annotated: false
      },
      name,
      open
    )
  end

  defp open(%{depth: 0} = state, name, "{"), do: %{state | depth: 1, class: name}
  defp open(state, _name, "{"), do: %{state | depth: state.depth + 1}
  defp open(state, _name, _no_body), do: state
end
